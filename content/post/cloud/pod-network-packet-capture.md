---
title: "抓包看 Pod 跨节点通信，直连、IPIP 和 VXLAN 差在哪"
date: 2027-01-02T15:12:00+08:00
description: "给同一对 Pod 发三次 ping，在节点网卡上抓到了 98、118 和 148 字节的帧。用四个 Linux 网络命名空间复现三条路径，顺着路由、邻居表和 FDB 找到对端，最后看 Calico CrossSubnet 和 eBPF 改了哪一步。附实验脚本和 pcap。"
versions: ["Linux 6.6.114.1 (WSL2)", "tcpdump 4.99.6", "Calico v3.31.4", "Flannel v0.26.7"]
sources:
  - "https://github.com/torvalds/linux/blob/v6.6/net/ipv4/arp.c#L836-L879"
  - "https://github.com/flannel-io/flannel/blob/v0.26.7/pkg/backend/hostgw/hostgw.go#L68-L77"
  - "https://github.com/flannel-io/flannel/blob/v0.26.7/pkg/backend/udp/proxy_amd64.c#L316-L363"
  - "https://github.com/projectcalico/calico/blob/v3.31.4/felix/vxlanfdb/vxlan_fdb.go#L181-L201"
  - "https://github.com/projectcalico/calico/blob/v3.31.4/felix/calc/l3_route_resolver.go#L869-L902"
  - "https://github.com/projectcalico/calico/blob/v3.31.4/felix/dataplane/linux/bpf_ep_mgr.go#L3168-L3175"
  - "https://github.com/projectcalico/calico/blob/v3.31.4/felix/bpf-gpl/fib_co_re.h#L146-L211"
tags: [kubernetes, cni, network, calico, flannel, vxlan, ebpf]
categories: [cloud]
image: "/images/wire-frames.png"
series: ["Kubernetes 网络"]
seriesOrder: 6
showToc: true
---

在 Pod 里执行 `ping 172.10.190.2`，能收到回复。到宿主机上执行下面这条命令，有可能一个包也抓不到。

```bash
tcpdump -ni ens33 'icmp and host 172.10.190.2'
```

我们在 [CNI 那篇文章](/post/cloud/kubernetes_cni_container_network_interface/)里讲过跨节点通信的几种方式。这次把两个 Pod 的 IP 固定下来，只换两台宿主机之间的转发方式。每次都发一个 `ping -s 56`，在同一张网卡上抓包。

三次都通了。上面的过滤条件只能抓到第一次，三次请求的帧长分别是 **98、118、148 字节**。

![同一个 84 字节的 IPv4 包，直连、IPIP 和 VXLAN 在节点链路上分别占 98、118 和 148 字节](/images/wire-frames.png)

图里的 Eth 是 14 字节的以太网头。先记住右边这 84 字节，后面我们在不同的地方抓包，都能找到它。

## 先把包抓下来

可以直接下载这次实验的 [pod-wire.pcap](/labs/pod-wire/pod-wire.pcap)，用 Wireshark 打开。文件里一共 6 帧，每两帧是一次请求和回复。也可以用 tcpdump 分开看。

```bash
tcpdump -nn -e -t -r pod-wire.pcap 'icmp'
tcpdump -nn -e -t -r pod-wire.pcap 'ip proto 4'
tcpdump -nn -e -t -r pod-wire.pcap 'udp port 4789'
```

`-e` 把以太网头也打印出来，`-t` 去掉时间戳。最后一条命令会把内层的以太网头另起一行打印。内层和外层合起来才是一个包，找回包时可以对一下 ICMP 的 `id` 和 `seq`。

想自己跑一遍，下载 [pod-wire.sh](/labs/pod-wire/pod-wire.sh)，在一个可写的目录里执行。

```bash
bash pod-wire.sh
```

脚本用 `unshare` 隔离用户、挂载点和网络，再创建四个 network namespace。`p1`、`p2` 模拟 Pod，`n1`、`n2` 模拟节点，两个叫 `ens33` 的接口是一对 veth。脚本退出后环境随之释放，当前目录里会留下一个 `pod-wire-*.pcap`。

