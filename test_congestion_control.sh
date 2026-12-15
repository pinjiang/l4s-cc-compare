#!/bin/bash

# =========================================================================
# 测试脚本: 拥塞控制与自适应编码调试
# 使用 square.csv 场景测试 SCReAM/Prague 带宽估计和编码器自适应
#
# 支持的子项目:
#   - scream: 使用 SCReAM 拥塞控制
#   - prague: 使用 Prague 拥塞控制
#
# 注意: 此脚本不需要 sudo 运行，但启动带宽限制器时会请求 sudo 权限
# =========================================================================

# 配置参数 (主机/密码不内置默认值, 按部署环境用环境变量注入, 避免泄露实验网信息):
#   REMOTE_HOST  receiver 主机 (必填, --limit-only 模式可省)
#   REMOTE_USER  receiver 主机 SSH 用户 (默认 developer)
#   SSH_PASS     receiver 主机 SSH 密码 (必填, --limit-only 模式可省)
#   LOCAL_IP     sender 本机对外 IP (仅用于信息展示, 可留空)
# 例: REMOTE_HOST=<receiver主机> SSH_PASS=<密码> ./test_congestion_control.sh
REMOTE_HOST="${REMOTE_HOST:-}"
REMOTE_USER="${REMOTE_USER:-developer}"
SSH_PASS="${SSH_PASS:-}"
LOCAL_IP="${LOCAL_IP:-}"
SENDER_PORT="${SENDER_PORT:-18000}"

# 本地网络接口 (本机限流的网卡)。可用环境变量覆盖, 例如 WiFi 环境下:
#   LOCAL_INTERFACE=wlp0s20f3 ./test_congestion_control.sh ...
LOCAL_INTERFACE="${LOCAL_INTERFACE:-enp0s31f6}"

# tc 命令路径: L4S 模式需要支持 dualpi2 的 iproute2 (>= v6.17.0)。
# 系统 tc (Ubuntu 22.04 自带 5.x) 不支持 dualpi2，这里默认使用
# l4s_setup 下编译的 iproute2 6.17.0。可用环境变量覆盖:
#   TC_CMD=/path/to/tc ./test_congestion_control.sh --limit-only
TC_CMD="${TC_CMD:-${SCRIPT_DIR:-$(cd "$(dirname "$0")" && pwd)}/l4s_setup/iproute2/tc/tc}"

# 脚本所在目录与本地限流器目录 (本机路径)
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LOCAL_BWLIMIT_DIR="${SCRIPT_DIR}/l4s_bwlimit"

# 路径配置
SCREAM_CC_DIR="/home/developer/benchmark/scream_cc"
GCC_CC_DIR="/home/developer/benchmark/webrtc-gcc-remote"
# gcc 项目的本地路径 (sender/日志目录) 与远程路径 (receiver 部署目标) 分离:
# 本机项目在 test_gcc/webrtc-gcc (带 pacer/Kalman/TWCC 补丁的变体，
# 修复了上游 pion pacer 队列无上限导致的码率锁死)，远程仍部署到 developer 机器的 benchmark 目录
GCC_CC_DIR_LOCAL="${SCRIPT_DIR:-$(cd "$(dirname "$0")" && pwd)}/test_gcc/webrtc-gcc"
# prague 项目的本地路径 (sender/日志目录) 与远程路径 (receiver 部署目标) 分离:
# 本机项目在 test_gcc/prague_cc，远程仍部署到 developer 机器的 benchmark 目录
PRAGUE_CC_DIR_LOCAL="/home/xlabs/jiezhiyuan/workspace/l4s_bwlimit/test_gcc/prague_cc"
PRAGUE_CC_DIR_REMOTE="/home/developer/benchmark/prague_cc"
L4S_BWLIMIT_DIR="/home/developer/benchmark/l4s_bwlimit"   # 远程主机上的路径
# 上传到远程的 receiver 二进制: 本地用系统 GStreamer 1.20 编译
# (PKG_CONFIG_LIBDIR=/usr/lib/x86_64-linux-gnu/pkgconfig go build)，
# 远程只有系统 gstreamer，没有自定义 gst 前缀，直接可跑
PRAGUE_RECEIVER_BIN="${PRAGUE_CC_DIR_LOCAL}/prague_receiver_gst120"
TEST_CASE="square_short_10-5-switch.csv"

# 默认使用 scream 项目
PROJECT="scream"

# 默认编码器: auto 在 NVENC 和兼容 GStreamer 元素可用时选择 nvench264，否则回退 h264。
CODEC="auto"

# 默认启用 L4S 模式
ENABLE_L4S=1

# 仅限流模式: 不启动 sender/receiver，不做任何远程操作，只运行带宽限制器
LIMIT_ONLY=0

# 远程网络延迟配置 (ingress direction on receiver side)
REMOTE_DELAY_MS=10               # 延迟毫秒数，0 表示禁用
REMOTE_INTERFACE="enp6s18"       # 远程主机网络接口
REMOTE_DELAY_SLOT_DIST=0         # 1=延迟使用 slot distribution (paretonormal 0ms 5ms) 突发抖动模型

# 日志目录 (根据 PROJECT 动态设置，在 main() 中初始化)
LOG_DIR=""

# 日志文件
BW_LIMIT_LOG=""
SENDER_LOG=""
RECEIVER_LOG=""

