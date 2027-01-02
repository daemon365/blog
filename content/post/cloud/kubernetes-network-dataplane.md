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

## 先把一条 curl 拆开

在 Pod 中访问 `http://backend.default.svc.cluster.local`，一直超时。换成 Pod IP 能通，接下来查 DNS 还是查 Service？

遇到网络问题，我比较喜欢先把那一条 curl 拆开。在发起请求的 Pod 里，先用原来的域名访问，接着指定 ClusterIP，最后逐个访问后端。下面几条命令都保留了原来的 HTTP Host，避免因为换了 Host 访问到另一个站点。

```bash
# 在 Pod A，用同一个无副作用的请求路径
name=backend.default.svc.cluster.local
curl -sv --noproxy '*' --connect-timeout 3 --max-time 8 "http://$name/"
curl -sv --noproxy '*' --resolve "$name:80:10.96.10.100" --max-time 8 "http://$name/"
for addr in 10.244.1.11 10.244.2.20 10.244.3.30; do
  curl -sv --noproxy '*' --connect-to "$name:80:$addr:8080" --max-time 8 "http://$name/"
done
```

`--resolve` 直接告诉 curl 这个名字对应哪个 IP，跳过 DNS。`--connect-to` 连目的端口也换了，直接去找监听 8080 的应用。结果可以这样看。

| 看到的现象 | 接下来查哪里 |
| --- | --- |
| 域名失败，指定 ClusterIP 能通 | 查 Pod 的解析配置和 DNS 缓存 |
| ClusterIP 失败，三个 Pod IP 都通 | 查 Service 端口、EndpointSlice 和节点上的转发规则 |
| 只有一个 Pod IP 不通 | 看它监听的地址，再沿着路由和策略查 |
| 收到了 HTTP 404 | 已经有 HTTP 服务应答，先核对 Host、路径和实际后端 |

要是三个后端里坏了一个，前两次 curl 也可能碰巧选到不同的后端。遇到时好时坏的情况，先找出失败的那条连接实际发给了谁。

[上一篇](/post/cloud/calico-bin/)讲到 Calico 给 Pod 分配 IP、创建 veth 和配置路由。接下来就用这几条命令，看看包从 Pod 发出以后走了哪条路。

![三个节点的底层子网、四个 Pod 以及 backend 的三个候选后端](/images/net-topology.png)

上图是示例拓扑，下面的地址、设备名、报文和规则节选都用它来推演。A 是客户端，B、C、D 是 `backend` 的三个副本。A 和 B 在同一台机器，C 在同子网的另一台机器，D 在跨子网的机器。通过 Service 访问时，假设这次选中了 D。

先用 IPv4、Calico VXLAN CrossSubnet 和 kube-proxy iptables 模式。假设策略放行，Pod 互访不做额外的 NAT。后面说的 VIP 就是 Service 的虚拟 IP，这里是 `10.96.10.100`。

## Pod A 访问同节点的 Pod B

A 的地址是 `10.244.1.10`，B 是 `10.244.1.11`，只差了 1。先在 A 里看三条命令。

```bash
ip addr show dev eth0
ip route get 10.244.1.11
ip neigh show dev eth0
```

精简镜像里经常没有 `ip` 命令。可以在 Node A 上用 `crictl pods --name pod-a` 找到对应的 Sandbox，核对命名空间和 UID 后，把 ID 填到 `SANDBOX_ID` 里。下面用 containerd 返回的 PID 进入 Pod 的网络命名空间。

```bash
PID=$(crictl inspectp -o json "$SANDBOX_ID" | jq -r '.info.pid')
nsenter -t "$PID" -n ip -o link show dev eth0
nsenter -t "$PID" -n ip addr show dev eth0
nsenter -t "$PID" -n ip route
nsenter -t "$PID" -n ip route get 10.244.1.11
nsenter -t "$PID" -n ip neigh show dev eth0
```

把访问过 B 以后的结果放到一起看。

