#!/usr/bin/env bash
#===============================================================================
#  proxy-opt.sh —— 代理服务器一键网络优化
#  参考: ylx2016/Linux-NetSpeed (tcpx.sh) 的 bbr+fq_pie 与"32 全局优化"逻辑
#  场景: VLESS/Xray/Trojan/Hysteria/SS 等代理节点，大量用户并发接入
#
#  一条命令:
#    bash <(curl -fsSL https://你的地址/proxy-opt.sh)
#  或本地:
#    curl -fsSL https://你的地址/proxy-opt.sh -o proxy-opt.sh && bash proxy-opt.sh
#
#  用法:
#    proxy-opt.sh                    默认: bbr + fq_pie + 全局优化(代理模式) 无交互
#    proxy-opt.sh --qdisc fq         指定队列算法 (fq_pie 不可用时自动回退 fq)
#    proxy-opt.sh --cc bbrplus       指定拥塞控制算法 (需内核已支持)
#    proxy-opt.sh --no-opt           只切算法，跳过全局参数优化
#    proxy-opt.sh --rps              额外自动配置 RPS (网卡队列 < CPU 核心时)
#    proxy-opt.sh --rollback         回滚本次优化
#    proxy-opt.sh --force            跳过内核版本检查强制应用
#    proxy-opt.sh -h                 帮助
#===============================================================================

set -o pipefail

# ---------- 颜色 ----------
if [[ -t 1 ]]; then
  R='\033[31m'; G='\033[32m'; Y='\033[33m'; B='\033[36m'; N='\033[0m'
else
  R=''; G=''; Y=''; B=''; N=''
fi
info()  { echo -e "${B}[INFO]${N} $*"; }
ok()    { echo -e "${G}[ OK ]${N} $*"; }
warn()  { echo -e "${Y}[WARN]${N} $*"; }
err()   { echo -e "${R}[ERROR]${N} $*" >&2; }

# ---------- 常量 ----------
SYSCTL_CONF="/etc/sysctl.d/99-proxy-opt.conf"
SYSTEMD_DROPIN_DIR="/etc/systemd/system.conf.d"
SYSTEMD_DROPIN="$SYSTEMD_DROPIN_DIR/proxy-opt.conf"
MOD_CT_LOAD="/etc/modules-load.d/proxy-opt-conntrack.conf"
MOD_CT_OPT="/etc/modprobe.d/proxy-opt-conntrack.conf"
MOD_QD_LOAD="/etc/modules-load.d/proxy-opt-qdisc.conf"
THP_SERVICE="/etc/systemd/system/proxy-opt-thp.service"
RPS_SERVICE="/etc/systemd/system/proxy-opt-rps.service"
BACKUP_SUFFIX=".bak-proxy-opt"

CC="bbr"          # 拥塞控制算法
QDISC="fq_pie"    # 队列算法
DO_OPT=1          # 是否执行全局参数优化
DO_LIMITS=1       # 是否优化文件描述符限制
DO_RPS=0          # 是否配置 RPS
FORCE=0           # 跳过内核版本检查

# ---------- 帮助 ----------
show_help() {
  cat <<EOF
代理服务器一键网络优化脚本 (参考 tcpx.sh 的 bbr+fq_pie 与 32 号全局优化)

用法: $(basename "$0") [选项]

选项:
  --cc <算法>      拥塞控制算法 (默认 bbr，需内核支持)
  --qdisc <算法>   队列算法 (默认 fq_pie，不可用时自动回退 fq)
  --no-opt         只设置加速算法，跳过全局参数优化
  --no-limits      跳过 systemd/limits 文件描述符优化
  --rps            自动配置 RPS (当网卡接收队列数 < CPU 核心数时生效)
  --rollback       回滚到本次优化前的备份状态
  --force          跳过内核版本检查强制应用
  -h, --help       显示本帮助

示例:
  $(basename "$0")                    # 默认一键: bbr + fq_pie + 全局优化
  $(basename "$0") --qdisc fq         # 换用 fq 队列
  $(basename "$0") --rollback         # 回滚
EOF
}

