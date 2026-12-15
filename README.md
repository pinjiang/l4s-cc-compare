# L4S 拥塞控制生态与对比测试项目

本项目用于验证和对比 **Prague L4S** 与 **GCC/TWCC** 拥塞控制在实时视频传输中的行为，覆盖拥塞控制算法、Pion WebRTC 集成、编传联动、Linux L4S 队列、双机网络损伤模拟以及日志分析。

当前交付形态为**预编译算法库、测试程序和测试脚本**，不包含 Prague CC 或 Pion 集成的源代码。使用与测试步骤见 [TESTING.md](TESTING.md)，双机拓扑见 [architecture.html](architecture.html)。

## 项目组成

### Linux Kernel with L4S Patch — DualPi2 调度器

- 上游生态：<https://github.com/L4Steam/linux/>
- 在发送端主机的出方向限流点（egress）使用 `sch_dualpi2`，配合支持 DualPi2 的新版 `tc`/iproute2，为 L4S 流提供 DualQ Coupled AQM 和 ECN CE 标记。
- mainline Linux 从 **6.17** 起包含 DualPi2；本包提供配套 `kernel/tc` 和特定内核版本的模块备查。
- L4S 限流采用 **HTB + DualPi2**；非 L4S 对照采用 **HTB + pfifo 尾丢**，用于比较 ECN 主动反馈与丢包/时延被动感知的差异。

### Prague L4S CC Algorithm

- 上游生态：<https://github.com/L4STeam/udp_prague/>
- `lib/libprague_cc.a` 提供预编译 Prague CC 静态库，`lib/include/c_wrapper.h` 提供 C ABI。
- 接口覆盖 RTT 样本、RFC8888 反馈、ACK/ECN/丢包统计、pacing rate、packet window/burst、速率上下限和调试状态。
- 算法库已编译进 `prague_sender`，同时作为独立静态库交付，便于集成到其他 x86_64 Linux 发送端。

### Prague CC 的 Pion WebRTC 插件化集成

Prague CC 通过 **Pion WebRTC interceptor 机制**接入 RTP/RTCP 媒体链路，作为可插拔的拥塞控制算法，而不是独立运行在媒体路径之外。集成主要围绕 **Pacer、RFC8888 RTCP Report 和快速编传联动**进行定制。

#### Interceptor 插件与算法调用

- 在 Pion interceptor 链中接入发送侧拥塞控制和接收侧反馈处理，复用 Pion 的 ICE、DTLS-SRTP、RTP/RTCP 媒体连接。
- 发送侧通过 C ABI 创建并驱动 Prague CC 实例，将发送时间、接收确认、RTT 和 ECN 统计传递给算法。
- 算法输出的 pacing rate、packet window 和 packet burst 转换为实际发送调度参数，形成从协议反馈到媒体发送的闭环。

#### Pacer 发送调度优化

- 将 Pacer 的速率目标改为 Prague CC 的输出，避免仅按固定码率或编码器瞬时输出向网络灌包。
- 根据 pacing rate 控制 RTP 包发送间隔，并结合 packet window/burst 约束短时突发。
- 跟踪实际发送速率与发送队列 backlog，识别编码器输出不足等 app-limited 情况，区分应用限速与网络拥塞。

#### RFC8888 RTCP Report

- 接收端记录 RTP 包的 ECN 状态、到达顺序和到达时间，生成 **RFC8888 CCFeedback RTCP Report**。
- 报告携带接收包数、CE 标记、丢包和 RTT 样本等 Prague CC 所需信息，并通过 Pion RTCP 通道返回发送端。
- 发送端 interceptor 解析报告并更新 Prague CC，使 DualPi2 的 CE 标记能够快速反映到 pacing 和编码码率控制中。

#### 快速编传联动

- 将 Prague CC 的目标速率同时用于网络发送调度和编码器码率控制，缩短“网络反馈 → 拥塞估计 → Pacer 降速/恢复 → 编码器调码”的响应链路。
- 编码器不再独立长期维持固定目标，而是跟随网络可用码率调整，降低拥塞时的队列堆积和时延。
- Pacer 负责平滑实际发包，编码器控制媒体产出，两者协同抑制瞬时速率失配造成的 backlog。
- Prague 路径使用 RFC8888；GCC 对照路径使用 TWCC 和发送端带宽估计，两类算法可在相同视频与网络场景下比较。

控制闭环可概括为：

```text
RTP/ECN 到达 → RFC8888 CCFeedback → Prague CC 更新
                                      │
                         ┌────────────┴────────────┐
                         ▼                         ▼
                   Pacer 发包调度             编码器码率调整
                         │                         │
                         └────── RTP 视频发送 ─────┘
```

### GCC/TWCC 对照实现