```text
eth0@if35    inet 10.244.1.10/32
default via 169.254.1.1 dev eth0
169.254.1.1 dev eth0 scope link
10.244.1.11 via 169.254.1.1 dev eth0 src 10.244.1.10
169.254.1.1 dev eth0 lladdr ee:ee:ee:ee:ee:ee REACHABLE
```

### 169.254.1.1 在哪台机器上

A 的掩码是 /32，路由表里没有一条把 B 看作直连邻居的路由。内核查到的是默认路由，所以发 ARP 请求问的是 `169.254.1.1` 的 MAC。这里容易看错，**以太网帧发给网关，IP 包的目的地址还是 B**。

Calico 给网关配了一条 `scope link` 路由，宿主机在 veth 的另一端开启 Proxy ARP，用自己的 MAC 代答。每个 Pod 都有自己的链路和邻居表，网关可以填同一个地址。去宿主机上执行 `ip addr`，很可能找不到哪个接口配了这个 IP。

![同机 SYN 从 A 的 eth0 进入 caliA，再由 caliB 送入 B 的 eth0](/images/net-local.png)

`eth0@if35` 里的 35 是对端的接口索引。回到 Node A，执行 `ip -o link`，找到编号为 35 的那个接口。下面把 A、B 对应的宿主机接口简写为 `caliA` 和 `caliB`，命令里的 `CALI_A` 填实际接口名。

```bash
sysctl net.ipv4.ip_forward
sysctl "net.ipv4.conf.$CALI_A.proxy_arp"
sysctl "net.ipv4.conf.$CALI_A.forwarding"
ip route get 169.254.1.1 from 10.244.1.10 iif "$CALI_A"
ip route get 10.244.1.11 from 10.244.1.10 iif "$CALI_A"
```

最后一条正常应该查到 caliB。包从 caliA 进来，先过 PREROUTING，查路由发现要转发，再过 FORWARD、POSTROUTING，从 caliB 发出去。B 收到 SYN 后，回的 SYN-ACK 也通过自己的网关交给宿主机，宿主机这次查到 caliA。

在 Node A 上执行 `tcpdump -eni "$CALI_A" 'tcp port 8080'`，再换成 B 对应的接口抓一次。对照同一个方向的包，IP 和端口没变，源、目的 MAC 都换了。数据只经过两对 veth，物理网卡上抓不到这条连接。

如果 A 的网关邻居一直是 INCOMPLETE，先看宿主机能不能代答 ARP。即使 `proxy_arp` 开了，还得允许转发，有合适的单播路由，出入接口也得符合条件。上面倒数第二条命令查的就是宿主机收到这次请求时，到网关地址的路由。

<!-- TODO(作者): 如遇到过 proxy_arp 已开启但网关没有应答，补充当时的宿主机路由和抓包现象。 -->

## 跨节点的包从哪块网卡出去

把 B 换成 C、D，Pod A 里面的下一跳还是 `169.254.1.1`。区别在 Node A 的路由表里。

```bash
# Node A
ip -4 route
ip route get 10.244.2.20 from 10.244.1.10 iif "$CALI_A"
ip route get 10.244.3.30 from 10.244.1.10 iif "$CALI_A"
```

假设物理接口叫 ensX，路由表里有下面几条。

```text
blackhole 10.244.1.0/26
10.244.1.10 dev caliA scope link
10.244.1.11 dev caliB scope link
10.244.2.0/26 via 192.168.1.12 dev ensX onlink
10.244.3.0/26 via 10.244.3.1 dev vxlan.calico onlink
```

### /26 和 /32

同一张表里，`10.244.1.11` 既能匹配本机的 /26 黑洞路由，又能匹配到 caliB 的 /32。Linux 按最长前缀匹配，选 /32。发给块里还没分配的地址，才会落到黑洞路由上。

Calico IPAM 默认把 IPv4 地址池按 /26 分块，每块 64 个位置。远端节点通常只需要一条到整块的路由。假如 Node B 上的 Pod 借到了 Node A 块里的 `10.244.1.42`，还会有一条更具体的 `10.244.1.42/32` 指向 Node B。借的地址越多，能合并到一起的路由越少。

