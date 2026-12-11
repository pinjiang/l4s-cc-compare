# l4s-cc-compare — L4S 拥塞控制算法对比测试包

Prague L4S 与 GCC/TWCC 拥塞控制的对比测试交付包。**只含二进制库 + 测试程序 + 控制脚本, 不含任何源代码。**

## 目录结构

```
l4s-cc-compare/
├── README.md                  # 本文件
├── architecture.html          # 测试拓扑架构图 (浏览器打开: 发送端/接收端/两处限速位置)
├── run_pair_test.sh           # 一键对比测试 (同机 loopback 或 --remote 双机, 自包含)
├── test_congestion_control.sh # 原生产双机编排脚本 (scream/prague/gcc 三项目; 主机/密码用环境变量注入, 见「待补文件」)
├── plot_cc.py                 # 日志画图 (bw_limit/sender/receiver 日志 → PNG)
├── bin/                       # 4 个测试程序 (x86_64 Linux, glibc>=2.34)
│   ├── prague_sender          # Prague L4S 发送端 (内含编译好的 Prague CC, 非源码)
│   ├── prague_receiver        # Prague L4S 接收端 (RFC8888 ECN feedback)
│   ├── gcc_sender             # GCC/TWCC 发送端 (pion GCC, 生产复刻配置)
│   └── gcc_receiver           # GCC/TWCC 接收端 (TWCC feedback)
├── lib/                       # Prague CC 二进制库 (供集成, 无源码)
│   ├── libprague_cc.a         # C/C++ 静态库, 31 个导出符号, 入口 PragueCC_New
│   └── include/c_wrapper.h    # C API 头 (PragueCC_New/Update/PacingRate 等)
├── runtime/                   # 捆绑 GStreamer 1.26 运行时 (212 插件 + 72 核心库 + plugin-scanner)
│   ├── env.sh                 # source 它即可 (设 LD_LIBRARY_PATH/GST_PLUGIN_*)
│   ├── lib/                   # libgstreamer/gstbase/gstapp/glib/gobject + vpx/openh264/x264/srtp/nice...
│   ├── gstreamer-1.0/         # 201 个 GST 插件 (vp8enc/vp9enc/x264enc/openh264enc/rtp*/decodebin...)
│   └── libexec/gst-plugin-scanner
├── l4s_bwlimit/               # 带宽限制资产 (双机 tc 限流拓扑用)
│   ├── test_cases/*.csv       # 带宽曲线场景 (flat/imgflat/staircase/TMobile/bw_rtt_pc 等 39 个)
│   ├── remote_netem_delay.sh  # 远端入方向延迟 (netem, 可 --slot-dist 抖动)
│   └── remote_bwlimit.sh      # 远端入方向限速 (ifb0 + HTB + netem)
└── kernel/                    # dualpi2 配套 (L4S 限流模式用, 见 kernel/README.md)
    ├── tc                     # iproute2 6.19.0, 系统 tc < 6.17 时用它配 dualpi2 (Ubuntu 24.04 x86_64 直接可跑)
    ├── sch_dualpi2.ko.zst     # mainline dualpi2 内核模块 (kernel 7.0.0-44-generic, Ubuntu 24.04 HWE)
    └── README.md              # 适配性/参数边界/用法 (含 dualpi2 需 Linux>=6.17 内核的说明)
```

## 快速开始 (同机 loopback)

要求: x86_64 Linux, **glibc >= 2.38** (Ubuntu 24.04 / Debian 12+ / RHEL 9+), 无需安装 GStreamer。

```bash
source runtime/env.sh
# Prague L4S 侧
./bin/prague_sender -codec vp8 -v 1 &
sleep 5
./bin/prague_receiver --sender-address http://127.0.0.1:18000
# 或一键:
./run_pair_test.sh --project prague --codec vp8 --duration 30
./run_pair_test.sh --project gcc --codec h264 --duration 30
```

`run_pair_test.sh` 自动: source 运行时 → 起 sender → 起 receiver → 跑 N 秒 → 打印双方摘要
(ICE 状态 / SSRC / PACER-RATE / Receiver Bitrate / CCFeedback 计数), 日志存 `test_logs/<时间戳>/`。

跨机双机模式 (receiver 在远端): `./run_pair_test.sh --project prague --remote <host>`
(需 `sshpass`, 设 `SSH_PASS`/`SSH_USER`; 自动建信令反向隧道 127.0.0.1:18000)。

## 双机 tc 限流对比 (L4S vs 非 L4S)

`l4s_bwlimit/` 是接收端侧限流资产。完整双机拓扑的编排脚本 (本机 L4S `bwlimit.sh` + dualpi2 tc)
依赖实验室内网机器, 见「待补文件」。已含部分:

```bash
# 远端 (receiver 机) 入方向延迟 + 限速, 例: 10ms 延迟
sudo ./l4s_bwlimit/remote_netem_delay.sh 10 <网卡名> --daemon
# 远端按带宽曲线限速
sudo ./l4s_bwlimit/remote_bwlimit.sh l4s_bwlimit/test_cases/flat_20m_90s.csv 10
# 清理
sudo ./l4s_bwlimit/remote_netem_delay.sh cleanup
```

## Prague CC 静态库集成 (lib/)

