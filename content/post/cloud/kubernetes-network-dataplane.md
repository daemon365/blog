---
title: "从 Pod 到 Service，深入理解 Kubernetes 网络数据包的完整流转过程"
date: 2026-12-31T18:30:00+08:00
description: "从 Pod 里的一条 curl 命令开始，跟踪一个 TCP SYN 怎样经过 veth、宿主机路由和 VXLAN 到达后端。结合 Calico Felix 和 kube-proxy 源码，分析 NodePort 源地址、NetworkPolicy、eBPF 与 NodeLocal DNSCache。"
versions: ["Kubernetes v1.35.0", "Calico v3.31.4", "Linux v6.12", "CNI plugins v1.9.0", "CoreDNS v1.13.1", "node-cache 1.26.4"]
sources:
  - "https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/l3_route_resolver.go"
  - "https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier.go"
  - "https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/tc.c"
  - "https://github.com/kubernetes/dns/blob/5c70f6cabb00e98e836fa0e4edf71f7b0b0e270b/cmd/node-cache/app/cache_app.go"
tags: [kubernetes, calico, network, ebpf, kube-proxy, dns]
categories: [cloud]
image: "/images/net-topology.png"
series: ["Kubernetes 网络"]
seriesOrder: 4
showToc: true
---

## 前言

在上一篇 [从源码看 Calico 如何为 Pod 配网](/post/cloud/calico-bin/) 中，我们跟着 `CNI ADD` 给 Pod 分配了 IP，创建了 veth pair，也配好了路由。到这里，Calico 的 CNI 二进制程序就可以退出了。

现在我们在这个 Pod 里执行下面三条命令，假设访问的是同一个应用。

```bash
curl http://10.244.1.11:8080
curl http://10.96.10.100
curl http://backend.default.svc.cluster.local
```

第一条命令里，两个 Pod 的 IP 只差了 1，在 Pod 里看 ARP 表，却很可能找不到 `10.244.1.11`。第二条访问的是 Service。用 kube-proxy 的 iptables 模式，在宿主机执行 `ip addr` 找不到 `10.96.10.100`，执行 `ss -lnt` 也看不到对应的监听端口。

再把 kube-proxy 换成 Calico eBPF，`curl` 访问的还是这个 ClusterIP，在 Pod 里抓到的第一个 TCP SYN，目的地址可能已经是后端 Pod 的 IP 了。

![三个节点的底层子网、四个 Pod 以及 backend 的三个候选后端](/images/net-topology.png)

为便于推演，下文使用一组固定示例拓扑。设备名、命令输出、规则节选和报文字段都是配合源码整理的示例。

Node A（192.168.1.11/24）和 Node B（192.168.1.12/24）在同一个二层网络，访问 Node C（192.168.2.13/24）要经过路由器。三台机器的 Node IP 双向可达。

几个 Pod 都在 default 命名空间。Pod A（10.244.1.10）、Pod B（10.244.1.11）在 Node A 上，Pod C（10.244.2.20）在 Node B 上，Pod D（10.244.3.30）在 Node C 上。

Pod A 的 Label 是 `app=frontend`。B、C、D 都是 `app=backend`，监听 TCP 8080。`backend` 的 ClusterIP 是 `10.96.10.100`，端口为 80，NodePort 为 30080。Pod A 访问 Service 时，取源端口为 41000、后端选中 Pod D 的那条连接来分析。

源码用 Kubernetes v1.35.0、Calico v3.31.4 和 Linux v6.12。集群用 containerd、IPv4、Calico IPAM 和 VXLAN CrossSubnet，Calico 和 kube-proxy 都用 iptables 模式。先假设策略放行，Pod 互访不做额外的 NAT。

## 同节点 Pod 之间的 /32 与网关

### 先找到 Pod 的网卡

[CNI 插件调用流程](/post/cloud/cni-call/) 里讲到 containerd 会给普通 Pod 准备 Network Namespace。我们可以在 Node A 上直接进入这个网络命名空间，不需要业务镜像里有 `ip` 命令。

```bash
# Node A，先按名称、namespace 和 UID 确认当前 Ready 的 sandbox
crictl pods --name pod-a
crictl inspectp -o json "$SANDBOX_ID" | jq '.info.pid'
# PID 取上一步 containerd 返回的 sandbox 进程号
ip netns list
nsenter -t "$PID" -n ip addr show dev eth0
nsenter -t "$PID" -n ip -o link show dev eth0
nsenter -t "$PID" -n ip route
nsenter -t "$PID" -n ip route get 10.244.1.11
nsenter -t "$PID" -n ip neigh show dev eth0
```

`ip netns list` 列出的是有名字的网络命名空间挂载。即使列表为空，也可以通过 `/proc/$PID/ns/net` 进去。`.info.pid` 是运行时提供的附加信息，拿不到就找这个 Pod 里一个运行中的普通容器，用它的 PID。这里只切换了网络命名空间，读到的 `/etc/resolv.conf` 还是宿主机的。

把结果放在一起，省去无关字段，示例如下。

```text
eth0@if35    inet 10.244.1.10/32
default via 169.254.1.1 dev eth0
169.254.1.1 dev eth0 scope link
10.244.1.11 via 169.254.1.1 dev eth0 src 10.244.1.10
169.254.1.1 dev eth0 lladdr ee:ee:ee:ee:ee:ee REACHABLE
```

再到宿主机上执行 `ip -o link`，找 ifindex 为 35 的接口。下面把 A、B 对应的两个宿主机接口简写为 `caliA`、`caliB`，实际是带一串字符的 `caliXXXX`。