这里更正一下上一篇对 `MaxBlocksPerHost` 的描述。Calico v3.31.4 遇到 `ErrBlockLimit` 会直接返回。借用要看亲和块是否满足分配请求、是否允许使用其他块，以及 `StrictAffinity` 是否为 false 等条件。

<details>
<summary>展开看地址块和借用地址对应的路由</summary>

![IPPool 划分地址块，借用地址时由更具体的主机路由覆盖块路由](/images/net-ipam.png)

</details>

### 去 C 直接发，去 D 走隧道

CrossSubnet 用本机的 Node CIDR 判断对端 Node IP 是否在同一子网。Node A 的网段是 `192.168.1.0/24`，包含 Node B 的 `192.168.1.12`。去 C 的包可以直接发给 Node B，物理网卡上能看到两个 Pod 的 IP。

Node C 的 `192.168.2.13` 在另一个子网。底层路由器只要能把包送到 Node C 就行，里面的 Pod 地址用 VXLAN 包起来。在 Node A 开两个终端，`NIC` 填去 Node C 的物理接口名。

```bash
tcpdump -nnei vxlan.calico 'host 10.244.3.30 and tcp port 8080'
tcpdump -nnei "$NIC" 'udp dst port 4789 and dst host 192.168.2.13'
```

![到 C 的直发报文与到 D 的 VXLAN 外层和内层报文](/images/net-vxlan.png)

第一个终端看内层，`10.244.1.10:41000 → 10.244.3.30:8080`。第二个终端看外层，`192.168.1.11 → 192.168.2.13`，UDP 目的端口是 4789。Node C 解封，按 D 的 /32 路由发给它。回包反过来走。

再回头看路由表，下一跳明明写着 `10.244.3.1`，两个 IP 头里都没有它。查下面两张表就能对上。

```bash
ip neigh show dev vxlan.calico
bridge fdb show dev vxlan.calico
```

邻居表用 `10.244.3.1` 找到对端隧道设备的 MAC，FDB 再用这个 MAC 找到宿主机 `192.168.2.13`。Felix 根据节点、地址块和隧道端点的变化维护这些信息。普通包转发时，内核直接查本机的表。纯 VXLAN 部署即使关掉 BGP，这条路也能走通。

换成无封装的集群，可以让 BIRD 通过 BGP 收发 Pod 路由，底层网络也要知道怎么把包送回来。给隔着路由器的 Node IP 加个 `onlink` 参数，不会让它突然可以回答本地的 ARP。

小包通，下载文件却卡住，要算一下 MTU。普通 IPv4 下，IPIP 多一个 20 字节的 IP 头。VXLAN 多了外层 IP、UDP、VXLAN 头和内层以太网头，一共 50 字节。底层 MTU 为 1500 时，Pod 走 VXLAN 通常按 1450 配置。即使同子网可以直发，跨子网仍得留出这 50 字节。

## 访问 ClusterIP 时，谁在监听 80 端口

换成 `curl http://10.96.10.100`。在 Node A 上查 `ip addr` 没找到这个地址，`ss -lnt` 也没看到哪个进程在它的 80 端口上监听。用 kube-proxy 的 iptables 模式，这很正常。

先在管理机上看 Service 和实际可用的后端。

```bash
kubectl -n default get svc backend -o yaml
kubectl -n default get endpointslice -l kubernetes.io/service-name=backend -o yaml
```

<details>
<summary>展开看示例 Service 配置</summary>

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

</details>

Service 对外给的是 `10.96.10.100:80`，三个后端在 EndpointSlice 里对应 TCP 8080。先核对地址、端口和 ready 条件。要是这里压根找不到 D，先查 Pod 的标签和就绪探针。

### 第一个 SYN 选后端

kube-proxy 监听 Service 和 EndpointSlice 的变化，提前把规则写进内核。在 Node A 执行 `iptables-save -t nat`，搜 `10.96.10.100`，沿着 `-j` 找下去。下面省略其他 Service 和无关分支，缩短了链名。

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

