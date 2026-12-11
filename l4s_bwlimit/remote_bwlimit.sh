#!/bin/bash
# =========================================================================
# Remote Bandwidth Limiter —— 接收端入方向限速
#
# 为什么不能直接照搬本机的 bwlimit.sh:
#   图片流方向是 sender(132) -> receiver(133), 到达 133 时是"入方向"。
#   在 133 的网卡上挂 root qdisc 限的是出方向 (反方向, 只影响 ACK/信令),
#   对图片流完全无效。所以这里先把 enp6s18 的入方向重定向到 ifb0, 再在
#   ifb0 上挂 HTB 根队列 —— 与本机 bwlimit.sh 的非 L4S 结构一致
#   (HTB 控速率 + 深队列尾丢), 叶子用 netem 顺便把原来的入方向延迟也带上:
#   HTB 决定放行速率, netem 给放行的包加固定延迟。
#
# 用法 (在 133 上以 root 运行):
#   ./remote_bwlimit.sh <用例csv> [延迟ms]
#   ./remote_bwlimit.sh cleanup
#
# 环境变量:
#   TC_CMD            tc 路径 (默认系统 tc)
#   REMOTE_QUEUE_LIMIT 叶子队列深度 (默认 1000 个包, 与 bwlimit.sh 对齐)
# =========================================================================

THROUGHPUT_FILE="${1:-}"
DELAY_MS="${2:-10}"

TARGET_INTERFACE="enp6s18"     # 接收端网卡 (图片流从这里进来)
IFB_INTERFACE="ifb0"           # 入方向重定向的目标设备
TC_CMD="${TC_CMD:-tc}"

ROOT_HANDLE="1"
TRAFFIC_CLASS_ID="1:10"
INITIAL_RATE="100mbit"
BURST_SIZE="5000"
QUEUE_LIMIT="${REMOTE_QUEUE_LIMIT:-1000}"

# -----------------------------------------------------
# 清理: 去掉 ifb0 上的整形队列、网卡上的 ingress 队列和 ifb 设备。
# 正常跑完 / 收到信号 / 显式 cleanup 都走这里, 避免在 133 上留下残留规则
# (残留规则会影响后续所有测试, 必须清干净)。
# -----------------------------------------------------
cleanup() {
    echo "Cleaning up traffic control rules..."
    $TC_CMD qdisc del dev "$IFB_INTERFACE" root 2>/dev/null
    $TC_CMD qdisc del dev "$TARGET_INTERFACE" ingress 2>/dev/null
    ip link set dev "$IFB_INTERFACE" down 2>/dev/null
    rmmod ifb 2>/dev/null
    echo "Script completed successfully"
}

trap 'cleanup; exit 0' SIGINT SIGTERM SIGHUP

if [ "$1" == "cleanup" ]; then
    cleanup
    exit 0
fi

if [ ! -f "$THROUGHPUT_FILE" ]; then
    echo "Error: Throughput data file '$THROUGHPUT_FILE' not found"
    exit 1
fi

# -----------------------------------------------------
# 建立入方向重定向 + ifb0 上的 HTB
# -----------------------------------------------------
echo "Cleaning existing traffic control rules..."
$TC_CMD qdisc del dev "$IFB_INTERFACE" root 2>/dev/null
$TC_CMD qdisc del dev "$TARGET_INTERFACE" ingress 2>/dev/null

echo "[REMOTE LIMIT] Loading ifb module..."
modprobe ifb numifbs=1 2>/dev/null || { echo "[REMOTE LIMIT] ERROR: failed to load ifb"; exit 1; }
ip link set dev "$IFB_INTERFACE" up 2>/dev/null || { echo "[REMOTE LIMIT] ERROR: failed to bring up $IFB_INTERFACE"; cleanup; exit 1; }