# 颜色输出
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# 获取本地项目路径 (sender 所在、日志目录、上传源)
get_local_project_dir() {
    case "${PROJECT}" in
        scream)
            echo "${SCREAM_CC_DIR}"
            ;;
        prague)
            echo "${PRAGUE_CC_DIR_LOCAL}"
            ;;
        gcc)
            echo "${GCC_CC_DIR_LOCAL}"
            ;;
        *)
            log_error "未知项目: ${PROJECT}"
            exit 1
            ;;
    esac
}

# 获取远程项目路径 (receiver 部署目录)
get_remote_project_dir() {
    case "${PROJECT}" in
        scream)
            echo "${SCREAM_CC_DIR}"
            ;;
        prague)
            echo "${PRAGUE_CC_DIR_REMOTE}"
            ;;
        gcc)
            echo "${GCC_CC_DIR}"
            ;;
        *)
            log_error "未知项目: ${PROJECT}"
            exit 1
            ;;
    esac
}

# 获取 sender 程序名
get_sender_name() {
    case "${PROJECT}" in
        scream)
            echo "scream_sender"
            ;;
        prague)
            echo "prague_sender"
            ;;
        gcc)
            echo "sender_bin"
            ;;
    esac
}

# 获取 receiver 程序名
get_receiver_name() {
    case "${PROJECT}" in
        scream)
            echo "scream_receiver"
            ;;
        prague)
            echo "prague_receiver"
            ;;
        gcc)
            echo "receiver_bin"
            ;;
    esac
}

# sudo 包装: 无 tty 环境 (如后台任务) 下通过 SUDO_PASS 环境变量非交互提权。
# 交互终端里不设置 SUDO_PASS 时行为与原来一致 (正常提示输密码)。
sudo_cmd() {
    if [ -n "${SUDO_PASS}" ]; then
        echo "${SUDO_PASS}" | sudo -S "$@"
    else
        sudo "$@"
    fi
}

# 检查并请求 sudo 权限
check_sudo() {
    # SUDO_PASS 模式下每次 sudo_cmd 都自带密码，无需提前 prime
    if [ -n "${SUDO_PASS}" ]; then
        return 0
    fi
    if ! sudo -n true 2>/dev/null; then
        log_info "需要 sudo 权限来运行带宽限制器..."
        sudo -v
    fi
}

# 清理函数
cleanup() {
    log_info "清理资源..."

    # 仅限流模式下没有启动 sender/receiver，也不触碰远程主机
    if [ "${LIMIT_ONLY}" -eq 0 ]; then
        SENDER_NAME=$(get_sender_name)
        RECEIVER_NAME=$(get_receiver_name)

        # 停止远程 receiver
        log_info "停止远程 receiver..."
        sshpass -p "${SSH_PASS}" ssh -o StrictHostKeyChecking=no ${REMOTE_USER}@${REMOTE_HOST} \
            "pkill -f ${RECEIVER_NAME}" 2>/dev/null

        # 清理远程网络延迟配置
        if [ "${REMOTE_DELAY_MS}" -gt 0 ]; then
            log_info "清理远程网络延迟配置..."
            log_info "远程主机需要 sudo 权限，请输入密码 (如果 sudo 权限已过期)..."
            # 通过 sshpass + sudo -S 非交互式清理延迟配置
            sshpass -p "${SSH_PASS}" ssh -o StrictHostKeyChecking=no ${REMOTE_USER}@${REMOTE_HOST} \
                "echo ${SSH_PASS} | sudo -S ${L4S_BWLIMIT_DIR}/remote_netem_delay.sh cleanup" 2>/dev/null
        fi

        # 停止本地 sender
        log_info "停止本地 sender..."
        pkill -f "${SENDER_NAME}" 2>/dev/null

        # 停止信令反向隧道
        pkill -f "ssh -o StrictHostKeyChecking=no -o ExitOnForwardFailure=yes -f -N -R 127.0.0.1:${SENDER_PORT}" 2>/dev/null
    fi

    # 停止带宽限制器 (如果需要 sudo)
    log_info "清理网络 qdisc..."
    sudo_cmd tc qdisc del dev "${LOCAL_INTERFACE}" root 2>/dev/null

    log_info "清理完成"
}

# 捕获 Ctrl+C
trap cleanup INT TERM

# 检查依赖
check_dependencies() {
    log_info "检查依赖..."

    # 检查 sshpass
    if ! command -v sshpass &> /dev/null; then
        log_warn "sshpass 未安装，请手动安装: sudo apt-get install sshpass"
        exit 1
    fi

    # 检查 scp
    if ! command -v scp &> /dev/null; then
        log_error "scp 未安装"
        exit 1
    fi

    # 检查 SSH 连接
    if ! sshpass -p "${SSH_PASS}" ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no ${REMOTE_USER}@${REMOTE_HOST} "echo ok" &>/dev/null; then
        log_error "无法连接到远程主机 ${REMOTE_HOST}"
        exit 1
    fi

    # 检查项目目录和可执行文件 (本地 sender)
    PROJECT_DIR=$(get_local_project_dir)
    SENDER_NAME=$(get_sender_name)

    if [ ! -f "${PROJECT_DIR}/${SENDER_NAME}" ]; then
        log_error "${SENDER_NAME} 可执行文件不存在: ${PROJECT_DIR}/${SENDER_NAME}"
        exit 1
    fi

    # 检查待上传的 receiver 二进制
    if [ "${PROJECT}" == "prague" ]; then
        if [ ! -f "${PRAGUE_RECEIVER_BIN}" ]; then
            log_error "receiver 二进制不存在: ${PRAGUE_RECEIVER_BIN}"
            log_error "请先用系统 GStreamer 1.20 编译: cd examples/prague_receiver && PKG_CONFIG_LIBDIR=/usr/lib/x86_64-linux-gnu/pkgconfig go build -o ../../prague_receiver_gst120 ."
            exit 1
        fi
    fi

    # 检查测试场景文件
    if [ ! -f "${LOCAL_BWLIMIT_DIR}/test_cases/${TEST_CASE}" ]; then
        log_error "测试场景文件不存在: ${LOCAL_BWLIMIT_DIR}/test_cases/${TEST_CASE}"
        exit 1
    fi

    log_info "依赖检查完成"
}