从 Pod A 进入宿主机的包走 PREROUTING。宿主机自己发起的连接走 OUTPUT。两条路都能进 KUBE-SERVICES，按 IP、协议和端口匹配到这组规则。

假设 kube-proxy 能识别 Pod 网段，`masqueradeAll` 关闭，没有会话亲和。A 的地址在 `10.244.0.0/16` 内，跳过伪装标记。第一条以 1/3 的概率选 B，剩下的 2/3 里再拿一半给 C，最后 1/3 落到 D。

![请求在 Node A 做 DNAT，回包在 Node A 恢复 Service 源地址](/images/net-service.png)

这次命中 D。内核把目的从 `10.96.10.100:80` 改成 `10.244.3.30:8080`，这一步叫 DNAT。接着用 D 的 IP 查路由，就又走到了前面的 vxlan.calico。所以宿主机上用不着有进程监听 Service 的 80 端口。

### 回包怎么变回 Service 地址

在 Node A 查这条连接。

```bash
conntrack -L -p tcp --orig-src 10.244.1.10 --orig-dst 10.96.10.100
```

把同一条记录的两个方向分开看，示例如下。

```text
original  src=10.244.1.10 dst=10.96.10.100 sport=41000 dport=80
reply     src=10.244.3.30 dst=10.244.1.10 sport=8080 dport=41000
```

original 是 A 发起连接时填的地址，reply 是内核等着从后端收回来的包。Node A 解封后，能用第二组字段认出 D 的回复。在 POSTROUTING 把源从 `10.244.3.30:8080` 恢复成 `10.96.10.100:80`，再交给 A。

同一条 TCP 连接复用这份映射。所以客户端一直用 HTTP 长连接，连续发了很多次请求都落在 D，也很正常。要验证负载均衡，观察多条新连接，别只数 HTTP 请求。

<details>
<summary>换成 IPVS 或 nftables，查哪张表</summary>

IPVS 会把 ClusterIP 绑到 `kube-ipvs0`，让请求进入本地接收路径。用 `ipvsadm -Ln` 看虚拟服务对应哪些真实后端，用 `ipvsadm -Lnc` 看实际连接。NodePort、过滤和伪装还用到 ipset、iptables。Kubernetes v1.35 已弃用 IPVS 模式，这个版本仍然能用。

原生 nftables 用目的 IP、协议和端口组成的键查 Map，再进 Service 链选择后端。查 `nft list table ip kube-proxy`。仅凭 `iptables -V` 输出 nf_tables，还分不清是 iptables-nft 兼容层还是 kube-proxy 自己在用原生模式。

![同一 Service 在三种模式下如何从三个候选后端中选择一个](/images/net-proxies.png)

</details>

## NodePort 请求的源地址转换

现在从集群外访问同一个 Service。外部客户端发给 Node A 的是 `203.0.113.100:53000 → 192.168.1.11:30080`。假设上游没改过源，kube-proxy 还是 iptables 模式，这次选的是 Node B 上的 Pod C。

如果只做 DNAT，C 看到的源是客户端，就会给客户端回包。Node B 有自己的默认网关，回包可能直接从那里走了。记录这次转换的却是 Node A。绕开它，客户端等着 `192.168.1.11:30080` 回话，收到的源地址就可能对不上。

![同一个外部 SYN 分别按 Cluster 和 Local 访问 NodePort](/images/net-nodeport.png)

默认 `externalTrafficPolicy: Cluster` 下，Node A 在选后端之前就打了伪装标记。选中 C，先做 DNAT，到了 POSTROUTING 再按标记做 MASQUERADE。这是一种源地址转换（SNAT），内核根据出口选一个源 IP。假设这次选了 Node A 的物理接口地址，转换后的源端口记为 p′。

| 抓包位置 | 源 | 目的 |
| --- | --- | --- |
| Node A 入站 | 203.0.113.100:53000 | 192.168.1.11:30080 |
| Node A 转发给 C | 192.168.1.11:p′ | 10.244.2.20:8080 |
| C 回包 | 10.244.2.20:8080 | 192.168.1.11:p′ |
| Node A 回给客户端 | 192.168.1.11:30080 | 203.0.113.100:53000 |

