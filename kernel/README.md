# kernel/ — dualpi2 配套（tc 二进制 + 内核模块）

`l4s_bwlimit/` L4S 限流模式（`bwlimit.sh` / `test_congestion_control.sh --l4s`）需要的
dualpi2 qdisc 配套内核件：tc 用户态工具 + 内核模块，使包在 Ubuntu 24.04 上可独立搭出
dualpi2 队列，不依赖原限流机的自编译 iproute2。

## 文件清单

| 文件 | 说明 |
|---|---|
| `tc` | iproute2 **6.19.0** 二进制（x86_64，动态链接，仅依赖 libc/libm）。系统 tc 版本低于 6.17（如 24.04 出厂 6.1.0、22.04 的 5.x）时，dualpi2 参数解析不全，用本文件 |
| `sch_dualpi2.ko.zst` | 内核模块原件（zstd 压缩，12KB），**mainline 版**（Nokia/L4S 作者组: Tilmans/Stein/Albisser/Chang/De Schepper，IETF RFC9332 DualQ Coupled AQM 参考实现）。取自 Ubuntu 24.04 HWE 内核 `7.0.0-44-generic` |

## Ubuntu 24.04 适配性（已验证）

**前提：dualpi2 的合入版本。** dualpi2 于 2025-07-24 合入 mainline
（commit 系列 `20250722095915.24485-*`，Jakub Kicinski 签入），**首个发布内核 = Linux 6.17**
（已核实：git tag v6.16 无 `net/sched/sch_dualpi2.c`，v6.17 起有）。

由此，Ubuntu 24.04 的适配边界是：

| 内核 | 是否带 sch_dualpi2 |
|---|---|
| 24.04 出厂 6.8.x-generic | **不带**（6.8 < 6.17）。装 HWE 内核升级：`sudo apt install linux-generic-hwe-24.04` 并重启 |
| hwe-24.04 口袋 7.0.x-generic | **带**（已验证：Ubuntu 24.04.4 LTS + 7.0.0-44-generic，`linux-image-generic-hwe-24.04`，模块文件在 `/lib/modules/7.0.0-44-generic/kernel/net/sched/sch_dualpi2.ko.zst`） |
| 本包 .ko 直接 insmod | **仅** kernel = 7.0.0-44-generic（vermagic: `7.0.0-44-generic SMP preempt mod_unload modversions`）；其他版本用 `sudo apt install linux-modules-$(uname -r)` 取同版本模块 |

**tc 二进制**：构建于 Ubuntu 24.04（glibc 2.39，x86_64），动态链接仅 `libc.so.6`/`libm.so.6`。
Ubuntu 24.04 任意 x86_64 机器可直接运行（`chmod +x tc && ./tc -V` → `iproute2-6.19.0`）；
glibc 更新的系统向后兼容。

## 能力边界（实测，勿混淆）

- **支持** mainline dualpi2 全部运行时参数（tc 6.19.0 usage 实测）:
  `limit / memlimit / target / tupdate / alpha / beta / step_thresh / min_qlen_step /
  coupling_factor / drop_on_overload / drop_enqueue / classic_protection / max_rtt /
  typical_rtt / split_gso`
- **不支持 `l4s_rate` 等 L4S 扩展参数**：那是 L4Steam 内核 fork 的参数，不在 mainline
  （本 tc 实测报 `What is "l4s_rate"?`；7.0.0-44 内核模块 strings 亦无该符号）。
  L4S 行为由 mainline 语义提供：ECT(1)/CE 包进 L-queue，队列深度超过 step 阈值
  （`step_thresh`，默认约 1ms 量级）即做 step 式 ECN 标记（CE），默认不独立丢弃。
- 生产 L4S 限流机若使用 L4Steam fork 内核 + `l4s_rate`，需该 fork 自己的内核与 tc，本包件为 mainline 口径。

## 用法

```bash
# 1. 确认模块（hwe-24.04 内核自带, 一般已可加载）
sudo modprobe sch_dualpi2 && lsmod | grep dualpi2

# 2. 手动挂 dualpi2（示例: 15ms 目标延迟, 1 包即开始 step 标记）
sudo ./kernel/tc qdisc add dev <IFACE> root handle 1: dualpi2 target 15000 min_qlen_step 1
sudo ./kernel/tc -s qdisc show dev <IFACE>      # 查看统计
sudo ./kernel/tc qdisc del dev <IFACE> root     # 清理

# 3. 与包内 L4S 编排脚本联动: 覆盖默认 TC_CMD (原指向限流机本地 iproute2)
TC_CMD=$(pwd)/kernel/tc ./test_congestion_control.sh --l4s <其他参数>
# 可选放宽 step 阈值: DUALPI2_STEP_THRESH= / DUALPI2_MIN_QLEN_STEP=
```

验证记录（2026-12-11，Ubuntu 24.04.4 LTS，kernel 7.0.0-44-generic）:
- `tc -V` = iproute2-6.19.0；`tc qdisc add ... dualpi2` 被识别，usage 含完整 mainline 参数集
- `l4s_rate` 被拒（`What is "l4s_rate"?`）
- 同机系统 tc 6.1.0 可挂默认参数 dualpi2（此前轮次已验证：ECT(1) 打标正常、灌压 CE 100%、L-queue 不丢包只标记）