# 上传二进制文件到远程主机
upload_binaries() {
    log_info "上传二进制文件到远程主机..."

    LOCAL_DIR=$(get_local_project_dir)
    REMOTE_DIR=$(get_remote_project_dir)
    RECEIVER_NAME=$(get_receiver_name)

    # prague: 上传系统 gst 1.20 编译的 receiver; 其他项目: 项目目录下的默认二进制
    RECEIVER_SRC="${LOCAL_DIR}/${RECEIVER_NAME}"
    if [ "${PROJECT}" == "prague" ]; then
        RECEIVER_SRC="${PRAGUE_RECEIVER_BIN}"
    fi

    # 上传 receiver 二进制文件
    log_info "上传 ${RECEIVER_SRC} 到远程主机 ${REMOTE_DIR}/${RECEIVER_NAME} ..."
    sshpass -p "${SSH_PASS}" ssh -o StrictHostKeyChecking=no ${REMOTE_USER}@${REMOTE_HOST} \
        "mkdir -p ${REMOTE_DIR}"
    sshpass -p "${SSH_PASS}" scp -o StrictHostKeyChecking=no "${RECEIVER_SRC}" \
        ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_DIR}/${RECEIVER_NAME}

    if [ $? -eq 0 ]; then
        log_info "${RECEIVER_NAME} 上传成功"
    else
        log_error "${RECEIVER_NAME} 上传失败"
        exit 1
    fi

    # 确保远程日志目录和限流脚本目录存在
    sshpass -p "${SSH_PASS}" ssh -o StrictHostKeyChecking=no ${REMOTE_USER}@${REMOTE_HOST} \
        "mkdir -p ${REMOTE_DIR}/test_logs ${L4S_BWLIMIT_DIR}"

    log_info "二进制文件上传完成"
}

# 配置远程网络延迟 (INGRESS 方向)
setup_remote_delay() {
    if [ "${REMOTE_DELAY_MS}" -le 0 ]; then
        log_info "远程网络延迟已禁用 (REMOTE_DELAY_MS=${REMOTE_DELAY_MS})"
        return 0
    fi

    log_info "配置远程网络延迟 (${REMOTE_DELAY_MS}ms ingress on ${REMOTE_INTERFACE})..."
    log_info "远程主机需要 sudo 权限，请输入密码..."

    # 上传延迟配置脚本到远程主机 (源是本机路径，目标是远程路径)
    if ! sshpass -p "${SSH_PASS}" scp -o StrictHostKeyChecking=no \
        "${LOCAL_BWLIMIT_DIR}/remote_netem_delay.sh" \
        ${REMOTE_USER}@${REMOTE_HOST}:${L4S_BWLIMIT_DIR}/remote_netem_delay.sh; then
        log_warn "上传 remote_netem_delay.sh 失败"
    fi

    # 在远程主机执行延迟配置 (需要 sudo)。通过 sshpass + sudo -S 非交互式提供密码，
    # 避免 -t 交互式 sudo 在非 tty 环境下失败 (之前会非致命失败导致延迟未生效)。
    # REMOTE_DELAY_SLOT_DIST=1 时追加 --slot-dist，netem 改用 slot distribution 模型
    SLOT_DIST_ARG=""
    if [ "${REMOTE_DELAY_SLOT_DIST}" -eq 1 ]; then
        SLOT_DIST_ARG="--slot-dist"
    fi
    sshpass -p "${SSH_PASS}" ssh -o StrictHostKeyChecking=no ${REMOTE_USER}@${REMOTE_HOST} \
        "echo ${SSH_PASS} | sudo -S ${L4S_BWLIMIT_DIR}/remote_netem_delay.sh ${REMOTE_DELAY_MS} ${REMOTE_INTERFACE} --daemon ${SLOT_DIST_ARG}"

    if [ $? -eq 0 ]; then
        log_info "远程网络延迟配置成功: ${REMOTE_DELAY_MS}ms"
    else
        log_warn "远程网络延迟配置失败，继续测试..."
    fi
}

