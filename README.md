# proxy-opt 🚀

<p align="center">
  <b>代理服务器一键网络优化脚本 —— bbr + fq_pie + 全局参数优化</b>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-Linux-blue" alt="platform">
  <img src="https://img.shields.io/badge/Kernel-%E2%89%A5%204.9-brightgreen" alt="kernel">
  <img src="https://img.shields.io/badge/Debian-Ubuntu-CentOS-orange" alt="distro">
  <img src="https://img.shields.io/badge/Interactive-none!-ff69b4" alt="non-interactive">
</p>

面向 **VLESS / Xray / Trojan / Hysteria / SS 等代理节点** 的一键网络优化脚本。
参考 [ylx2016/Linux-NetSpeed](https://github.com/ylx2016/Linux-NetSpeed)（tcpx.sh）的
**bbr + fq_pie**（原菜单 `21`）与 **32 号全局参数优化** 逻辑重写，合并为**一条命令、无交互**，
并对代理场景做了增强。

## 📖 目录

- [特性](#-特性)
- [快速开始](#-快速开始)
- [命令行参数](#-命令行参数)
- [优化内容](#-优化内容)
- [自适应分档](#-自适应分档)
- [回滚与安全](#-回滚与安全)
- [FAQ](#-faq)
- [兼容性](#-兼容性)
- [致谢](#-致谢)

## ✨ 特性

- ✅ **一条命令**完成 bbr + fq_pie 切换和全局参数优化，全程无交互，适合批量部署
- ✅ **读回验证**：写入后立即校验 `tcp_congestion_control` / `default_qdisc` 真实生效，静默失败会报错
- ✅ **按内存/CPU 自适应**分档调参，小机不虚高、大机不吃满
- ✅ **代理场景增强**：UDP 缓冲、conntrack 扩容与超时、邻居表、低延迟合包策略
- ✅ **自动回退**：fq_pie 不可用（如 CentOS 7 老内核）自动降级 `fq`
- ✅ **安全可回滚**：所有改动先备份，`--rollback` 一键还原
- ✅ **幂等**：重复运行只覆盖自身配置，不产生重复行

## 🚀 快速开始

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/areyouokbro/proxy-opt/master/proxy-opt.sh)
```

或先下载后执行：

```bash
curl -fsSL https://raw.githubusercontent.com/areyouokbro/proxy-opt/master/proxy-opt.sh -o proxy-opt.sh
chmod +x proxy-opt.sh && ./proxy-opt.sh
```

执行完毕后会输出验证面板：

```
============================================================
  代理服务器网络优化完成 ✓
============================================================
  拥塞控制算法   : bbr
  队列算法       : fq_pie
  BBR 已启用     : 是
  TCP FastOpen   : 3
  somaxconn      : 65535
  file-max       : 1048576
  UDP 缓冲上限   : 262144 524288 1048576
  conntrack 上限 : 524288
  IPv6 转发      : 1
============================================================
```

> ⚠️ 建议优化完成后执行 `reboot`，让文件描述符限制等重启级参数完全生效。

## 🔧 命令行参数

| 参数 | 说明 |
|---|---|
| `--cc <算法>` | 拥塞控制算法，默认 `bbr`（bbr / bbrplus / cubic…，需内核支持） |
| `--qdisc <算法>` | 队列算法，默认 `fq_pie`（不可用自动回退 `fq`） |
| `--no-opt` | 只切换加速算法，跳过全局参数优化 |
| `--no-limits` | 跳过 systemd / limits 文件描述符优化 |
| `--rps` | 网卡接收队列 < CPU 核心时，自动配置 RPS 软中断摊核 |
| `--rollback` | 回滚本次优化（恢复备份、删除专属文件、清理注入行） |
| `--force` | 跳过内核版本检查强制应用 |
| `-h, --help` | 显示帮助 |

常用组合：

```bash
RAW='https://raw.githubusercontent.com/areyouokbro/proxy-opt/master/proxy-opt.sh'

# 默认一键：bbr + fq_pie + 全局优化
bash <(curl -fsSL $RAW)

# 指定算法：换用 bbrplus + fq（需内核已支持 bbrplus）
bash <(curl -fsSL $RAW) --cc bbrplus --qdisc fq

# 完整组合：显式算法 + RPS 软中断摊核 + 全套优化
bash <(curl -fsSL $RAW) --cc bbr --qdisc fq_pie --rps

# 只调系统参数，跳过 systemd/limits 文件描述符优化（容器内建议）
bash <(curl -fsSL $RAW) --no-limits

# 只切算法，不动任何系统参数
bash <(curl -fsSL $RAW) --no-opt

# 批量部署：遍历代理节点一键执行（需已配 ssh 免密登录）
for ip in 1.2.3.4 5.6.7.8; do
  ssh root@$ip "bash <(curl -fsSL $RAW)"
done

# 老内核强行试跑（仅调试用，不推荐生产）
bash <(curl -fsSL $RAW) --force

# 回滚本次优化
bash proxy-opt.sh --rollback
```

## 📋 优化内容

脚本统一写入 `/etc/sysctl.d/99-proxy-opt.conf`，按用途分类：

### 加速算法

| 参数 | 值 |
|---|---|
| `net.ipv4.tcp_congestion_control` | `bbr` |
| `net.core.default_qdisc` | `fq_pie`（回退 `fq`） |

### 连接与队列

| 参数 | 值 | 说明 |
|---|---|---|
| `net.core.somaxconn` | 按档位 | 监听队列上限 |
| `net.core.netdev_max_backlog` | CPU×10000 | 网卡积压，钳制 32768~100000 |
| `net.core.netdev_budget` / `_usecs` | CPU×20+300 / 8000 | 软中断预算 |
| `net.ipv4.tcp_max_syn_backlog` | 按档位 | SYN 半连接队列 |
| `net.ipv4.tcp_syncookies` | `1` | 抗 SYN 洪水 |
| `net.ipv4.tcp_synack_retries` | `2` | 弱网可达性与抗洪水折中 |

### TCP 吞吐与延迟

| 参数 | 值 | 说明 |
|---|---|---|
| `net.ipv4.tcp_rmem` / `tcp_wmem` | `4096 131072 <档位>` | 缓冲自适应 |
| `net.core.rmem_default` / `wmem_default` | `262144` | **保持小值防 OOM**，只抬 max |
| `net.ipv4.tcp_mtu_probing` | `1` | MTU 黑洞探测 |
| `net.ipv4.tcp_slow_start_after_idle` | `0` | 空闲后不重置 cwnd |
| `net.ipv4.tcp_autocorking` | `0` | **关闭合包换低延迟**（代理档） |
| `net.ipv4.tcp_no_metrics_save` | `1` | 不缓存坏指标拖累新连接 |
| `net.ipv4.tcp_fastopen` | `3` | TFO 客户端+服务端 |
| `net.ipv4.tcp_ecn` | `1`（+fallback） | ECN 开启且可回退 |
| `net.ipv4.ip_local_port_range` | `1024 65535` | 出向端口池拉满 |

### UDP（VLESS Reality / QUIC / Hysteria）

| 参数 | 值 |
|---|---|
| `net.ipv4.udp_mem` | 按内存分档 |
| `net.ipv4.udp_rmem_min` / `udp_wmem_min` | `8192` |

### 连接追踪与邻居表（防 NAT 表打满丢连接）

| 参数 | 值 | 说明 |
|---|---|---|
| `net.netfilter.nf_conntrack_max` | 按档位 | + hashsize=max/4 持久化 |
| `net.netfilter.nf_conntrack_tcp_timeout_time_wait` | `60` | 默认 120s，减轻 NAT 压力 |
| `net.netfilter.nf_conntrack_udp_timeout_stream` | `180` | UDP 流保持 |
| `net.ipv4.neigh.default.gc_thresh1/2/3` | 按档位 | 防 neighbor table overflow |

### 连接回收与转发

| 参数 | 值 |
|---|---|
| `net.ipv4.tcp_fin_timeout` | `15` |
| `net.ipv4.tcp_max_tw_buckets` | `55000`（+`tw_reuse=1`） |
| `net.ipv4.tcp_keepalive_time/intvl/probes` | `600 / 15 / 2`（代理长连接友好） |
| `net.ipv4.ip_forward` / `conf.*.forwarding` | `1`（v4/v6 全开，兼容 Docker/WireGuard） |
| `net.ipv4.ip_unprivileged_port_start` | `80`（非 root 跑 xray 可绑低端口） |

### 系统资源

| 项目 | 内容 |
|---|---|
| systemd drop-in | `DefaultLimitNOFILE` / `NPROC` / `TasksMax` / 关闭 core dump（防核心转储泄露私钥撑爆磁盘） |
| `/etc/security/limits.conf` | `nofile` / `nproc`（带标记行，回滚可清理） |
| THP | `madvise` + 开机 oneshot 服务（防 Redis/DB 等延迟敏感服务卡顿） |
| 网卡 `txqueuelen` | 默认路由网卡提升至 `10000` |

> 刻意**不写**的项：`tcp_tw_recycle`（内核 4.12+ 已移除）、`tcp_notsent_lowat`（参考脚本新版刻意省略，避免额外 syscall 开销）。

## 📊 自适应分档

| 内存 | socket 缓冲上限 | somaxconn | file-max | conntrack |
|---|---|---|---|---|
| ≥ 8G | 64MB | 1048576 | 2097152 | 1048576 |
| 2G ~ 8G | 32MB | 65535 | 1048576 | 524288 |
| < 2G | 16MB | 32768 | 524288 | 262144 |

## 🔄 回滚与安全

- 所有覆盖文件首次修改前自动备份为 `*.bak-proxy-opt`
- `bash proxy-opt.sh --rollback` 一键还原（恢复备份、删除专属文件、清理 limits/profile 注入行）
- 已写入内核的运行值需重启后完全恢复默认
- 动态继承当前 IPv6 开关状态；开启转发时 `accept_ra` 1→2 防 SLAAC 断网

## ❓ FAQ

**Q: 老内核（CentOS 7 3.10 等）能用吗？**
A: BBR 需要内核 ≥ 4.9。脚本会明确报错提示，不会静默失败。请先换内核（可用 ylx2016/Linux-NetSpeed 安装新内核）再执行。

**Q: 跑完必须重启吗？**
A: sysctl 类参数即时生效；文件描述符限制（systemd/limits）、部分模块参数建议 `reboot` 完全生效。

**Q: 会影响 Docker / WireGuard / Tailscale 吗？**
A: 不影响。转发默认全开且兼容这些场景；IPv6 开关状态动态继承，不会擅自改动。

**Q: 可以重复执行吗？**
A: 可以，脚本幂等，重复运行只覆盖自己的配置文件。

**Q: 和 tcpx.sh 能共存吗？**
A: 两者都会写 sysctl 配置。本脚本写入 `99-proxy-opt.conf` 并清理旧算法行，建议二选一使用，避免参数互相覆盖。

## 🖥 兼容性

- **发行版**：Debian 9-12 / Ubuntu 18-24 / CentOS 7-9
- **内核**：≥ 4.9（BBR）；`fq_pie` 需 ≥ 4.13，不满足自动回退 `fq`
- **依赖**：仅需 `bash`、`awk`、`sed`、`grep`、`modprobe`、`ip`（发行版自带）

## 🙏 致谢

- [ylx2016/Linux-NetSpeed](https://github.com/ylx2016/Linux-NetSpeed) —— 参考其 tcpx.sh 的加速引擎与全局优化设计

## ⚠️ 免责声明

本脚本修改内核网络参数与系统资源限制，仅用于**自有服务器**的合法网络优化。
执行前请确认已了解各参数含义；生产环境建议先在测试机验证。

---

如果对你有帮助，欢迎点个 ⭐ Star！