# ---------- 参数解析 ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cc)          CC="${2:?--cc 需要一个参数}"; shift 2 ;;
    --qdisc)       QDISC="${2:?--qdisc 需要一个参数}"; shift 2 ;;
    --no-opt)      DO_OPT=0; shift ;;
    --no-limits)   DO_LIMITS=0; shift ;;
    --rps)         DO_RPS=1; shift ;;
    --rollback)    ROLLBACK=1; shift ;;
    --force)       FORCE=1; shift ;;
    -h|--help)     show_help; exit 0 ;;
    *)             err "未知参数: $1"; show_help; exit 1 ;;
  esac
done

# ---------- 基础检查 ----------
[[ $EUID -ne 0 ]] && { err "请用 root 运行: sudo bash proxy-opt.sh"; exit 1; }

backup_file() { # 仅首次备份原始文件，避免覆盖最初版本
  local f="$1"
  [[ -f "$f" && ! -f "${f}${BACKUP_SUFFIX}" ]] && cp -p "$f" "${f}${BACKUP_SUFFIX}"
}

KERNEL_MAJOR=$(uname -r | cut -d. -f1)
KERNEL_MINOR=$(uname -r | cut -d. -f2)
CPU_CORES=$(nproc)
TOTAL_MEM_KB=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
TOTAL_MEM_MB=$((TOTAL_MEM_KB / 1024))

# ---------- 回滚 ----------
do_rollback() {
  info "开始回滚代理优化配置..."
  # 专属文件: 有备份则恢复，无备份(本次新建)则直接删除
  local f
  for f in "$SYSCTL_CONF" "$SYSTEMD_DROPIN" "$MOD_CT_LOAD" "$MOD_CT_OPT" "$MOD_QD_LOAD" \
           "$THP_SERVICE" "$RPS_SERVICE"; do
    if [[ -f "${f}${BACKUP_SUFFIX}" ]]; then
      cp -p "${f}${BACKUP_SUFFIX}" "$f" && rm -f "${f}${BACKUP_SUFFIX}" && ok "已恢复: $f"
    elif [[ -f "$f" ]]; then
      rm -f "$f" && ok "已移除: $f"
    fi
  done
  # 共享系统文件: 仅恢复备份，不删除
  for f in /etc/security/limits.conf /etc/profile /etc/pam.d/common-session; do
    if [[ -f "${f}${BACKUP_SUFFIX}" ]]; then
      cp -p "${f}${BACKUP_SUFFIX}" "$f" && rm -f "${f}${BACKUP_SUFFIX}" && ok "已恢复: $f"
    fi
  done
  systemctl disable proxy-opt-thp.service proxy-opt-rps.service >/dev/null 2>&1
  # 清理共享文件中我们追加的标记行
  sed -i '/# proxy-opt/d' /etc/security/limits.conf 2>/dev/null
  sed -i '/ulimit -SHn.*proxy-opt/d' /etc/profile 2>/dev/null
  sysctl -e --system >/dev/null 2>&1
  ok "回滚完成。已生效的运行值需重启后完全恢复内核默认。"
  exit 0
}
[[ "${ROLLBACK:-0}" == "1" ]] && do_rollback

# ---------- 拥塞算法可用性 ----------
modprobe "tcp_${CC}" >/dev/null 2>&1
if ! grep -qw "$CC" /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
  err "当前内核不支持拥塞控制算法 [$CC]。"
  warn "bbr 需要内核 >= 4.9 (推荐 5.x/6.x)。当前内核: $(uname -r)"
  if [[ $FORCE -eq 0 ]]; then
    err "可用算法: $(cat /proc/sys/net/ipv4/tcp_available_congestion_control)"
    warn "老内核请先更换内核 (可参考 ylx2016/Linux-NetSpeed 安装新内核)，或用 --force 跳过检查。"
    exit 1
  fi
  warn "--force 已指定，继续尝试应用 (失败将以红色显示)。"
fi

if [[ "$KERNEL_MAJOR" -lt 4 || ( "$KERNEL_MAJOR" -eq 4 && "$KERNEL_MINOR" -lt 9 ) ]] && [[ $FORCE -eq 0 ]]; then
  err "当前内核 $(uname -r) 低于 4.9，BBR 无法正常工作，请先更换内核。"
  exit 1