# 启动远程 Receiver
start_remote_receiver() {
    log_info "启动远程 Receiver (${REMOTE_HOST})..."

    REMOTE_DIR=$(get_remote_project_dir)
    RECEIVER_NAME=$(get_receiver_name)

    # 先上传最新的二进制文件
    upload_binaries

    # 配置远程网络延迟 (在启动 receiver 之前)
    setup_remote_delay

    # 远程日志文件路径 (在远程机器上)
    REMOTE_RECEIVER_LOG="${REMOTE_DIR}/test_logs/receiver_$(date +%Y%m%d_%H%M%S).log"

    # 建立 SSH 反向隧道: 远程 127.0.0.1:${SENDER_PORT} -> 本机 127.0.0.1:${SENDER_PORT}
    # 远程 receiver 无法直连本机内网 IP，通过隧道访问 sender 的 HTTP 信令端口
    log_info "建立信令反向隧道 (远程 127.0.0.1:${SENDER_PORT} -> 本机:${SENDER_PORT})..."
    sshpass -p "${SSH_PASS}" ssh -o StrictHostKeyChecking=no -o ExitOnForwardFailure=yes -f -N \
        -R 127.0.0.1:${SENDER_PORT}:127.0.0.1:${SENDER_PORT} ${REMOTE_USER}@${REMOTE_HOST}

    # 启动 remote receiver。
    # 若远程存在自定义 gst 环境 (gst-env.py) 则使用之; 否则直接运行 —
    # prague 的 receiver 是本地用系统 GStreamer 1.20 编译的 (prague_receiver_gst120)，
    # 远程只要有系统 gstreamer 插件 (rtp/playback/vpx/openh264/libav) 即可运行。
    #
    # RECEIVER_DISPLAY=1 (或 --receiver-display) 时给 receiver 加 --display 并导出
    # DISPLAY=${RECEIVER_DISPLAY_NUM:-:1}，视频窗口直接弹在远程机器的桌面上
    # (developer 已登录远程 :1 会话，xdpyinfo 已验证可访问)。
    # prague 与 gcc (webrtc-gcc receiver -display, fpsdisplaysink) 均支持。
    RECEIVER_DISPLAY_ENV=""
    RECEIVER_DISPLAY_ARG=""
    if [ "${RECEIVER_DISPLAY}" == "1" ]; then
        if [ "${PROJECT}" == "scream" ]; then
            log_warn "--receiver-display 仅 prague/gcc receiver 支持，已忽略"
        else
            RECEIVER_DISPLAY_ENV="export DISPLAY=${RECEIVER_DISPLAY_NUM:-:1} && "
            RECEIVER_DISPLAY_ARG=" --display"
            log_info "Receiver 视频显示已启用 (远程 DISPLAY=${RECEIVER_DISPLAY_NUM:-:1})"
        fi
    fi
    sshpass -p "${SSH_PASS}" ssh -o StrictHostKeyChecking=no -f ${REMOTE_USER}@${REMOTE_HOST} \
        "cd ${REMOTE_DIR} && ${RECEIVER_DISPLAY_ENV}if [ -f /home/developer/gstreamer/gst-env.py ]; then eval \$(/home/developer/gstreamer/gst-env.py --only-environment) && export LD_LIBRARY_PATH=/home/developer/gstreamer/prefix/lib/x86_64-linux-gnu:\${LD_LIBRARY_PATH}; fi && nohup ./${RECEIVER_NAME} --sender-address http://127.0.0.1:${SENDER_PORT}${RECEIVER_DISPLAY_ARG} > ${REMOTE_RECEIVER_LOG} 2>&1 &"

    # 等待 receiver 启动
    sleep 2

    # 保存远程日志路径，后续可以用来拉取
    echo "${REMOTE_RECEIVER_LOG}" > "${LOG_DIR}/remote_receiver_log_path.txt"

    log_info "远程 Receiver 已启动"
}

# 启动本地 Sender
start_local_sender() {
    log_info "启动本地 Sender..."

    PROJECT_DIR=$(get_local_project_dir)
    SENDER_NAME=$(get_sender_name)

    # 构建启动命令 (prague 项目支持 --codec / -v 参数；scream 项目不支持 -v)
    if [ "${PROJECT}" == "prague" ]; then
        SENDER_CMD="./${SENDER_NAME} --port ${SENDER_PORT} --codec ${CODEC} -v 2 ${BYPASS_PACER:+--bypass-pacer}"
    elif [ "${PROJECT}" == "gcc" ]; then
        # GCC/TWCC 发送端 (webrtc-gcc-remote)，与 prague 侧视频流配置对齐，
        # 用于对比 L4S (Prague) 与 TWCC (GCC) 的码率控制行为。
        # 编码器与 GCC 估计器初始码率均为 2 Mbps，自适应调码率由 sender 内部完成。
        SENDER_CMD="./${SENDER_NAME} --port ${SENDER_PORT} --codec ${CODEC} -v 2 ${MIN_BITRATE:+--min-bitrate ${MIN_BITRATE}}"
    else
        SENDER_CMD="./${SENDER_NAME} --port ${SENDER_PORT}"
    fi

    # 启动 sender，连接到远程 receiver。
    # sender 是 CGo 链接 GStreamer 的二进制，运行时需能找到对应插件。
    # 本机: 自定义 gst-1.24 装在 /usr/local/gst-1.24，把插件路径限定到它，
    # 避免加载到系统 1.20 的插件 (符号冲突)。若存在 gst-env.py (原环境) 则优先使用。
    cd "${PROJECT_DIR}"
    if [ -f /home/developer/gstreamer/gst-env.py ]; then
        nohup bash -c "eval \$(/home/developer/gstreamer/gst-env.py --only-environment) && export LD_LIBRARY_PATH=/home/developer/gstreamer/prefix/lib/x86_64-linux-gnu:\${LD_LIBRARY_PATH} && exec ${SENDER_CMD}" > "${SENDER_LOG}" 2>&1 &
    else
        nohup bash -c "export GST_PLUGIN_SYSTEM_PATH_1_0=/usr/local/gst-1.24/lib/x86_64-linux-gnu/gstreamer-1.0 && exec ${SENDER_CMD}" > "${SENDER_LOG}" 2>&1 &
    fi
    SENDER_PID=$!

    # 等待 sender 启动
    sleep 3

    # 检查 sender 是否成功启动
    if ! ps -p ${SENDER_PID} > /dev/null; then
        log_error "Sender 启动失败"
        cat "${SENDER_LOG}"
        exit 1
    fi

    log_info "本地 Sender 已启动 (PID: ${SENDER_PID})，日志: ${SENDER_LOG}"
}