```c
#include "c_wrapper.h"
PragueCC* cc = PragueCC_New();          // 创建
PragueCC_Update(cc, /*...*/);           // 喂入到达/反馈样本
int64_t pacing = PragueCC_PacingRate(cc);  // 取 pacing 目标 (bps)
PragueCC_Free(cc);
```

`libprague_cc.a` 无 GStreamer 依赖, 可移植到任意 x86_64 Linux (g++ -std=c++11 编译)。
GCC 侧算法 (pion interceptor GCC) 已编译进 `gcc_sender`/`gcc_receiver` 二进制, 不以库形式交付。

## 二进制构建环境 (复现/排障用, 运行方无需)

- 构建机: Ubuntu 24.04 (x86_64, gcc 13.3, glibc 2.39), Go 1.24.3, GStreamer 1.26.0 (gstreamer-full, 已启用 vpx/x264/openh264)
- 二进制: Go 1.24.3 + cgo 链接 GStreamer 1.26; `bin/` 全部动态链 `runtime/lib`
- 验证记录 (2026-12-09/10, 构建机同环境, 干净环境 `env -i` + 仅 source 包内 env.sh, 含双机系统库清理后复验):
  - prague loopback: ICE connected, SSRC 正常, pacer 慢启动 0.39→9.70 Mbps, receiver 解码 575 包, CCFeedback 1387 条, 0 panic
- 2026-12-10 二进制更新: ICE 的 STUN 由原实验网地址改为公网 `stun:stun.l.google.com:19302`,
  gcc_receiver 默认 sender 地址改为 `http://127.0.0.1:18000` (跨机用 `--sender-address` 指定);
  包内已不含任何实验局域网地址 (已用 strings 全量核对)

## 指标口径说明

- sender `PACER-RATE`: 实际发送速率 (app-limited 时受编码器 CBR 约束) vs CC pacing 目标
- receiver `Receiver Bitrate`: 收到的 RTP payload 吞吐, 不含 RTP/UDP/IP/SRTP/TWCC/RTCP/重传开销
- `Packets=0` 的 CCFeedback 行是 receiver 计数口径常态, 以 Receiver Bitrate 行为准

## 内核 qdisc 说明 (dualpi2 配套件已含, 见 kernel/)

dualpi2 是限流机上的内核 qdisc 环境配置, 不是应用运行时依赖:
- `run_pair_test.sh` loopback 自验不走任何 qdisc, 自验无需 dualpi2
- **Ubuntu 24.04 可用性**: dualpi2 于 2025-07-24 合入 mainline, **首个发布内核 = Linux 6.17**。
  24.04 出厂 6.8.x 内核不带该模块, 需 HWE 内核 (hwe-24.04 口袋 7.0.x, 已验证 7.0.0-44-generic 可用):
  `sudo apt install linux-generic-hwe-24.04 && 重启`, 然后 `sudo modprobe sch_dualpi2`
- **tc 配套**: `kernel/tc` = iproute2 6.19.0 (Ubuntu 24.04 x86_64 直接可跑, 仅依赖 libc/libm),
  支持 dualpi2 全部 mainline 运行时参数 (`target/step_thresh/min_qlen_step/...`);
  **不支持** L4Steam fork 的 `l4s_rate` 参数 (mainline 无此参数, 边界详见 kernel/README.md)
- `test_congestion_control.sh --l4s` 默认 TC_CMD 指向原限流机本地 iproute2, 用本包配套时覆盖:
  `TC_CMD=$(pwd)/kernel/tc ./test_congestion_control.sh --l4s ...`
- 模块原件 `kernel/sch_dualpi2.ko.zst` (vermagic 7.0.0-44-generic) 仅供同版本内核直接 insmod 备查;
  其他内核版本 `sudo apt install linux-modules-$(uname -r)` 即得同一 mainline 模块
- 验证机 (Ubuntu 24.04, kernel 7.0.0-44-generic): dualpi2 已验证 ECT(1) 打标/灌压 CE 100%/L-queue 不丢包

## 待补文件 (原实验网 sender 机独占, 打包机不可达)

| 文件 | 用途 | 原位置 (原 sender 机) |
|---|---|---|
| `l4s_bwlimit/bwlimit.sh` | 本机 L4S (dualpi2) / 非 L4S (HTB 尾丢) 出方向限流, 读 test_cases csv | `~/l4s_setup/.../l4s_bwlimit/bwlimit.sh` |
| ~~dualpi2 版 `tc` (iproute2 >=6.17)~~ | **已由 `kernel/tc` (6.19.0) 覆盖**, `TC_CMD=` 指向它即可 | `~/l4s_setup/iproute2/tc/tc` |
| `test_cases/flat_5mbps_3min.csv` 等 3min 长场景 | README 示例命令用的场景 | `~/l4s_setup/.../l4s_bwlimit/test_cases/` |

补法: 从原 sender 机拷贝到 `l4s_bwlimit/` 下同名位置即可 (脚本通过 `SCRIPT_DIR` 相对定位)。
已含的 39 个 test_cases 可直接用于 `remote_bwlimit.sh` / `remote_netem_delay.sh`。

## 不交付的内容

- prague_cc 仓库源码 (pkg/、internal/、examples/、go.mod)
- pion-webrtc-l4s 的 Go 源码、go.mod/go.sum、local_patches/ (pion interceptor 补丁副本)
- 算法以二进制 + 静态库形式交付; 集成用 `c_wrapper.h` C API