这样 C 一定会回到 Node A，代价是应用看见的 TCP 对端成了节点地址。选到本机的 B 也会做这次伪装，因为打标记时还没选后端。具体用哪个源 IP，要看出口和路由。

改成 `externalTrafficPolicy: Local`，这条外部连接只会选 Node A 上的 B。回包本来就经过 Node A，可以保留客户端地址。如果前面的负载均衡器已经改过源，B 看到的还是负载均衡器的地址。

Node A 没有 Ready 的本地后端，先看有没有还在服务的终止中端点。连这样的候选也没有，其他节点却有可用后端时，外部的新连接会被丢弃。在 Node A 上自己 curl 本机 NodePort 还可能走集群候选，所以验证 Local 要从外部发请求。

## Calico eBPF 接管 Service 转发

回到 Pod A 访问 ClusterIP。以前在 A 的 eth0 上抓包，看得到发往 `10.96.10.100:80` 的 SYN。换成 Calico eBPF，按同一个条件抓，可能一个包也没有。

先把过滤条件放宽，在 A 里同时抓两个端口，重新发起一条连接。

```bash
tcpdump -nni eth0 'tcp port 80 or tcp port 8080'
```

![传统 PREROUTING、TC 和 cgroup 在三个不同位置改变请求目标](/images/net-ctlb.png)

开启 TCP 连接时负载均衡（CTLB）后，应用调用 `connect()`，挂在 cgroup 上的程序就有机会改目的地址。Felix 把 Service 和 EndpointSlice 的信息同步到两张 BPF Map。第一张用 VIP、端口和协议查出 Service ID 和后端数量，第二张用 ID 和序号查到实际的 Pod。

假设又选中了 D，内核按 `10.244.3.30:8080` 建立连接。第一份 SYN 就直接发往 D，回包也从 D 来，跟 Socket 的实际对端正好一致。在 Pod 的 eth0 上等一个发往 VIP 的包，自然等不到。

如果关闭 CTLB，A 发出的 SYN 仍然指向 VIP。宿主机 veth 上的 TC ingress 程序收到这个包后，再选后端、改目的地址。这时要看 BPF 的连接状态和反向转换。在对应节点的 calico-node 容器里可以这样查。

```bash
calico-node -bpf nat dump
calico-node -bpf routes dump
calico-node -bpf conntrack dump
```

先按 VIP 找 ID，再按 ID 找 D，接着核对 D 的下一跳。Map 都对却没按预期转发，再去宿主机用 `bpftool net`、`bpftool link show` 和 `bpftool cgroup tree /sys/fs/cgroup effective` 看程序实际挂到了哪里。

### 外部 NodePort 回包的两种走法

外部客户端在集群外发起 connect。Node A 要等包到了物理口才能处理。用 Calico v3.31.4 的 eBPF 数据面，假设 Cluster 模式下这次选到远端的 D，Node A 可以把原始 NodePort 请求封到 VXLAN 里，记录转发状态。Node C 解封后在本地候选里选中 D，才把内层目的改成 D 的地址。

抓到的外层源 IP 是 Node A，内层源 IP 仍然是客户端。这里连同子网的远端后端也可能走隧道，跟前面普通 Pod 通信的 CrossSubnet 判断分开看。

![Calico eBPF 外部 NodePort 通过专用 VXLAN 到达 D，Tunnel 与 DSR 回程的区别](/images/net-dsr.png)

默认 Tunnel 模式，Node C 把响应源恢复成 `192.168.1.11:30080`，封回 Node A，再由 Node A 发给客户端。DSR 模式，Node C 在物理口发出前恢复这个源，直接回客户端。底层必须允许 Node C 发出源地址属于 Node A 的包。