# 启动带宽限制器 (需要 sudo)
start_bw_limiter() {
    if [ "${ENABLE_L4S}" -eq 1 ]; then
        log_info "启动带宽限制器 (L4S 模式)..."
    else
        log_info "启动带宽限制器 (非 L4S 模式)..."
    fi

    # 请求 sudo 权限
    check_sudo

    # 检查 TC_CMD 存在 (L4S 模式必须有支持 dualpi2 的 tc)
    if [ ! -x "${TC_CMD}" ] && ! command -v "${TC_CMD}" &>/dev/null; then
        log_error "TC_CMD 不存在或不可执行: ${TC_CMD}"
        exit 1
    fi

    # 使用 sudo 启动带宽限制器，记录日志 (使用绝对路径)
    # 用 env 把 TC_CMD 传给 sudo 后的 bwlimit.sh (sudo 默认会清空环境变量)
    # DUALPI2_STEP_THRESH / DUALPI2_MIN_QLEN_STEP 可选: 放宽 L4S step 标记阈值
    sudo_cmd env TC_CMD="${TC_CMD}" TARGET_INTERFACE="${LOCAL_INTERFACE}" ${DUALPI2_STEP_THRESH:+DUALPI2_STEP_THRESH="${DUALPI2_STEP_THRESH}"} ${DUALPI2_MIN_QLEN_STEP:+DUALPI2_MIN_QLEN_STEP="${DUALPI2_MIN_QLEN_STEP}"} nohup bash "${LOCAL_BWLIMIT_DIR}/bwlimit.sh" "${LOCAL_BWLIMIT_DIR}/test_cases/${TEST_CASE}" ${ENABLE_L4S} > "${BW_LIMIT_LOG}" 2>&1 &

    log_info "带宽限制器已启动，日志: ${BW_LIMIT_LOG}"
}

resolve_codec() {
    if [ "${CODEC}" != "auto" ]; then
        return
    fi

    CODEC="h264"
    command -v nvidia-smi >/dev/null 2>&1 || return
    command -v strings >/dev/null 2>&1 || return
    nvidia-smi --query-gpu=encoder.stats.sessionCount --format=csv,noheader >/dev/null 2>&1 || return

    local plugin
    for plugin in "${SCRIPT_DIR}/runtime/gstreamer-1.0/libgstnvcodec.so" "${SCRIPT_DIR}/runtime/gstreamer-1.0/libgstnvenc.so"; do
        [ -f "${plugin}" ] || continue
        if strings "${plugin}" | awk '$0 == "nvh264enc" { found=1 } END { exit !found }'; then
            CODEC="nvench264"
            return
        fi
    done
}

# 解析命令行参数
parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --limit-only)
                LIMIT_ONLY=1
                shift
                ;;
            --l4s)
                ENABLE_L4S=1
                shift
                ;;
            --no-l4s)
                ENABLE_L4S=0
                shift
                ;;
            --delay)
                REMOTE_DELAY_MS="$2"
                shift 2
                ;;
            --no-delay)
                REMOTE_DELAY_MS=0
                shift
                ;;
            --slot-dist)
                # 延迟使用 slot distribution (paretonormal 0ms 5ms)，仅在 --delay 生效时有意义
                REMOTE_DELAY_SLOT_DIST=1
                shift
                ;;
            --no-slot-dist)
                REMOTE_DELAY_SLOT_DIST=0
                shift
                ;;
            --project)
                PROJECT="$2"
                if [[ "${PROJECT}" != "scream" && "${PROJECT}" != "prague" && "${PROJECT}" != "gcc" ]]; then
                    log_error "项目必须是 'scream'、'prague' 或 'gcc'"
                    exit 1
                fi
                shift 2
                ;;
            --test-case)
                TEST_CASE="$2"
                shift 2
                ;;
            --codec)
                CODEC="$2"
                shift 2
                ;;
            --min-bitrate)
                # gcc x264 模式: 编码器码率下限 (bps), 默认 8M=生产现状
                MIN_BITRATE="$2"
                shift 2
                ;;
            --receiver-display)
                # 在远程机器的桌面 (DISPLAY=:1) 弹窗播放 receiver 收到的视频
                # 支持 prague 和 gcc receiver; 可用 RECEIVER_DISPLAY_NUM 覆盖显示号
                RECEIVER_DISPLAY=1
                shift
                ;;
            -h|--help)
                echo "用法: $0 [选项]"
                echo ""
                echo "选项:"
                echo "  --limit-only     仅限流模式: 不启动 sender/receiver，不做远程操作，"
                echo "                   只按测试场景运行带宽限制器 (sender/receiver 请手动启动)"
                echo "  --project NAME   指定项目 (scream、prague 或 gcc，默认: scream)"
                echo "  --codec NAME     指定编码器 (auto, vp8, vp9, h264, nvench264, x264，默认: auto；"
                echo "                   auto 在 NVENC 及兼容元素可用时选 nvench264，否则回退 h264；"
                echo "                   适用于 prague 和 gcc 项目；gcc 侧 x264 = 生产复刻模式)"
                echo "                   (robot_dog_follow_cloud 同款 x264enc+adjustRate 控制环)"
                echo "  --min-bitrate N  编码器码率下限 bps (仅 gcc x264 模式, 默认 8000000=生产现状)"
                echo "  --l4s            启用 L4S 模式 (默认)"
                echo "  --no-l4s         禁用 L4S 模式"
                echo "  --delay MS       设置远程网络延迟 (毫秒，默认: 10)"
                echo "  --no-delay       禁用远程网络延迟"
                echo "  --slot-dist      延迟启用 slot distribution (paretonormal 0ms 5ms) 突发抖动"
                echo "  --no-slot-dist   延迟使用固定延迟 (默认)"
                echo "  --receiver-display  在远程机器桌面上弹窗播放 receiver 视频 (prague/gcc;"
                echo "                   默认显示在远程 DISPLAY=:1，可用 RECEIVER_DISPLAY_NUM 覆盖)"
                echo "  -h, --help       显示此帮助信息"
                echo ""
                echo "示例:"
                echo "  $0 --limit-only                         # 只跑限流 (L4S 模式，sender/receiver 手动启动)"
                echo "  $0 --limit-only --no-l4s --test-case square.csv"
                echo "  $0                                    # 使用 SCReAM 运行测试 (L4S 模式，10ms 延迟)"
                echo "  $0 --project prague                   # 自动选择 Prague H264 硬件/软件编码"
                echo "  $0 --project prague --codec vp8       # 使用 Prague + vp8 运行测试"
                echo "  $0 --project gcc --codec h264         # 使用 GCC/TWCC + h264 运行测试 (与 prague 对比)"
                echo "  $0 --project scream --no-l4s          # 使用 SCReAM 运行测试 (非 L4S 模式)"
                echo "  $0 --delay 20                         # 使用 20ms 延迟"
                echo "  $0 --no-delay                         # 禁用延迟"
                exit 0
                ;;
            *)
                echo "未知选项: $1"
                echo "使用 -h 或 --help 查看帮助"
                exit 1
                ;;
        esac
    done
}