fi

# ---------- 队列算法可用性 (fq_pie 模块必须显式加载) ----------
ACTUAL_QDISC="$QDISC"
modprobe "sch_${QDISC}" >/dev/null 2>&1
if [[ ! -d "/sys/module/sch_${QDISC}" ]]; then
  warn "sch_${QDISC} 模块不可用 (内核 $(uname -r))。"
  if [[ "$QDISC" == "fq_pie" ]]; then
    ACTUAL_QDISC="fq"
    modprobe sch_fq >/dev/null 2>&1
    if [[ -d "/sys/module/sch_fq" ]]; then
      ok "已自动回退到 fq (fq_pie 需内核 >= 4.13)。"
    else
      err "fq 模块也不可用，无法设置队列算法。"
      exit 1
    fi
  else
    err "无法加载 sch_${QDISC}，请换用 --qdisc fq 或 fq_pie。"
    exit 1
  fi
fi
echo "sch_${ACTUAL_QDISC}" >"$MOD_QD_LOAD"

# ---------- 切换加速算法 (对应 tcpx 菜单 21: bbr + fq_pie) ----------
apply_accel() {
  local conf="$SYSCTL_CONF"
  # 关键: 必须在首次写入前备份，否则备份内容会被算法行污染，回滚不干净
  backup_file "$conf"
  # 清掉所有可能残留的旧算法行，保证本次选择唯一生效
  local f
  for f in "$SYSCTL_CONF" /etc/sysctl.d/99-sysctl.conf /etc/sysctl.conf; do
    [[ -f "$f" ]] && sed -i '/net\.core\.default_qdisc/d; /net\.ipv4\.tcp_congestion_control/d' "$f"
  done
  mkdir -p /etc/sysctl.d
  {
    echo "# proxy-opt: 加速算法 (自动生成)"
    echo "net.core.default_qdisc = ${ACTUAL_QDISC}"
    echo "net.ipv4.tcp_congestion_control = ${CC}"
  } >>"$conf"
  sysctl -e --system >/dev/null 2>&1

  # 读回验证，防止静默失败
  local cc_now qd_now
  cc_now=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null)
  qd_now=$(cat /proc/sys/net/core/default_qdisc 2>/dev/null)
  if [[ "$cc_now" == "$CC" && "$qd_now" == "$ACTUAL_QDISC" ]]; then
    ok "加速算法生效: 拥塞控制=${cc_now}  队列=${qd_now}"
  else
    err "算法应用异常: 期望 ${CC}/${ACTUAL_QDISC}，实际 ${cc_now}/${qd_now}"
    exit 1
  fi
}

apply_accel

[[ $DO_OPT -eq 0 ]] && {
  ok "已完成算法切换 (跳过全局参数优化)。"
  exit 0
}

# ---------- 全局参数优化 (对应 tcpx 菜单 32，代理模式 + 场景增强) ----------
info "开始全局参数优化 (自适应 CPU=${CPU_CORES} 核 / 内存=${TOTAL_MEM_MB}MB)..."

# 按内存分档
if [[ "$TOTAL_MEM_MB" -ge 8192 ]]; then
  SOCK_MAX=67108864; SOMAXCONN=1048576; FILE_MAX=2097152; SYN_BACKLOG=65535
  UDP_MEM="524288 1048576 2097152"
  CT_MAX=1048576
  NEIGH1=65536; NEIGH2=131072; NEIGH3=262144
elif [[ "$TOTAL_MEM_MB" -ge 2048 ]]; then
  SOCK_MAX=33554432; SOMAXCONN=65535; FILE_MAX=1048576; SYN_BACKLOG=32768
  UDP_MEM="262144 524288 1048576"
  CT_MAX=524288
  NEIGH1=32768; NEIGH2=65536; NEIGH3=131072
else
  SOCK_MAX=16777216; SOMAXCONN=32768; FILE_MAX=524288; SYN_BACKLOG=16384
  UDP_MEM="131072 262144 524288"
  CT_MAX=262144
  NEIGH1=16384; NEIGH2=32768; NEIGH3=65536