这次实验用的是 WSL2 的 Linux 6.6 内核。运行脚本需要允许创建非特权 user namespace，内核支持 veth、IPIP 和 VXLAN，命令依赖写在脚本开头。只看抓包文件就不需要这些条件。

实验里没启动 Kubernetes，路由和隧道都用 `ip` 和 `bridge` 配。为了跟原来的 CNI 文章对上，两个 Pod 沿用了当时的地址。`172.10.0.0/16` 属于公网地址范围，这里只在隔离的命名空间里用。

## 先看 Pod 发给了谁

用过 Docker 的话，应该见过 `docker0`。在 Linux 上用默认 bridge 网络启动两个容器，执行 `bridge link show master docker0`，可以找到接在这个网桥上的 veth。另一端就是各自容器里的 `eth0`。

![Docker 同网段的容器通过 bridge 交换以太网帧，Calico 的两个 Pod 各自通过网关把包送到宿主机](/images/wire-bridge.png)

左边两个容器在同一个 `/16` 里，A 发 ARP 问 B 的 MAC。右边换成 [Calico 给 Pod 配的网络](/post/cloud/calico-bin/)，两个 Pod 的 IP 就算只差 1，A 查到的也是默认路由。实验里的 `p1` 用的也是右边的方式。

```text
# p1
inet 172.10.184.69/32 scope global eth0
169.254.1.1 dev eth0 scope link
default via 169.254.1.1 dev eth0
```

`p1` 要访问 `172.10.190.2`，先问谁是 `169.254.1.1`。正常情况下，宿主机这一端的 `cali1` 开了 Proxy ARP，会把自己的 MAC `ee:ee:ee:ee:ee:ee` 回给它。

### 开了 Proxy ARP，第一次 ping 还是没通

搭这个环境的时候，第一次配完两个 Pod 网段的路由就开始 ping 了。`n1` 上查对端 Pod 的路由没问题，抓 `cali1` 却只看到下面这条 ARP 请求，连续发了三次。

```text
Request who-has 169.254.1.1 tell 172.10.184.69, length 28
```

执行 `bash pod-wire.sh no-gw` 可以复现。脚本里有两次路由查询，只有目的地址不同。

```bash
ip -n n1 route get 172.10.190.2 from 172.10.184.69 iif cali1
ip -n n1 route get 169.254.1.1 from 172.10.184.69 iif cali1
```

```text
172.10.190.2 from 172.10.184.69 via 192.168.229.102 dev ens33
RTNETLINK answers: Network is unreachable
```