# 打印测试信息
print_test_info() {
    L4S_MODE="L4S 模式"
    if [ "${ENABLE_L4S}" -eq 0 ]; then
        L4S_MODE="非 L4S 模式"
    fi

    DELAY_INFO="禁用"
    if [ "${REMOTE_DELAY_MS}" -gt 0 ]; then
        DELAY_INFO="${REMOTE_DELAY_MS}ms (ingress on ${REMOTE_INTERFACE})"
        if [ "${REMOTE_DELAY_SLOT_DIST}" -eq 1 ]; then
            DELAY_INFO="${DELAY_INFO} + slot distribution (paretonormal 0ms 5ms)"
        fi
    fi

    PROJECT_NAME="SCReAM"
    if [ "${PROJECT}" == "prague" ]; then
        PROJECT_NAME="Prague"
    elif [ "${PROJECT}" == "gcc" ]; then
        PROJECT_NAME="GCC (remote replica)"
    fi

    echo "========================================================================"
    echo "                    拥塞控制与自适应编码测试"
    echo "========================================================================"
    echo "测试项目:      ${PROJECT_NAME}"
    if [ "${PROJECT}" == "prague" ] || [ "${PROJECT}" == "gcc" ]; then
        echo "编码器:        ${CODEC}"
    fi
    echo "测试场景:      ${TEST_CASE}"
    echo "L4S 模式:      ${L4S_MODE}"
    echo "远程延迟:      ${DELAY_INFO}"
    echo "远程 Receiver: ${REMOTE_USER}@${REMOTE_HOST}"
    LOCAL_IP_DISPLAY="${LOCAL_IP:-$(hostname -I 2>/dev/null | awk '{print $1}':-)}"
    echo "本地 Sender:   ${LOCAL_IP_DISPLAY:-localhost}:${SENDER_PORT}"
    echo ""
    echo "日志文件:"
    echo "  - 带宽限制: ${BW_LIMIT_LOG}"
    echo "  - Sender:   ${SENDER_LOG}"
    echo "  - Receiver: ${RECEIVER_LOG}"
    echo "========================================================================"
    echo ""
    echo "测试场景说明 (${TEST_CASE}):"
    echo "  15.0 mbit (20秒) -> 3.0 mbit (20秒) -> 交替"
    echo "  总时长约: 3 分钟"
    echo ""
    echo "等待测试完成或按 Ctrl+C 停止..."
    echo ""
}

# 等待测试完成
wait_for_test() {
    log_info "等待测试完成..."

    # 监控进程
    while true; do
        # 检查 bandwidth limiter 是否还在运行
        if ! pgrep -f "bwlimit.sh" > /dev/null; then
            log_info "带宽限制器已结束"
            break
        fi

        sleep 5
    done
}

# 从远程拉取 receiver 日志
fetch_receiver_log() {
    log_info "拉取远程 Receiver 日志..."

    if [ -f "${LOG_DIR}/remote_receiver_log_path.txt" ]; then
        REMOTE_LOG_PATH=$(cat "${LOG_DIR}/remote_receiver_log_path.txt")
        sshpass -p "${SSH_PASS}" scp -o StrictHostKeyChecking=no ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_LOG_PATH} "${RECEIVER_LOG}" 2>/dev/null
        if [ -f "${RECEIVER_LOG}" ]; then
            log_info "Receiver 日志已拉取到: ${RECEIVER_LOG}"
        fi
    fi
}