echo "[REMOTE LIMIT] Redirecting ingress of $TARGET_INTERFACE to $IFB_INTERFACE..."
# protocol all: 同子网环境下 ICE 可能走 IPv6, 只匹配 ipv4 会让媒体流绕过整形
$TC_CMD qdisc add dev "$TARGET_INTERFACE" ingress 2>/dev/null
$TC_CMD filter add dev "$TARGET_INTERFACE" parent ffff: protocol all u32 match u32 0 0 \
    action mirred egress redirect dev "$IFB_INTERFACE" 2>/dev/null || {
    echo "[REMOTE LIMIT] ERROR: failed to add ingress redirect filter"
    cleanup
    exit 1
}

# HTB 根 + 单个整形类 (default 10 让所有未分类流量都进整形类, 与 bwlimit.sh 一致)
echo "[REMOTE LIMIT] Initializing HTB on $IFB_INTERFACE (rate=$INITIAL_RATE)..."
$TC_CMD qdisc add dev "$IFB_INTERFACE" root handle "$ROOT_HANDLE": htb default 10 || {
    echo "[REMOTE LIMIT] ERROR: failed to add HTB root"
    cleanup
    exit 1
}
$TC_CMD class add dev "$IFB_INTERFACE" parent "$ROOT_HANDLE": classid "$TRAFFIC_CLASS_ID" \
    htb rate "$INITIAL_RATE" burst "$BURST_SIZE" cburst "$BURST_SIZE" || {
    echo "[REMOTE LIMIT] ERROR: failed to add HTB class"
    cleanup
    exit 1
}

# 叶子: netem 固定延迟 + 深队列 (尾丢)。HTB 控速率, netem 加延迟,
# 队列满时丢包 —— 与非 L4S 的 "HTB + 深 pfifo 尾丢" 行为一致, 只是多了延迟。
echo "[REMOTE LIMIT] Adding netem leaf (delay=${DELAY_MS}ms, limit=$QUEUE_LIMIT)..."
$TC_CMD qdisc add dev "$IFB_INTERFACE" parent "$TRAFFIC_CLASS_ID" handle 20: \
    netem delay "${DELAY_MS}ms" limit "$QUEUE_LIMIT" || {
    echo "[REMOTE LIMIT] ERROR: failed to add netem leaf"
    cleanup
    exit 1
}

echo "[REMOTE LIMIT] Configuration:"
echo "  - Target interface: $TARGET_INTERFACE (ingress) -> $IFB_INTERFACE"
echo "  - Delay: ${DELAY_MS}ms, queue limit: $QUEUE_LIMIT packets"
$TC_CMD qdisc show dev "$IFB_INTERFACE"

echo "Starting dynamic rate adjustment... (Press Ctrl+C to stop)"

# -----------------------------------------------------
# 按用例逐段调速 (格式与 bwlimit.sh 保持一致, 便于现成的分析脚本解析)
# -----------------------------------------------------
while IFS=, read -r tput tdiff
do
    tput=$(echo "$tput" | tr -d ' \t\r')
    tdiff=$(echo "$tdiff" | tr -d ' \t\r')

    if [ -z "$tput" ] || [ -z "$tdiff" ]; then
        continue
    fi

    timestamp=$(date +"%Y-%m-%d %H:%M:%S%.3N")
    echo "[${timestamp}] Rate: ${tput}mbit, Duration: ${tdiff}us"

    $TC_CMD class change dev "$IFB_INTERFACE" parent "$ROOT_HANDLE": \
        classid "$TRAFFIC_CLASS_ID" htb rate "${tput}mbit" burst "$BURST_SIZE" cburst "$BURST_SIZE"

    if command -v usleep >/dev/null 2>&1; then
        usleep "$tdiff"
    elif command -v busybox >/dev/null 2>&1; then
        busybox usleep "$tdiff"
    else
        sleep_duration=$(awk -v tdiff="$tdiff" 'BEGIN { print tdiff / 1000000 }')
        sleep "$sleep_duration"
    fi
done < "$THROUGHPUT_FILE"

# 跑完也要清, 不留残留规则
cleanup