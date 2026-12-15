# l4s-cc-compare — L4S 拥塞控制算法对比测试包

Prague L4S 与 GCC/TWCC 拥塞控制的对比测试交付包。**只含二进制库 + 测试程序 + 控制脚本, 不含任何源代码。**

项目生态与组件综述见 [README.md](README.md)。

## 快速开始 (同机 loopback)

要求: x86_64 Linux, **glibc >= 2.38** (Ubuntu 24.04 / Debian 12+ / RHEL 9+), 无需安装 GStreamer。
测试默认使用 `auto`：NVENC 和 `nvh264enc` 元素可用时选择硬件 `nvench264`，否则回退到软件 `h264`（OpenH264），无 GPU 主机也可运行。
当前捆绑 `libgstnvcodec.so` 与 sender 均使用 `nvh264enc`；每次测试使用独立 GStreamer registry，避免旧缓存影响插件发现。

```bash
source runtime/env.sh
# Prague L4S 侧
./bin/prague_sender -codec h264 -v 1 &
sleep 5
./bin/prague_receiver --sender-address http://127.0.0.1:18000
# 或一键 (默认 auto: 硬件优先, 软件回退):
./run_pair_test.sh --project prague --duration 30
./run_pair_test.sh --project gcc --duration 30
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

PragueCCHandle cc = PragueCC_New();
PragueCC_SetMaxRate(cc, 10000000);  // 最大速率, bps

uint64_t pacing_rate;
uint64_t packet_size;
int32_t packet_window;
int32_t packet_burst;
PragueCC_GetCCInfo(cc, &pacing_rate, &packet_window, &packet_burst, &packet_size);

PragueCC_Delete(cc);
```

RFC8888、RTT 和 ACK/ECN 样本分别通过 `PragueCC_RFC8888Received`、`PragueCC_PacketReceived`、`PragueCC_ACKReceived` 传入，接口定义以 `lib/include/c_wrapper.h` 为准。
`libprague_cc.a` 无 GStreamer 依赖, 可移植到任意 x86_64 Linux (g++ -std=c++11 编译)。
GCC 侧算法 (pion interceptor GCC) 已编译进 `gcc_sender`/`gcc_receiver` 二进制, 不以库形式交付。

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
- 模块原件 `kernel/sch_dualpi2.ko.zst` (vermagic 7.0.0-44-generic) 仅供同版本内核直接 insmod 备查;
  其他内核版本 `sudo apt install linux-modules-$(uname -r)` 即得同一 mainline 模块