# 生成分析报告
generate_report() {
    log_info "生成分析报告..."

    # 先拉取远程 receiver 日志
    fetch_receiver_log

    PROJECT_NAME="SCReAM"
    if [ "${PROJECT}" == "prague" ]; then
        PROJECT_NAME="Prague"
    elif [ "${PROJECT}" == "gcc" ]; then
        PROJECT_NAME="GCC (remote replica)"
    fi

    REPORT_FILE="${LOG_DIR}/analysis_report_$(date +%Y%m%d_%H%M%S).txt"

    cat > "${REPORT_FILE}" << EOF
================================================================================
                      拥塞控制与自适应编码测试分析报告
================================================================================
测试时间: $(date)
测试项目: ${PROJECT_NAME}
测试场景: ${TEST_CASE}
L4S 模式:  $(if [ "${ENABLE_L4S}" -eq 1 ]; then echo "启用 (dualpi2 队列)"; else echo "禁用 (仅 HTB)"; fi)
远程延迟:  $(if [ "${REMOTE_DELAY_MS}" -gt 0 ]; then echo "${REMOTE_DELAY_MS}ms (ingress on ${REMOTE_INTERFACE})"; else echo "禁用"; fi)

一、网络配置 (bw_limit.log)
--------------------------------------------------------------------------------
EOF

    # 提取 L4S 模式配置
    if [ -f "${BW_LIMIT_LOG}" ]; then
        grep -E "\[L4S MODE\]|\[NON-L4S MODE\]" "${BW_LIMIT_LOG}" >> "${REPORT_FILE}"
        echo "" >> "${REPORT_FILE}"
    fi

    cat >> "${REPORT_FILE}" << EOF
二、带宽变化记录 (bw_limit.log)
--------------------------------------------------------------------------------
EOF

    # 提取带宽变化
    if [ -f "${BW_LIMIT_LOG}" ]; then
        grep "Rate:" "${BW_LIMIT_LOG}" >> "${REPORT_FILE}"
    fi

    cat >> "${REPORT_FILE}" << EOF

三、${PROJECT_NAME} 估计器目标比特率 (sender.log)
--------------------------------------------------------------------------------
EOF

    # 提取估计器输出
    if [ -f "${SENDER_LOG}" ]; then
        grep "Prague estimator\|target bps\|\[GCC\] target=\|\[码率\]" "${SENDER_LOG}" >> "${REPORT_FILE}"
    fi

    cat >> "${REPORT_FILE}" << EOF

四、编码器比特率调整 (sender.log)
--------------------------------------------------------------------------------
EOF

    # 提取编码器调整
    if [ -f "${SENDER_LOG}" ]; then
        grep -E "Increasing bitrate|Decreasing bitrate|Adjusting bitrate" "${SENDER_LOG}" >> "${REPORT_FILE}"
        grep "targetBitrate=" "${SENDER_LOG}" >> "${REPORT_FILE}"
    fi

    cat >> "${REPORT_FILE}" << EOF

五、ECN 反馈统计 (sender.log)
--------------------------------------------------------------------------------
EOF

    # 提取 ECN 反馈
    if [ -f "${SENDER_LOG}" ]; then
        grep "ECN Summary" "${SENDER_LOG}" >> "${REPORT_FILE}"
    fi

    cat >> "${REPORT_FILE}" << EOF

五-A、RTT 统计 (sender.log, srtt/vrtt)
--------------------------------------------------------------------------------
EOF

    # 提取 RTT（带时间戳）用于 L4S vs Non-L4S 对比
    if [ -f "${SENDER_LOG}" ]; then
        grep "Prague DEBUG.*srtt=" "${SENDER_LOG}" >> "${REPORT_FILE}"
    fi

    cat >> "${REPORT_FILE}" << EOF

================================================================================
                              分析要点
================================================================================
1. 观察带宽下降时 (15->3 mbit)，估计器是否在 2-3 秒内响应
2. 观察编码器比特率是否跟随估计器目标调整
3. 观察带宽恢复时 (3->15 mbit)，是否有过冲/振荡
4. 检查 ECN 标记是否正确触发 (CE/ECT(1)/ECT(0)/Not-ECT)

日志文件路径:
  - 带宽限制: ${BW_LIMIT_LOG}
  - Sender:   ${SENDER_LOG}
  - Receiver: ${RECEIVER_LOG}
================================================================================
EOF

    log_info "分析报告已生成: ${REPORT_FILE}"
}