翻一下 Linux 的 [arp_process](https://github.com/torvalds/linux/blob/v6.6/net/ipv4/arp.c#L836-L879)，收到 ARP 请求后，内核会拿请求里要找的 IP 查路由。这时它手里只有 `169.254.1.1`，连要访问哪个 Pod 都还不知道。

![n1 查不到网关路由时 p1 的邻居状态变成 FAILED，查到经 ens33 的单播路由后 cali1 才代答](/images/wire-arp.png)

这里用的是普通 Proxy ARP。入接口要开启转发，查到的单播路由还得从另一个接口出去。平时节点上有默认路由，往往就能匹配。新建的 `n1` 里没有默认路由，实验里就补了一条 `169.254.1.1/32 dev ens33`。

再跑一次，`p1` 的邻居表里就有网关的 MAC 了。这条路由用在代答 ARP 的判断上。真正发出来的 ICMP 包，目的 IP 仍然是 `172.10.190.2`。

## 第一次，直接把包发给下一台机器

![p1 到 p2 经过 n1 和 n2，三段链路的 MAC 各不相同，IP 地址保持不变，TTL 从 64 递减到 62](/images/wire-path.png)

拿一组 Calico 的接口和路由举例。下面是两台机器上的输出节选，实验脚本把这两个很长的接口名简写成了 `cali1` 和 `cali2`。

```text
# 第一个 Pod 和它所在的节点
2: eth0@if10
10: calia78b8700057@if2
172.10.190.0/26 via 192.168.229.102 dev ens33 proto bird

# 第二个 Pod 所在的节点和 Pod
172.10.190.2 dev calie28ee63d6b0 scope link
7: calie28ee63d6b0@if2
2: eth0@if7
```

`eth0@if10` 里的 10 就是这对 veth 另一端的接口索引。回到第一台宿主机，`ip -o link` 找编号 10 的接口，在它上面抓包就能看到 Pod 发出的请求。

包到了 `n1`，目的 IP 落在 `172.10.190.0/26` 里。`via 192.168.229.102` 的意思是去找这台机器的 MAC。把实验里第一帧的以太网头和 IP 头分两行看。

```text
02:00:00:00:01:01 > 02:00:00:00:01:02, ethertype IPv4 (0x0800), length 98
172.10.184.69 > 172.10.190.2: ICMP echo request, id 25334, seq 1, length 64
```

两台节点的 IP 都没出现在这里，倒是两个节点的 MAC 都在。`n2` 收到后按目的 IP 再查一次路由，命中本机 Pod 的 `/32`，从 `cali2` 发出去。第二帧是回包，`n2` 靠 `172.10.184.64/26 via 192.168.229.101` 把包送回 `n1`。

这也解释了 Flannel 的 `host-gw` 为什么要求节点间二层可达。它拿远端节点的地址当下一跳，本机得能直接解析出这个邻居。中间隔了一台路由器，也可以让路由器学习 Pod 网段，再把包交给路由器。那就要连同中间设备的去程和回程路由一起配了。

### 路由里的 proto bird

实验里手工写的路由没有这个标记。上面 Calico 的例子里，远端节点通过 BGP 通告网段，本机的 BIRD 学到后把选中的路由写进内核。`proto bird` 记的是路由来源。真发包时，直接查内核路由表就够了。

![BIRD 通过 BGP 学习路由，或由 Felix 从集群状态计算 VXLAN 路由，包到达后内核按已安装的路由转发](/images/wire-routes.png)

CNI 约定了运行时怎么调用插件给 Pod 配网。`ADD` 执行完，插件进程就退出了。Felix 一直运行在节点上，跟踪本机的工作负载和远端路由变化。用 Calico 的 VXLAN 模式，即使关掉 BGP，Felix 也能根据地址块归属、节点地址和隧道信息算出远端路由。

一个节点可以有多个地址块。如果另一个节点借了块里的某个地址，还需要一条更具体的 `/32` 把它指过去。所以查某个 Pod 在哪台机器上，直接用它的完整 IP 做 `ip route get`，比对着网段猜要准。

## 第二次，给 IP 包再套一个 IP 头

假设两台节点之间隔了几台路由器，路由器只认识节点网段，我们又没办法在上面加 Pod 路由。既然 `192.168.229.101` 能访问 `192.168.229.102`，就可以把发给 Pod 的包放在发给节点的包里。

为了方便比较，实验里底层链路保持不变。我们在 `n1` 和 `n2` 上各建了一个 IPIP 设备，把到对端 Pod 网段的路由切到这个设备上。下面是把脚本里的变量展开后，`n1` 上执行的命令。

```bash
ip -n n1 link add ipip0 type ipip local 192.168.229.101 remote 192.168.229.102
ip -n n1 link set ipip0 up
ip -n n1 route replace 172.10.190.0/26 dev ipip0
```

再看 pcap 里的第 3 帧，省略以太网头，按层换行。

```text
192.168.229.101 > 192.168.229.102:
    172.10.184.69 > 172.10.190.2: ICMP echo request, id 25346, seq 1, length 64
```

从 `ens33` 看，目的地址变成了 `192.168.229.102`，外层 IPv4 头的 Protocol 字段是 4，意思是里面还有一个 IPv4 包。所以抓 IPIP 要用 `ip proto 4`。这里没有端口。

到了 `n2`，内核去掉外层 IP 头，拿 `172.10.190.2` 再查路由，后面跟第一次一样。两次抓到的帧长正好差一个 IPv4 头，`118 - 98 = 20`。Calico 里常见的 IPIP 设备叫 `tunl0`，这里为了把两端地址写清楚，单独建了点对点隧道。

## 第三次，换成 VXLAN

### 两种用 UDP 发包的方式

还有一个很容易想到的做法。在两台机器上各起一个进程，把收到的 IP 包当成一段数据，通过 UDP 发给对方。对方收到后，再把这段数据交给内核。

Flannel 的 UDP backend 就是这么做的。`flanneld` 从 TUN 设备读出一个 IP 包，根据目的地址查到对端节点，往 UDP socket 写。接收端把 UDP 里的 IP 包写回 TUN。看它的 [tun_to_udp 和 udp_to_tun](https://github.com/flannel-io/flannel/blob/v0.26.7/pkg/backend/udp/proxy_amd64.c#L316-L363)，两个方向加起来也就几十行。

![Flannel 的 UDP 后端从 TUN 读包再写 UDP socket，Linux VXLAN 设备直接在内核中封装以太网帧](/images/wire-udp.png)

我们这次用的 [Linux VXLAN 设备](https://docs.kernel.org/networking/vxlan.html)也发 UDP。区别在于包交给 `vxlan0` 后，封装和解封装由内核处理，省掉了进程逐包读写的过程。再看一下 UDP 里面装了什么。

```text
# 第 5 帧，省略外层 MAC，按层换行
192.168.229.101.41907 > 192.168.229.102.4789: VXLAN, flags [I] (0x08), vni 4096
    02:00:00:00:02:01 > 02:00:00:00:02:02, ethertype IPv4 (0x0800), length 98
    172.10.184.69 > 172.10.190.2: ICMP echo request, id 25406, seq 1, length 64
```

UDP 头后面跟着 VXLAN 头，里面有个 24 位的 VNI，用来区分不同的虚拟网络。再往里居然还有一对 MAC。跟第 1 帧比一下，两个 Pod 的 IP 一样，两对 MAC 却完全不同。

### 顺着这对 MAC 查下去

脚本给两端的 `vxlan0` 分别配了 `10.255.0.1` 和 `10.255.0.2`。这两个隧道端点叫 VTEP。把 `n1` 上跟这次请求有关的几行放在一起。

```text
# ip -n n1 route get 172.10.190.2 from 172.10.184.69 iif cali1
172.10.190.2 from 172.10.184.69 via 10.255.0.2 dev vxlan0

# ip -n n1 neigh show dev vxlan0
10.255.0.2 lladdr 02:00:00:00:02:02 PERMANENT

# ip netns exec n1 bridge fdb show dev vxlan0
02:00:00:00:02:02 dst 192.168.229.102 self permanent
```

第一条路由给了一个下一跳 `10.255.0.2`。跟直连时一样，要发以太网帧，得先从邻居表里把下一跳的 MAC 找出来。这个 MAC 就是抓包时看到的内层目的 MAC。

现在有了帧，`vxlan0` 还得知道 UDP 该往哪台机器发。拿刚查到的 MAC 去查 FDB（转发表），最后一行的 `dst` 就是外层目的 IP。

![目的 Pod IP 查路由得到隧道下一跳，邻居表得到内层目的 MAC，FDB 得到外层节点 IP](/images/wire-vtep.png)

绕了一圈，路由里的 `10.255.0.2` 在两层 IP 头里都找不到。它只在中间用了一次，帮我们找到了 `02:00:00:00:02:02`。

到 Calico 标准 VXLAN 数据面上，可以这样查。

```bash
ip -d link show vxlan.calico
ip neigh show dev vxlan.calico
bridge fdb show dev vxlan.calico
```

第一条先看 VNI 和 `dstport`，实验指定的是 4096 和 4789。后两条对应 Felix 在 `SetVTEPs` 里维护的两份记录。邻居表有记录，FDB 却缺了对应的 `dst`，在上面这种静态单播配置下，内核就找不到该把帧封装给谁。

### 在六个接口上抓同一个包

执行 `bash pod-wire.sh trace`，除了生成 pcap，还会在第三次 ping 的时候，把两台机器各三个接口上抓到的请求打印出来。下面这张图对应附件里的第 5 帧。自己再跑一次，ICMP 的 `id` 和 UDP 源端口可能会变。

![同一个 ICMP 请求从 cali1 到 vxlan0，再经过两端 ens33，到达对侧 vxlan0 和 cali2，各接口的帧长和 TTL](/images/wire-trace.png)

在 `n1` 的 `vxlan0` 上抓，已经能看到两端 VTEP 的 MAC，帧长还是 98。到 `ens33` 上才多出 50 字节。`n2` 这边正好倒过来。特别注意 `ens33` 上有两个 TTL，外层的 64 是封装时新写的，内层的 63 跟 `vxlan0` 上的一样。

如果用 `tcpdump -vv` 读这份 pcap，还会看到 `bad udp cksum`。这里抓的是 veth 上尚未完成校验和计算的包，接收端解了封装，`p2` 也回了包。`-K` 可以让 tcpdump 跳过校验，文件本身不会变。

### 大包为什么差一个字节就发不出去

`ping -s 56` 的 56 是 ICMP 数据长度。加上 8 字节 ICMP 头和 20 字节 IPv4 头，正好是开头那 84 字节。抓包显示的 98 还算了 14 字节以太网头，不含 FCS。

算 MTU 时从 IP 层开始。底层 IPv4 MTU 是 1500，VXLAN 要占外层 IP 头 20、UDP 头 8、VXLAN 头 8，加上**内层**以太网头 14，留给 Pod 的就是 1450。一样的条件换成 IPIP，能留 1480。

脚本把 `p1` 的 `eth0` 固定成了 1450。`trace` 最后还会在 `p1` 里跑两次 ping，`-M do` 要求不分片。

```bash
ping -n -M do -s 1422 -c 1 -W 2 172.10.190.2
ping -n -M do -s 1423 -c 1 -W 2 172.10.190.2
```

第一条刚好 `1422 + 8 + 20 = 1450`，能收到回复。第二条报 `sendmsg: Message too long`，在 `p1` 就失败了。要是本地能发出去，跨节点才超时，还得接着查中间链路的 MTU 和 ICMP 报错能不能回来。

## 换到 Calico 的 CrossSubnet

实验里两台节点在同一子网，为了看清封装，我们手动指定了走隧道。在 Calico 里给地址池配上 `vxlanMode: CrossSubnet`，按这两台节点的地址再跑一次，应该抓到的是第 1 帧那样的包。

假设再加一个节点 `n3`，IP 是 `192.168.230.103/24`。两个远端 Pod 用同一个 VXLAN 地址池，从 `n1` 访问它们，走的路径就不同了。

![n1 用本机的节点子网判断，去 n2 直接从 ens33 发，去 n3 经 vxlan.calico 封装](/images/wire-subnet.png)

Felix 的 `nodeInOurSubnet` 在 IPv4 分支做的判断很短。

```go
// felix/calc/l3_route_resolver.go，节选 IPv4 分支
return localNodeInfo.V4CIDR != ip.V4CIDR{} && localNodeInfo.V4CIDR.ContainsV4(nodeInfo.V4Addr)
```

用 `n1` 的 `192.168.229.0/24` 去看对端**节点 IP** 在不在里面。`n2` 在，直接把 `192.168.229.102` 当下一跳。`n3` 不在，走 `vxlan.calico`。假如把 `n1` 的掩码错配成 `/16`，它还会把 `n3` 当成邻居。遇到这种情况，先在 `ens33` 上看有没有人一直在问 `192.168.230.103` 的 MAC。

`ipipMode: CrossSubnet` 的判断思路也一样，跨子网时换成 IPIP。把模式改成 `Always`，同子网的跨节点流量也封装。两种封装都关掉，就得保证底层网络能转发 Pod 的包。

选 IPIP 还是 VXLAN，可以先看底层能不能放行 IP 协议号 4。只方便按 UDP 端口放行时，VXLAN 好配一些。还有个差别藏在第 5 帧的 `41907` 里。[VXLAN 的 UDP 源端口](https://www.rfc-editor.org/rfc/rfc7348.html#section-5)可以按内层流量计算。中间设备如果把端口也算进 ECMP 哈希，同一对节点间的不同连接就有机会分到不同的链路上。

## 开了 eBPF，在哪个方向看 Pod 的出流量

先把视角放在 `p1` 里，包从 `eth0` 出去，这是 Pod 的 Egress。站到宿主机上看，同一个包正从 `cali1` 进来，所以要看宿主机这端的 **TC ingress**。反过来，Pod 的 Ingress 对应宿主机这端的 TC egress。

![Calico eBPF 从宿主机 veth 的 TC ingress 处理 Pod 出流量，通过策略后可查 FIB、设置 VXLAN 元数据或交回协议栈](/images/wire-hooks.png)

图里画的是 Calico v3.31.4 启用 BTF、走 CO-RE 程序时的部分转发路径。前面的脚本只用了 Linux 网络设备，这一段对照的是 Calico 源码。

从 `calico_tc_main` 看进去，沿着连接跟踪和策略处理找到 `forward_or_drop`。普通路由下，如果需要查转发表，程序可以调用 `bpf_fib_lookup` 找到出口和下一跳，再由 `bpf_redirect_neigh` 借助内核的邻居子系统发出去。TTL 快耗尽时，还可以交回 IP 协议栈处理。

看同节点的分支，会遇到 `try_redirect_to_peer`。再回头看 [Felix 设置挂载点的代码](https://github.com/projectcalico/calico/blob/v3.31.4/felix/dataplane/linux/bpf_ep_mgr.go#L3102-L3128)，这个版本只给非工作负载接口设置 `RedirectPeer`。从源 Pod 的 `cali*` 进来，开关就是关的。即使挂载点开了这个选项，还得检查连接跟踪结果是不是 `CALI_CT_ESTABLISHED_BYPASS`、转发接口索引是否有效等。

变化最大的是前面查 FDB 的那一步。去 `n3` 时，程序查到目标路由要走 VXLAN，且没有 `SameSubnet` 标记，就可以通过 `bpf_skb_set_tunnel_key` 把 VNI 和远端节点 IP 写进包的隧道元数据，再通过 `bpf_redirect` 交给 VXLAN 设备封装。

如果 `ip -d link show vxlan.calico` 显示 `external`，目的节点信息可以由程序直接给出。此时 FDB 里少一条记录，和前面手动配静态隧道的情况就不一样了。可以在对应节点的 `calico-node` 容器里用 `calico-node -bpf routes dump` 看目标前缀，在宿主机上用 `bpftool net` 对照挂载的接口和方向。

在 `tc.c` 里搜 VXLAN 还会搜到 [nat_encap 里的 vxlan_encap](https://github.com/projectcalico/calico/blob/v3.31.4/felix/bpf-gpl/tc.c#L1166-L1221)。那是另一条 NAT 隧道路径。[通过 NodePort 访问远端后端](/post/cloud/kubernetes-network-dataplane/)时要单独看。这里直接 ping Pod IP，沿着普通 Pod 路由看就可以了。

## 回到开头的 tcpdump

排查跨节点通信，我会先在源节点上查到目标 Pod 的路由。走 `ens33` 直连，就在 `ens33` 上抓 Pod IP。走 `vxlan.calico`，可以开两个终端，把封装前后放在一起看。

```bash
# 用实际的 Pod IP、对端节点 IP、底层网卡和 VXLAN 端口替换
tcpdump -nnei vxlan.calico 'icmp and host 172.10.190.2'
tcpdump -nnei ens33 'udp port 4789 and host 192.168.229.102'
```

如果源节点的 `ens33` 已经发了 UDP 包，下一处就去对端的 `ens33` 抓。对端收到了，再到它的 `vxlan.calico` 上找相同 `id` 和 `seq` 的 ICMP 请求。一路找到目标 Pod，回包也照着反过来查一遍。

开头那条命令只看 `ens33` 最外面的 IP 头。第 3 帧的协议号是 4，第 5 帧是 UDP。把 `icmp` 这个过滤条件换个位置，刚才找不到的 ping 就出现了。
