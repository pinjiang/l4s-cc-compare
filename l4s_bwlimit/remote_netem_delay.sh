#!/bin/bash

# =========================================================================
# Remote Network Delay Configuration Script
# Configures network delay on INGRESS using IFB and NETEM
# =========================================================================

# Configuration
DELAY_MS="${1:-10}"               # Delay in milliseconds (default: 10ms)
TARGET_INTERFACE="${2:-enp6s18}"  # Target network interface (default: enp6s18)
IFB_INTERFACE="ifb0"              # IFB interface name

# Keyword options (any position after the two positional args):
#   --slot-dist  use "slot distribution paretonormal 0ms 5ms" instead of a fixed delay
#   --daemon     exit after setup (configuration persists)
SLOT_DIST=0
DAEMON=0
for arg in "$@"; do
    case "$arg" in
        --slot-dist) SLOT_DIST=1 ;;
        --daemon)    DAEMON=1 ;;
    esac
done

# -----------------------------------------------------
# Cleanup function
# -----------------------------------------------------
cleanup() {
    echo "[Netem Delay] Cleaning up network delay configuration..."

    # Remove netem qdisc from IFB
    tc qdisc del dev $IFB_INTERFACE root 2>/dev/null

    # Remove ingress qdisc from target interface
    tc qdisc del dev $TARGET_INTERFACE ingress 2>/dev/null

    # Remove IFB interface
    ip link set dev $IFB_INTERFACE down 2>/dev/null
    rmmod ifb 2>/dev/null

    echo "[Netem Delay] Cleanup completed"
}

# -----------------------------------------------------
# Setup function
# -----------------------------------------------------
setup() {
    echo "[Netem Delay] Setting up ${DELAY_MS}ms ingress delay on ${TARGET_INTERFACE}..."

    # Load IFB kernel module
    modprobe ifb numifbs=1 2>/dev/null || {
        echo "[Netem Delay] ERROR: Failed to load ifb module"
        exit 1
    }

    # Bring up IFB interface
    ip link set dev $IFB_INTERFACE up 2>/dev/null || {
        echo "[Netem Delay] ERROR: Failed to bring up $IFB_INTERFACE"
        cleanup
        exit 1
    }

    # Add ingress qdisc to target interface
    tc qdisc add dev $TARGET_INTERFACE ingress 2>/dev/null || {
        echo "[Netem Delay] WARNING: Ingress qdisc may already exist, trying to replace..."
        tc qdisc replace dev $TARGET_INTERFACE ingress 2>/dev/null || {
            echo "[Netem Delay] ERROR: Failed to add ingress qdisc"
            cleanup
            exit 1
        }
    }

    # Redirect ingress traffic to IFB
    # protocol all: 同时捕获 IPv4 和 IPv6 (同子网环境下 ICE 可能走 IPv6 ULA，
    # 用 protocol ip 只匹配 IPv4 会导致 IPv6 媒体流绕过延迟)
    tc filter add dev $TARGET_INTERFACE parent ffff: protocol all u32 match u32 0 0 action mirred egress redirect dev $IFB_INTERFACE 2>/dev/null || {
        echo "[Netem Delay] ERROR: Failed to add redirect filter"
        cleanup
        exit 1
    }

    # Add netem delay on IFB (egress direction, which handles redirected ingress traffic)
    # --slot-dist 开启时改用 slot distribution (paretonormal 0ms 5ms) 突发抖动模型
    if [ "${SLOT_DIST}" -eq 1 ]; then
        tc qdisc add dev $IFB_INTERFACE root netem delay ${DELAY_MS}ms slot distribution paretonormal 0ms 5ms 2>/dev/null || {
            echo "[Netem Delay] ERROR: Failed to add netem qdisc (slot distribution)"
            cleanup
            exit 1
        }
    else
        tc qdisc add dev $IFB_INTERFACE root netem delay ${DELAY_MS}ms 2>/dev/null || {
            echo "[Netem Delay] ERROR: Failed to add netem qdisc"
            cleanup
            exit 1
        }
    fi

    echo "[Netem Delay] Successfully configured ${DELAY_MS}ms ingress delay"
    echo "[Netem Delay] Configuration:"
    echo "  - Target interface: $TARGET_INTERFACE (ingress)"
    echo "  - IFB interface: $IFB_INTERFACE"
    echo "  - Delay: ${DELAY_MS}ms"
    if [ "${SLOT_DIST}" -eq 1 ]; then
        echo "  - Slot distribution: paretonormal 0ms 5ms"
    fi

    # Show current configuration
    echo "[Netem Delay] Current qdisc configuration:"
    tc qdisc show dev $TARGET_INTERFACE ingress
    tc qdisc show dev $IFB_INTERFACE
}

# -----------------------------------------------------
# Main
# -----------------------------------------------------
if [ "$1" == "cleanup" ]; then
    cleanup
    exit 0
fi

# Cleanup any existing configuration first
cleanup 2>/dev/null

# Setup new configuration
setup

# Keep running until interrupted (for cleanup)
echo "[Netem Delay] Press Ctrl+C to remove delay configuration and exit..."
trap 'cleanup; exit 0' SIGINT SIGTERM

# If --daemon flag is provided, exit after setup
if [ "${DAEMON}" -eq 1 ]; then
    echo "[Netem Delay] Running in daemon mode, configuration will persist"
    exit 0
fi

# Wait for interrupt
wait
