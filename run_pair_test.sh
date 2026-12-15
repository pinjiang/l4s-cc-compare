#!/usr/bin/env bash
# l4s-cc-compare 快速对比测试 (自包含, 用包内捆绑 GStreamer 1.26 运行时)
#
# 用法:
#   ./run_pair_test.sh --project prague [选项]      # Prague L4S 侧
#   ./run_pair_test.sh --project gcc    [选项]      # GCC/TWCC 侧
#
# 模式:
#   默认: 同机 loopback (sender + receiver 都跑在本机)
#   --remote <host>: receiver 部署到远程机 (需 sshpass + 同机 GStreamer 兼容,
#                    本包 receiver 链 GStreamer 1.26, 远程需 glibc>=2.38;
#                    否则把整个包拷到远程再跑)
#
# 选项:
#   --project prague|gcc   算法侧 (默认 prague)
#   --codec auto|vp8|vp9|h264|nvench264|x264
#                            编码器 (默认 auto: NVENC 可用时用 nvench264, 否则 h264;
#                            gcc 侧 x264=生产复刻模式)
#   --duration N           运行秒数 (默认 30)
#   --port N               信令端口 (默认 18000)
#   --remote host          远程 receiver 主机 (developer@host, sshpass -p $SSH_PASS)
#   --display              receiver 弹窗口播放 (需 X 显示)
#   -h                     帮助
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT="prague"
CODEC="auto"
DURATION=30
PORT=18000
REMOTE=""
DISPLAY_FLAG=0
SSH_PASS="${SSH_PASS:-}"
SSH_USER="${SSH_USER:-developer}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) PROJECT="$2"; shift 2 ;;
    --codec) CODEC="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --remote) REMOTE="$2"; shift 2 ;;
    --display) DISPLAY_FLAG=1; shift ;;
    -h|--help) grep '^# ' "$0" | sed 's/^# //'; exit 0 ;;
    *) echo "未知参数: $1"; exit 1 ;;
  esac
done

case "$PROJECT" in
  prague) SENDER="$SCRIPT_DIR/bin/prague_sender"; RECEIVER="$SCRIPT_DIR/bin/prague_receiver" ;;
  gcc)    SENDER="$SCRIPT_DIR/bin/gcc_sender";    RECEIVER="$SCRIPT_DIR/bin/gcc_receiver" ;;
  *) echo "project 必须是 prague 或 gcc"; exit 1 ;;
esac

resolve_codec() {
  [[ "$CODEC" == "auto" ]] || return
  CODEC="h264"
  command -v nvidia-smi >/dev/null 2>&1 || return
  command -v strings >/dev/null 2>&1 || return
  nvidia-smi --query-gpu=encoder.stats.sessionCount --format=csv,noheader >/dev/null 2>&1 || return

  local plugin
  for plugin in "$SCRIPT_DIR/runtime/gstreamer-1.0/libgstnvcodec.so" "$SCRIPT_DIR/runtime/gstreamer-1.0/libgstnvenc.so"; do
    [[ -f "$plugin" ]] || continue
    if strings "$plugin" | awk '$0 == "nvh264enc" { found=1 } END { exit !found }'; then
      CODEC="nvench264"
      return
    fi
  done
}

# 加载捆绑运行时
source "$SCRIPT_DIR/runtime/env.sh"
if [[ "$CODEC" == "auto" ]]; then
  resolve_codec
  echo "[INFO] 自动选择编码器: $CODEC (硬件优先, 软件回退)"
fi

LOG_DIR="$SCRIPT_DIR/test_logs/$(date +%Y%m%d_%H%M%S)"
mkdir -p "$LOG_DIR"
export GST_REGISTRY="$LOG_DIR/registry.dat"
SENDER_LOG="$LOG_DIR/sender.log"
RECEIVER_LOG="$LOG_DIR/receiver.log"

echo "[INFO] project=$PROJECT codec=$CODEC duration=${DURATION}s"
echo "[INFO] sender=$SENDER"
echo "[INFO] 日志: $LOG_DIR"

cleanup() {
  kill $SENDER_PID 2>/dev/null || true
  if [[ -n "$REMOTE" ]]; then
    sshpass -p "$SSH_PASS" ssh -o StrictHostKeyChecking=no "$SSH_USER@$REMOTE" "pkill -f '$(basename $RECEIVER)_ccverify' || pkill -f '$(basename $RECEIVER)'" 2>/dev/null || true
  else
    kill $RECEIVER_PID 2>/dev/null || true
  fi
}
trap cleanup EXIT

