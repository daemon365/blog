#!/usr/bin/env bash
# 在独立的 user、mount 和 network namespace 内模拟两台节点和两个 Pod。
# 依赖 Linux、Bash、util-linux、iproute2、iputils-ping、tcpdump、coreutils、procps、grep。
set -euo pipefail
export LC_ALL=C
export MODE=${1:-all}
case "$MODE" in
    all|no-gw|trace) ;;
    *) echo "Usage: bash pod-wire.sh [no-gw|trace]" >&2; exit 2 ;;
esac
for cmd in unshare mount ip bridge sysctl tcpdump ping timeout mktemp grep; do
    command -v "$cmd" >/dev/null || { echo "Missing command: $cmd" >&2; exit 1; }
done

# 只有成功进入隔离环境才执行以下操作。临时 /run 用于 ip netns 的挂载点。
unshare --user --map-root-user --net --mount --propagation private bash -seu <<'LAB'
set -o pipefail
mount -t tmpfs tmpfs /run
for ns in n1 n2 p1 p2; do
    ip netns add "$ns"
    ip -n "$ns" link set lo up
done

# ens33 这对 veth 模拟节点间的底层链路。每个 Pod 各有一对 veth。
ip link add ens33 netns n1 type veth peer name ens33 netns n2
p1=172.10.184.69
p2=172.10.190.2
for i in 1 2; do
    n=n$i
    p=p$i
    ip link add cali$i netns "$n" type veth peer name eth0 netns "$p"
    ip -n "$n" link set ens33 address "02:00:00:00:01:0$i" up
    ip -n "$n" addr add "192.168.229.10$i/24" dev ens33
    ip -n "$n" link set cali$i address ee:ee:ee:ee:ee:ee up
    ip netns exec "$n" sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.cali$i.proxy_arp=1
    # 让节点查 169.254.1.1 时有一条指向其他设备的单播路由，供 Proxy ARP 判断。
    if [[ $MODE != no-gw || $n != n1 ]]; then
        ip -n "$n" route add 169.254.1.1/32 dev ens33
    fi
    ip -n "$n" route add "${!p}/32" dev cali$i
    ip -n "$p" link set eth0 address "02:00:00:00:00:0$i" mtu 1450 up
    ip -n "$p" addr add "${!p}/32" dev eth0
    ip -n "$p" route add 169.254.1.1/32 dev eth0
    ip -n "$p" route add default via 169.254.1.1 dev eth0
done

wait_capture() {
    for ((k=0; k<150; k++)); do
        grep -q 'listening on' "$1" && return 0
        sleep 0.02
    done
    cat "$1" >&2
    exit 1
}

# 所有模式都保留去对端 Pod 的路由，no-gw 只去掉 n1 查网关用的路由。
block=([1]=172.10.190.0/26 [2]=172.10.184.64/26)
for i in 1 2; do
    j=$((3-i))
    ip -n n$i route add "${block[i]}" via "192.168.229.10$j" dev ens33
done
if [[ $MODE == no-gw ]]; then
    ip -n n1 route get "$p2" from "$p1" iif cali1
    ip -n n1 route get 169.254.1.1 from "$p1" iif cali1 || true
    ip netns exec n1 timeout 6 tcpdump -Z root -nnte -i cali1 -c 3 arp 2>/run/arp.log &
    capture=$!
    wait_capture /run/arp.log
    ip netns exec p1 ping -n -c 1 -W 2 "$p2" || true
    wait "$capture" || { cat /run/arp.log >&2; exit 1; }
    sleep 1.2
    ip -n p1 neigh show dev eth0
    exit 0
fi

pcap=$(mktemp ./pod-wire-XXXXXXXX.pcap)
echo "PCAP: $pcap"
ip netns exec n1 timeout 25 tcpdump -Z root -U -nn -i ens33 -c 6 -w - \
    'icmp or ip proto 4 or udp port 4789' >"$pcap" 2>/run/capture.log &
capture=$!
trap 'kill "$capture" 2>/dev/null || true' EXIT
wait_capture /run/capture.log

probe() {
    echo "---- $1 ----"
    ip -n n1 route get "$p2" from "$p1" iif cali1
    ip -n n2 route get "$p1" from "$p2" iif cali2
    ip netns exec p1 ping -n -c 1 -W 5 -s 56 "$p2"
}

# 对同一对 Pod 依次使用直连、IPIP 和 VXLAN，两端同时切换远端块路由。
probe direct
ip -n p1 neigh show dev eth0
ip -n n1 neigh show dev ens33

for i in 1 2; do
    j=$((3-i))
    ip -n n$i link add ipip0 type ipip local "192.168.229.10$i" remote "192.168.229.10$j"
    ip -n n$i link set ipip0 up
    ip -n n$i route replace "${block[i]}" dev ipip0
done
probe ipip

for i in 1 2; do
    j=$((3-i))
    ip -n n$i link add vxlan0 type vxlan id 4096 local "192.168.229.10$i" dev ens33 dstport 4789 nolearning
    ip -n n$i link set vxlan0 address "02:00:00:00:02:0$i" up
    ip -n n$i addr add "10.255.0.$i/32" dev vxlan0
    ip -n n$i neigh replace "10.255.0.$j" lladdr "02:00:00:00:02:0$j" nud permanent dev vxlan0
    ip netns exec n$i bridge fdb replace "02:00:00:00:02:0$j" dev vxlan0 dst "192.168.229.10$j" self permanent
    ip -n n$i route replace "${block[i]}" via "10.255.0.$j" dev vxlan0 onlink
done
ip -n n1 -d link show vxlan0
ip -n n1 neigh show dev vxlan0
ip netns exec n1 bridge fdb show dev vxlan0
# trace 模式在同一次请求经过的 6 个接口上分别保留第一个匹配的帧。
if [[ $MODE == trace ]]; then
    traces=()
    for endpoint in n1/cali1 n1/vxlan0 n1/ens33 n2/ens33 n2/vxlan0 n2/cali2; do
        file=/run/${endpoint/\//-}
        ip netns exec "${endpoint%/*}" timeout 12 tcpdump -Z root -K -nnvte -i "${endpoint#*/}" \
            -c 1 'icmp or udp port 4789' >"$file" 2>"$file.log" &
        traces+=("$!")
        wait_capture "$file.log"
    done
fi
probe vxlan

status=0
wait "$capture" || status=$?
trap - EXIT
if ((status)); then cat /run/capture.log >&2; exit "$status"; fi
tcpdump -Z root -nn -e -t -r "$pcap"

if [[ $MODE == trace ]]; then
    for pid in "${traces[@]}"; do wait "$pid"; done
    for dev in n1-cali1 n1-vxlan0 n1-ens33 n2-ens33 n2-vxlan0 n2-cali2; do
        echo "---- $dev ----"
        cat "/run/$dev"
    done
    echo "---- MTU 1450 ----"
    ip netns exec p1 ping -n -M do -s 1422 -c 1 -W 2 "$p2"
    # 第二次应在 p1 本地失败。
    ip netns exec p1 ping -n -M do -s 1423 -c 1 -W 2 "$p2" || true
fi
LAB