fi

# 按 CPU 分档
NETDEV_BACKLOG=$((10000 * CPU_CORES))
[[ $NETDEV_BACKLOG -lt 32768 ]] && NETDEV_BACKLOG=32768
[[ $NETDEV_BACKLOG -gt 100000 ]] && NETDEV_BACKLOG=100000
NETDEV_BUDGET=$((300 + 20 * CPU_CORES))
[[ $NETDEV_BUDGET -gt 50000 ]] && NETDEV_BUDGET=50000

# 继承当前 IPv6 开关状态，不擅自改用户选择
CUR_IPV6_DISABLE=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)
[[ "$CUR_IPV6_DISABLE" != "1" ]] && CUR_IPV6_DISABLE=0

# IPv6 接口 RA 策略: 保持现状 (开启转发时 1→2，避免 SLAAC 断网)
RA_CONFIG=""
for ra_file in /proc/sys/net/ipv6/conf/*/accept_ra; do
  [[ -f "$ra_file" ]] || continue
  iface=${ra_file%/accept_ra}; iface=${iface##*/}
  case "$iface" in all|lo) continue ;; esac
  read -r ra <"$ra_file" 2>/dev/null || continue
  [[ "$ra" == "1" ]] && ra=2
  RA_CONFIG+="net.ipv6.conf.${iface}.accept_ra = ${ra}"$'\n'
done

# 接管专属配置文件 (备份已在 apply_accel 首次写入前完成，此处直接覆盖)
cat >"$SYSCTL_CONF" <<EOF
# ============================================================
# proxy-opt 自动生成 (参考 tcpx.sh 32 号全局优化 + 代理场景增强)
# 用途: 代理/转发 (VLESS/Xray/Trojan/Hysteria/SS 等)
# ============================================================

# --- 文件系统与内存 ---
fs.file-max = ${FILE_MAX}
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = ${FILE_MAX}
kernel.pid_max = 4194304
vm.swappiness = 1

# --- 网络核心队列与连接数 ---
net.core.somaxconn = ${SOMAXCONN}
net.core.netdev_max_backlog = ${NETDEV_BACKLOG}
net.core.netdev_budget = ${NETDEV_BUDGET}
net.core.netdev_budget_usecs = 8000
net.core.rmem_max = ${SOCK_MAX}
net.core.wmem_max = ${SOCK_MAX}
# 默认缓冲刻意保持小值，由内核按 min~max 自动放大；写大会让空闲连接吃满内存
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.optmem_max = 65536

# --- TCP 核心 (缓冲区自适应) ---
net.ipv4.tcp_rmem = 4096 131072 ${SOCK_MAX}
net.ipv4.tcp_wmem = 4096 65536 ${SOCK_MAX}
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
# 代理场景: 关闭合包换取低延迟 (小响应立即发出)
net.ipv4.tcp_autocorking = 0
net.ipv4.tcp_max_syn_backlog = ${SYN_BACKLOG}
# 不缓存上一条连接的坏指标，避免拖累新连接初始拥塞窗口
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_ecn = 1
net.ipv4.tcp_ecn_fallback = 1

# --- UDP (VLESS Reality/QUIC/Hysteria 大量 UDP 流) ---
net.ipv4.udp_mem = ${UDP_MEM}
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192

# --- TCP 超时/重传/KeepAlive (代理长连接友好) ---
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 15
net.ipv4.tcp_keepalive_probes = 2
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_orphan_retries = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_max_tw_buckets = 55000
net.ipv4.tcp_fastopen = 3
# 允许非 root 进程绑定低端口 (以非特权用户运行 xray 时用)
net.ipv4.ip_unprivileged_port_start = 80

# --- ARP/邻居表 (大量并发 NAT 转发防 "neighbor table overflow") ---
net.ipv4.neigh.default.gc_thresh1 = ${NEIGH1}
net.ipv4.neigh.default.gc_thresh2 = ${NEIGH2}
net.ipv4.neigh.default.gc_thresh3 = ${NEIGH3}