# --- 启动 sender (本机) ---
if [[ "$PROJECT" == "prague" ]]; then
  nohup "$SENDER" -codec "$CODEC" -port "$PORT" -v 1 > "$SENDER_LOG" 2>&1 &
else
  nohup "$SENDER" -codec "$CODEC" -port "$PORT" > "$SENDER_LOG" 2>&1 &
fi
SENDER_PID=$!
sleep 4
if ! kill -0 $SENDER_PID 2>/dev/null; then
  echo "[ERROR] sender 启动失败:"; cat "$SENDER_LOG"; exit 1
fi
echo "[INFO] sender 已启动 (PID $SENDER_PID)"

# --- 启动 receiver ---
if [[ -n "$REMOTE" ]]; then
  [[ -n "$SSH_PASS" ]] || { echo "[ERROR] --remote 需要 SSH_PASS 环境变量"; exit 1; }
  REMOTE_DIR="/tmp/l4s-cc-compare-$$"
  echo "[INFO] 部署 receiver + 运行时到 $REMOTE:$REMOTE_DIR ..."
  sshpass -p "$SSH_PASS" ssh -o StrictHostKeyChecking=no "$SSH_USER@$REMOTE" "mkdir -p $REMOTE_DIR"
  sshpass -p "$SSH_PASS" scp -o StrictHostKeyChecking=no "$RECEIVER" "$REMOTE_DIR/receiver"
  # 运行时较大, 建议先整体拷贝包; 这里只传最小集 (若远程已有则跳过)
  sshpass -p "$SSH_PASS" ssh -o StrictHostKeyChecking=no "$SSH_USER@$REMOTE" "test -f $REMOTE_DIR/env.sh" || \
    sshpass -p "$SSH_PASS" scp -o StrictHostKeyChecking=no -r "$SCRIPT_DIR/runtime" "$REMOTE_DIR/"
  # 信令反向隧道: 远程 127.0.0.1:PORT -> 本机 127.0.0.1:PORT
  sshpass -p "$SSH_PASS" ssh -o StrictHostKeyChecking=no -o ExitOnForwardFailure=yes -f -N \
    -R 127.0.0.1:$PORT:127.0.0.1:$PORT "$SSH_USER@$REMOTE" &
  TUNNEL_PID=$!
  sleep 2
  DISPLAY_ARG=""; [[ $DISPLAY_FLAG -eq 1 ]] && DISPLAY_ARG="--display"
  sshpass -p "$SSH_PASS" ssh -o StrictHostKeyChecking=no -f "$SSH_USER@$REMOTE" \
    "cd $REMOTE_DIR && bash -c 'source ./runtime/env.sh && exec ./receiver --sender-address http://127.0.0.1:$PORT $DISPLAY_ARG' > $REMOTE_DIR/receiver.log 2>&1" &
  sleep 5
  sshpass -p "$SSH_PASS" ssh -o StrictHostKeyChecking=no "$SSH_USER@$REMOTE" "tail -5 $REMOTE_DIR/receiver.log"
  echo "[INFO] 远程 receiver 已启动, 日志在 $REMOTE:$REMOTE_DIR/receiver.log"
else
  DISPLAY_ARG=""; [[ $DISPLAY_FLAG -eq 1 ]] && DISPLAY_ARG="--display"
  nohup "$RECEIVER" --sender-address "http://127.0.0.1:$PORT" $DISPLAY_ARG > "$RECEIVER_LOG" 2>&1 &
  RECEIVER_PID=$!
  sleep 5
  echo "[INFO] receiver 已启动 (PID $RECEIVER_PID)"
fi

# --- 运行 duration 秒, 汇总 ---
echo "[INFO] 运行 ${DURATION}s ..."
sleep "$DURATION"

if [[ -z "$REMOTE" ]]; then
  echo ""
  echo "===== SENDER 摘要 ====="
  grep -E "connected|SSRC|PACER-RATE" "$SENDER_LOG" | head -3
  grep -E "PACER-RATE" "$SENDER_LOG" | tail -2
  echo ""
  echo "===== RECEIVER 摘要 ====="
  grep "Receiver Bitrate" "$RECEIVER_LOG" | tail -3
  echo "CCFeedback 报告数: $(grep -c CCFeedbackReport "$RECEIVER_LOG" 2>/dev/null || echo 0)"
fi