如果应用日志里出现了 Node IP，我会先对照同一条连接在入口网卡、隧道内层和后端 eth0 上的源地址。入口收到时已经改了源，查上游负载均衡器。进 Node A 时还是客户端，发出去时内层源地址变了，就查旧的 kube-proxy 规则有没有命中、BPF 程序有没有挂到收包网卡。后端的 `ss -nt` 里还是客户端，再去看日志记的是 TCP 对端还是代理传来的请求头。

## 加上 NetworkPolicy 再试一次

现在只允许 default 命名空间里带 `app=frontend` 的 A 访问 `app=backend` 的 B、C、D。应用监听 8080，Service 端口是 80。下面这条入站策略写的是 8080。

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
```

回到最初的 iptables 路径。PREROUTING 已经把目的改成 D 的 8080，到了 FORWARD 才检查工作负载策略。eBPF 也可以先算出后端，用转换后的端口检查策略，通过后再改包。要看策略读取的地址和端口，不能只按抓到的包头判断。

再把 A 的标签换成 `app=worker`。D 没动，策略也没动，下一条连接却会被拒绝。原因在 Node C 上。

![更改 A 的标签后，iptables 和 BPF 如何从原有地址集合删除同一条成员](/images/net-policy.png)

Felix 把满足 `app=frontend` 的 Pod 地址放在一个集合里。A 改了标签，Node C 收到更新，就把 A 的 IP 从集合里移掉。iptables 规则仍然引用原来的 ipset，单看 `iptables-save` 两次输出可能一模一样。找出 D 的入站规则引用的集合，再用 `ipset list "$SET_NAME"` 查成员，才看得到变化。eBPF 模式可以查 `calico-node -bpf ipsets dump`。

<details>
<summary>展开看 Felix 如何把标签变化同步到节点</summary>

![Felix 对端点、地址块和策略的计算，以及各个 Linux Manager 的输出](/images/net-felix.png)

![Pod A 改标签后，Node C 上的 Felix 如何从索引更新到 ipset restore](/images/net-events.png)

</details>

这里假设没有其他策略放行。原生 NetworkPolicy 同一方向上取允许规则的并集。如果 A 的出站也被隔离，A 的 Egress 和 D 的 Ingress 都要允许，还得给实际使用的 DNS 地址放行 UDP 和 TCP 53。改完标签，等策略同步，再用新连接试。没必要清空整台机器的连接跟踪表。

NodePort 还会影响按客户端网段写的策略。前面的 Cluster 例子里，如果后端在 Node A，入站策略检查时还没做本机的 SNAT，应用收包时已经改了源。换成远端 C，包到 Node B 之前就改过源了，按 `203.0.113.0/24` 匹配自然会失败。NAT 和策略的先后顺序还得结合具体实现看。

## 通过 Service 域名访问后端

把 A 的标签恢复成 frontend，再看最开始那条 `curl http://backend.default.svc.cluster.local`。如果指定 ClusterIP 能通，先在 A 里面执行 `cat /etc/resolv.conf`。只用 `nsenter -n` 切换网络命名空间，读到的文件仍然是宿主机的。

```text
nameserver 169.254.25.10
search default.svc.cluster.local svc.cluster.local cluster.local
options ndots:5
```

前面 ARP 用的 `169.254.1.1` 是网关，这里的 `169.254.25.10` 是本机 NodeLocal DNSCache 的监听地址。一个只要宿主机代答 ARP，另一个要真有进程在 53 端口收包。

`backend.default.svc.cluster.local` 有 4 个点。遇到 `ndots:5`，常见的 glibc 解析器可能先拼上 search 里的后缀。一次 curl 抓到好几次 DNS 查询，可以把下面三条命令的结果对照一下。

```bash
getent ahosts backend.default.svc.cluster.local
dig +search backend.default.svc.cluster.local A
dig @169.254.25.10 backend.default.svc.cluster.local. A
```

第一条走系统解析，第二条让 dig 使用搜索域，第三条指定服务器，末尾加点表示完整域名。第三条很快、第一条却很慢，先查拼出来的名字和 A、AAAA 查询分别花了多久。