# --- 路由转发 (代理网关必备，全开) ---
net.ipv4.ip_forward = 1
net.ipv4.conf.all.forwarding = 1
net.ipv4.conf.default.forwarding = 1
net.ipv6.conf.all.forwarding = 1
net.ipv6.conf.default.forwarding = 1
net.ipv6.conf.all.disable_ipv6 = ${CUR_IPV6_DISABLE}
net.ipv6.conf.default.disable_ipv6 = ${CUR_IPV6_DISABLE}

# --- IPv6 RA (维持现状，开启转发时 1→2 兼容 SLAAC) ---
${RA_CONFIG}
# --- 连接跟踪 (防 conntrack 表打满丢连接) ---
net.netfilter.nf_conntrack_max = ${CT_MAX}
# 代理节点 NAT 压力大: TIME_WAIT 5分钟→60秒，UDP 流超时放宽
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 60
net.netfilter.nf_conntrack_udp_timeout_stream = 180
net.netfilter.nf_conntrack_udp_timeout = 60

# --- 拥塞控制与队列 (与加速算法部分保持一致) ---
net.core.default_qdisc = ${ACTUAL_QDISC}
net.ipv4.tcp_congestion_control = ${CC}
EOF

# 低版本内核兼容参数
if [[ "$KERNEL_MAJOR" -lt 4 || ( "$KERNEL_MAJOR" -eq 4 && "$KERNEL_MINOR" -lt 11 ) ]]; then
  echo "net.ipv4.tcp_fack = 1" >>"$SYSCTL_CONF"
fi

# ---------- conntrack 模块持久化 + hashsize ----------
modprobe nf_conntrack >/dev/null 2>&1
echo "nf_conntrack" >"$MOD_CT_LOAD"
CT_HASHSIZE=$((CT_MAX / 4))
echo "options nf_conntrack hashsize=${CT_HASHSIZE}" >"$MOD_CT_OPT"
[[ -w /sys/module/nf_conntrack/parameters/hashsize ]] &&
  echo "$CT_HASHSIZE" >/sys/module/nf_conntrack/parameters/hashsize 2>/dev/null

# ---------- 应用 sysctl ----------
sysctl -e --system >/dev/null 2>&1 || warn "部分 sysctl 应用失败 (不存在于当前内核的键会被忽略，重启后由新内核生效)。"

# ---------- systemd / limits 文件描述符优化 ----------
if [[ $DO_LIMITS -eq 1 ]]; then
  info "正在优化文件描述符与进程限制 (no_file=${FILE_MAX})..."

  # systemd 用 drop-in 方式，不覆盖用户原有 system.conf
  if [[ -d "/etc/systemd" ]]; then
    mkdir -p "$SYSTEMD_DROPIN_DIR"
    backup_file "$SYSTEMD_DROPIN"
    cat >"$SYSTEMD_DROPIN" <<EOF
# proxy-opt (自动生成)
[Manager]
DefaultLimitNOFILE=${FILE_MAX}
DefaultLimitNPROC=infinity
DefaultTasksMax=infinity
DefaultLimitCORE=0
EOF
    systemctl daemon-reload >/dev/null 2>&1
  fi

  # limits.conf 追加 (带标记，回滚可清理)，不覆盖原文件
  backup_file /etc/security/limits.conf
  sed -i '/# proxy-opt/d' /etc/security/limits.conf 2>/dev/null
  cat >>/etc/security/limits.conf <<EOF
# proxy-opt (自动生成)
* soft nofile ${FILE_MAX}
* hard nofile ${FILE_MAX}
* soft nproc unlimited
* hard nproc unlimited
root soft nofile ${FILE_MAX}
root hard nofile ${FILE_MAX}
# proxy-opt end
EOF

  # /etc/profile ulimit 注入 (去重后追加)
  backup_file /etc/profile
  sed -i '/ulimit -SHn.*proxy-opt/d' /etc/profile 2>/dev/null
  echo "ulimit -SHn ${FILE_MAX} # proxy-opt" >>/etc/profile

  # PAM 会话限制
  if [[ -f /etc/pam.d/common-session ]]; then
    backup_file /etc/pam.d/common-session
    grep -q "pam_limits.so" /etc/pam.d/common-session ||
      echo "session required pam_limits.so # proxy-opt" >>/etc/pam.d/common-session
  fi