# 仅限流模式: 不启动 sender/receiver，不做任何远程操作，只运行带宽限制器
run_limit_only() {
    # 日志放在脚本所在目录下的 logs/，不依赖远端项目路径
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
    LOG_DIR="${SCRIPT_DIR}/logs"
    mkdir -p "${LOG_DIR}"
    BW_LIMIT_LOG="${LOG_DIR}/bw_limit_$(date +%Y%m%d_%H%M%S).log"

    # 检查测试场景文件
    if [ ! -f "${LOCAL_BWLIMIT_DIR}/test_cases/${TEST_CASE}" ]; then
        log_error "测试场景文件不存在: ${LOCAL_BWLIMIT_DIR}/test_cases/${TEST_CASE}"
        exit 1
    fi

    L4S_MODE="L4S 模式 (HTB + DualPi2)"
    if [ "${ENABLE_L4S}" -eq 0 ]; then
        L4S_MODE="非 L4S 模式 (HTB + pfifo 尾丢)"
    fi

    echo "========================================================================"
    echo "                    限流模拟 (sender/receiver 请手动启动)"
    echo "========================================================================"
    echo "测试场景:      ${TEST_CASE}"
    echo "限流模式:      ${L4S_MODE}"
    echo "限流接口:      ${LOCAL_INTERFACE}"
    echo "日志文件:      ${BW_LIMIT_LOG}"
    echo "========================================================================"
    echo ""
    echo "请手动启动你的 sender 和 receiver，等待剧本跑完或按 Ctrl+C 停止..."
    echo ""

    # 清理旧的 qdisc 后启动带宽限制器 (需要 sudo)
    check_sudo
    sudo_cmd tc qdisc del dev "${LOCAL_INTERFACE}" root 2>/dev/null
    start_bw_limiter

    # 等待剧本跑完 (或 Ctrl+C 触发 cleanup)
    wait_for_test

    log_info "限流剧本执行完毕"
    echo "日志文件: ${BW_LIMIT_LOG}"
}

# 主函数
main() {
    # 解析命令行参数
    parse_args "$@"
    if [ "${CODEC}" = "auto" ]; then
        resolve_codec
        log_info "自动选择编码器: ${CODEC} (硬件优先, 软件回退)"
    fi

    # 仅限流模式: 跳过 sender/receiver 及远程主机的所有操作
    if [ "${LIMIT_ONLY}" -eq 1 ]; then
        run_limit_only
        exit 0
    fi

    # 完整模式需要 receiver 主机信息 (环境变量注入, 不内置默认 IP)
    if [ -z "${REMOTE_HOST}" ]; then
        log_error "完整模式需要设置 REMOTE_HOST (receiver 主机), 例如:"
        echo "  REMOTE_HOST=<receiver主机> SSH_PASS=<密码> ./$(basename "$0") --project prague"
        exit 1
    fi
    if [ -z "${SSH_PASS}" ]; then
        log_error "完整模式需要设置 SSH_PASS (receiver 主机 SSH 密码)"
        exit 1
    fi

    # 初始化日志目录 (根据 PROJECT 设置，使用本地项目路径)
    PROJECT_DIR=$(get_local_project_dir)
    LOG_DIR="${PROJECT_DIR}/test_logs"
    mkdir -p "${LOG_DIR}"
    export GST_REGISTRY="${LOG_DIR}/registry_$(date +%Y%m%d_%H%M%S).dat"

    # 初始化日志文件
    BW_LIMIT_LOG="${LOG_DIR}/bw_limit_$(date +%Y%m%d_%H%M%S).log"
    SENDER_LOG="${LOG_DIR}/sender_$(date +%Y%m%d_%H%M%S).log"
    RECEIVER_LOG="${LOG_DIR}/receiver_$(date +%Y%m%d_%H%M%S).log"

    echo ""
    print_test_info

    # 检查依赖 (不需要 sudo)
    check_dependencies

    # 清理旧进程 (清理时需要 sudo 清理 tc qdisc)
    cleanup
    sleep 1

    # 1. 启动本地 Sender (不需要 sudo)
    log_info "步骤1: 启动本地 Sender..."
    start_local_sender

    # 2. 启动远程 Receiver (不需要 sudo)
    log_info "步骤2: 启动远程 Receiver..."
    start_remote_receiver

    # 3. 等待连接建立并稳定
    log_info "步骤3: 等待 WebRTC 连接建立并稳定 (5秒)..."
    sleep 5

    # 4. 启动带宽限制器 (这里会请求 sudo)
    log_info "步骤4: 启动带宽限制器..."
    start_bw_limiter

    # 等待测试完成
    wait_for_test

    # 停止 Sender
    log_info "停止 Sender..."
    SENDER_NAME=$(get_sender_name)
    pkill -f "${SENDER_NAME}" 2>/dev/null
    sleep 1

    # 停止远程 Receiver
    log_info "停止远程 Receiver..."
    RECEIVER_NAME=$(get_receiver_name)
    sshpass -p "${SSH_PASS}" ssh -o StrictHostKeyChecking=no ${REMOTE_USER}@${REMOTE_HOST} \
        "pkill -f ${RECEIVER_NAME}" 2>/dev/null
    sleep 1

    # 停止信令反向隧道
    pkill -f "ssh -o StrictHostKeyChecking=no -o ExitOnForwardFailure=yes -f -N -R 127.0.0.1:${SENDER_PORT}" 2>/dev/null

    # 清理远程网络延迟配置 (正常结束路径也要清，否则 netem 会残留在远程主机上)
    if [ "${REMOTE_DELAY_MS}" -gt 0 ]; then
        log_info "清理远程网络延迟配置..."
        sshpass -p "${SSH_PASS}" ssh -o StrictHostKeyChecking=no ${REMOTE_USER}@${REMOTE_HOST} \
            "echo ${SSH_PASS} | sudo -S ${L4S_BWLIMIT_DIR}/remote_netem_delay.sh cleanup" 2>/dev/null
    fi

    # 生成分析报告
    generate_report

    log_info "测试完成!"
    echo ""
    echo "日志文件位置:"
    echo "  - 带宽限制: ${BW_LIMIT_LOG}"
    echo "  - Sender:   ${SENDER_LOG}"
    echo "  - Receiver: ${RECEIVER_LOG}"
    echo ""
}

# 运行主函数
main "$@"
