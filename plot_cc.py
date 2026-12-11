#!/usr/bin/env python3
"""从 webrtc-gcc-remote 测试日志画 限流 vs GCC 评估速率/实际发送速率/接收码率 vs RTT/帧时延 对比图。

上: 速率面板 (HTB 限流、GCC target、BitrateMeter 实际发送、Receiver 接收)
下: 时延面板 (RTT ICE/RRI 左轴, FRAME-LAT 帧级端到端 med/p90 右轴)

用法: plot_cc.py <bw_limit.log> <sender.log> <receiver.log> <out.png>

改编自 prague_cc/test_logs/plot_cc.py: sender/receiver 日志格式不同
(GCC target / GCC-RTT / RECV throughput / FRAME-LAT), bw_limit 日志格式两边一致。
"""
import re
import sys
from datetime import datetime

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager

# 注册系统 CJK 字体 (matplotlib 默认索引不到 .ttc)
for f in ("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
          "/usr/share/fonts/truetype/arphic/uming.ttc"):
    try:
        font_manager.fontManager.addfont(f)
    except Exception:
        pass
_cjk = [n for n in ("Noto Sans CJK JP", "Noto Sans CJK SC", "AR PL UMing CN")
        if any(n == f.name for f in font_manager.fontManager.ttflist)]
plt.rcParams["font.family"] = (_cjk or ["sans-serif"]) + ["DejaVu Sans"]
plt.rcParams["axes.unicode_minus"] = False

BW_RE = re.compile(r"\[(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2})[^\]]*\] (?:L4S HTB )?Rate: ([\d.]+)mbit")
# [17:22:26.689] [GCC] target=2100000 bps (2.10 Mbps)
TGT_RE = re.compile(r"\[(\d{2}:\d{2}:\d{2}\.\d+)\] \[GCC\] target=\d+ bps \(([\d.]+) Mbps\)")
# [17:22:26.502] [GCC-RTT] tgt=2.00Mbps act=0.00Mbps rtt=0.0ms rri=0.0ms ...
RTT_RE = re.compile(r"\[(\d{2}:\d{2}:\d{2}\.\d+)\] \[GCC-RTT\].*? rtt=([\d.]+)ms")
# rri = remote-inbound-rtp-stream RTT (RTCP SR/RR LSR/DLSR), 生产监控同款指标
RRI_RE = re.compile(r"\[(\d{2}:\d{2}:\d{2}\.\d+)\] \[GCC-RTT\].*? rri=([\d.]+)ms")
# act = 实际发送速率 (BitrateMeter 编码器出口实测), 与 RTT 同一行解析
ACT_RE = re.compile(r"\[(\d{2}:\d{2}:\d{2}\.\d+)\] \[GCC-RTT\].*? act=([\d.]+)Mbps")
# [12:06:31.132] [FRAME-LAT] n=30 total=50.9/53.5 enc=... ms (med/p90)
FLAT_RE = re.compile(r"\[(\d{2}:\d{2}:\d{2}\.\d+)\] \[FRAME-LAT\] n=\d+ total=([\d.]+|-)/([\d.]+|-)")
# [17:22:27.507] [RECV] throughput=8436 bps (0.01 Mbps)
RECV_RE = re.compile(r"\[(\d{2}:\d{2}:\d{2}\.\d+)\] \[RECV\] throughput=\d+ bps \(([\d.]+) Mbps\)")

DATE = "1970-01-01"  # 占位, 实际从 bw 日志第一条记录提取 (见 main)


def ts(s):
    return datetime.strptime(f"{DATE} {s}", "%Y-%m-%d %H:%M:%S.%f" if "." in s else "%Y-%m-%d %H:%M:%S")