- `gcc_sender` 和 `gcc_receiver` 提供基于 Pion 的 GCC/TWCC 对照路径。
- 接收端生成 TWCC 包级到达反馈，发送端根据延迟、丢包和接收速率估计可用带宽。
- GCC 算法已编译进测试二进制，不以独立静态库形式交付。

### 测试程序与 GStreamer 运行时

- `bin/` 包含 Prague 和 GCC 各自的 sender/receiver。
- 支持 VP8、VP9、H264 等编码路径；GCC 另提供 x264 生产复刻模式。
- 测试默认使用 `auto`：NVENC 和 `nvh264enc` 元素可用时选择硬件 `nvench264`，否则回退到软件 `h264`（OpenH264）；`x264` 也是软件编码。
- 当前捆绑 `libgstnvcodec.so` 提供 `nvh264enc`，sender 已使用同一元素；每次测试使用独立 GStreamer registry，避免旧缓存影响插件发现。
- `runtime/` 捆绑 GStreamer 1.26 运行库和插件，目标平台为 x86_64 Linux、glibc 2.38 及以上。
- 视频链路包含编码、RTP、ICE、DTLS-SRTP、反馈、解码和指标统计。

### 网络限流与延迟模拟

- `l4s_bwlimit/bwlimit.sh`：本机出方向动态限流，支持 L4S 和非 L4S 两种队列模式。
- `l4s_bwlimit/remote_bwlimit.sh`：远端入方向 IFB、HTB 和 netem 限流。
- `l4s_bwlimit/remote_netem_delay.sh`：远端入方向固定延迟和可选抖动。
- `l4s_bwlimit/test_cases/`：flat、imgflat、staircase、TMobile、带宽/RTT 录制曲线等测试场景。

### 测试编排与分析

- `run_pair_test.sh`：Prague/GCC 同机或双机快速测试入口。
- `test_congestion_control.sh`：原生产双机编排脚本，包含限流、延迟、日志拉取和报告生成；部分模式依赖外部项目路径。
- `plot_cc.py`：将限流、sender 和 receiver 日志绘制成速率/时延图。
- `architecture.html`：发送端、接收端、反馈路径及两处限流位置的可视化拓扑。
- [TESTING.md](TESTING.md)：运行要求、快速开始、双机测试、指标口径、静态库集成和内核适配说明。

## 交付目录

| 路径 | 内容 |
|---|---|
| `bin/` | Prague/GCC sender 与 receiver |
| `lib/` | Prague CC 静态库及 C API 头文件 |
| `runtime/` | GStreamer 运行库和插件 |
| `l4s_bwlimit/` | 限流、延迟脚本与带宽场景 |
| `kernel/` | DualPi2 配套 `tc`、内核模块及适配说明 |
| `run_pair_test.sh` | 快速双端测试编排 |
| `test_congestion_control.sh` | 完整生产测试编排 |
| `plot_cc.py` | 日志可视化 |
| `architecture.html` | 测试拓扑图 |
| `TESTING.md` | 使用、测试与集成说明 |

## 验证入口

1. 阅读 [TESTING.md](TESTING.md)，确认系统、glibc、内核和 DualPi2 环境。
2. 用 `run_pair_test.sh` 完成 Prague/GCC 媒体链路自验。
3. 在双机拓扑下加载所需带宽场景，分别执行 L4S 与非 L4S 对照。
4. 对比接收码率、pacing/估计目标、RTT、CE、丢包和编码器调码行为。

## 示例结果：Prague/L4S vs GCC20/Non-L4S

双机方波测试使用 720p30 NVENC H264，Prague 侧采用 HTB + DualPi2，GCC 侧采用 HTB + pfifo。GCC 编码器与 SendSide BWE 上限均为 20 Mbps。链路限速在 15 Mbps 和 3 Mbps 之间每 20 秒切换，不额外添加 netem 延迟。

![Prague/L4S 与 GCC20/Non-L4S 的带宽和 RTP RTT 对比](docs/images/square_l4s_prague_vs_nonl4s_gcc20_rtt.png)

图中黑色虚线为 15/3 Mbps 限速包络，灰色背景为 3 Mbps 阶段，带宽和 RTP RTT 均使用线性纵轴。Prague RTT 为 1 秒中位数形式的 `srtt`，GCC RTT 来自 TWCC 反馈计算的 RTP RTT。

| 指标 | Prague + L4S | GCC20 + Non-L4S |
|---|---:|---:|
| 15 Mbps 阶段平均接收码率 | 11.427 Mbps | 7.663 Mbps |
| 3 Mbps 阶段平均接收码率 | 2.323 Mbps | 3.461 Mbps |
| RTP RTT 平均值 | 2.569 ms | 92.598 ms |
| RTP RTT 中位数 | 1.526 ms | 32.011 ms |
| RTP RTT 最大值 | 117.528 ms | 394.035 ms |

该示例用于展示测试指标和绘图口径，属于特定双机环境下的一次测量，不代表所有网络条件下的性能结论。
