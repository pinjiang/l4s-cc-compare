#!/bin/bash

# =========================================================================
# Network Traffic Controller Script
# Dynamically adjusts network interface bandwidth based on input throughput data
#
# L4S Mode (--l4s):
#   Uses HTB for rate limiting with large buffer
#   DualPi2 as leaf qdisc for ECN CE marking
#   Large buffer prevents HTB from dropping before DualPi2 can mark CE
#
# Non-L4S Mode (--no-l4s):
#   Uses HTB for rate limiting (packets dropped on congestion)
# =========================================================================

# Validate input file argument
if [ $# -ne 2 ]; then
    echo "Error: Please provide a throughput data file as an argument"
    echo "Usage: $0 <throughput_data_file> <enable_l4s>"
    exit 1
fi

THROUGHPUT_FILE="$1"

# Check if input file exists
if [ ! -f "$THROUGHPUT_FILE" ]; then
    echo "Error: Throughput data file '$THROUGHPUT_FILE' not found"
    exit 1
fi

# -----------------------------------------------------------------------
# Configuration Variables - Update these according to your environment
# -----------------------------------------------------------------------
TC_CMD="/home/developer/benchmark/l4s_bwlimit/tc"

TARGET_INTERFACE="enp6s18"
ROOT_HANDLE="1"                # Root qdisc handle identifier
TRAFFIC_CLASS_ID="1:1"
INITIAL_RATE="100mbit"          # Initial bandwidth rate
BURST_SIZE="15000"             # Maximum burst size in bytes
ADJUSTMENT_INTERVAL="100000"      # u seconds
THROUGHPUT_PRECISION=2         # Decimal places for throughput formatting
TRAFFIC_CLASS_ID_1="1:10"

ENABLE_L4S="$2"

# L4S mode specific: burst for HTB.
# IMPORTANT: a large HTB burst bucket masks the L4S advantage. When the bandwidth
# drops (10->5mbit), tokens accumulated during the high-rate period let the sender
# keep bursting at the old rate for ~512KB/Δrate ≈ 0.8s + queue drain, so DualPi2
# does NOT mark CE until ~3s after the tc change. That makes L4S look as slow to
# react as Non-L4S. Setting burst tiny (~2KB, just above MTU) means HTB enforces
# the new rate almost immediately, so DualPi2 marks CE within one RTT + one RTCP
# feedback interval — the true L4S reaction speed.
# r2q parameter controls quantum = rate/r2q, avoiding quantum warning.
# For 100mbit with r2q=1: quantum = 12.5MB (larger than any burst)
L4S_BURST_SIZE="2000"          # ~2KB burst for L4S mode (near-zero token bucket, enforce rate promptly)
L4S_CBURST_SIZE="2000"         # ~2KB ceil burst; MUST be >= BURST_SIZE or HTB 'class change' rejects (RTNETLINK No such file or directory)
L4S_R2Q="1"                    # r2q=1 to make quantum large, avoid warnings

# -----------------------------------------------------------------------
# Deep-queue configuration for bufferbloat demonstration
# -----------------------------------------------------------------------
# To clearly show L4S advantage (lower RTT under heavy congestion), both
# modes must use a DEEP queue so that excess sending can actually build up
# queueing delay. Without a deep child queue, HTB tail-drops immediately and
# no bufferbloat (hence no RTT difference) appears.
#
# DEEP_QUEUE_LIMIT = number of packets the child queue may hold.
#   30000 packets * 1500B ≈ 45MB ≈ ~36s of backlog at 10Mbit.
#   This is deep enough that an over-sending flow accumulates seconds of
#   queueing delay under Non-L4S (tail-drop FIFO), while L4S (DualPi2)
#   marks CE as soon as the queue starts growing, keeping delay low.
DEEP_QUEUE_LIMIT="30000"       # packets held by the L4S (DualPi2) child queue
# Non-L4S (tail-drop FIFO) buffer depth. Kept at a realistic size (1000 packets
# ≈ 1.1s of backlog at 5Mbit) so that GCC's delay-based controller actually sees
# a sharp delay gradient and backs off. A 30000-deep buffer absorbs overshoot
# without dropping, so GCC never gets a loss/overuse signal and the RTT explodes
# to seconds — that exaggerates the L4S-vs-Non-L4S gap and is not representative
# of a real network. 1000 packets still shows GCC running above the link rate
# and higher latency than L4S, but at believable magnitudes.
# NONL4S_QUEUE_LIMIT: packets held by the Non-L4S pfifo child queue.
# A DEEP limit (e.g. 1000) lets overshoot build tens of seconds of backlog,
# hiding the delay gradient from GCC (it sees flat delay, not growth) -> GCC
# locks at the cap. A SHALLOW limit makes overshoot register as a sharp delay
# gradient (+ some tail-drop) so GCC's delay controller backs off. Override per
# run with env (e.g. NONL4S_QUEUE_LIMIT=150) to sweep without editing here.
NONL4S_QUEUE_LIMIT="${NONL4S_QUEUE_LIMIT:-1000}"
# DualPi2 target (ms): marks CE once sojourn time exceeds this.
# MUST be >= the path's natural RTT, otherwise the queue sojourn (serialization
# + baseline delay ~13-25ms on this 37.18.4.x link) always exceeds the target,
# so DualPi2 marks CE on ~every packet. Prague then cuts rate ~alpha/2 every RTT
# and collapses to a small fraction of the link rate (and thrashes cs_in_cwr
# ~10000+ times). Raising the target above the RTT lets capacity sending sit
# below target (marking -> ~0, full link utilization) while genuine congestion
# (link drop to 5Mbit) still drives sojourn past target -> prompt CE marks.
DUALPI2_TARGET_MS="25"
# L4S keeps the deep DualPi2 limit; its low-RTT benefit comes from target
# marking, not from a small packet limit. A too small limit (e.g. 200) caused
# tail-drops during rate changes -> 1.7s RTT spikes, so we keep the deep limit
# here. The Non-L4S mode uses its own (smaller) NONL4S_QUEUE_LIMIT instead.
# L4S DualPi2 packet limit. By default keep the deep limit, but allow an env
# override (L4S_QUEUE_LIMIT) so the L4S leaf can be made as shallow as the
# Non-L4S pfifo (e.g. 50) for an apples-to-apples shallow-queue comparison:
# CE marking vs tail-drop under identical buffering.
L4S_DUALPI2_LIMIT="${L4S_QUEUE_LIMIT:-$DEEP_QUEUE_LIMIT}"

# -----------------------------------------------------
# Register cleanup function
# -----------------------------------------------------
cleanup() {
    echo "Cleaning up traffic control rules..."
    $TC_CMD qdisc del dev "$TARGET_INTERFACE" root 2>/dev/null
    echo "Script completed successfully"
    exit 0
}

trap cleanup SIGINT

# Clean up existing qdisc rules on tgt_ens to start fresh
echo "Cleaning existing traffic control rules on $TARGET_INTERFACE..."
$TC_CMD qdisc del dev "$TARGET_INTERFACE" root 2>/dev/null

# -----------------------------------------------------
# L4S Mode: HTB for rate limiting + DualPi2 for CE marking
# Key: HTB controls rate, DualPi2 handles queue and CE marking
# -----------------------------------------------------
if [ "$ENABLE_L4S" -eq 1 ]; then
    echo "[L4S MODE] Enabled - using HTB (rate limit) + DualPi2 (CE marking)"

    # HTB root + class for rate limiting. The class burst/cburst are kept TINY
    # (2000B, ~1 MTU) so HTB does NOT hoard tokens: when the rate drops (10->5),
    # the small token bucket can't sustain the old rate for long, so the excess
    # overflows into the DualPi2 leaf within ~1s -> DualPi2 marks CE. A large
    # burst would let HTB smooth the rate change over seconds, delaying CE and
    # making L4S look as slow as Non-L4S.
    # cbwurst MUST be >= burst or HTB 'class change' rejects (RTNETLINK error).
    # IMPORTANT: 'default 10' routes unclassified traffic into class 1:10, which
    # is the class we create below with DualPi2 attached. If this were 'default 1'
    # (class 1:1), traffic would bypass the shaping class entirely -> no rate limit
    # and no CE marking (DualPi2 only sees the 1:10 leaf). No filter is needed.
    echo "[L4S MODE] Initializing HTB root qdisc (rate=$INITIAL_RATE)..."
    # default 10 routes unclassified traffic into class 1:10 (the shaped class
    # created below with DualPi2 attached). Do NOT change this to 'default 1'
    # — class 1:1 does not exist, so traffic would fall through HTB's direct
    # (unshaped) queue and bypass rate limiting entirely.
    $TC_CMD qdisc add dev "$TARGET_INTERFACE" root handle "$ROOT_HANDLE": htb default 10
    $TC_CMD class add dev "$TARGET_INTERFACE" parent "$ROOT_HANDLE": classid "$TRAFFIC_CLASS_ID_1" \
        htb rate "$INITIAL_RATE" burst $L4S_BURST_SIZE cburst $L4S_CBURST_SIZE

    # DualPi2 leaf: marks CE for L4S. Deep limit so the queue CAN build up
    # (fair comparison with Non-L4S) but small target -> CE marked early.
    echo "[L4S MODE] Adding DualPi2 as leaf qdisc for ECN CE marking..."
    $TC_CMD qdisc add dev "$TARGET_INTERFACE" parent "$TRAFFIC_CLASS_ID_1" handle 20: \
        dualpi2 limit "$L4S_DUALPI2_LIMIT" target "${DUALPI2_TARGET_MS}ms"

    if [ $? -eq 0 ]; then
        echo "[L4S MODE] HTB + DualPi2 configuration successful"
        echo "[L4S MODE] Current qdisc configuration:"
        $TC_CMD qdisc show dev "$TARGET_INTERFACE"
    else
        echo "[L4S MODE] ERROR: Failed to add DualPi2 qdisc"
        exit 1
    fi

    echo "[L4S MODE] Starting dynamic rate adjustment with CE marking... (Press Ctrl+C to stop)"

    while IFS=, read -r tput tdiff
    do
        # Remove carriage returns and extra whitespace (fast)
        tput=$(echo "$tput" | tr -d ' \t\r')
        tdiff=$(echo "$tdiff" | tr -d ' \t\r')

        # Skip empty lines
        if [ -z "$tput" ] || [ -z "$tdiff" ]; then
            continue
        fi

        timestamp=$(date +"%Y-%m-%d %H:%M:%S.%3N")
        epoch_ms=$(date +%s%3N)
        echo "[${timestamp}] L4S HTB Rate: ${tput}mbit, Duration: ${tdiff}us, epoch_ms=${epoch_ms}"

        # Update HTB class rate. Tiny burst/cburst keeps the token bucket small
        # so the rate change reaches DualPi2 promptly.
        $TC_CMD class change dev "$TARGET_INTERFACE" parent "$ROOT_HANDLE": \
            classid "$TRAFFIC_CLASS_ID_1" htb rate "${tput}mbit" burst $L4S_BURST_SIZE cburst $L4S_CBURST_SIZE

        # Use usleep for microsecond precision
        if command -v usleep >/dev/null 2>&1; then
            usleep "$tdiff"
        else
            sleep_duration=$(awk -v tdiff="$tdiff" 'BEGIN { print tdiff / 1000000 }')
            sleep "$sleep_duration"
        fi
    done < "$THROUGHPUT_FILE"

else
    # -----------------------------------------------------
    # Non-L4S Mode: HTB for rate limiting + deep pfifo (tail-drop, no CE)
    # -----------------------------------------------------
    echo "[NON-L4S MODE] Disabled - using HTB (rate limit) + deep pfifo (tail-drop, no CE marking)"

    # HTB root + class for rate limiting (large default burst so bufferbloat can
    # build in the deep pfifo leaf when the rate drops; no CE marking).
    echo "Initializing traffic control on $TARGET_INTERFACE..."
    # default 10 routes unclassified traffic into class 1:10 (the shaped class).
    # Do NOT change to 'default 1' — class 1:1 does not exist, so traffic would
    # bypass shaping via the direct queue.
    $TC_CMD qdisc add dev "$TARGET_INTERFACE" root handle "$ROOT_HANDLE": htb default 10
    $TC_CMD class add dev "$TARGET_INTERFACE" parent "$ROOT_HANDLE": classid "$TRAFFIC_CLASS_ID_1" \
        htb rate "$INITIAL_RATE" burst "$BURST_SIZE" cburst "$BURST_SIZE"

    # FIFO leaf with a realistic (shallow) depth: over-sent packets queue up and
    # delay grows, but the queue is small enough that GCC's delay-based controller
    # sees a sharp gradient and backs off. No CE marking -> sender reacts via
    # RTT/loss only.
    echo "[NON-L4S MODE] Adding pfifo child queue (limit=$NONL4S_QUEUE_LIMIT)..."
    $TC_CMD qdisc add dev "$TARGET_INTERFACE" parent "$TRAFFIC_CLASS_ID_1" handle 20: \
        pfifo limit "$NONL4S_QUEUE_LIMIT"

    echo "Starting dynamic rate adjustment... (Press Ctrl+C to stop)"

    while IFS=, read -r tput tdiff
    do
        # Remove carriage returns and extra whitespace (fast)
        tput=$(echo "$tput" | tr -d ' \t\r')
        tdiff=$(echo "$tdiff" | tr -d ' \t\r')

        # Skip empty lines
        if [ -z "$tput" ] || [ -z "$tdiff" ]; then
            continue
        fi

        timestamp=$(date +"%Y-%m-%d %H:%M:%S.%3N")
        epoch_ms=$(date +%s%3N)
        echo "[${timestamp}] Rate: ${tput}mbit, Duration: ${tdiff}us, epoch_ms=${epoch_ms}"

        $TC_CMD class change dev "$TARGET_INTERFACE" parent "$ROOT_HANDLE": \
            classid "$TRAFFIC_CLASS_ID_1" htb rate "${tput}mbit" burst "$BURST_SIZE" cburst "$BURST_SIZE"

        # Use usleep for microsecond precision on OpenWrt
        # Avoids floating point sleep issues and awk overhead
        if command -v usleep >/dev/null 2>&1; then
            usleep "$tdiff"
        else
            # Fallback if usleep is missing (unlikely on OpenWrt)
            sleep_duration=$(awk -v tdiff="$tdiff" 'BEGIN { print tdiff / 1000000 }')
            sleep "$sleep_duration"
        fi
    done < "$THROUGHPUT_FILE"
fi

# ------------------------------------------------------------------------------
# Cleanup - Remove all traffic control rules when done
# ------------------------------------------------------------------------------
cleanup
