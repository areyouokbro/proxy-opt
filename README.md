# proxy-opt —— 代理服务器一键网络优化脚本

参考 [ylx2016/Linux-NetSpeed](https://github.com/ylx2016/Linux-NetSpeed) (tcpx.sh) 的
**bbr + fq_pie**（原菜单 21）与 **32 号全局参数优化** 逻辑，针对
**VLESS/Xray/Trojan/Hysteria/SS 等代理节点、大量用户并发接入** 场景定制的一键脚本。

> 对照关系：原脚本菜单 `21` = `enable_acceleration "fq_pie" "bbr"`；
> 菜单 `32` = `optimizing_system`（自适应内存/CPU 的 sysctl + systemd/limits + conntrack + THP）。
> 本脚本把这两步合并为**一条命令、无交互**，并做了代理场景增强。

## 一条命令部署

```bash
bash <(curl -fsSL 你的托管地址/proxy-opt.sh)
```

本地文件方式：

```bash
curl -fsSL 你的托管地址/proxy-opt.sh -o proxy-opt.sh && bash proxy-opt.sh
```

> 托管方式任选：自己 GitHub 仓库 raw 链接 / Gitee raw / 自建文件服务器均可。

## 默认行为（无参数）

1. 检查内核是否支持 BBR（≥4.9），加载 `tcp_bbr` 与 `sch_fq_pie` 模块
2. 写入 `net.ipv4.tcp_congestion_control = bbr`、`net.core.default_qdisc = fq_pie` 并**读回验证**
   （fq_pie 不可用，如 CentOS 7 老内核，自动回退 fq）
3. 按 **内存 / CPU 核心数自适应** 生成全套 sysctl（`/etc/sysctl.d/99-proxy-opt.conf`）
4. systemd drop-in + limits.conf 文件描述符优化（不覆盖用户原 system.conf）
5. conntrack 表扩容 + hashsize + 开机模块持久化
6. THP → madvise（oneshot 服务持久化）
7. 输出验证面板

## 命令行参数

| 参数 | 说明 |
|---|---|
| `--cc <算法>` | 拥塞控制算法，默认 `bbr`（bbr/bbrplus/cubic…需内核支持） |
| `--qdisc <算法>` | 队列算法，默认 `fq_pie`（不可用自动回退 `fq`） |
| `--no-opt` | 只切算法，跳过全局参数优化 |
| `--no-limits` | 跳过 systemd/limits 优化 |
| `--rps` | 网卡接收队列 < CPU 核心时自动配置 RPS |
| `--rollback` | 回滚本次优化（恢复备份、删除专属文件、清理注入行） |
| `--force` | 跳过内核版本检查强制应用 |
| `-h` | 帮助 |

示例：

```bash
bash proxy-opt.sh                    # 默认一键: bbr + fq_pie + 全局优化
bash proxy-opt.sh --qdisc fq         # 队列换 fq
bash proxy-opt.sh --no-opt           # 只切算法
bash proxy-opt.sh --rps              # 额外配置 RPS
bash proxy-opt.sh --rollback         # 回滚
```

## 代理场景增强点（相对参考脚本）

- **UDP 专项**：`udp_mem` 按内存分档、`udp_rmem/wmem_min`，适配 VLESS Reality / QUIC / Hysteria 的 UDP 流量
- **conntrack 超时**：`tcp_timeout_time_wait=60`（默认 120/5 分钟级）、`udp_timeout_stream=180`，减轻 NAT 网关压力
- **邻居表**：`neigh gc_thresh1/2/3` 按内存分档，防大并发下 "neighbor table overflow" 丢连接
- **`tcp_autocorking=0`**：关闭合包换低延迟（代理默认档，同参考脚本的"代理/转发"用途选项）
- **`netdev_budget_usecs=8000`**、默认路由网卡 **txqueuelen=10000**
- **`ip_unprivileged_port_start=80`**：允许非 root 用户运行 xray 绑低端口（不需要可删除该行）
- **可选 RPS**：单队列/少队列网卡把软中断摊到多核（`--rps`）

## 自适应分档

| 内存 | socket 上限 | somaxconn | file-max | conntrack |
|---|---|---|---|---|
| ≥8G | 64MB | 1048576 | 2097152 | 1048576 |
| 2~8G | 32MB | 65535 | 1048576 | 524288 |
| <2G | 16MB | 32768 | 524288 | 262144 |

> `netdev_max_backlog = CPU×10000`（钳制 32768~100000）、`netdev_budget = 300+CPU×20`（钳制 ≤50000）

## 继承参考脚本的关键设计

- 默认收发缓冲保持小值（262144），只抬 max —— 防高并发空闲连接吃满内存 OOM
- `tcp_no_metrics_save=1`、`tcp_slow_start_after_idle=0`、`tcp_fastopen=3`、`tcp_mtu_probing=1`
- 不写 `tcp_tw_recycle`（4.12+ 已移除）、不写 `tcp_notsent_lowat`（参考脚本新版刻意省略）
- 动态继承当前 IPv6 开关状态；开启转发时 `accept_ra` 1→2 防 SLAAC 断网
- THP → madvise + 开机 oneshot 持久化

## 安全与回滚

- 所有覆盖文件首次修改前自动备份 `*.bak-proxy-opt`
- `bash proxy-opt.sh --rollback` 一键还原
- 幂等：重复运行直接覆盖自身配置，不产生重复行

## 兼容性

- Debian 9-12 / Ubuntu 18-24 / CentOS 7-9（sysctl `-e` 兼容旧 procps）
- 内核 ≥ 4.9（BBR）；`fq_pie` 需 ≥ 4.13，不满足自动回退 `fq`
- 老内核（如 CentOS 7 3.10）请先换内核，再跑本脚本