def main():
    global DATE
    bw_log, sender_log, receiver_log, out_png = sys.argv[1:5]

    bw_t, bw_r = [], []
    for line in open(bw_log, errors="replace"):
        m = BW_RE.search(line)
        if m:
            if DATE == "1970-01-01":
                DATE = m.group(1)  # 用日志里的真实日期
            bw_t.append(ts(m.group(2)))
            bw_r.append(float(m.group(3)))

    tgt_t, tgt_r, rtt_t, rtt_v = [], [], [], []
    rri_t, rri_v = [], []
    act_t, act_r = [], []
    flat_t, flat_med, flat_p90 = [], [], []
    for line in open(sender_log, errors="replace"):
        m = TGT_RE.search(line)
        if m:
            tgt_t.append(ts(m.group(1)))
            tgt_r.append(float(m.group(2)))
            continue
        m = RTT_RE.search(line)
        if m:
            rtt_t.append(ts(m.group(1)))
            rtt_v.append(float(m.group(2)))  # 已是 ms
            m2 = RRI_RE.search(line)
            if m2:
                rri_t.append(ts(m2.group(1)))
                rri_v.append(float(m2.group(2)))
            m3 = ACT_RE.search(line)
            if m3:
                act_t.append(ts(m3.group(1)))
                act_r.append(float(m3.group(2)))
            continue
        m = FLAT_RE.search(line)
        if m and m.group(2) != "-":
            flat_t.append(ts(m.group(1)))
            flat_med.append(float(m.group(2)))
            flat_p90.append(float(m.group(3)) if m.group(3) != "-" else float("nan"))

    recv_t, recv_r = [], []
    for line in open(receiver_log, errors="replace"):
        m = RECV_RE.search(line)
        if m:
            recv_t.append(ts(m.group(1)))
            recv_r.append(float(m.group(2)))

    if not (tgt_t and rtt_t):
        sys.exit(f"数据不足: bw={len(bw_t)} tgt={len(tgt_t)} rtt={len(rtt_t)}")

    # 限流阶梯线: 把最后一段延长到数据末尾, 否则 flat 场景 (单点) 画不出线
    t_end = max([t[-1] for t in (tgt_t, rtt_t, recv_t, rri_t, act_t, flat_t) if t])
    if bw_t:
        if bw_t[-1] < t_end:
            bw_t.append(t_end)
            bw_r.append(bw_r[-1])

    fig, (ax1, ax2) = plt.subplots(2, 1, figsize=(14, 9), sharex=True,
                                   gridspec_kw={"height_ratios": [2, 1]})

    # 面板1: 限流 vs 速率
    ax1.step(bw_t, bw_r, where="post", color="black", linewidth=2,
             label="HTB 链路限流 (mbit)")
    ax1.plot(tgt_t, tgt_r, color="tab:blue", linewidth=1.2,
             label="GCC target bitrate (Mbps)")
    if act_t:
        ax1.plot(act_t, act_r, color="tab:purple", linewidth=1.2, alpha=0.8,
                 label="实际发送速率 (Mbps, BitrateMeter)")
    if recv_t:
        ax1.plot(recv_t, recv_r, color="tab:green", linewidth=1.2, alpha=0.8,
                 label="Receiver 接收码率 (Mbps)")
    ax1.set_ylabel("速率 (Mbps)")
    ax1.set_title("L4S 限流 vs GCC/TWCC 评估速率 vs 发送/接收码率")
    ax1.legend(loc="upper right")
    ax1.grid(True, alpha=0.3)

    # 面板2: RTT (ICE=链路层, RRI=RTCP SR/RR) + 帧级端到端时延 (med/p90), 只画原始值。
    # 帧时延在限流期会堆积到秒级, 和 RTT 量纲差太大, 放右轴避免压扁 RTT 曲线。
    ax2.plot(rtt_t, rtt_v, color="tab:red", linewidth=1.2,
             label="RTT ICE/STUN (ms, 链路)")
    if rri_v and any(v > 0 for v in rri_v):
        ax2.plot(rri_t, rri_v, color="tab:orange", linewidth=1.4, linestyle="--",
                 label="RTT remote-inbound (ms, RTCP SR/RR)")
    ax2.set_ylabel("RTT (ms)")
    lines1, labels1 = ax2.get_legend_handles_labels()
    if flat_t:
        ax3 = ax2.twinx()
        ax3.plot(flat_t, flat_med, color="tab:cyan", linewidth=1.4,
                 label="帧时延 total med (ms)")
        ax3.plot(flat_t, flat_p90, color="tab:cyan", linewidth=1.2, linestyle="--", alpha=0.7,
                 label="帧时延 total p90 (ms)")
        ax3.set_ylabel("帧时延 (ms)", color="tab:cyan")
        ax3.tick_params(axis="y", labelcolor="tab:cyan")
        lines2, labels2 = ax3.get_legend_handles_labels()
        lines1 += lines2
        labels1 += labels2
    ax2.set_xlabel("时间")
    ax2.set_title("时延 (RTT 链路层 + 帧级端到端)")
    ax2.legend(lines1, labels1, loc="upper right")
    ax2.grid(True, alpha=0.3)

    fig.autofmt_xdate()
    fig.tight_layout()
    fig.savefig(out_png, dpi=120)
    print(f"saved: {out_png}")
    print(f"points: bw={len(bw_t)} tgt={len(tgt_t)} act={len(act_t)} rtt={len(rtt_t)} rri={len(rri_t)} recv={len(recv_t)} flat={len(flat_t)}")


if __name__ == "__main__":
    main()