![缓存命中直接返回，集群域名和外部域名未命中时分别走向不同的上游](/images/net-dns.png)

缓存命中，Node A 直接回答。没命中，集群域名按这里的配置用 TCP 转给中心 CoreDNS。CoreDNS 根据已经同步的 Service 信息返回 `10.96.10.100`。普通 ClusterIP Service 的 A 记录只给出地址，至于这次 HTTP 连接要选哪个后端，得到这个结果以后才决定。

### 为什么缓存还需要一个上游 Service

用 iptables 双监听方案，缓存同时接收 `169.254.25.10` 和原 kube-dns 地址 `10.96.0.3` 上的查询。它把地址配到本机的 dummy 设备，在 raw 表提前给这段流量设置 NOTRACK。这样查询跳过依赖连接跟踪的 Service DNAT，经 INPUT 交给本机进程。

缓存未命中，再把同一个问题发往 `10.96.0.3`，就可能转回自己。所以另建 `kube-dns-upstream`，选中同一批 CoreDNS Pod，给缓存一个独立的转发地址。图里把它记作 U。

IPVS 已经把原 VIP 绑在 `kube-ipvs0` 上，常用做法是缓存只监听本地地址，kubelet 的 clusterDNS 也指向它，缓存再问原 VIP。Calico eBPF 若用双监听，要给原 kube-dns Service 加 `projectcalico.org/natExcludeService: "true"`，避免提前选到中心 Pod。U 还要正常转发，别一起排除。

### 本地缓存超时

在 A 里把同一个查询分别用 UDP 和 TCP 发给本地缓存。在 Node A 上对照缓存实际使用的上游 Service 和一个 Ready 的 CoreDNS Pod。下面两个变量分别填上游地址和 Pod IP。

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

本地失败、后两次成功，先查本机监听、dummy 地址和 raw 规则。上游 Service 超时、直查中心 Pod 正常，就回去看 Service 规则。只有缓存过期时才超时，尤其要查 Node A 到上游的 TCP 53。

集群内部域名能解析，外部域名失败，先看 node-cache 最终生成的 Corefile。外部查询通常走根区或更具体的企业域名配置，未必经过中心 CoreDNS。

遇到 `plugin/forward: no nameservers found`，我会先看是哪个进程打印的。这个错误出现在解析配置时，查询还没发出去。检查那个容器实际挂载的 `/etc/resolv.conf`。如果里面只有 `127.0.0.53`，普通 Pod 访问的是自己的回环地址，使用 hostNetwork 的缓存才可能访问到宿主机的 systemd-resolved。

## 把一次 curl 从头跑一遍

现在用同一个域名访问同一个 Service，两次都假设选中 D。重点看 A 发出的第一份 SYN 和它收到的第一份 SYN-ACK。

<details>
<summary>iptables 路径，A 发给 VIP，回包在 Node A 恢复成 VIP</summary>

![DNS 未命中到建立 TCP 连接，iptables 在 Node A 完成 DNAT 和反向转换](/images/net-flow-iptables.png)

</details>

<details>
<summary>Calico eBPF 开启 TCP CTLB，A 直接和 D 建立连接</summary>

![CTLB 在 TCP 建连前选择 Pod D，TC 检查策略，TCP 回包直接来自 D](/images/net-flow-ebpf.png)

</details>

<details>
<summary>展开看节点上的路由和规则由哪些组件维护</summary>

![控制面怎样生成本机状态，以及解析域名后两种 Service 路径怎样把请求送到 D](/images/net-stack.png)

</details>

![从域名、VIP 和逐个后端的测试结果选择下一处抓包位置](/images/net-debug.png)

下次再碰到“抓不到发往 ClusterIP 的包”，我会先去掉只匹配 VIP 的过滤条件。在 A 看第一个 SYN 发给谁，到后端看 SYN 有没有到，再沿着 SYN-ACK 往回查。比如 Node A 已经发出了 UDP 4789，Node C 的物理口没收到，就先查中间的路由和防火墙。Node C 能解封，包却没到 D，再去查它的 /32 路由和入站策略。