fi

# ---------- 透明大页 madvise (延迟敏感服务防卡顿) ----------
if [[ -f /sys/kernel/mm/transparent_hugepage/enabled ]]; then
  echo madvise >/sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null
  backup_file "$THP_SERVICE"
  cat >"$THP_SERVICE" <<'EOF'
[Unit]
Description=Set Transparent HugePage to madvise (proxy-opt)
After=local-fs.target
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'echo madvise > /sys/kernel/mm/transparent_hugepage/enabled'
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload >/dev/null 2>&1
  systemctl enable proxy-opt-thp.service >/dev/null 2>&1
fi

# ---------- RPS (可选: 网卡接收队列 < CPU 核心时把负载摊到多核) ----------
setup_rps() {
  local iface
  iface=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [[ -z "$iface" ]] && { warn "未找到默认路由网卡，跳过 RPS。"; return 0; }
  local rxq cpu_mask
  rxq=$(ls -d /sys/class/net/"$iface"/queues/rx-* 2>/dev/null | wc -l)
  [[ "$rxq" -ge "$CPU_CORES" ]] && {
    info "网卡 $iface 接收队列($rxq) >= CPU 核心($CPU_CORES)，无需 RPS。"
    return 0
  }
  if [[ "$CPU_CORES" -le 31 ]]; then
    cpu_mask=$(printf '%x' $(( (1 << CPU_CORES) - 1 )))
  else
    cpu_mask="ffffffff"  # >31 核直接用低 32 核的 mask，覆盖已足够
  fi
  [[ -z "$cpu_mask" ]] && cpu_mask="f"
  info "网卡 $iface 队列 $rxq < 核心 $CPU_CORES，配置 RPS (mask=0x$cpu_mask)..."
  backup_file "$RPS_SERVICE"
  cat >"$RPS_SERVICE" <<EOF
[Unit]
Description=Enable RPS for $iface (proxy-opt)
After=network-online.target
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for q in /sys/class/net/$iface/queues/rx-*/rps_cpus; do echo $cpu_mask > \\\$q; done'
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload >/dev/null 2>&1
  systemctl enable proxy-opt-rps.service >/dev/null 2>&1
  systemctl start proxy-opt-rps.service >/dev/null 2>&1
  ok "RPS 已配置并生效。"
}
[[ $DO_RPS -eq 1 ]] && setup_rps

# ---------- 网卡 txqueuelen (默认路由网卡，降低丢包) ----------
default_iface=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
if [[ -n "$default_iface" ]] && command -v ip >/dev/null 2>&1; then
  ip link set dev "$default_iface" txqueuelen 10000 2>/dev/null &&
    ok "网卡 $default_iface txqueuelen 提升至 10000。"
fi

# ---------- 验证面板 ----------
print_verify() {
  echo ""
  echo "============================================================"
  echo -e "${G}  代理服务器网络优化完成 ✓${N}"
  echo "============================================================"
  printf "  拥塞控制算法   : %s\n" "$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null)"
  printf "  队列算法       : %s\n" "$(cat /proc/sys/net/core/default_qdisc 2>/dev/null)"
  printf "  BBR 已启用     : %s\n" "$(lsmod | grep -q '^tcp_bbr' && echo 是 || echo 否)"
  printf "  TCP FastOpen   : %s\n" "$(cat /proc/sys/net/ipv4/tcp_fastopen 2>/dev/null)"
  printf "  somaxconn      : %s\n" "$(cat /proc/sys/net/core/somaxconn 2>/dev/null)"
  printf "  file-max       : %s\n" "$(cat /proc/sys/fs/file-max 2>/dev/null)"
  printf "  UDP 缓冲上限   : %s\n" "$(cat /proc/sys/net/ipv4/udp_mem 2>/dev/null)"
  printf "  conntrack 上限 : %s\n" "$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)"
  printf "  IPv6 转发      : %s\n" "$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null)"
  echo "============================================================"
}

print_verify

warn "建议重启服务器以完全生效: reboot"
ok "如需回滚: bash proxy-opt.sh --rollback"
exit 0
