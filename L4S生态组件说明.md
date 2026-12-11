# L4S 生态组件说明

## Linux Kernel with L4S Patch — DualPi2 调度器
- 链接: [https://github.com/L4Steam/linux/]
- 进行L4S验证时，项目发送端主机的出方向（限流机 egress）需带 `sch_dualpi2` 模块; 挂载需支持 dualpi2 的 `tc`（较新版 iproute2）
- 编译使用对应的内核版本或移植sch_dualpi2到对应版本的Linux ( DualPi2在6.17版本后的Linux主分支版本上）

## Prague L4S CC Algorithm
- 链接: [https://github.com/L4STeam/udp_prague/]
- 项目预编译libprague_cc.a库来只对应代码仓

## 拥塞控制算法测试对比系统
- 说明: 拥塞控制算法一键对比测试系统（SCReAM / Prague L4S / GCC-TWCC 三选一对比）。交付物见 README + `architecture.html` 拓扑图 + `run_pair_test.sh` 一键自验/双机对比）。