[dataplane_linux.go 的 DoWorkloadNetnsSetUp](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/cni-plugin/pkg/dataplane/linux/dataplane_linux.go#L125-L167) 创建 veth 时，把 peer 放到宿主机一侧，尝试把这一端的 MAC 设成 `ee:ee:ee:ee:ee:ee`，失败时可以沿用内核生成的地址。再看 Pod 这一端，函数把 IPv4 地址的掩码改成了 /32。

如果给 A 配上 `10.244.1.10/26`，让内核生成一条直连路由，A 访问 `10.244.1.11` 时就会在 eth0 上发 ARP 请求。我们在[Kubernetes CNI](/post/cloud/kubernetes_cni_container_network_interface/)里做 Docker 实验时，两根 veth 都接在 docker0 上，Bridge 可以把广播帧转发过去。这里 eth0 的另一头只有 caliA，B 的 veth 也单独接在宿主机的 IP 协议栈上。

### 169.254.1.1 在哪台机器上

用了 /32，Pod 连网关的直连路由也没有。Calico [先给网关加一条 scope link 路由，再配置经由它的路由](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/cni-plugin/pkg/dataplane/linux/dataplane_linux.go#L238-L263)，用 `169.254.1.1` 这个 IPv4 链路本地地址做下一跳。每个 Pod 都有各自的路由表、邻居表和链路，网关地址可以相同。

如果邻居缓存为空，A 要问的是 `169.254.1.1` 的 MAC。到 Node A 上看一下。

```bash
sysctl net.ipv4.ip_forward
sysctl "net.ipv4.conf.$CALI_A.proxy_arp"
sysctl "net.ipv4.conf.$CALI_A.forwarding"
ip route get 169.254.1.1 from 10.244.1.10 iif "$CALI_A"
ip route get 10.244.1.11 from 10.244.1.10 iif "$CALI_A"
```

[configureSysctls](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/cni-plugin/pkg/dataplane/linux/dataplane_linux.go#L429-L463) 会在宿主机端开启转发、Proxy ARP，并尝试把代理应答的延时调为 0。宿主机可以用 caliA 的 MAC 代答，没必要真的给每个 cali 接口配置这个 IP。

如果 `proxy_arp` 已经打开，A 一直在发 ARP 请求却收不到应答，可以接着查宿主机到网关的路由。Linux 的 [arp_process](https://github.com/torvalds/linux/blob/v6.12/net/ipv4/arp.c#L837-L876) 和 [arp_fwd_proxy](https://github.com/torvalds/linux/blob/v6.12/net/ipv4/arp.c#L474-L498) 在普通代理分支还要检查转发、路由类型和出入接口。比如宿主机没有默认路由，也没有其他通往这个网关的单播路由，就会卡在这里。

最后一条命令模拟的是到 B 的 FIB 查询，正常应该查到 caliB。DNAT 和策略的匹配情况要另外看。

<!-- TODO(作者): 如遇到过 proxy_arp 已开启但网关没有应答，补充当时的宿主机路由和抓包现象。 -->

A 发出的帧，目的 MAC 填的是网关的 MAC，IP 头里的目的地址还是 B。接下来就看宿主机怎么找到 B 对应的设备。

## 从 IPAMBlock 到一条路由

在 Node A 和 Node C 上分别执行 `ip route get 10.244.1.11`。Node A 的路由要指到 caliB，Node C 只要知道这一批 IP 都在 Node A 上就行。上一篇 IPAM 分配地址时用到的 Block，在这里也用上了。

![IPPool 划分地址块，借用地址时由更具体的主机路由覆盖块路由](/images/net-ipam.png)

假设 IPPool 是 `10.244.0.0/16`，[IPv4 默认 blockSize 为 26](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/clientv3/ippool.go#L388-L400)，可以按需划出 1024 个块。每块有 64 个位置，隧道地址、保留地址等都可能占用名额。块越大，能聚合的路由越多，许多只跑了几个 Pod 的节点也容易占着大量空闲地址。块太小，同一个节点可能需要经常申请新块，远端也要维护更多前缀。

前面出现了三种掩码。宿主机的网卡配的是 `/24`，IPAM 按 `/26` 分块，分到 Pod 的 IP 在网卡上配成 `/32`。

### IPAMBlock 的记录内容

在有集群读取权限的机器上可以这样看，以下选取 Kubernetes datastore 的实现。

```bash
calicoctl get ippool -o yaml
calicoctl ipam show --show-blocks
kubectl get blockaffinities.crd.projectcalico.org -o yaml
kubectl get ipamblocks.crd.projectcalico.org -o json |
  jq '.items[] | select(.spec.cidr=="10.244.1.0/26") | .spec'
```

下面截取 [BlockAffinity](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/apis/v3/blockaffinity.go#L40-L49)、[IPAMBlock](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/apis/v3/ipam_block.go#L40-L89) 和 IPAMHandle 的部分字段，省略 metadata、空闲列表等，分配数组只列前 12 项。

```yaml
kind: BlockAffinity
spec:
  node: node-a
  type: host
  cidr: 10.244.1.0/26
  state: confirmed
  deleted: "false"
---
kind: IPAMBlock
spec:
  cidr: 10.244.1.0/26
  affinity: "host:node-a"
  allocations: [null, null, null, null, null, null, null, null, null, null, 0, 1]
  attributes:
    - handle_id: k8s-pod-network.id-a
      secondary: {node: node-a, namespace: default, pod: pod-a}
    - handle_id: k8s-pod-network.id-b
      secondary: {node: node-a, namespace: default, pod: pod-b}
---
kind: IPAMHandle
spec:
  handleID: k8s-pod-network.id-a
  block: {"10.244.1.0/26": 1}
```

`allocations[10]` 等于 0，表示 `10.244.1.10` 的分配信息存在 `attributes[0]` 里，空闲位置填 `null`。对应 [ipam_block.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/ipam/ipam_block.go#L93-L145) 里的赋值语句 `b.Allocations[ordinal] = attrIndexPtr`。IPAMBlock 和内部用的 `model.AllocationBlock` 是同一份数据的两种表示，[可以相互转换](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/backend/k8s/resources/ipam_block.go#L199-L276)。Handle 通常由网络名和 CNI ContainerID 组成，记录在哪些块里各拿了多少个 IP，删除时可以反查。

### 多个节点并发申请地址块

[cmdAdd](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/cni-plugin/pkg/ipamplugin/ipam_plugin.go#L279-L317) 调用 AutoAssign 之前会尝试获取本机文件锁，减少同一台机器上并发创建 Pod 时的冲突。Node A 和 Node B 同时申请，就要靠 datastore 来协调。

看 [findOrClaimBlock 所在的分配循环](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/ipam/ipam.go#L680-L821) 和 [申领过程](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/ipam/ipam_block_reader_writer.go#L171-L285)。优先使用本机已有亲和关系的块。需要新块时，先记录 pending 的亲和关系，再尝试以块 CIDR 为键创建块，成功后确认亲和关系。两台机器可以各自有 pending 记录，但同一个块只能创建成功一次。另一方要读回实际的 affinity，发现归属其他节点就清理自己的待确认记录，重新选择。

已经有了块，两个请求也可能同时读到同一个空闲位置。[assignFromExistingBlock](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/ipam/ipam.go#L1239-L1290) 修改的是读出来的那一版数据。Kubernetes 后端把 Revision 对应到 `metadata.resourceVersion`，先写回的请求更新成功，另一个请求用旧版本写回就会冲突，得重新读块再分配。Handle 计数和 Block 分开更新，写块失败时还要尝试回退计数。进程中途退出，可能留下不一致的记录。

### /26 块路由与 /32 主机路由

这里更正一下上一篇对 `MaxBlocksPerHost` 的描述。看 v3.31.4 的[错误处理和借用分支](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/ipam/ipam.go#L765-L882)，达到块上限遇到 `ErrBlockLimit` 时会直接返回。借用走的是另一个分支。亲和块满足不了请求时，还得看是否允许使用其他块、全局 `StrictAffinity` 是否为 false 等条件，满足后才可能从非亲和块分配。

单独举个例子，Node B 的另一个 Pod 借到了 `10.244.1.42`。如果 Node C 还把整个 `10.244.1.0/26` 无条件交给 Node A，这个 Pod 就收不到包了。Calico [从分配属性找出归属例外](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/backend/model/block.go#L200-L224)，Felix 的 [routesFromBlock](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/l3_route_resolver.go#L675-L709) 会算出两条不同粒度的路由。整块仍指向 Node A，单独的 `10.244.1.42/32` 指向 Node B。最长前缀匹配刚好能解决这个问题，代价是借用多了以后聚合效果变差。

Pod 删除时，cmdDel 通过 [ReleaseByHandle](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/ipam/ipam.go#L1676-L1797) 找回分配，释放它占用的位置。整块还可以留给这个节点，相应的路由也会保留。对于异常退出留下的记录，kube-controllers 还会检查空闲块和[疑似泄漏的分配](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/kube-controllers/pkg/controllers/node/ipam.go#L1104-L1148)。


## Felix 给 Linux 配置路由和策略

给 Pod A 配网的这次 CNI ADD 只在 Node A 上执行。Node C 上通往 Pod A 的路由，以及按 A 的 Label 匹配来源的地址集合，都由 Node C 的 Felix 维护。先看一下 `calico-node` 的启动脚本。

### calico-node 里的几个进程

![Felix 对端点、地址块和策略的计算，以及各个 Linux Manager 的输出](/images/net-felix.png)

`calico-node` 的[启动脚本](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/node/filesystem/etc/rc.local#L42-L69)里，网络后端配成 `vxlan` 或 `none` 时会跳过 BIRD 和 confd。需要 BGP 时，confd 根据 datastore 的内容渲染配置，BIRD 建立对等连接、收发路由。Felix 负责本节点的数据面。是否运行 BIRD 和 IPPool 里是否开启 VXLAN 分开配置，这个 VXLAN 例子用不到 BGP。

前面的 IPAMBlock 记了地址分配情况。要给本地 Pod 配置策略，还得知道接口名、Pod 的 Label、所属的 Namespace 等信息，这些在 WorkloadEndpoint 里，下面简写为 WEP。

用 Kubernetes datastore 时，CNI 调用 [workloadendpoint.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/backend/k8s/resources/workloadendpoint.go#L54-L140) 里的写入逻辑，把 IP、容器 ID 等写到 Pod 注解里。[Watch 的对象也是 Pod](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/backend/k8s/resources/workloadendpoint.go#L392-L441)，再由转换逻辑生成 WEP。直接去查独立的 WEP CRD 可能找不到记录。Pod 的 Label 改了，Felix 也能通过这条路径收到更新。

### 从 daemon.Run 到 Calculation Graph

[felix/daemon/daemon.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/daemon/daemon.go#L179-L285) 中的 `Run` 先读环境变量和本地配置文件，创建 datastore 客户端，再合并全局和节点级配置。环境变量的优先级高于配置文件，节点配置的优先级高于全局配置。接下来初始化数据面驱动，建立[计算图和输入管道](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/daemon/daemon.go#L524-L682)。

看[felixsyncer 订阅的资源](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/backend/syncersv1/felixsyncer/felixsyncerv1.go#L58-L132)，除了 Node、IPPool、WEP、原生 NetworkPolicy 等，用 Calico IPAM 时还会同步 Block。节点少时 Felix 可以直接跟 datastore 同步。节点多了，可以由 Typha 维护上游同步，把快照和后续变化分发给多个 Felix，减少各节点直接 List/Watch 的压力。两种方式收到的数据都要经过缓冲、去重和校验，再交给 `AsyncCalcGraph`。

[NewCalculationGraph](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/calc_graph.go#L137-L254) 里有两个 Dispatcher。一个接收各节点的端点信息，另一个只把本节点的端点交给后面的部分组件。比如 Node C 只需要给本地的 D 生成端点规则，匹配来源地址却可能用到 Node A 上的 Pod 信息。

假设现在给 D 加一条策略，只允许 `app=frontend` 的 Pod 访问。

[ActiveRulesCalculator](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/active_rules_calculator.go#L352-L398) 根据策略选中的本地端点，算出本机要用的策略和 Profile。[RuleScanner](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/rule_scanner.go#L190-L280) 扫描活跃规则里引用的 Selector、命名端口等。另一路的 PolicyResolver 给发生变化的本地端点整理按 Tier、Order 排列的策略。

收到 TCP SYN 时，Node C 能拿来匹配来源的是源 IP。要把 `app=frontend` 换成一组地址，[SelectorAndNamedPortIndex](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/labelindex/named_port_index.go#L536-L661) 得用到各节点的端点、标签和命名端口信息。哪怕 A 已经运行了一个月，今天才添加这条策略，A 的 IP 也要加到集合里。

把 A 的 Label 从 `app=frontend` 改成 `app=worker`，看看 Node C 上发生的事情。

![Pod A 改标签后，Node C 上的 Felix 如何从索引更新到 ipset restore](/images/net-events.png)

如果 `10.244.1.10` 在该集合中只有这一处引用，[计数减到 0](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/labelindex/named_port_index.go#L671-L721) 后会发出成员删除事件。[EventSequencer](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/event_sequencer.go#L933-L953) 可以把它放到 `IPSetDeltaUpdate.RemovedMembers`。此时 D、策略对象、A 到 D 的路由一个也没改，Node C 上已有规则所引用的集合却少了一个成员。只看 `iptables-save` 前后差异就很容易漏掉这个变化。

以上改标签是单独的推演。下面仍用最初的 `app=frontend`，策略暂时放行。

路由的计算走另外一条分支。`RouteSource` 用默认的 `CalicoIPAM` 时，[L3RouteResolver](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/l3_route_resolver.go#L193-L215) 主要根据全体 Block 和本地 WEP 计算工作负载路由。换成 `WorkloadIPs` 才用全体 WEP。它用前缀树记录信息，块变化时对比新旧前缀，结合所属地址池和目的节点信息生成 `RouteUpdate`。[VXLANResolver](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/vxlan_resolver.go#L286-L334) 单独计算隧道端点。

所以，新建 A 时，本机需要多一条接口路由，其他节点可能只更新集合，原来已有这个块就不用多一条聚合路由。删除 A 时刚好相反。假如修改的是 Node C 的底层地址，即使 D 的 IP 没有变，远端下一跳、是否同子网以及隧道 MAC 对应的宿主机地址都要重新检查。

### Felix 批量更新路由和 iptables 规则

Felix 重启时会收到大量 WEP。把更新攒到一起处理，可以少执行很多次 iptables 命令，不过各项操作有先后顺序。比如创建一条引用 ipset 的规则之前，集合得先存在，删除时顺序正好反过来。

[AsyncCalcGraph](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/async_calc_graph.go#L136-L241) 在自己的循环里顺序处理输入，在有变化且限速允许时做 Flush。先让计算图把待处理的策略关系算完，再让 [EventSequencer.Flush](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/event_sequencer.go#L863-L893) 发消息。下面截取其中两组调用，省略其余部分。

```go
buf.flushAddedIPSets()
buf.flushIPSetDeltas()
buf.flushPolicyUpdates()
buf.flushProfileUpdates()
buf.flushEndpointTierUpdates()
// ... 删除端点、策略和集合等 ...
buf.flushRouteRemoves()
buf.flushVTEPRemoves()
buf.flushVTEPAdds()
buf.flushRouteAdds()
```

第一组解决规则的依赖。第二组解决路由和隧道端点的依赖，增加时先有 VTEP，删除时先撤路由。首次同步完成且前面的变化已经输出，才会发送 `InSync`。这些消息经 DataplaneConnector 进入驱动。

[InternalDataplane](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/int_dataplane.go#L2284-L2383) 批量接收这些消息，`processMsgFromCalcGraph` 再调用各个 Manager 的 `OnUpdate`。

* [Endpoint Manager](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/endpoint_mgr.go#L690-L842) 维护本地端点对应的链，根据 WEP 的接口名和地址调用 `SetRoutes`。Policy Manager 管策略链，[IP Sets Manager](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/ipsets/ipsets_mgr.go#L87-L123) 处理全量集合和成员增删。
* [Route Manager](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/route_mgr.go#L343-L430) 把目标分成直发、走隧道等情况。[VXLAN Manager](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/vxlan_mgr.go#L146-L197) 还得管 VTEP、邻居和 FDB。
* 换用 Calico 原生 nftables 数据面，规则表和集合交给对应的 nftables 实现。打开 eBPF 后，[BPF Endpoint Manager](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/bpf_ep_mgr.go#L831-L894) 负责接口上挂的程序，BPF Route Manager 维护路由 Map。不同配置下注册的 Manager 可以对照 [int_dataplane.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/int_dataplane.go#L838-L996)。

等 datastore 和接口监控都完成初次同步，再看 [apply](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/int_dataplane.go#L2526-L2740)。各 Manager 有机会先处理整批更新、完成推迟的计算。新增或修改的 IP 集合要在更新规则表前准备好，删除要等规则解除引用。FDB 先于相关路由应用，写路由和更新规则可以并行。失败要重试，定期重同步还能发现实际状态和期望状态的差异。

Linux 路由、FDB 和 iptables 分别更新，没有共同的事务。刚启动那一会儿 `curl` 不通，可以分开查这几处同步到了哪一步。等规则和路由配好，后续转发都在内核里完成。

## Pod A 访问同节点的 Pod B

先看 `curl http://10.244.1.11:8080`。这次访问只在 Node A 上转一圈，先后用到了 A、宿主机和 B 三个网络命名空间的路由表。

![同机 SYN 从 A 的 eth0 进入 caliA，再由 caliB 送入 B 的 eth0](/images/net-local.png)

`curl` 创建 Socket，调用 `connect`。Linux 在 [tcp_v4_connect](https://github.com/torvalds/linux/blob/v6.12/net/ipv4/tcp_ipv4.c#L218-L255) 中调用 `ip_route_connect`，按 A 所在网络命名空间的路由选出源地址和出口。TCP 准备好 SYN，报文在这个命名空间里经过 LOCAL_OUT 和 POST_ROUTING，到[输出邻居](https://github.com/torvalds/linux/blob/v6.12/net/ipv4/ip_output.c#L229-L237)这一步才需要下一跳的 MAC。邻居表里已经有可用的缓存，就省掉了前面的 ARP 请求。

帧从 eth0 发出，由 [veth_xmit](https://github.com/torvalds/linux/blob/v6.12/drivers/net/veth.c#L317-L375) 送到 peer 的接收路径。宿主机从 caliA 收到包，ip_rcv 进入 PREROUTING。开启连接跟踪后，普通的 Pod 互访即使不做 NAT，宿主机也可以给它建一条 Conntrack 记录。接着[查输入路由](https://github.com/torvalds/linux/blob/v6.12/net/ipv4/ip_input.c#L360-L367)，目的地址不属于宿主机本地，命中 `10.244.1.11 dev caliB scope link`。

这条主机路由最早可以在 CNI 的 [SetupRoutes](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/cni-plugin/pkg/dataplane/linux/dataplane_linux.go#L359-L371) 里找到，后面由 Felix 维护。切换命名空间的操作可以看 CNI plugins v1.9.0 的 [WithNetNSPath 和 Do](https://github.com/containernetworking/plugins/blob/9b3772e1a7abf93cbb7c6526a28bc0d27b830e02/pkg/ns/ns_linux.go#L222-L286)，进入目标网络命名空间执行回调时要锁住 OS 线程。加路由用的 ip.AddRoute 封装了 Netlink 操作。

开启 IPv4 转发后，[ip_forward](https://github.com/torvalds/linux/blob/v6.12/net/ipv4/ip_forward.c#L135-L164) 检查 MTU、减 TTL，再过 FORWARD。普通新连接在这里检查 A 的出方向和 B 的入方向策略。过了 POSTROUTING，宿主机用 caliB 发包，目的 MAC 来自 B 的邻居项，按配置可能已经有静态项，缺少时还需要邻居解析。B 的 eth0 收到以后，再走 B 自己的 PREROUTING、本地路由和 [LOCAL_IN](https://github.com/torvalds/linux/blob/v6.12/net/ipv4/ip_input.c#L246-L258)，最后由 TCP 找到监听 8080 的 Socket。

下面用 A、B 表示 Pod 网卡的 MAC，HA、HB 表示两侧宿主机 veth 的 MAC。HA、HB 的值可以相同。表里是两个方向的示例，MAC 只在有以太网头的观察点列出。

| 观察点 | 源 MAC → 目的 MAC | 源 IP 和端口 | 目的 IP 和端口 |
|---|---|---|---|
| A eth0 发出，caliA 收到 | A → HA | 10.244.1.10:41000 | 10.244.1.11:8080 |
| caliB 发出，B eth0 收到 | HB → B | 10.244.1.10:41000 | 10.244.1.11:8080 |
| B 发出 SYN-ACK | B → HB | 10.244.1.11:8080 | 10.244.1.10:41000 |
| caliA 发出，A 收到 | HA → A | 10.244.1.11:8080 | 10.244.1.10:41000 |

从 B 回来同样经由它自己的 `169.254.1.1`，宿主机这次查到的是 caliA，Conntrack 能认出反方向。整个过程只用到两对 veth，物理网卡抓不到这条连接很正常。抓包时要比较 MAC，可以在两个 cali 接口分别用 `tcpdump -eni`，不要只看 `-i any` 的 cooked capture。

## 跨节点 Pod 通信的路由和封装

把第一条命令的目的地址先换成 `10.244.2.20`，再换成 `10.244.3.30`。在 A 的 eth0 上抓包，目的 IP 变了，下一跳的 MAC 还是一样的。到 Node A 上查路由就能看出区别。

```bash
# Node A
ip -4 route
ip route get 10.244.2.20 from 10.244.1.10 iif "$CALI_A"
ip route get 10.244.3.30 from 10.244.1.10 iif "$CALI_A"
```

把宿主机路由简化一下，下面以 ensX 代指物理接口，假设 Node C 分配到的 VXLAN 隧道地址为 `10.244.3.1`。

```text
blackhole 10.244.1.0/26
10.244.1.10 dev caliA scope link
10.244.1.11 dev caliB scope link
10.244.2.0/26 via 192.168.1.12 dev ensX onlink
10.244.3.0/26 via 10.244.3.1 dev vxlan.calico onlink
```

前面两条 /32 比 blackhole 具体，已分配的本地 Pod 正常收包。目的地址落在本机块内，又没命中更具体的路由，包就会被丢弃，避免跟着默认路由跑出去。再看后两条，去 Pod C 的下一跳是 Node IP，去 Pod D 的下一跳却是一个隧道 IP。

### BGP 路由分发和无封装转发

先假设换成无封装且开启 BGP 的集群。Node B 把本机可聚合的工作负载前缀发布出去，Node A 的 BIRD 收到路由，经选路和过滤后，通过 kernel 协议同步到 Linux。可以对照 confd 的 [BIRD 配置模板](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/confd/etc/calico/confd/templates/bird.cfg.template#L92-L106) 和[聚合配置](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/confd/etc/calico/confd/templates/bird_aggr.cfg.template#L1-L15)。本机最后一跳到 cali 接口的路由仍由 Felix 管。

用 [Node-to-Node Mesh](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/confd/etc/calico/confd/templates/bird.cfg.template#L159-L191) 时节点间直接建邻。规模大了可以通过 Route Reflector 反射路由，减少会话。学到路由以后，Linux 按 FIB 转发。A 发给 C 的 SYN 从 Node A 直接到 Node B，BIRD 进程和反射器都用不着转发这个包。

Node A 和 Node B 二层可达，A 对 `192.168.1.12` 做邻居解析，就能把目的 IP 仍为 `10.244.2.20` 的包交给 Node B。若全程无封装地访问 D，中间路由器也得知道 Pod 前缀怎么走，反向同理。给一个隔着路由器的 Node IP 加个 `onlink` 参数不会让它突然可以回答本地的 ARP。

### IPIP 的内外层 IP 头

再把池换成 IPIP。以到 D 需要封装为例，内层还是 `10.244.1.10:41000 → 10.244.3.30:8080`。经 `tunl0` 送出时套一个源为 `192.168.1.11`、目的为 `192.168.2.13` 的 IPv4 头，外层协议号 4。中间路由器只看外层。Node C 解封后按里面的目的 IP 查本地 /32 路由，回程再从 Node C 封到 Node A。没有 UDP 端口，也没有内层 Ethernet 头，普通 IPv4 头多占 20 字节。

默认由 BIRD 下发这类集群路由，配置见 [bird_ipam.cfg.template](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/confd/etc/calico/confd/templates/bird_ipam.cfg.template#L76-L111)。IPIP CrossSubnet 对同网段下一跳清掉隧道属性，需要封装的才指定隧道。这里还会过滤 VXLAN 池的相关路由。Felix 也可以管理 IPIP 路由。查 tunl0 上的路由是谁加的，得对照 [ProgramClusterRoutes 的配置](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/ipip_mgr.go#L139-L174)。

### VXLAN CrossSubnet 的子网判断

回到前面的 VXLAN CrossSubnet。即使不启动 BIRD，Felix 也已经从 datastore 拿到了块归属和 Node 信息。下面把 [L3RouteResolver](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/l3_route_resolver.go#L869-L903) 中两处相关的代码放在一起，只保留 IPv4 分支。

```go
rt.SameSubnet = poolAllowsCrossSubnet && c.nodeInOurSubnet(rt.DstNodeName, ipFamily)

// nodeInOurSubnet 内部，省略节点不存在等分支
return localNodeInfo.V4CIDR != ip.V4CIDR{} && localNodeInfo.V4CIDR.ContainsV4(nodeInfo.V4Addr)
```

`nodeInOurSubnet` 判断远端 Node IP 是不是落在本机的 Node CIDR 里。Felix [读取 Node 地址时](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/calc/l3_route_resolver.go#L345-L408)优先用 Calico Node 的 `spec.bgp.ipv4Address`，缺少相应地址信息时还会找 InternalIP、ExternalIP。即使没运行 BIRD，Felix 也会读这个带 bgp 的字段。多网卡机器上要核对它实际拿到的节点地址和前缀。

`192.168.1.0/24` 包含 `192.168.1.12`。所以发往 Pod C 时，[noEncapRoute](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/route_mgr.go#L411-L429) 在父设备和目的节点 IP 齐备的情况下，可以直接用 Node B 做下一跳。物理线上以太网头从 Node A 网卡指向 Node B 网卡，里面还是两个 Pod 通信。Node B 收到后再从本地 cali 接口发给 C。回包按 B 的视角做一次同样的判断。

`192.168.2.13` 在这个范围以外。`updateRoutes` 尝试直发失败，接着调用 [tunnelRoute](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/vxlan_mgr.go#L267-L293)。远端 VTEP 自身按直连目标处理，D 所在的前缀用远端 VTEP 的隧道地址做网关。VTEP 信息还没到就等下次更新。这里的 `10.244.3.1` 是单独[分配的隧道地址](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/node/pkg/allocateip/allocateip.go#L480-L517)，跟 Pod IP 没有固定的偏移关系。

两个方向独立计算。如果 Node A 错填了 /16，可能直接去 ARP 路由器另一边的 Node C。反过来 Node C 仍然会走隧道。掩码太窄则可能让本来能直发的请求也多套一层。

![到 C 的直发报文与到 D 的 VXLAN 外层和内层报文](/images/net-vxlan.png)

### VTEP 地址 10.244.3.1 与邻居表、FDB

在 Node A 执行下面的命令，最后两条在不同终端观察同一次访问，`NIC` 填到底层下一跳的实际接口。

```bash
ip -d link show vxlan.calico
ip neigh show dev vxlan.calico
bridge fdb show dev vxlan.calico
ip route get 192.168.2.13
ip neigh show dev "$NIC"
tcpdump -nnei vxlan.calico 'host 10.244.3.30 and tcp port 8080'
tcpdump -nnei "$NIC" 'udp dst port 4789 and dst host 192.168.2.13'
```

[updateNeighborsAndAllowedSources](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/vxlan_mgr.go#L221-L265) 把 TunnelIP、TunnelMAC、HostIP 放到一起。[vxlan_fdb.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/vxlanfdb/vxlan_fdb.go#L181-L251) 把它们拆成两种对应关系。第一步查 Neighbor Table，`10.244.3.1` 对应 Node C 的隧道 MAC，Felix 可以提前维护永久邻居，不用每次在隧道内广播 ARP。第二步查 FDB，这个 MAC 对应的远端宿主机 IP 是 `192.168.2.13`。

Linux 的 [vxlan_xmit](https://github.com/torvalds/linux/blob/v6.12/drivers/net/vxlan/vxlan_core.c#L2752-L2796) 依据目的 MAC、VNI 等查找转发项，随后[构造报文并通过 UDP 发出](https://github.com/torvalds/linux/blob/v6.12/drivers/net/vxlan/vxlan_core.c#L2512-L2521)。对照两个接口上的抓包看一下封装前后有什么变化。

在 vxlan.calico 上看，内层 TCP 和 IPv4 仍然是 `10.244.1.10:41000 → 10.244.3.30:8080`，内层 Ethernet 头的源和目的分别是 Node A 和 Node C 的 VTEP MAC。

在物理接口上可以看到外层的 IPv4 和 UDP，`192.168.1.11:动态端口 → 192.168.2.13:4789`。UDP 后面的 VXLAN 头里 VNI 为 4096，再往里就是刚才那一帧。外层要重新查路由和邻居，第一跳从 Node A 的物理 MAC 发到底层网关的 MAC。

路由表里的 `10.244.3.1` 用来查隧道 MAC，所以抓包时在内外两个 IP 头里都找不到它。到 Node C 后，[vxlan_rcv](https://github.com/torvalds/linux/blob/v6.12/drivers/net/vxlan/vxlan_core.c#L1665-L1703) 根据 VNI 等找到接收设备，解封后的内层帧进入接收路径，查 D 的 /32，经目标端策略送入 D。D 回 A 时，外层变成 `192.168.2.13 → 192.168.1.11`，内层两个 TCP 端点对调。

这里用的是 [Calico 默认 VXLAN 参数](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/config/config_params.go#L350-L351)。在 BPF 和 BTF 满足相应条件时还可能使用 [FlowBased 设备](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/vxlan_mgr.go#L331-L337)，后面分析 eBPF NodePort 时要另外看。

### 底层路由和隧道的取舍

如果底层网络每一跳都能把 Pod 前缀的去程和回程路由配好，可以用无封装路由，额外开销为 0，直接在物理网卡上就能抓到 Pod 的包。路由可以静态配置，也可以用 BGP 或让 Felix 按配置下发。用 BGP 要维护邻居和路由策略，保证对等连接可达，BIRD 负责学习、过滤和发布路由。上面的例子里，同子网允许带 Pod 源地址直发，路由器却只认识 Node IP，这时用 CrossSubnet 就能省掉同子网封装的 CPU 和带宽开销。代价是要核对节点掩码，排障时直发和隧道两条路径都得查。

节点之间能互通，还要看底层放行了什么协议。IPv4 网络下，IPIP 常用 BIRD 配合 Felix，要求放行 IP 协议 4，IPIP Always 跨节点多 20 字节，IPIP CrossSubnet 按下一跳区分，多 0 或 20 字节。VXLAN 由 Felix 同步 Block 和 VTEP，要求放行配置的 UDP 端口，VXLAN Always 跨节点多 50 字节，VXLAN CrossSubnet 按 SameSubnet 决定，多 0 或 50 字节。按普通 IPv4 算，VXLAN 的 50 字节包括外层 IP 20、UDP 8、VXLAN 8、内层 Ethernet 14。底层 IPv4 网络的 IP MTU 为 1500 时，IPIP 和 VXLAN 的 Pod MTU 分别按 1480 和 1450 考虑，用 CrossSubnet 也要按会走隧道的那条路径算。


## 访问 ClusterIP 时，谁在监听 80 端口

现在 A 已经能访问 B、C、D 了。假如 D 被删了，重新建出来的 Pod 很可能换了 IP。每次扩缩容、滚动更新或者 Pod 的就绪状态发生变化，frontend 都得跟着更新这组地址。

我们给三个 Pod 建一个 Service。假设地址在集群的 Service CIDR 内、端口和地址都可分配，示例如下。

```yaml
apiVersion: v1
kind: Service
metadata:
  name: backend
  namespace: default
spec:
  type: NodePort
  selector:
    app: backend
  clusterIP: 10.96.10.100
  externalTrafficPolicy: Cluster
  ports:
    - name: http
      protocol: TCP
      port: 80
      targetPort: 8080
      nodePort: 30080
```

`port` 是 Service 的端口，`targetPort` 是后端接收连接的端口。这个 NodePort Service 也有 ClusterIP，还能通过符合条件的 Node 地址加 `30080` 访问。LoadBalancer 类型通常由外部控制器再配置负载均衡器，是否经由 NodePort 看具体实现。`externalIPs` 则要求外部网络已经能把相应地址的流量送到节点，Service 对象本身不会把这个 IP 配到上游路由器。

用 `kubectl -n default get endpointslice -l kubernetes.io/service-name=backend -o yaml` 看一下控制器根据 Selector 维护的后端。下面只摘出一个示例 Slice，实际可能分成多个。

```yaml
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: backend-example
  namespace: default
  labels:
    kubernetes.io/service-name: backend
addressType: IPv4
ports:
  - {name: http, port: 8080, protocol: TCP}
endpoints:
  - addresses: ["10.244.1.11"]
    nodeName: node-a
    conditions: {ready: true}
  - addresses: ["10.244.2.20"]
    nodeName: node-b
    conditions: {ready: true}
  - addresses: ["10.244.3.30"]
    nodeName: node-c
    conditions: {ready: true}
```

Slice 里已经是 8080 了。targetPort 用命名端口时，到对应的 Slice 里就能查到端口号。Headless Service 配的是 `clusterIP: None`，省掉了这层 VIP 转发，客户端通常通过 DNS 拿到一组端点地址。

### kube-proxy 同步 Service 和 EndpointSlice

从 cmd/kube-proxy/app/server.go 的 `newProxyServer` 跟进去，Linux 的 [createProxier](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/cmd/kube-proxy/app/server_linux.go#L127-L288) 按配置构造 iptables、IPVS 或 nftables 的 Proxier。[ProxyServer.Run](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/cmd/kube-proxy/app/server.go#L581-L624) 创建 Service、EndpointSlice 等 Informer，通过 pkg/proxy/config 注册事件处理函数，启动同步循环。

假设 Pod D 从一个 Slice 移到另一个 Slice，先收到新 Slice 里增加 D 的事件，再收到旧 Slice 里删除 D 的事件。要是直接按顺序往一张表里增删，最后就把 D 删掉了。[EndpointSliceCache](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/endpointslicecache.go#L95-L196) 按 Service 跟踪各 Slice 已应用和待应用的状态，同步时合并同一 Service 的多个 Slice，再通过 [EndpointsMap.Update](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/endpointschangetracker.go#L193-L237) 更新端口对应的后端。Service 侧的结构在这个版本叫 ServicePortMap，一个 Service 可能对应多组端口和协议。

Proxier 等初始同步完成再更新规则，避免用一部分数据把原有的转发规则清掉。后续事件合并起来，按频率限制调度 `syncProxyRules`。以 [iptables 实现](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier.go#L735-L791) 为例，初始化、同步失败后的恢复以及超过全量同步周期等情况会走全量逻辑。增量同步时，[没有变化的 Service 私有链可以省去写入](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier.go#L1170-L1183)，共享入口链和遍历计算仍有开销。

三种模式都用到了 [CategorizeEndpoints](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/topology.go#L48-L147)。[EndpointSliceCache](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/endpointslicecache.go#L209-L248) 根据 nodeName 判断端点是否在本机。按需分别找 Cluster、Local 候选时，优先选 Ready，同一范围没有 Ready 后端时才回退到同时 Serving 和 Terminating 的后端。比如 B 正在退出，Node A 上没有其他 Ready 后端，哪怕 C、D 都正常，Node A 的 Local 候选仍可能是 B。

### iptables 模式

以前在[kube-proxy 流量流转方式](/post/cloud/kube_proxy_traffic_flow_mode/)里看过一组 nginx 的规则。在宿主机上执行 `curl`，本机发起的请求走 OUTPUT。在 Pod 里执行，包经过 veth 进入宿主机，走的是宿主机的 PREROUTING。两处都可以跳转到 `KUBE-SERVICES`。下面假设没有 Sidecar 拦截请求，kube-proxy 能正确识别 Pod 网段，`masqueradeAll` 关闭。

Netfilter 提供的是内核协议栈上的 Hook。收进来的报文先到 PREROUTING，路由决定是本地接收走 INPUT，还是转发走 FORWARD 再到 POSTROUTING。本地产生的包从 OUTPUT 走到 POSTROUTING，OUTPUT 做了 DNAT 还可能需要重查路由。iptables 的 raw、mangle、nat、filter 则按表的用途把处理逻辑注册在相应位置。

看一下[IPv4 的优先级](https://github.com/torvalds/linux/blob/v6.12/include/uapi/linux/netfilter_ipv4.h#L30-L45)，同一个 Hook 上通常 raw 在连接跟踪之前，可以做 NOTRACK。跟踪之后有 mangle 等处理，可以改标记等字段。目的 NAT 的常规优先级为 -100，filter 为 0，源 NAT 为 100。具体执行哪些规则要看各张表在哪些 Hook 上注册了处理函数。

在 Node A 上执行 `iptables-save -t nat`，按 `default/backend:http` 和 `10.96.10.100` 找到入口，再沿每条规则的 `-j` 往下找。下面按源码写出等价示例，链名的哈希缩短了，省略注释、其他 Service 和无关分支。

```text
-A PREROUTING -j KUBE-SERVICES
-A OUTPUT -j KUBE-SERVICES
-A KUBE-SERVICES -d 10.96.10.100/32 -p tcp --dport 80 -j KUBE-SVC-HTTP
-A KUBE-SVC-HTTP ! -s 10.244.0.0/16 -d 10.96.10.100/32 -p tcp --dport 80 -j KUBE-MARK-MASQ
-A KUBE-SVC-HTTP -m statistic --mode random --probability 0.3333333333 -j KUBE-SEP-B
-A KUBE-SVC-HTTP -m statistic --mode random --probability 0.5000000000 -j KUBE-SEP-C
-A KUBE-SVC-HTTP -j KUBE-SEP-D
-A KUBE-SEP-D -s 10.244.3.30/32 -j KUBE-MARK-MASQ
-A KUBE-SEP-D -p tcp -j DNAT --to-destination 10.244.3.30:8080
```

[ClusterIP 入口](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier.go#L1033-L1065) 匹配协议、地址和端口。A 的 IP 属于 Pod 网段，跳过第一条伪装标记。接着看 [writeServiceToEndpointRules](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier.go#L1541-L1585)。不开会话亲和时，每条规则的概率是剩余候选数量的倒数。第一条以 1/3 命中 B，走到第二条的概率只有 2/3，再乘 1/2，C 同样是 1/3。最后一条兜底，这次刚好选中 D。

[Endpoint 链](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier.go#L1326-L1356) 做完 DNAT，宿主机拿 `10.244.3.30:8080` 查路由，就又走到上一节的 vxlan.calico 了。目的地址在路由判定之前就换掉了，`10.96.10.100` 可以不绑在任何网卡上，本机也用不着有进程在这个 IP 的 80 端口 accept。

![请求在 Node A 做 DNAT，回包在 Node A 恢复 Service 源地址](/images/net-service.png)

### Conntrack 和 TCP 连接复用

先看 `conntrack -L -p tcp --orig-src 10.244.1.10 --orig-dst 10.96.10.100`。在 Node A 可以按下面两组字段理解同一条记录，省略状态和超时。

```text
original  src=10.244.1.10 dst=10.96.10.100 sport=41000 dport=80
reply     src=10.244.3.30 dst=10.244.1.10 sport=8080 dport=41000
```

第一组是 A 认为自己发起的连接。第二组告诉内核，将来从 D 回来的包怎么匹配到它。看内核 [nf_nat_inet_fn](https://github.com/torvalds/linux/blob/v6.12/net/netfilter/nf_nat_core.c#L916-L982)，需要初始化对应方向的 NAT 时才查规则。已建立映射的包继续按连接状态转换。[nf_nat_packet](https://github.com/torvalds/linux/blob/v6.12/net/netfilter/nf_nat_core.c#L878-L903) 会结合方向处理 NAT 标志。回包到 Node A 后，发给 A 之前在 POSTROUTING 把源 `10.244.3.30:8080` 恢复成 `10.96.10.100:80`。

这条 TCP 连接上后续的 ACK、HTTP 请求体，甚至复用连接发起的下一次 HTTP 请求，都还发给 D。新建连接时才重新选后端。即使 EndpointSlice 删了 D，已有的 TCP 连接也不会迁到其他机器上。

还有一条规则没走过。假如是 D 自己访问 Service 又选中自己，`KUBE-SEP-D` 看到源 IP 就是 D，会先打 MASQ 标记。否则 DNAT 完源和目的都是 D，回包可能走本地路径，绕过做转换的宿主机。这就是这里要处理的 Hairpin NAT。

### IPVS 模式

换成 IPVS，再执行前面那条 `ip addr`，这次就能找到 ClusterIP 了。

```bash
# 任一运行 IPVS proxier 的节点
ip addr show kube-ipvs0
ip route show table local
ipvsadm -Ln
ipvsadm -Lnc
ipset list KUBE-LOOP-BACK
```

[IPVS proxier](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/ipvs/proxier.go#L1017-L1069) 给 ClusterIP 建 Virtual Server，并把地址绑到 dummy 设备 `kube-ipvs0`。这样就有本地路由，进入节点的请求能走到本地接收路径。端口对应的可用 Endpoint 则作为 Real Server。`ipvsadm -Ln` 的示例节选如下。

```text
TCP  10.96.10.100:80 rr
  -> 10.244.1.11:8080  Masq  1  0  0
  -> 10.244.2.20:8080  Masq  1  0  0
  -> 10.244.3.30:8080  Masq  1  0  0
```

rr 表示轮询，也可以配置其他调度器。假设这次轮到 D。看 Linux 的 [IPVS Hook](https://github.com/torvalds/linux/blob/v6.12/net/netfilter/ipvs/ip_vs_core.c#L2133-L2179)，普通入站 VIP 请求在 LOCAL_IN 的过滤之后进入 IPVS，本机请求有 LOCAL_OUT 的处理。选出 RS 后，ip_vs_nat_xmit 查后端路由、改写目标。普通 Pod 在另外的网络命名空间，报文经 [ip_vs_nat_send_or_cont](https://github.com/torvalds/linux/blob/v6.12/net/netfilter/ipvs/ip_vs_xmit.c#L634-L660) 从 LOCAL_OUT 路径继续发出去。查策略时还得跟着看这段路径。

`ipvsadm -Lnc` 查的是 IPVS 自己的连接表，内核还可以配合 nf_conntrack。表里的 Masq 表示 IPVS 的 NAT 转发方法。要确认后端看到的源地址，还得查 kube-proxy 维护的 ipset 和 iptables，NodePort 标记、源地址转换、过滤和回环处理都用到了它们。

例如 [KUBE-LOOP-BACK 的成员](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/ipvs/proxier.go#L992-L1019) 是端点 IP、端口、同一个端点 IP。匹配方向 `dst,dst,src`，取改写后的目的 IP、目的端口、源 IP 去查。A 访问 D，第三项是 A，跟集合里要求的 D 对不上，跳过这条回环伪装规则。

### nftables 模式

`iptables-legacy` 使用传统的 xtables 接口，`iptables-nft` 接受 iptables 命令，后端用 nf_tables。所以执行 `iptables -V` 看到 `nf_tables`，kube-proxy 还可能跑在 iptables 模式。原生 nftables Proxier 自己组织表、链、Set 和 Map。Calico 是否用 nftables 管策略要另外配置。

nftables 还是利用 Netfilter Hook。Table 组织规则，基础链挂到 Hook，普通链由其他链跳转进来。Set 用来判断一个键在不在，Map 可以由键得到值。如果值本身就是 goto、drop 这样的处理动作，就可以用 Verdict Map。

在用原生模式的 Node A 上执行 `nft list table ip kube-proxy`，把看到的 ClusterIP 元素跟[入口 Map 的定义](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/nftables/proxier.go#L671-L708)和[生成负载均衡规则的代码](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/nftables/proxier.go#L1881-L1903)对照一下。下面缩短链名，分行展示规则和元素的关系，省略外层定义。

```text
ip daddr . meta l4proto . th dport vmap @service-ips
10.96.10.100 . tcp . 80 : goto svc-http

numgen random mod 3 vmap { 0 : goto ep-b, 1 : goto ep-c, 2 : goto ep-d }
dnat to 10.244.3.30:8080
```

先按三个字段组成的键找到 Service 链，再生成 0 到 2 的随机数，假设是 2，就进 D 的链。[Endpoint 链](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/nftables/proxier.go#L1711-L1738) 还会处理 Hairpin、会话亲和等情况。需要伪装时同样先标记，到 [POSTROUTING](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/nftables/proxier.go#L515-L539) 才做 masquerade。NodePort 另有 `service-nodeports`，通过地址条件后用协议和端口查。

假如只换了 D 的地址，Service 的键没变，其他几千个 Service 的入口元素也都可以沿用。kube-proxy [跟踪元素的变化](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/nftables/proxier.go#L1020-L1085)，把要增删、替换的项连同受影响的链放在[一次事务里提交](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/nftables/proxier.go#L1744-L1804)。如果把 D 删了，后端数量跟着变，这个 Service 里的随机分配规则也要改。

![同一 Service 在三种模式下如何从三个候选后端中选择一个](/images/net-proxies.png)

对照上图看 v1.35.0 的 Linux 实现。iptables 依赖相应的 Netfilter 模块，新连接要逐条匹配共享入口，再按条件概率跳转。同步时可以跳过未变的私有链，共享链和 restore 仍有开销。IPVS 依赖内核的 IPVS 和调度模块，按虚拟服务查找和调度，自己维护连接表，kube-proxy 得分别管理 VS、RS、地址、ipset 和规则。nftables 从 v1.33 起稳定，用组合键查 Map，进 Service 链再查 vmap，能省掉长入口链的扫描，也能按集合元素做增量更新。

[KEP-3866](https://github.com/kubernetes/enhancements/blob/f14d7a29aef265cbe175e3fc7108366015163004/keps/sig-network/3866-nftables-proxy/README.md#L90-L135) 将大规模集群的规则更新开销和新连接的查找开销分开讨论。IPVS 改善了其中一部分，但同一个 Service 的多种入口、来源和本地性要求都得映射到 VS、RS 上，下面的 Local 就是个例子。[KEP-5495](https://github.com/kubernetes/enhancements/blob/f14d7a29aef265cbe175e3fc7108366015163004/keps/sig-network/5495-deprecate-ipvs-mode-in-kube-proxy/README.md#L37-L68) 还提到了维护成本和人员问题。

按[v1.35 发布说明](https://kubernetes.io/blog/2025/12/17/kubernetes-v1-35-release/)，IPVS 模式从 v1.35 起弃用，这个版本仍能使用。

切到 nftables 前先看 [getNFTablesInterface](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/nftables/proxier.go#L283-L327)，这个版本常规检查要求内核至少 5.13，nft 至少 1.0.1。还要确认 CNI 兼容，配好主机防火墙。原生 nftables 下 NodePort 默认用 primary 地址，iptables 模式下 IPv4 localhost NodePort 的特殊行为也有差异，见[v1.35 的 Virtual IPs and Service Proxies](https://v1-35.docs.kubernetes.io/docs/reference/networking/virtual-ips/)。


## NodePort 请求的源地址转换

这次我们从集群外访问，假设上游路由已经打通，入口允许这个 Node IP，没有七层代理和额外的地址转换。客户端发来的 SYN 是 `203.0.113.100:53000 → 192.168.1.11:30080`。先把之前举例的限制性策略拿掉，单独看地址怎么变。

### externalTrafficPolicy 为 Cluster

假设 Node A 只做 DNAT，把连接交给 Node B 上的 Pod C。C 收到的源是 `203.0.113.100`，就往这个地址回包。Node B 有自己的默认网关，回包可能直接从那边走了。NodePort 的转换关系却记在 Node A 上。绕开 A，客户端等的是 `192.168.1.11:30080`，收到的包可能源地址对不上，也可能包在中途就被丢弃了。

看 kube-proxy 的 iptables 规则。物理网卡收到请求，在 PREROUTING 进入 KUBE-SERVICES。[KUBE-SERVICES 的末尾](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier.go#L1388-L1424) 先看目的地址是不是本机允许的地址，再进 KUBE-NODEPORTS 匹配 TCP 30080，跳到 `KUBE-EXT-*`。在 Cluster 分支里，[externalTrafficChain](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier.go#L1211-L1262) 先跳到 KUBE-MARK-MASQ，打完标记再去选后端。

这个时候只是给 skb 的 mark 置位，常见配置下是 `0x4000`，实际取决于 masqueradeBit。包里的源 IP 还没变。走到 `KUBE-SVC-*`，这次假设选到了 Pod C。`KUBE-SEP-*` 做完 DNAT，路由指向 Node B，再经过 FORWARD。[KUBE-POSTROUTING](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier.go#L849-L875) 检查并清掉标记位，执行 MASQUERADE，源 IP 到这里才变。

![同一个外部 SYN 分别按 Cluster 和 Local 访问 NodePort](/images/net-nodeport.png)

假设这次 Linux 选了 Node A 的物理接口地址。支持时会用 `--random-fully`，源端口也可能从 53000 换成其他值，下面用 p′ 表示转换后的端口。

| 观察位置和网络命名空间 | 源 IP | 源端口 | 目的 IP | 目的端口 | 这一步做了什么 |
|---|---|---:|---|---:|---|
| Node A 物理接口入站 | 203.0.113.100 | 53000 | 192.168.1.11 | 30080 | 原始 SYN |
| Node A PREROUTING，EXT 链 | 203.0.113.100 | 53000 | 192.168.1.11 | 30080 | 只打标 |
| Node A 转发过滤时 | 203.0.113.100 | 53000 | 10.244.2.20 | 8080 | 已 DNAT |
| Node A 物理接口出站 | 192.168.1.11 | p′ | 10.244.2.20 | 8080 | 已 SNAT |
| Node B 转发，Pod C 接收 | 192.168.1.11 | p′ | 10.244.2.20 | 8080 | C 的 TCP 对端为 Node A |
| Pod C 发出，Node B 回传 | 10.244.2.20 | 8080 | 192.168.1.11 | p′ | 回到 A |
| Node A 回程 PREROUTING 后 | 10.244.2.20 | 8080 | 203.0.113.100 | 53000 | 撤销请求的 SNAT |
| Node A 回程 POSTROUTING 后 | 192.168.1.11 | 30080 | 203.0.113.100 | 53000 | 撤销请求的 DNAT |

C 现在往 Node A 回包。Node A 从 Conntrack 里查到这条连接，分两步把请求时的转换还原。

选到同机的 B 也会做这次 MASQUERADE，打标记的时候后端还没选出来。具体用哪个源地址，Linux 在 [nf_nat_masquerade_ipv4](https://github.com/torvalds/linux/blob/v6.12/net/netfilter/nf_nat_masquerade.c#L37-L71) 和 [inet_select_addr](https://github.com/torvalds/linux/blob/v6.12/net/ipv4/devinet.c#L1348-L1415) 里会看出接口和下一跳，接口没有合适的地址时还有回退路径。比如本机的 caliB 通常没有 IPv4 地址，换成 D，出口又可能是有地址的 vxlan.calico。上表的 `192.168.1.11` 是走物理接口时选出来的。

### externalTrafficPolicy 改成 Local

仍然是上面这个外部客户端。现在 `KUBE-EXT-*` 不为这条外部请求打伪装标记，只走本地候选链 `KUBE-SVL-*`。Node A 上只有 B。B 收到 `203.0.113.100:53000 → 10.244.1.11:8080`，返回时一定要经过它所在的 Node A，正好可以把响应源恢复为 `192.168.1.11:30080`。如果前面有 LB 已经做了源地址转换，B 能保留的也只是到达 Node A 时的来源。

本机没有 Ready 的 B，先看有没有 Serving 且 Terminating 的本地候选。如果也没有，其他节点还有可用后端，普通外部新请求在 [iptables](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier.go#L999-L1025) 和 [nftables](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/nftables/proxier.go#L1328-L1352) 这两个实现里会被 DROP。整个 Service 都没有可用后端则有 REJECT 逻辑。两个现象在客户端一个可能表现为超时，另一个可能很快失败。

单独创建 NodePort Service 不会因此多出健康检查端口。对于 [LoadBalancer 加 Local](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/api/v1/service/util.go#L93-L99)，可以用 `healthCheckNodePort` 让 LB 判断要不要继续往该节点发。kube-proxy 的[健康检查处理](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/healthcheck/service_health.go#L223-L253) 还会看本机 Ready 后端数和代理健康状态。健康检查已经返回 503、上游还没完成摘除时，正在退出但仍能服务的后端就有用处了。另一个实际问题是上游如果按节点等权分配，节点上分别跑 1 个和 5 个副本，平均到每个 Pod 的请求数就差很多。

### 不同来源访问 NodePort 时的 Local 分支

在宿主机上 curl 本机 Node IP，和外部客户端访问同一个端口，可能选到不同的后端。对照 [iptables](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/iptables/proxier_test.go#L5066-L5254) 和[原生 nftables](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/nftables/proxier.go#L1552-L1614)的 NodePort 外部入口链，假设目的都是 Node A 的主地址，Pod 网段识别有效，没有提前改源，也没有 Hairpin。表中的“标记”表示随后安排 MASQUERADE。

| 到 Node A 的实际来源 | Cluster | Local |
|---|---|---|
| 外部客户端 | 集群候选，标记 | 本地候选，保留到达时的源 |
| Pod A 或仍保留 Pod 源的其他节点 Pod | 集群候选，标记 | 识别为 Pod，提前转入集群候选，不加这次标记 |
| Node A 进程访问本机 Node IP | OUTPUT，集群候选，标记 | 源类型 LOCAL，仍标记并使用集群候选 |
| Node B 进程访问 Node A | 到 A 时走 PREROUTING，集群候选，标记 | 通常按外部来源，只用本地候选 |
| 上游 LB 转过来的连接 | 集群候选，标记 | 本地候选，看到客户端还是 LB 取决于上游 |

Pod 访问其他节点的 Node IP 时，如果 CNI 已经在出口做了 SNAT，查上表就得用入口节点实际收到的源地址。

IPVS 把[NodePort 的 Virtual Server](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/ipvs/proxier.go#L1296-L1347)建在符合条件的 Node IP 上，省掉了往 dummy 设备绑地址的步骤。入口用 `KUBE-NODE-PORT`，Local 的[ipset 规则先 RETURN](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/ipvs/proxier.go#L504-L522)，普通 Cluster 集合则打标，等到 POSTROUTING 做伪装。Cluster 选中本机 RS 时也保留这个标记。

再看 [syncEndpoint](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/ipvs/proxier.go#L1816-L1837)。Local 有本地候选时，这个 VS 只装本地 RS，各种来源共用这组后端。没有本地候选时，为了让本机 Pod 能访问，代码会回退到 `clusterEndpoints`。源码注释也提到了副作用，外部的 SYN 可能已经转到远端，回复却带着 Pod 地址绕过入口节点。遇到远端抓得到 SYN、客户端连不上的情况，接着查 SYN-ACK 从哪里回去。

`internalTrafficPolicy` 管 ClusterIP 的候选范围，`externalTrafficPolicy` 管 NodePort、外部 IP、LB 等入口。设成 Local，对应流量就限制在本机候选范围内。`trafficDistribution` 表达的是偏好，v1.35 下要结合功能开关和 [EndpointSlice hints](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/topology.go#L156-L217) 看。同节点、同可用区等偏好可以放宽，Local 的范围限制仍然有效。源 IP 能否保留要看实际转发路径。

## Calico eBPF 接管 Service 转发

现在把 kube-proxy 换成 Calico eBPF。先在 Pod A 里执行 `curl http://10.96.10.100`，再从集群外访问 Node A 的 30080。前一条连接，Felix 装的程序可以在进程调用 connect 时就选好后端。后一条连接要等包到了节点才有机会处理。

### BPF 程序的挂载位置

用户态加载 BPF Program 时，Verifier 检查访问边界、指针类型和控制流等，支持并开启 JIT 时可以生成本机指令。程序之间以及程序和用户态可以通过 BPF Map 共享数据。比如后端增删通常只需更新 Map。LRU Map 容量有上限，紧张时旧项会被淘汰。另一种常用的组合方式是 Tail Call，根据程序数组跳到下一段程序，成功跳过去后不会再返回原来的调用点。

XDP 可以在网卡刚收包时处理报文。到了有 skb 的阶段，可以在接口的 TC ingress、egress 上做策略、查表、改包、重定向。TCX 提供了另一种管理这些 TC 程序挂载的方式。这个版本 [BPFAttachType 默认 TCX](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/config/config_params.go#L221-L226)，[不支持时可以退回 TC](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/bpf_ep_mgr.go#L595-L601)。`tc filter show` 查不到程序时，接着查 TCX 挂载。Service 连接也可以直接走 TC，路径上不一定有 XDP。

如果发起连接的进程就在本节点，还能在 cgroup Socket Hook 改它传给内核的目标地址。这个时候连 SYN 都还没构造出来。

### Felix 同步 Service Map

从 [int_dataplane.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/int_dataplane.go#L2938-L2955) 继续往下，Felix 调用了 `bpfproxy.StartKubeProxy`。打开 [kube-proxy.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/proxy/kube-proxy.go#L59-L93)，这部分代码跑在 Felix 进程里，直接用 Kubernetes 客户端和 BPF Map 维护 Service 转发。

[proxy.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/proxy/proxy.go#L131-L213) 创建 Service 和 EndpointSlice 的 Informer 以及相应的变更跟踪器。[OnServiceUpdate、OnEndpointSliceUpdate 等入口](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/proxy/proxy.go#L256-L348) 记录变化，等两边初始同步完成，合并 ServicePortMap 和 EndpointsMap 的变更，调用数据面 Syncer。这一路事件单独处理，绕开了前面讲的 Felix Calculation Graph。

集群是 v1.35.0，打开 [Calico v3.31.4 的 go.mod](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/go.mod#L112-L117) 却能看到它依赖的是 Kubernetes v1.33.8。具体到选后端，看 [updateService](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/proxy/syncer.go#L746-L837)，先遍历本地，再遍历远程，写入后端表的条件是 `IsReady()`。清理连接用的视图还可以保留 Terminating 信息。前面 v1.35.0 Proxier 在没有 Ready 后端时还会尝试回退，这里给新连接写后端表时只取 Ready 的端点。

到 Node A 的 calico-node 容器里执行 `calico-node -bpf nat dump`。假设 Service ID 是 N，远端顺序恰好为 C、D，可以把[前端和后端 Map](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/nat/maps.go#L366-L390) 简化成下面的样子。这是逻辑表示，省略字节序、前缀长度等字段。

```text
cali_v4_nat_fe3
  (10.96.10.100, 80, TCP)  ->  id=N  count=3  local=1  flags=0
cali_v4_nat_be
  (N, 0)  ->  10.244.1.11:8080
  (N, 1)  ->  10.244.2.20:8080
  (N, 2)  ->  10.244.3.30:8080
```

前端是 LPM trie，还能表达来源网段等条件。[值里](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/nat/maps.go#L201-L227)有 ID、候选数、本地数、亲和超时和标志等。N 是本机用来关联两张表的 ID，独立于 Service UID。后端表按 ID 和序号查，先写本地后端，限定本地时把选择范围从 count 缩到 local 就行。普通 Cluster 按 count 选，排在前面的 B 和其他后端权重一样。

[calico_nat_lookup](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/nat_lookup.h#L105-L227) 会处理拒绝、排除、来源和本地范围，候选数是 0 时可以返回 `NAT_NO_BACKEND`。需要会话亲和时还会查看对应的 LRU 表。普通新连接用伪随机数对候选数取模得到序号。这次还是假设取到 2。

如果滚动更新时先把 count 改成 4，后端表的第 4 项还没写，刚好抽中就会出问题。看 [syncer.go 的提交顺序](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/proxy/syncer.go#L672-L691)，下面省略错误处理。

```go
err := s.bpfSvcs.ApplyDeletionsOnly()
err = s.bpfEps.ApplyUpdatesOnly()
err = s.bpfSvcs.ApplyUpdatesOnly()
err = s.bpfEps.ApplyDeletionsOnly()
```

先撤掉要删除的入口，准备好新增、变更的后端，再发布前端变化，最后清理不再使用的后端。这里同样没有一个跨 Map 的原子事务。

选中 D 以后，要根据它的 IP 找到 Node C。[bpf_route_mgr.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/bpf_route_mgr.go#L192-L276) 接收计算图的路由、端点和接口变化，[计算受影响的前缀](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/bpf_route_mgr.go#L309-L453)，写入 `cali_v4_routes`。本地工作负载可以关联 ifindex，远端前缀可以关联节点下一跳。跟 Linux 路由表相比，这张 Map 只保留转发需要的前缀，还记录了路由类型、同子网等标志。

### 开启 CTLB 前后 SYN 的目的地址

![传统 PREROUTING、TC 和 cgroup 在三个不同位置改变请求目标](/images/net-ctlb.png)

先假设关闭 Connect Time Load Balancing，简称 CTLB。A 发往 VIP 的 SYN 到达宿主机 caliA 的 TC ingress。[tc.c](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/tc.c#L441-L505) 在 BPF Conntrack 和 Service 查找后，把新连接选中的目标放在 `post_nat_ip_dst`、`post_nat_dport` 等字段中，后面的策略可以使用这些值。允许转发后执行相应的 NAT，维护正反方向的连接状态。D 到 A 的回复匹配反向状态时，源地址和端口可以恢复为 VIP 和 80。

打开 CTLB 再看。按[Felix 默认配置](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/config/config_params.go#L198-L200)和[安装条件](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/int_dataplane.go#L1000-L1045)，`BPFConnectTimeLoadBalancing` 默认 TCP，搭配默认开启的 `BPFHostNetworkedNATWithoutCTLB`，安装程序时会排除 UDP。程序挂在 cgroup v2 上。这个 IPv4 例子从 `cgroup/connect4` 进去，`connect6` 还要考虑 IPv4-mapped IPv6 地址。

看 [connect_balancer.c](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/connect_balancer.c#L26-L96) 的 `calico_connect_v4`，再跟到 [connect.h 的 connect 和 do_nat_common](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/connect.h#L13-L128)。只摘出匹配成功后的两行。

```c
*dst = nat_dest->addr;
ctx->user_port = dport_be;
```

传进来的是 `ctx->user_ip4` 的地址。进程传给 connect 的参数是 `10.96.10.100:80`，Socket 建连的实际目的已经改成 `10.244.3.30:8080`。此时内核可能还没选好源地址，调用共享查找逻辑时传的是 `VOID_IP`，分析这个阶段的源地址亲和行为要用这个值。

现在就算把 tcpdump 放到 A 的 eth0 上，第一份 SYN 也已经直接发往 D。回来的包是 `10.244.3.30:8080 → 10.244.1.10:41000`，和 TCP Socket 一致，线上不用再改成 VIP。查找未命中或者 Service 明确排除了转换，就不会走上面两行。命中了却没有可用后端时，connect 还可能直接失败。

[cali_v4_ct_nats](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/nat/maps.go#L776-L791) 按 Socket cookie、后端地址、端口和协议记录原目的。[TC 能拿到 cookie 且命中时](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/tc.c#L603-L625)，可以把原 VIP 补到策略判断用的上下文里。这张反查表在这里给策略用，TCP 回包仍按 Socket 的实际地址交付。

UDP 要分开看。允许 UDP CTLB 时，连接式 UDP 可以进 connect，未连接的可以走 sendmsg，后者还有临时亲和处理。UDP 另存 `cali_v4_srmsg`，recvmsg 命中时可以把返回给程序的来源改回原来的 Service。查 DNS 流量时，先确认实际挂了哪些 UDP 程序。

### eBPF NodePort 跨节点转发时保留客户端 IP

外部客户端在集群外调用 connect，Node A 上的 CTLB 管不到这条 Socket。我们从物理口的 TC 程序开始看，保留 `externalTrafficPolicy: Cluster`，假设是普通 TCP，没经过上游代理，也没有连接键冲突。

Node A 选到本机 B，查路由确认是本地，直接把目的改成 `10.244.1.11:8080`，B 收到的来源仍为 `203.0.113.100:53000`。回程根据 NAT 反向状态恢复源为 `192.168.1.11:30080`。遇到[Conntrack 键冲突](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/conntrack.h#L235-L269)时，源 IP 可以保留，源端口可能会调整。

换成远端的 D，跟一下 [tc.c 里建连接状态和封装的分支](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/tc.c#L833-L935)。下面摘出关键语句，省略检查、标记和连接创建等代码。

```c
// 进入需要判断是否封装的分支
rt = cali_rt_lookup(&STATE->post_nat_ip_dst);
// ... 确认 rt 有效 ...
encap_needed = !cali_rt_is_local(rt);
// ... 建立带有下一跳的 CT 状态 ...
if (encap_needed) {
    // ...
    goto nat_encap;
}
ip_hdr_set_ip(ctx, saddr, STATE->ct_result.nat_sip);
ip_hdr_set_ip(ctx, daddr, STATE->post_nat_ip_dst);
```

`post_nat_ip_dst` 里已经有 D 的地址，可以用来查 Node C。改写内层目的 IP 和 TCP 端口的代码在下面，这个分支执行 `goto nat_encap` 时就跳过去了。

![Calico eBPF 外部 NodePort 通过专用 VXLAN 到达 D，Tunnel 与 DSR 回程的区别](/images/net-dsr.png)

Node A 记录转发状态和隧道下一跳，[在原包前面加上封装](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/nat4.h#L22-L77)。外层 `192.168.1.11 → 192.168.2.13`，默认 UDP 4789，专用 [VNI 为 0xca11c0](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/nat.h#L8-L22)。内层仍是 **203.0.113.100:53000 → 192.168.1.11:30080**。这里看到的 Node A 是外层源地址。

Node C [识别隧道并解封](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/tc.c#L249-L293)，记下入口节点地址。再查 NodePort 时，[from_tun 会限制为本地候选](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/nat_lookup.h#L60-L149)，本例只有 D，才真正 DNAT 到 `10.244.3.30:8080`。如果 Node C 有多个本地副本，要看第二次查找结果。后端拿到原始客户端 IP 的同时，节点通过连接状态还知道请求从哪里进来。

走这条隧道的判断条件是后端是否在本机。即使改选同一底层子网的 Node B 上的 C，外部 NodePort 请求仍然可能走隧道，把入口信息带到后端节点。前面 IPPool CrossSubnet 计算的 SameSubnet 用来决定普通 Pod 流量的走法。

### Tunnel 和 DSR 的回程

D 发出的都是 `10.244.3.30:8080 → 203.0.113.100:53000`。接下来按 [BPFExternalServiceMode](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/api/pkg/apis/projectcalico/v3/felixconfig.go#L739-L760) 的配置分两条路。看 conntrack.h 的反查和 [tc.c 的 ESTABLISHED_SNAT 分支](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/tc.c#L1033-L1137)。

默认 Tunnel 模式下，回包从 D 进入 Node C 的 caliD，在 from-WEP 路径把源恢复到 `192.168.1.11:30080`，再套一层从 `192.168.2.13` 到 `192.168.1.11` 的 VXLAN。Node A 解封，认出自己是这条连接的入口节点，再转给客户端。代码里的 SNAT 改的是响应的源地址，D 收到请求时看到的还是客户端 IP。

DSR 也就是 Direct Server Return。请求仍然要从 A 隧道转交给 C。回程在 C 的 from-WEP 跳过这次改源和封装，路由选好后在发往物理接口的 to-HEP 路径恢复源为 `192.168.1.11:30080`，直接出 Node C。客户端看到的对端没有改变，Node A 少走一次回程。

这要求 `192.168.2.13` 所在网络允许它发出源 IP 为 `192.168.1.11` 的包。跨子网时尤其要查云平台源目的检查、网络反欺骗、反向路径校验、有状态防火墙和返回路由。个别客户端网段不适合直返时，还要看 `bpfDSROptoutCIDRs`。[Calico 的 NodePort 测试用例](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/ut/nat_test.go#L620-L737)里也有校验连接状态和内层地址的代码，里面的 UDP 用例和这里的 TCP 请求要分开看。

如果配置 Local，前端标志会让被识别为外部的来源只用本地候选。排查时先看前端是否存在、候选数是多少。命中了前端却没有后端，[TC 还有返回 ICMP port unreachable 的处理](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/tc.c#L481-L491)，客户端看到的现象就可能跟 iptables 的 DROP 不同。

### 切换 eBPF 后应用记录的来源变成 Node IP

假设迁移后有人反馈，应用记录的来源成了节点地址，原来放行客户端网段的策略也开始拒绝。先找一条可识别的新连接，记下时间、入口和源端口。被目标入口策略拦掉的 SYN 不会同时在目标进程产生一条成功的 HTTP 访问日志。要先分清这两条证据分别属于哪个请求。

我会先在真正的外部机器发请求，同时在 Node A 物理口、选中后端所在节点的物理口、后端 eth0 上对照。节点上用 `tcpdump -nni "$NIC" -s 0 -vv 'tcp port 30080 or tcp port 8080 or udp port 4789'`，后端网络命名空间看 `tcpdump -nni eth0 'tcp port 8080'` 和 `ss -nt`。如果 A 收到时就已经换源，往上游 LB、代理查。外层是节点地址，内层和 Pod 的 TCP 对端都是客户端，就去核对应用记录的是 TCP peer、Sidecar 地址还是代理传来的请求头。TC 重定向或更早的 XDP 处理也会影响抓包可见性。

如果 A 收到的确实是原始客户端，出 A 就被改了，再比较新连接前后的 `iptables-save -c -t nat`、`ipvsadm -Ln --stats` 里的计数变化。`nft list ruleset` 可以核对链和 Map，原生 Service 规则未必带 counter，还需要结合五元组抓包和连接跟踪判断。确认有没有 kube-proxy 进程、残留规则是否还命中，不能见到一条旧链就开始清表。接着确认接收网卡、cali 接口的 TC 或 TCX 挂载和实际生效的 Felix 配置。外部请求不用先查客户端 CTLB，在宿主机或者集群内 Pod 做的对照实验则要查。

最后对照 Node A 和 Node C 的 BPF NAT 本地候选数、Route Map 下一跳、Conntrack 的 NAT 正反向和隧道地址，再查对应策略的检查点。比如传统规则已经在 Node A 上改了源，Node C 再按外部网段匹配就可能失败。即使是同一个请求，Pod 应用和策略看到的源地址也可能不同。


## NetworkPolicy 在收发两端的检查

先回到 Pod A。假设只允许 default 下的 frontend 访问 backend 的 TCP 8080，同时限制 frontend 的出站流量。DNS 使用本节点的 `169.254.25.10`，下一节再看这个地址的来历。下面是两个原生 Kubernetes NetworkPolicy。

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: backend-in
  namespace: default
spec:
  podSelector:
    matchLabels: {app: backend}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: frontend}
      ports:
        - {protocol: TCP, port: 8080}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: frontend-out
  namespace: default
spec:
  podSelector:
    matchLabels: {app: frontend}
  policyTypes: [Egress]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: backend}
      ports:
        - {protocol: TCP, port: 8080}
    - to:
        - ipBlock: {cidr: 169.254.25.10/32}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
```

假设没有其他放行规则。第一条隔离 B、C、D 的入站，其他普通 Pod 默认不能访问它们。第二条隔离 A 的出站。A 到 D 必须两边都满足，允许建立的连接可以正常回复，不需要再放行 A 的临时端口。上面那个外部客户端也不属于 frontend，前面的 NodePort 成功示例是在加策略之前分析的。

[NetworkPolicySpec](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/staging/src/k8s.io/api/networking/v1/types.go#L61-L119) 里，`spec.podSelector` 决定哪个 Pod 受管，规则里的选择器决定允许和谁通信。没有被这个方向的策略选中时，原生策略默认允许该方向。选中后取所有适用策略允许范围的并集，再加一条空 ingress 不会抵消已有的 Allow。这里显式写出 policyTypes，避免省略时默认包含 Ingress、再根据 egress 规则推断方向带来的误解。

[NetworkPolicyPeer](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/staging/src/k8s.io/api/networking/v1/types.go#L193-L215) 中只写 podSelector 时限定在本 Namespace。要允许指定 Namespace 中的特定 Pod，要把 namespaceSelector 和 podSelector 放在同一个 peer 里，拆成两项就变成了或。ipBlock 可以指定 CIDR 并用 except 排除子网，不能再和这两个 Selector 放在同一项。

最后一条 DNS 规则放行了本地缓存的地址。NodeLocal DNSCache 用的是 hostNetwork，本机流量有特殊处理，要结合节点防火墙、HostEndpoint 和缓存自身的放行规则，判断这条原生策略对本机 DNS 进程实际起了什么作用。改为直连中心 CoreDNS 后，还得按新的路径改规则。

### 从 Kubernetes NetworkPolicy 到 ipset

从 [kubenetworkpolicy.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/backend/k8s/resources/kubenetworkpolicy.go#L101-L133) 的 Watch 往下找，[K8sNetworkPolicyToCalico](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/backend/k8s/conversion/conversion.go#L787-L893) 给名字加前缀，设置内部 Order 为 1000，构造 Calico 策略并用 KVPair 包起来。这是读取原生策略时在进程里做的转换，API Server 里仍然只有原来的对象。

[k8sRuleToCalico](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/backend/k8s/conversion/conversion.go#L948-L1079) 按协议整理端口，与 peer 组合成允许规则。Ingress 的 from 写 Source，Egress 的 to 写 Destination，两种规则里的端口都填目的端口。ipBlock 和 except 转换为 Nets 和 NotNets。后续的 [update processor](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/libcalico-go/lib/backend/syncersv1/updateprocessors/networkpolicyprocessor.go#L40-L85) 还会处理 Namespace 作用范围。

在 Felix 的计算图里，D 的策略关联到本地 WEP，frontend 的来源条件对应一个集合。普通选择器可以匹配地址，命名端口的集合还需要协议和端口。[Policy Manager](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/policy_mgr.go#L81-L125) 调用 `PolicyToIptablesChains` 生成策略链，[Endpoint Manager](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/endpoint_mgr.go#L895-L956) 维护接口和策略之间的跳转。

### iptables 里的策略检查链

先查同机的 A 到 B。对照 [felix/rules/static.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/rules/static.go#L626-L668) 和[链名前缀](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/rules/rule_defs.go#L43-L110)，省略中间可能的分组链和 Profile。从 caliA 收到新连接的第一个包，filter 表的 `cali-FORWARD` 通过 `cali-from-wl-dispatch` 跳到 A 的接口链 `cali-fw-*`，再进 `cali-po-*` 检查 A 的 Egress。

出接口是 caliB，`cali-FORWARD` 还要通过 `cali-to-wl-dispatch` 跳到 B 的接口链 `cali-tw-*`，进 `cali-pi-*` 检查 B 的 Ingress。

[规则匹配地址集合](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/rules/policy.go#L841-L888)时，A 侧查 B 是不是 backend，B 侧查 A 是不是 frontend。A 侧放行后，[端点链](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/rules/endpoints.go#L637-L695)用标记和 RETURN 把控制权交回上层，继续查 B。换成 A 到 D，这两次检查分别在 Node A 封装之前、Node C 解封之后完成。

现在只把 A 的 Label 改成 `app=worker`。A 自己已经不再被第二条出站策略选中，如果没有其他 Egress 策略，出方向反而放开了。可是 Node C 上给 D 检查来源的集合里也没有 A 了，最后被拒绝的位置在 D 这一侧。

![更改 A 的标签后，iptables 和 BPF 如何从原有地址集合删除同一条成员](/images/net-policy.png)

要验证这个变化，等策略同步完成后，从新进程直接访问 `10.244.3.30:8080`，不要复用原来的 HTTP 连接。标准数据面[对已建立连接有单独处理](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/rules/endpoints.go#L781-L807)。[Kubernetes 策略语义](https://kubernetes.io/docs/concepts/services-networking/network-policies/) 也没有规定修改标签和策略后必须怎样处置所有旧连接。后面的正常请求把 A 恢复为 frontend。

### eBPF 策略程序的生成和挂载

[onPolicyUpdate](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/bpf_ep_mgr.go#L1322-L1332) 会把引用了这条策略的端点标成需要更新。顺着 [updatePolicyProgram](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/bpf_ep_mgr.go#L4008-L4029) 看下去，Felix 用 polprog 的 Builder 生成指令，加载 SCHED_CLS 类型程序，更新策略跳转表并清理旧程序。接口上的通用程序通过 Tail Call 进入对应的策略程序。

方向从宿主机一侧看。[宿主机 veth 的 TC ingress](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/dataplane/linux/bpf_ep_mgr.go#L2732-L2753) 收到从 Pod 出来的包，检查 Pod Egress。TC egress 发往 Pod，检查 Pod Ingress。地址集合存在 cali_v4_ip_sets 这张共享 LPM trie 里，键包含集合 ID、地址以及端口、协议等。[策略程序查 Map](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/polprog/pol_prog_builder.go#L941-L965)时读的是当前成员，所以 A 的 Label 改了，不再匹配某个来源条件，Node C 可以只更新集合成员。

[BPF Conntrack](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/conntrack.h#L933-L961) 按方向检查批准状态。已跟踪的包可以复用之前的判断，TCP SYN 有需要重新检查策略的分支。A 的出站和 D 的入站各自检查。

### NetworkPolicy 匹配的端口和源地址

普通 Pod 访问这个 Service，连接的是 80 端口，策略里填后端的 8080。kube-proxy 的 iptables 规则在 PREROUTING 已经把目的改成 D 的 8080，工作负载策略在后面的 filter/FORWARD 执行。

再看外部客户端按 Cluster 访问 NodePort，仍用 kube-proxy 的 iptables 模式。SNAT 发生在入口节点的 POSTROUTING，晚于这台机器上的 FORWARD。后端在不在入口节点，影响的是目标 Pod 的 Ingress 能看到哪个源地址。

| 外部 Cluster 请求的后端 | 目标工作负载 Ingress 可能看到的源 | 后端 Socket 看到的源 |
|---|---|---|
| Node A 本机的 B | 203.0.113.100，此时本机还没做 MASQUERADE | Node A 选出的伪装地址 |
| Node B 上的 C | 192.168.1.11，入口节点已经做完 SNAT | 192.168.1.11 |

上表假设流量走普通转发路径，执行了相应的检查并放行。远端节点收到的报文已经改过源，按 `203.0.113.0/24` 配的 ipBlock 匹配不到它。换成 IPVS，还得看 Calico 对 [INPUT 的来源标记](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/rules/static.go#L135-L166) 和 [OUTPUT 恢复分派](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/rules/static.go#L711-L741) 的特殊处理。

BPF 的普通工作负载策略也可以按 8080 匹配。看 [pol_prog_builder.go](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/polprog/pol_prog_builder.go#L579-L600)，`legDest` 读的是 post-NAT 目的地址和端口，`legDestPreNAT` 读另外一组字段。TC 先算出后端，把 8080 填到策略要读的字段里，检查通过后才真正改包。CTLB 命中时，SYN 发出来就已经指向 8080 了。

[Kubernetes 对地址改写和策略顺序的说明](https://kubernetes.io/docs/concepts/services-networking/network-policies/#behavior-of-to-and-from-selectors)给不同实现留了余地，原生策略还对来自 Pod 所在节点的流量有例外。要在宿主机入口限制转换前的 30080，可以用 Calico 的 HostEndpoint 配合[GlobalNetworkPolicy 的 preDNAT 和 applyOnForward](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/api/pkg/apis/projectcalico/v3/globalnetworkpolicy.go#L111-L118)。

Calico 的 NetworkPolicy 有命名空间，GlobalNetworkPolicy 可以跨命名空间并选择主机端点，还支持 Tier、Order、显式 Deny、Pass 等。混用时要一起看执行顺序，前面说的允许规则取并集只适用于原生策略这部分。


## 通过 Service 域名访问后端

我们前面一直在看 TCP 80。回到开头的第三条命令。

```bash
curl http://backend.default.svc.cluster.local
```

假设没有 HTTP 代理，应用没有命中自身缓存，使用读取 `/etc/resolv.conf` 的解析器。这个时候抓包，可能先看到好几次 53 端口的请求。再仔细看，第一个域名可能比我们敲进去的还要长。

### kubelet 和容器运行时生成 resolv.conf

先在 Pod A 中执行 `cat /etc/resolv.conf`。下面是一份示例配置，假设 kubelet 的 `clusterDNS` 已指向本节点的 DNS 缓存地址，`clusterDomain` 为 `cluster.local`。

```text
nameserver 169.254.25.10
search default.svc.cluster.local svc.cluster.local cluster.local
options ndots:5
```

看 kubelet 的 [GetPodDNS](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/kubelet/network/dns/dns.go#L385-L450)。先从 `resolvConf` 指向的文件读取基础配置，再按 [dnsPolicy](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/kubelet/network/dns/dns.go#L304-L323) 处理。`Default` 沿用节点提供的配置。普通 Pod 的 `ClusterFirst` 用 clusterDNS 替换 nameserver，把命名空间和集群的搜索域加在前面。缺少 clusterDNS 时会产生事件并回退。hostNetwork 的 Pod 单写 ClusterFirst 也会回退，要用集群 DNS 可以显式选 `ClusterFirstWithHostNet`。`None` 从空配置开始，由 dnsConfig 提供内容。

最后合并 `dnsConfig`，服务器和搜索域追加去重，同名 option 可以覆盖，还受数量、长度限制。kubelet 把结果放进 [PodSandboxConfig](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/kubelet/kuberuntime/kuberuntime_sandbox.go#L95-L99) 交给 CRI。以 [containerd v2.2.0 的 Linux 实现](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/internal/cri/server/podsandbox/sandbox_run_linux.go#L271-L288) 为例，运行时为 sandbox 准备文件。改了 kubelet 配置以后要对比新建 Pod，原有 Pod 的文件不会因为修改 clusterDNS 就自动全部重写。

数一下 `backend.default.svc.cluster.local`，一共只有 4 个点。常见的 glibc 解析器在 `ndots:5` 下可能先把 search 里的域名拼上去，于是会问到下面这个名字。

```text
backend.default.svc.cluster.local.default.svc.cluster.local.
```

再换下一个搜索域，最后才问原来的名字。还可能同时查 A、AAAA，叠加失败重试，一次 curl 发几次 DNS 包取决于实际解析器和缓存。可以在有工具的 Pod 里对照下面三条命令。

```bash
getent ahosts backend.default.svc.cluster.local
dig +search backend.default.svc.cluster.local A
dig @169.254.25.10 backend.default.svc.cluster.local. A
```

第一条走系统的名字解析配置，第二条让 dig 用搜索域，第三条用尾点固定绝对域名，还指定了服务器。要是第三条能通，前两条超时，可以接着查解析器实际拼出了哪些名字。下面的时序只画最后成功的那次 A 查询。

### CoreDNS 解析 backend 的过程

先暂时拿掉本地缓存，假设 nameserver 是 `10.96.0.3`。`kubectl -n kube-system get svc kube-dns` 查到这个地址。虽然 Service 还叫 kube-dns，后面通常是 CoreDNS Deployment。Pod 到 `10.96.0.3:53` 的请求本身又是一次 Service 访问，需要从 DNS 的 EndpointSlice 中选择一个 CoreDNS Pod。

[Kubernetes v1.35.0 的中心 CoreDNS 清单](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/cluster/addons/dns/coredns/coredns.yaml.base#L56-L140)用的是 v1.13.1。打开 ConfigMap 里的 Corefile，可以看到 `kubernetes`、`forward`、`cache`、`loop` 和 `reload`。插件的调用顺序要看 plugin.cfg，请求可能先在 [cache.ServeDNS](https://github.com/coredns/coredns/blob/1db4568df6aaacda6ebbce87717156bd855f8103/plugin/cache/handler.go#L17-L81) 命中。

没命中时，`kubernetes` 插件负责相应的集群域和反向区域。[newdnsController](https://github.com/coredns/coredns/blob/1db4568df6aaacda6ebbce87717156bd855f8103/plugin/kubernetes/controller.go#L128-L181) 通过 ListWatch 维护 Service、EndpointSlice 等资源的本地索引。我们每次查 backend，不用等 CoreDNS 再调用一次 API Server。

继续看 [findServices](https://github.com/coredns/coredns/blob/1db4568df6aaacda6ebbce87717156bd855f8103/plugin/kubernetes/kubernetes.go#L446-L542)。普通 Service 按 ClusterIPs 生成结果，A 记录是 `10.96.10.100`，里面没有端口 8080。即使三个后端暂时都没 Ready，默认也可能正常解析出这个地址，`ignore empty_service` 等选项会影响结果。Headless Service 查的是端点索引，[转换 EndpointSlice](https://github.com/coredns/coredns/blob/1db4568df6aaacda6ebbce87717156bd855f8103/plugin/kubernetes/object/endpoint.go#L86-L119)时还会看 Ready。ExternalName 返回 CNAME。

外部域名由 `forward . /etc/resolv.conf` 交给中心 CoreDNS 进程能看到的上游。集群域名查不到时，是否继续交给后面的插件处理，取决于 fallthrough 配了哪些区域。[loop](https://coredns.io/plugins/loop/)在启动时用特定请求探测简单的转发环，运行中新增的循环可能漏掉。[reload](https://github.com/coredns/coredns/blob/1db4568df6aaacda6ebbce87717156bd855f8103/plugin/reload/setup.go#L27)监控的是 Corefile，其他挂载文件单独发生变化时，要确认进程有没有重新读取上游配置。

### 节点本地缓存省下的 DNS 请求

Node A 上一批 Pod 同时启动，都在查 backend。即使中心 CoreDNS 全部命中缓存，查询还是要经过 Service，有些还得跨节点。UDP 没有 TCP 那样的挥手过程，为了让回复能按原路转换，nf_conntrack 还要把记录保留一段时间。并发创建和确认映射时会有竞争。丢一次 DNS 包，上层可能要等解析器超时再重试，前面 search 多查的几次又放大了这个问题。

在每个节点放一个缓存，重复的查询就可以在本机回答，查不到的名字也可以短时间缓存。需要问中心 CoreDNS 时，缓存还可以复用 TCP 连接。分开看 Pod 到本机缓存、本机缓存到上游这两段，抓包时就知道该在哪一段找超时。

![缓存命中直接返回，集群域名和外部域名未命中时分别走向不同的上游](/images/net-dns.png)

### NodeLocal DNSCache 在本机接收发往 10.96.0.3 的查询

先看 [nodelocaldns.yaml](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/cluster/addons/dns/nodelocaldns/nodelocaldns.yaml#L25-L102)。它新建了一个叫 `kube-dns-upstream` 的 Service，同样选择 `k8s-app=kube-dns` 的中心 Pod。为方便说明，把这个新分配的 ClusterIP 记为 U。U 和 `10.96.0.3` 是两个不同地址。

再看 [DaemonSet](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/cluster/addons/dns/nodelocaldns/nodelocaldns.yaml#L127-L190)，hostNetwork、dnsPolicy Default，带 NET_ADMIN，运行的是 `node-cache:1.26.4`。它[内嵌的 CoreDNS 版本是 v1.11.3](https://github.com/kubernetes/dns/blob/5c70f6cabb00e98e836fa0e4edf71f7b0b0e270b/go.mod#L7)。所以中心 CoreDNS 和节点缓存的代码，得分别对版本。

从 [cmd/node-cache/main.go](https://github.com/kubernetes/dns/blob/5c70f6cabb00e98e836fa0e4edf71f7b0b0e270b/cmd/node-cache/main.go#L56-L92) 跟到 [NewCacheApp](https://github.com/kubernetes/dns/blob/5c70f6cabb00e98e836fa0e4edf71f7b0b0e270b/cmd/node-cache/app/cache_app.go#L277-L292)。参数 `-upstreamsvc kube-dns-upstream` 会被转换成环境变量名 `KUBE_DNS_UPSTREAM_SERVICE_HOST`，取到的就是 U。如果日志里有 `Unable to lookup IP address of Upstream service`，先看 Service 创建顺序、Service 环境变量是否注入，以及实际模板是否依赖这个值。

[updateCorefile](https://github.com/kubernetes/dns/blob/5c70f6cabb00e98e836fa0e4edf71f7b0b0e270b/cmd/node-cache/app/configmap.go#L83-L135) 读 `/etc/coredns/Corefile.base`，结合监听地址、上游、可选的 kube-dns 配置和 stubDomains，替换占位符并写到 `/etc/Corefile`。后面还有[挂载文件同步逻辑](https://github.com/kubernetes/dns/blob/5c70f6cabb00e98e836fa0e4edf71f7b0b0e270b/cmd/node-cache/app/configmap.go#L150-L209)。所以拿到 ConfigMap 后要多看一步，日志里 `Using config file` 打出来的内容，才更接近进程最终使用的配置。

按[官方 iptables 部署方法](https://kubernetes.io/docs/tasks/administer-cluster/nodelocaldns/)，同一个 node-cache 可以监听 `169.254.25.10` 和原先的 `10.96.0.3`。已有 Pod 沿用原来的 nameserver 就能访问缓存。为了让发往 `10.96.0.3:53` 的查询留在本机，node-cache 还要赶在 kube-proxy 的 DNAT 之前处理它。

[CacheApp.Init](https://github.com/kubernetes/dns/blob/5c70f6cabb00e98e836fa0e4edf71f7b0b0e270b/cmd/node-cache/app/cache_app.go#L79-L157) 准备好规则，初始化时先配置网络接口。[EnsureDummyDevice](https://github.com/kubernetes/dns/blob/5c70f6cabb00e98e836fa0e4edf71f7b0b0e270b/pkg/netif/netif.go#L24-L60) 通过 Netlink 创建 nodelocaldns 这个 dummy 设备，把监听地址配上去。这样 local 路由表就有了两个本地地址。后面的周期检查再补齐规则，降低解析进程还没起来就先接管流量的风险。

看 `initIptables`，把一组规则按参数展开，只保留原 DNS VIP 的 UDP 示例，实际还会处理 TCP、另一个监听地址、本机发起的请求以及健康检查等。

```text
raw     PREROUTING  -p udp -d 10.96.0.3 --dport 53 -j NOTRACK
filter  INPUT       -p udp -d 10.96.0.3 --dport 53 -j ACCEPT
raw     OUTPUT      -p udp -s 10.96.0.3 --sport 53 -j NOTRACK
filter  OUTPUT      -p udp -s 10.96.0.3 --sport 53 -j ACCEPT
```

包从 veth 进来先过 raw PREROUTING，在连接跟踪之前标成不跟踪。[nf_nat_inet_fn](https://github.com/torvalds/linux/blob/v6.12/net/netfilter/nf_nat_core.c#L916-L935) 拿不到相应的连接时会直接放过，跳过常规有状态的 Service DNAT。接着查 local 表，经 INPUT 到本机监听 53 的 Socket，回复从 OUTPUT 发给 Pod。这段流量走本机收发，用不上常规的 ESTABLISHED 放行规则，所以还能看到配套的 filter 规则。排查时也要检查这条路径上的其他过滤和策略。

绕过宿主机 nf_conntrack 的只有 Pod 到本地缓存这一段。集群域名没命中时，node-cache 自己通过 TCP 查询 U，这一段照常走 Service 转发和连接跟踪。如果再把查询发给已由自己接管的 `10.96.0.3`，就可能转回自己。

### 缓存未命中时的上游选择

以 `backend.default.svc.cluster.local.` 为例。`cluster.local:53` 里的 `success 9984 30` 和 `denial 9984 5` 分别设置成功、否定缓存的容量和 TTL 上限。未命中就 `forward` 到 U。这里配了 `force_tcp`，即使 Pod 发的是 UDP，缓存到中心 CoreDNS 也用 TCP 53。CoreDNS 回答 `10.96.10.100`，缓存再用客户端请求的协议回复。

换成 `www.example.org.`，默认进入根区 `.:53`。企业内部域名如果配了更具体的 stubDomain，就交给对应的上游。其余查询默认用 node-cache 自己的 `/etc/resolv.conf`，也可以用 upstreamNameservers 覆盖。标准模板的根区没写 force_tcp，具体用什么协议可以对照内嵌版本的 [proxy.Connect](https://github.com/coredns/coredns/blob/v1.11.3/plugin/pkg/proxy/connect.go#L79-L89)。这条路径可以直接访问递归 DNS。

### 不同数据面下的监听地址和上游

kube-proxy 用 iptables 时，按官方双监听模板，Pod 查 `10.96.0.3` 或 `169.254.25.10` 都到本机缓存，集群域名转给独立的 `kube-dns-upstream`，地址是 U。IPVS 的官方替换脚本只让缓存监听 `169.254.25.10`，上游直接用原 kube-dns VIP `10.96.0.3`。原生 nftables 没有单独的官方模板，可以先验证只监听本地地址、按实际 Corefile 把查询转给未被截获的 DNS Service。Calico eBPF 用双监听时，Pod 可以查本地地址或排除了 Service 转换的原 VIP，上游仍用正常负载均衡的 U。

对照[两种替换脚本](https://kubernetes.io/docs/tasks/administer-cluster/nodelocaldns/)，IPVS 去掉第二个监听地址，是因为它已经[把 DNS VIP 绑到 kube-ipvs0](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/ipvs/proxier.go#L1767-L1781)。kubelet 的 clusterDNS 要跟着改成本地地址。清单里虽然创建了 `kube-dns-upstream`，实际转给谁还得看生成的 Corefile。

验证原生 nftables 单地址方案时，也要相应修改 clusterDNS。除了 kube-proxy 的 [NAT 基础链](https://github.com/kubernetes/kubernetes/blob/66452049f3d692768c39c797b21b793dce80314e/pkg/proxy/nftables/proxier.go#L391-L405)，还得查 node-cache 调用 iptables 时用的是 iptables-legacy 还是 iptables-nft，NOTRACK 是否在连接跟踪前生效，以及其他基础链和节点防火墙有没有拦截。

换成 eBPF，在 raw PREROUTING 之前，TC 甚至 cgroup 的 Socket Hook 就可能选好了中心 Pod。按 [Calico 3.31 的 NodeLocal DNSCache 配置](https://docs.tigera.io/calico/3.31/networking/configuring/node-local-dns-cache)，双监听时给 `kube-system/kube-dns` 加上注解 `projectcalico.org/natExcludeService: "true"`。

proxy.go 读取注解，[syncer.go 写前端标志](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf/proxy/syncer.go#L908-L936)。共享 NAT 查找返回 NAT_EXCLUDE，相应的 CTLB 保留 Socket 原目的，[TC 设置 SKIP_FIB 和 NAT_EXCLUDE](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/tc.c#L493-L501)，让主机协议栈有机会在本机接收。监听和策略放行还得单独配置。U 要继续转发到中心 Pod，别给它加上这个注解。Pod 直接查 `169.254.25.10` 时，目的地址本来就是本地缓存。

两个以 169.254 开头的地址用途不同。`169.254.1.1` 是 Pod 的下一跳，宿主机代答 ARP 就可以了。`169.254.25.10` 是 DNS 查询的目的地址，得有进程监听。

### CoreDNS 正常但 Pod 解析超时的排查

先在出问题的 Pod 网络环境中查本地缓存，再在 Node A 的主机网络中查 U 和实际的中心 CoreDNS Pod。变量 `UPSTREAM_IP`、`COREDNS_IP` 从对应 Service 和 EndpointSlice 读取，IPVS 单监听时上游按实际配置替换。

```bash
# Pod A
dig @169.254.25.10 backend.default.svc.cluster.local. A
dig @169.254.25.10 backend.default.svc.cluster.local. A +tcp
# Node A
dig @"$UPSTREAM_IP" backend.default.svc.cluster.local. A +tcp
dig @"$COREDNS_IP" backend.default.svc.cluster.local. A +tcp
ip -brief addr show nodelocaldns
ip route show table local
ss -lntup '( sport = :53 )'
iptables-save -t raw
tcpdump -nni any 'port 53'
```

前两个应该都能拿到同一个 A 记录。UDP 超时而 TCP 正常，先分协议查放行和丢包。双监听情况下，改查 `@10.96.0.3` 可能还是命中本机缓存。真正的上游 VIP 超时、直查中心 Pod 正常，就回 Service 转发路径。如果后两次都失败，先查主机到中心 Pod 的 TCP 53、路由和两边策略。只给 frontend 放行 UDP 53 到 CoreDNS Pod，既没覆盖当前的本地目的地址，也没覆盖从 hostNetwork 发起的上游 TCP 连接。

如果上游两次都正常，本地失败，接着看 dummy 地址、local 路由、UDP 和 TCP 监听是否同时存在以及 raw 规则是否对应。`kubectl -n kube-system get pod -l k8s-app=node-local-dns -o wide` 找到 Node A 那个实例，结合 `kubectl -n kube-system describe pod "$CACHE_POD"` 和 `kubectl -n kube-system logs "$CACHE_POD" --previous` 看端口冲突、权限、配置错误和 OOM。进程异常退出，有可能规则和地址还在，流量也被接过来了，唯独没有人答。

遇到 `plugin/forward: no nameservers found`，我会先找是哪个进程打印的。看 [HostPortOrFile](https://github.com/coredns/coredns/blob/v1.11.3/plugin/pkg/parse/host.go#L82-L102)，解析完配置没有找到任何服务器，此时还没到向上游发包那一步。检查最终的 Corefile、进程挂载命名空间里的 resolv.conf、Pod 的 volumeMount、节点的软链和 kubelet 的 resolvConf。精简镜像里没有 cat 时，节点上可通过实际容器进程的 `/proc/$PID/root/etc/resolv.conf` 核对，注意换成 DNS 容器的 PID。

节点跑了 systemd-resolved，有时文件指向 `127.0.0.53`。对普通 CoreDNS Pod 来说，这是它自己网络命名空间里的回环地址，可能没人监听，也可能转回自己。hostNetwork 的 node-cache 则可能真能找到宿主机的 stub，还得查 stub 会不会再转回缓存。按发行版核对 `/run/systemd/resolve/resolv.conf` 和实际企业上游，保留需要的分域解析。直接编辑容器里被挂载的文件，下一次重建还会被覆盖。

集群域名一直正常、外域一直失败，先检查根区和企业 stubDomain 的上游、到递归 DNS 的 UDP 和 TCP 53。间歇性超时可以把同一节点的冷查询、热查询和 `:9253/metrics` 的请求数、缓存命中、转发延时、错误及重启时间对起来。命中时很快，过期就超时，先查上游。连热查询也收不到回复，先查本机监听和规则。`:8080` 健康检查通过以后，上游还得逐个验证。


## 把一次 curl 从头跑一遍

回到 `curl http://backend.default.svc.cluster.local`。Pod A 是 frontend，B、C、D 都 Ready，采用前面的两条 NetworkPolicy。假设两次对比都从 `169.254.25.10` 查 DNS，缓存未命中，集群域名的上游使用 U，客户端没复用旧连接，HTTP 这次都选中 D。两张图分别从新建连接开始，源端口都记作 41000。

### Calico 标准数据面加 kube-proxy iptables

![DNS 未命中到建立 TCP 连接，iptables 在 Node A 完成 DNAT 和反向转换](/images/net-flow-iptables.png)

应用根据 resolv.conf 解析域名。A 把 DNS 请求交给网关，Node A 把 `169.254.25.10:53` 当作本地地址接收。缓存未命中，node-cache 从宿主机网络向 U 发起 TCP 查询，这一段可以在 Node A 的 nat OUTPUT 做 Service 转换，选到一个 CoreDNS Pod。CoreDNS 从索引里找到 backend，A 最终拿到 `10.96.10.100`。80 来自请求使用的 HTTP 默认端口。

接下来才是业务 TCP。A 根据自己的默认路由发出 `10.244.1.10:41000 → 10.96.10.100:80`。进入 Node A 的 PREROUTING，Conntrack 记录原方向，kube-proxy 生成的规则选中 D，改为 `10.244.3.30:8080`。查到跨子网路由，FORWARD 检查 A 的出站，POSTROUTING 不需要给这次 Pod 互访改源。内层 SYN 封在从 Node A 到 Node C 的 VXLAN 里。

Node C 解封，内层目的命中本机 /32，D 的入站检查匹配到 frontend 的地址和 8080。D 的 TCP 栈发回 SYN-ACK，内层回复指向 A，外层指向 Node A。Node A 解封并匹配 reply 方向，在 POSTROUTING 恢复源 `10.96.10.100:80`。A 收到与 Socket 对应的 SYN-ACK，完成握手。后面的 HTTP GET 和响应继续用这条连接的映射，响应数据才被 `curl` 读到。

### Calico eBPF 加 TCP CTLB

![CTLB 在 TCP 建连前选择 Pod D，TC 检查策略，TCP 回包直接来自 D](/images/net-flow-ebpf.png)

DNS 到本地地址这段可以保持不变。缓存向 U 发 TCP 查询时，如果 node-cache 所在 cgroup 也挂了相应程序，这条上游连接同样可以使用 CTLB。解析结果依然是 `10.96.10.100`。

在 A 里抓第一份 SYN，目的地址就已经是 D 了。`cgroup/connect4` 用两张 NAT Map 找到 D，内核针对 D 选路建连，发出 `10.244.1.10:41000 → 10.244.3.30:8080`。宿主机 caliA 的 TC ingress 根据连接状态、地址集合等检查 Egress，具备条件时还可以反查最初的 VIP。

这里走普通工作负载路由。在启用了相应 BPF 和 BTF 能力的 [fib_co_re.h](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/bpf-gpl/fib_co_re.h#L146-L211) 路径中，远端路由属于 VXLAN 且不在同子网时，可以通过 `bpf_skb_set_tunnel_key` 传入下一跳，再重定向到隧道设备。和外部 NodePort 在 `nat4.h` 里直接套专用封装的条件不同。选中 C 时可以同子网直发，选中 B 时连跨机这一步也没有。

Node C 解封，发到 D 的宿主侧 veth 时由 TC egress 检查 Ingress，D 收到 SYN。D 回 A，沿途按 BPF 连接状态检查，A 收到的源一直是 `10.244.3.30:8080`。握手、HTTP 请求和响应都用这个实际对端。查这条连接，应该看 BPF Map 和 Socket 对端，Node A 上的 `KUBE-SEP-*` 命中计数和 Linux Conntrack 里的 VIP 反向 NAT 记录是前一种路径的查法。

## Kubernetes 网络排障

遇到网络问题，我比较喜欢先把那一条 curl 拆开。每次只换一个条件，保留相同的客户端、Host、请求路径和连接方式。比如从另一个 Namespace 新起一个工具 Pod，可能连策略匹配的 Label 都变了。下面假设我们有对应的只读权限，`$PID`、`$CALI_A`、`$CALI_D`、`$NIC` 等都换成目标节点上的实际值。

### 区分域名解析、TCP 握手和 HTTP 错误

```bash
# 在 Pod A，用同一个无副作用的请求路径
name=backend.default.svc.cluster.local
curl -sv --noproxy '*' --connect-timeout 3 --max-time 8 "http://$name/"
curl -sv --noproxy '*' --resolve "$name:80:10.96.10.100" --max-time 8 "http://$name/"
for addr in 10.244.1.11 10.244.2.20 10.244.3.30; do
  curl -sv --noproxy '*' --connect-to "$name:80:$addr:8080" --max-time 8 "http://$name/"
done
```

第一条看实际解析和连接的地址，第二条绕开正常解析但保留 Host，最后三次访问指定 Pod 的 8080，也保留原来的 HTTP Host。这里排除了环境变量中的代理，如果应用依赖代理，还要和未加 `--noproxy` 的结果对照。HTTP 404 至少说明有 HTTP 进程应答，和一直在等 SYN-ACK 是两个方向。

域名不通，固定 VIP 能通，回上一节按实际 nameserver 逐级 dig，核对搜索域、尾点、A 和 AAAA，以及应用有没有缓存旧记录。如果只有 D 不通，直接到 D 的网络命名空间执行 `ss -lntp 'sport = :8080'`，看进程是否监听 Pod IP 或合适的通配地址。只监听 `127.0.0.1` 时，容器里用 localhost 能通，换成 Pod IP 就连不上了。

### 同节点通，跨节点不通

沿着前面 `crictl inspectp`、`nsenter` 的步骤确认 A 的 /32、默认路由、eth0 对端和网关邻居。发过请求以后，如果邻居一直 INCOMPLETE，先查 caliA 上的 Proxy ARP、转发和对应的宿主路由。网关正常时再看 Node A 的转发表。

```bash
# Node A，目标是 Pod D
ip rule show
ip route get 10.244.3.30 from 10.244.1.10 iif "$CALI_A"
ip -d link show vxlan.calico
ip neigh show dev vxlan.calico
bridge fdb show dev vxlan.calico
ip route get 192.168.2.13
tcpdump -nni "$CALI_A" 'tcp port 80 or tcp port 8080'
tcpdump -nni "$NIC" 'udp port 4789 or (host 10.244.2.20 and tcp port 8080)'
```

在 Node C 同步观察对应物理口、vxlan.calico 和 caliD。Node A 查不到 D 的前缀，回头查 `calicoctl get node -o yaml`、IPPool、块归属、Felix 同步。BGP 模式另外用 `calicoctl node status` 看邻居，纯 VXLAN 环境没有 BGP 会话是正常的。

同机 B 能通，同子网 C 也不通，要看 Node B 的邻居、底层是否允许源为 Pod 的包、两端路由和转发策略。C 能通，只有跨子网 D 不通，如果 A 已经发出 UDP 4789、Node C 物理口没有收到，就查底层路由和防火墙。收到外层却没有内层，核对 VNI、设备、允许的隧道来源。内层已经到达而 caliD 没有，查本机 /32 和 Ingress。看到 SYN-ACK 发回也要沿反方向再走一次。

### 所有 Pod IP 都能访问，ClusterIP 失败

```bash
# 管理机
kubectl -n default get svc backend -o yaml
kubectl -n default get endpointslice -l kubernetes.io/service-name=backend -o yaml
kubectl -n default get pods -o wide --show-labels
# Node A，按实际模式选用
iptables-save -c -t nat
iptables-save -c -t filter
ipvsadm -Ln --stats
ipvsadm -Lnc
nft list table ip kube-proxy
conntrack -L -p tcp --orig-src 10.244.1.10 --orig-dst 10.96.10.100
```

先确认 backend 的 80 映射到 Slice 的 TCP 8080，地址、Ready 和 nodeName 与 Pod 一致。空 Slice 先看 Selector、端口名和就绪探针。全局有后端还要看当前入口的 Local 限制。再从应用所在的 Node A 对照 Service 规则是否同步，按模式找跳转目标、RS 或 vmap。iptables 的 nat 计数不会随着一条长连接传输的每个数据包持续增加，要用新连接观察。

有 VIP 规则却拿错后端时，把原方向和回复方向同时对照。只有 SYN、状态迟迟没有回复，按记录里实际的后端去对端抓，别只抓自己认为最可能被选中的那个 Pod。IPVS 查自己的连接表，eBPF 再看下面的 Map。

### NodePort 本机正常，从外部或者其他节点访问失败

先从集群外访问同一个 Node IP 和端口。入口物理口没有 SYN，就先核对 LB、健康检查、路由和防火墙。看到 SYN 后核对 `nodePortAddresses`、externalTrafficPolicy 和该节点的 Slice 候选。Local 时尤其要把本机 OUTPUT 实验和实际网卡入站分开。

Cluster 时从入口到远端用改写后的端口查，服务端已经回复就看回包是否经过持有映射的节点。eBPF 下先确定 Tunnel 还是 DSR。Tunnel 在入口找回程的隧道包，DSR 则到后端节点的物理口查恢复后的源地址，回包从这里直接发给客户端。

### 加策略以后不通

管理机执行 `kubectl get networkpolicy -A -o yaml`、`kubectl get ns --show-labels` 和前面的 Pod Label 查询，分别列出选中源 Egress 和目的 Ingress 的规则。注意命名空间范围、两项 peer 的并集以及真正的目标端口。同时通过 `calicoctl get globalnetworkpolicy -o yaml`、`calicoctl get hostendpoint -o wide` 核对额外的主机和全局策略。

标准数据面在源节点、目标节点分别从 `iptables-save -c -t filter` 找到接口跳进去的策略链，再用 `ipset list "$SET_NAME"` 查规则实际引用的集合。Node C 的来源集合应该有 A 的地址。策略存在但成员不对，回到 WEP 和标签同步。成员也对，就用目的节点入口抓到的真实源核对有没有提前 SNAT。DNS 单独按本机接收和上游转发检查。不要为了测试一条新规则清空整台机器的连接跟踪表。

### 小包通，大包超时

握手成功，下载响应体才卡住，先在两边 Pod 网络命名空间看 `ip link show eth0` 和 `ss -tin`，比较 MTU、MSS 和重传，再在节点看隧道与物理接口 MTU。假设允许 ICMP，Pod MTU 预期为 1450，可以在 A 中用 `ping -4 -M do -s 1422 10.244.3.30` 对比更小的包。1422 加 20 字节 IPv4 头、8 字节 ICMP 头刚好等于 1450。ICMP 被禁时不能靠 ping 单独下结论。

在两端物理口执行 `tcpdump -nni "$NIC" 'icmp or udp port 4789'`，看提示需要分片的 ICMP 报文有没有回到发送方。用 `ethtool -k "$NIC"` 查分段、聚合和校验和卸载。发送端抓到大于 MTU 的 skb 或者校验和错误，可能跟卸载有关，要和收端抓到的包及实际重传情况对照。

### 切换 eBPF 后行为变了

```bash
# 源和目标宿主机，按实际接口和 cgroup v2 挂载点检查
bpftool net
bpftool link show
bpftool cgroup tree /sys/fs/cgroup effective
bpftool prog show
bpftool map show
tc filter show dev "$NIC" ingress
tc filter show dev "$NIC" egress

# 对应节点的 calico-node 容器，最后一条在 Node C 使用实际 caliD 名称
calico-node -bpf ifstate dump
calico-node -bpf nat dump
calico-node -bpf routes dump
calico-node -bpf conntrack dump
calico-node -bpf ipsets dump
calico-node -bpf counters dump
calico-node -bpf policy dump "$CALI_D" all
```

第一组命令查程序挂在什么地方。TCP CTLB 要查应用所在 cgroup 上实际生效的 connect 程序。外部 NodePort 要查收包网卡和后端 veth，留意 TCX。

再看第二组。先对前端的 count、local 和 ID，按 ID 找后端，再按目的地址找路由和隧道下一跳。用连接状态核对正反向转换，结合策略集合、丢弃计数和[接口策略 dump](https://github.com/projectcalico/calico/blob/6d8c39b0ef01cdf92960e08f704c7198ffe42eac/felix/cmd/calico-bpf/commands/policy_debug.go#L37-L84)确认拒绝位置。策略调试信息是否可用还要看 Felix 的配置。

Pod 里抓不到 VIP，先去掉只匹配 VIP 的过滤条件，再对照 `ss -nt` 里的 TCP 对端。如果只有 DNS 间歇失败，到 node-cache 所在节点比较缓存命中和未命中的两段流量，重点查 DNS VIP 的排除标志、U 的实际后端和重启时监听缺失的那段时间。

![从域名、VIP 和逐个后端的测试结果选择下一处抓包位置](/images/net-debug.png)

## 总结

![控制面怎样生成本机状态，以及解析域名后两种 Service 路径怎样把请求送到 D](/images/net-stack.png)

第一条 curl 直接访问 B。CNI 用 IPAM 分配的地址配好 veth 和路由，Felix 根据端点和 NetworkPolicy 更新规则，Linux 按 /32 找到 caliB。换成远端 Pod，路由可以由 BIRD 通过 BGP 学到，也可以像上面的 VXLAN 网络一样由 Felix 根据地址块和节点信息算出来。

第二条访问 ClusterIP，同样选中 D，A 的 eth0 上抓到的目的 IP 却可能不同。kube-proxy 预先配好 Netfilter 规则或 IPVS，包到了宿主机再选后端。Calico eBPF 开了 CTLB，调用 connect 时就可以查 Service Map 选好 D。

第三条先查域名。NodeLocal DNSCache 命中就直接回答，没命中再问 CoreDNS。A 拿到 VIP 时，这次 HTTP 请求要发给哪个 Pod 还没定。

下次再碰到“抓包看不到发往 ClusterIP 的请求”，我会先看连接从哪个网络命名空间发起，在哪一步选了后端，再把过滤条件换成后端的 IP 和端口。对照两边的第一份 SYN 和 SYN-ACK，通常就知道该接着查哪台机器了。

