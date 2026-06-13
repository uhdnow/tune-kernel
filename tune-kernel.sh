#!/usr/bin/env bash
# =============================================================================
# CDN / 边缘代理节点内核参数调优脚本
# 适合：Debian 12/13, Linux 6.x, 2C/4G~8G 小型边缘节点
#
# 用法：
#   bash tune-kernel.sh          # 干跑，只看差异
#   bash tune-kernel.sh --apply  # 写入 /etc/sysctl.d/99-cdn-edge.conf 并立即生效
# =============================================================================

set -euo pipefail

DRY_RUN=true
[[ "${1:-}" == "--apply" ]] && DRY_RUN=false

SYSCTL_FILE="/etc/sysctl.d/99-cdn-edge.conf"
BACKUP_DIR="/root/sysctl-backup"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
diff_() { echo -e "${CYAN}[DIFF]${NC}  $*"; }

declare -A RECOMMEND=(
    # --- TCP / 队列 ---
    ["net.core.default_qdisc"]="fq"
    ["net.ipv4.tcp_congestion_control"]="bbr"
    ["net.ipv4.tcp_mtu_probing"]="1"
    ["net.ipv4.tcp_ecn"]="2"
    ["net.ipv4.tcp_syncookies"]="1"
    ["net.ipv4.tcp_rfc1337"]="1"
    ["net.ipv4.tcp_slow_start_after_idle"]="0"
    ["net.ipv4.tcp_no_metrics_save"]="1"
    ["net.ipv4.tcp_notsent_lowat"]="131072"

    # --- 连接与队列容量 ---
    ["net.core.somaxconn"]="65535"
    ["net.ipv4.tcp_max_syn_backlog"]="65535"
    ["net.ipv4.ip_local_port_range"]="10000 65000"
    ["net.ipv4.tcp_fin_timeout"]="15"
    ["net.ipv4.tcp_syn_retries"]="3"
    ["net.ipv4.tcp_synack_retries"]="3"
    ["net.ipv4.tcp_retries2"]="8"

    # --- 网卡软中断预算，适度提高，不开 busy_poll ---
    ["net.core.netdev_budget"]="600"
    ["net.core.netdev_budget_usecs"]="12000"

    # --- IPv4 安全 ---
    ["net.ipv4.conf.all.rp_filter"]="2"
    ["net.ipv4.conf.default.rp_filter"]="2"
    ["net.ipv4.conf.all.accept_redirects"]="0"
    ["net.ipv4.conf.default.accept_redirects"]="0"
    ["net.ipv4.conf.all.send_redirects"]="0"
    ["net.ipv4.conf.default.send_redirects"]="0"
    ["net.ipv4.conf.all.accept_source_route"]="0"
    ["net.ipv4.conf.default.accept_source_route"]="0"
    ["net.ipv4.icmp_echo_ignore_broadcasts"]="1"
    ["net.ipv4.icmp_ignore_bogus_error_responses"]="1"

    # --- IPv6 安全 ---
    ["net.ipv6.conf.all.accept_redirects"]="0"
    ["net.ipv6.conf.default.accept_redirects"]="0"

    # --- VM ---
    ["vm.swappiness"]="10"
    ["vm.vfs_cache_pressure"]="50"
    ["vm.dirty_background_ratio"]="5"
    ["vm.dirty_ratio"]="10"
    ["vm.dirty_expire_centisecs"]="1500"
    ["vm.dirty_writeback_centisecs"]="250"
    ["vm.min_free_kbytes"]="131072"

    # --- 文件句柄 / inotify ---
    ["fs.file-max"]="2097152"
    ["fs.nr_open"]="2097152"
    ["fs.inotify.max_user_watches"]="65536"
    ["fs.inotify.max_user_instances"]="256"
)

mapfile -t KEYS < <(printf '%s\n' "${!RECOMMEND[@]}" | sort)

declare -A ORIG
declare -A EXISTS

if $DRY_RUN; then
    MODE="干跑预览"
else
    MODE="执行变更"
fi

echo "============================================================"
echo "  CDN 边缘节点内核参数调优"
echo "  Hostname: $(hostname)"
echo "  CPU: $(nproc) vCPU"
echo "  RAM: $(awk '/MemTotal/{printf \"%.1fG\", $2/1048576}' /proc/meminfo)"
echo "  Kernel: $(uname -r)"
echo "  Mode: $MODE"
echo "============================================================"
echo ""

CHANGES=0
NOCHANGE=0
SKIPPED=0

for key in "${KEYS[@]}"; do
    if cur_val="$(sysctl -n "$key" 2>/dev/null)"; then
        EXISTS["$key"]="1"
        ORIG["$key"]="$cur_val"
    else
        warn "当前内核不存在参数：$key，跳过"
        SKIPPED=$((SKIPPED + 1))
        continue
    fi

    new_val="${RECOMMEND[$key]}"

    if [[ "$cur_val" == "$new_val" ]]; then
        NOCHANGE=$((NOCHANGE + 1))
    else
        CHANGES=$((CHANGES + 1))
        diff_ "$key = $cur_val -> $new_val"
    fi
done

echo ""
echo "------------------------------------------------------------"
echo "  需变更: $CHANGES 项"
echo "  已就绪: $NOCHANGE 项"
echo "  已跳过: $SKIPPED 项"
echo "------------------------------------------------------------"
echo ""

if $DRY_RUN; then
    warn "当前是干跑模式，未修改系统。确认后执行："
    echo ""
    echo "    bash $0 --apply"
    echo ""
    exit 0
fi

mkdir -p "$BACKUP_DIR"

TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
if [[ -f "$SYSCTL_FILE" ]]; then
    cp "$SYSCTL_FILE" "$BACKUP_DIR/$(basename "$SYSCTL_FILE").$TIMESTAMP"
    info "已备份旧配置到：$BACKUP_DIR/$(basename "$SYSCTL_FILE").$TIMESTAMP"
fi

{
    echo "# ============================================================================="
    echo "# CDN / Edge TCP tuning"
    echo "# Generated at: $(date)"
    echo "# Hostname: $(hostname)"
    echo "# Kernel: $(uname -r)"
    echo "# ============================================================================="
    echo ""

    for key in "${KEYS[@]}"; do
        [[ "${EXISTS[$key]:-0}" == "1" ]] || continue
        echo "# 原值: ${ORIG[$key]}"
        echo "$key = ${RECOMMEND[$key]}"
        echo ""
    done

    echo "# --- end ---"
} > "$SYSCTL_FILE"

info "配置已写入：$SYSCTL_FILE"

if sysctl -p "$SYSCTL_FILE"; then
    info "配置已加载，当前内核已生效"
else
    warn "sysctl -p 加载时出现警告，请检查：$SYSCTL_FILE"
fi

echo ""
info "完成。回滚备份目录：$BACKUP_DIR"
