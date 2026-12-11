#!/bin/bash
# =============================================================================
#  tcp-bbr-optimize.sh   —   TCP + BBR 「最终状态」部署器
#  目标平台: Debian 11 (内核 5.10) / Debian 12 (6.1) / Debian 13 (6.12)，systemd
# =============================================================================
#
#  ---------------------------------------------------------------------------
#  【这个脚本是怎么来的】—— 需求来源与派生关系
#  ---------------------------------------------------------------------------
#
#  需求（2026-12-11，目标平台见上）：
#    在保留参考脚本参数优化的前提下，解决它在已有其它 TCP/BBR 优化的机器上
#    覆盖不足的问题。即两条硬性要求：
#      (a) 参数取值必须与参考脚本完全一致，不得自行发挥；
#      (b) 必须"真的生效"——能覆盖机器上已有的其它 TCP/BBR 优化，
#          并且立即加载、重启后不回退。
#
#  参考脚本（sysctl 取值的唯一来源）：
#    https://scripts.zeroteam.top/PortForwardGo/tcp.sh
#    （注：该站点 HTTPS 在部分网络下握手异常，可用 http:// 前缀取到同一文件）
#
#  派生关系（哪些照搬、哪些重写）：
#    · sysctl 参数名与取值          → 全部照搬，逐项一致（共 61 项）
#    · /etc/security/limits.d 内容  → 照搬
#    · 文件命名 / 加载方式 / 覆盖策略 → 重写（正是参考脚本的薄弱点）
#    · 唯一的值层修正：net.ipv4.somaxconn → net.core.somaxconn
#      内核中不存在 net.ipv4.somaxconn，参考脚本该行从未生效（属修 bug，非改值）
#
#  自行核对方法（可复现）：
#    curl -sL http://scripts.zeroteam.top/PortForwardGo/tcp.sh -o /tmp/ref.sh
#    bash ./tcp-bbr-optimize.sh --print-conf      # 与本文件 emit_params() 逐行比对
#
#  ---------------------------------------------------------------------------
#  【参考脚本为什么会"覆盖不掉"】—— 四类具体原因
#  ---------------------------------------------------------------------------
#    1. 它写 97-system-port-range.conf / 98-optimize.conf / 98-tcp.conf，
#       排序靠前；任何 99-*.conf 都排在它之后，而 sysctl.d(5) 规定
#       /etc/sysctl.conf 最后处理、优先级最高（Debian 另有 99-sysctl.conf
#       软链指向它）。于是旧值把新值压回去。
#    2. net.ipv4.somaxconn 键名错误，该行从未生效。
#    3. tcp_tw_recycle(4.12 起移除)、tcp_fack、tcp_low_latency、
#       fs.pipe-max-size 等键在 5.10/6.1/6.12 上不存在，盲写后静默失败。
#    4. 没有 modprobe tcp_bbr、没有重建 qdisc（default_qdisc 只影响新建队列）、
#       没有任何校验，所以"看起来执行成功"≠"实际生效"。
#
#  ---------------------------------------------------------------------------
#  【相对参考脚本的六处结构性补强】
#  ---------------------------------------------------------------------------
#    1. 落盘改为 99-zz 前缀，并主动注释 /etc/sysctl.conf 与 /etc/sysctl.d/*.conf
#       中的冲突键（标记 #[bbr-override]，备份到 /var/backups，可 --restore）。
#       点号与斜杠两种键名写法、以及 -key 删除语法均纳入清理范围。
#    2. 逐键探测 /proc/sys 是否存在，不支持的键跳过并列出，不整体失败。
#    3. 运行时用 tc 重建根队列；mq/mqprio 多队列按子队列逐个替换为 fq。
#    4. 开机兜底：oneshot service + 开机 90s 延时重放；--enforce 可再加
#       每 30 分钟强制校正，应对面板/云初始化程序反复回写旧值。
#    5. 逐键校验输出 PASS/FAIL/SKIP 表；兜底单元自检拥塞控制与 qdisc，
#       不符合时以非 0 退出，便于 systemctl 与监控发现。
#    6. --systemd-limits 可让 fd 上限对 systemd 服务也生效（limits.d
#       只作用于 PAM 会话，nginx/mysql 这类服务并不读它）。
#
#  ---------------------------------------------------------------------------
#  用法:
#    bash tcp-bbr-optimize.sh                # 安装 + 立即应用 + 校验
#    bash tcp-bbr-optimize.sh --check        # 只读校验，不改任何东西
#    bash tcp-bbr-optimize.sh --apply        # 仅重新应用（开机兜底单元调用）
#    bash tcp-bbr-optimize.sh --print-conf   # 打印将要写入的配置
#    bash tcp-bbr-optimize.sh --uninstall    # 移除本方案（保留备份）
#    bash tcp-bbr-optimize.sh --restore      # 从最近备份还原被注释掉的旧配置
#
#  选项:
#    --no-purge        不清理其它文件中的冲突键（仅靠 99-zz 文件名排序）
#    --no-timer        不安装 90s 延时兜底 timer
#    --no-limits       不写 /etc/security/limits.d/99-unlock.conf
#    --systemd-limits  额外写 DefaultLimitNOFILE=1048576（让服务真正拿到 1M fd）
#    --enforce         timer 改为周期性强制执行（开机 90s 后每 30 分钟校正）
#    --ssai0           把 tcp_slow_start_after_idle 改为 0（偏离参考脚本）
#    --quiet           精简输出
# =============================================================================

set -u
set -o pipefail

# ----------------------------------------------------------------------------
# 常量
# ----------------------------------------------------------------------------
readonly CONF_MAIN="/etc/sysctl.d/99-zz-tcp-bbr-optimize.conf"
readonly APPLIER="/usr/local/sbin/tcp-bbr-optimize-apply"
readonly MODULES_FILE="/etc/modules-load.d/tcp-bbr.conf"
readonly LIMITS_FILE="/etc/security/limits.d/99-unlock.conf"
readonly SYSLIMITS_FILE="/etc/systemd/system.conf.d/99-tcp-bbr-nofile.conf"
readonly SVC_FILE="/etc/systemd/system/tcp-bbr-optimize.service"
readonly TMR_FILE="/etc/systemd/system/tcp-bbr-optimize.timer"
readonly BACKUP_ROOT="/var/backups/tcp-bbr-optimize"
readonly MARKER="#[bbr-override]"

MODE="install"
DO_PURGE=1
DO_TIMER=1
DO_LIMITS=1
DO_SYSLIMITS=0
DO_ENFORCE=0
SSAI0=0
QUIET=0
CC_TARGET="bbr"
QDISC_TARGET="fq"
DEGRADED=0
QDISC_FAIL=0
# 这些变量在 set -u 下必须先有初值：uninstall / restore 路径不调用 detect_env，
# 否则会以 "unbound variable" 中途退出，留下半卸载状态。
HAVE_SYSTEMD=0
KREL=""
KMAJ=0
KMIN=0
OS_PRETTY="unknown"

WORK=""
SKIPPED_KEYS=()
FAILED_APPLY=()

# ----------------------------------------------------------------------------
# 输出
# ----------------------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'
    C_B=$'\033[36m'; C_D=$'\033[90m'; C_0=$'\033[0m'; BOLD=$'\033[1m'
else
    C_R=""; C_G=""; C_Y=""; C_B=""; C_D=""; C_0=""; BOLD=""
fi

info() { [ "$QUIET" -eq 1 ] || printf '%s[*]%s %s\n' "$C_B" "$C_0" "$*"; }
ok()   { [ "$QUIET" -eq 1 ] || printf '%s[+]%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
err()  { printf '%s[x]%s %s\n' "$C_R" "$C_0" "$*" >&2; }
die()  { err "$*"; exit 2; }
hdr()  { [ "$QUIET" -eq 1 ] || printf '\n%s=== %s ===%s\n' "$BOLD" "$*" "$C_0"; }

# 表格分隔线：不依赖 seq / coreutils
RULE=$(printf '%100s' '' | tr ' ' '-')

cleanup() { [ -n "$WORK" ] && [ -d "$WORK" ] && rm -rf -- "$WORK"; }
trap cleanup EXIT

# ----------------------------------------------------------------------------
# 参数表（唯一数据源）
#   格式固定为 "键 = 值"，键名与内核 /proc/sys 路径一一对应。
#   这里不判断内核是否存在该键 —— 交由运行期按 /proc/sys 探测。
# ----------------------------------------------------------------------------
emit_params() {
    cat <<'PARAMS_EOF'
fs.file-max = 1000000
fs.inotify.max_user_instances = 8192
fs.pipe-max-size = 1048576
fs.pipe-user-pages-hard = 0
fs.pipe-user-pages-soft = 0

net.ipv4.ip_local_port_range = 1024 65535

net.core.somaxconn = 3276800
net.ipv4.tcp_syn_retries = 2
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_probes = 3
net.ipv4.tcp_keepalive_intvl = 15
net.ipv4.tcp_retries1 = 5
net.ipv4.tcp_retries2 = 5
net.ipv4.tcp_orphan_retries = 3
net.ipv4.tcp_fin_timeout = 2
net.ipv4.tcp_max_tw_buckets = 4096
net.ipv4.tcp_tw_recycle = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_max_orphans = 3276800
net.ipv4.tcp_abort_on_overflow = 0
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_stdurg = 0
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_fack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_frto = 2
net.ipv4.tcp_ecn = 1
net.ipv4.tcp_ecn_fallback = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_reordering = 300
net.ipv4.tcp_retrans_collapse = 0
net.ipv4.tcp_autocorking = 1
net.ipv4.tcp_low_latency = 0
net.ipv4.tcp_slow_start_after_idle = 1
net.ipv4.tcp_no_metrics_save = 0
net.ipv4.tcp_moderate_rcvbuf = 1
net.ipv4.tcp_tso_win_divisor = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv4.tcp_congestion_control = bbr

net.ipv4.ip_forward = 1
net.ipv4.route.gc_timeout = 100
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1

net.core.netdev_max_backlog = 16384
net.core.netdev_budget = 600
net.core.default_qdisc = fq

net.core.optmem_max = 81920
net.core.wmem_default = 262144
net.core.wmem_max = 67108864
net.core.rmem_default = 262144
net.core.rmem_max = 67108864

net.ipv4.tcp_mem = 786432 2097152 3145728
net.ipv4.tcp_rmem = 4096 524288 67108864
net.ipv4.tcp_wmem = 4096 524288 67108864
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192
PARAMS_EOF
}

# 生效参数表：把拥塞控制/qdisc 换成运行期实际可用的目标值
effective_params() {
    local sedexpr=()
    sedexpr+=(-e "s|^net\.ipv4\.tcp_congestion_control = .*|net.ipv4.tcp_congestion_control = ${CC_TARGET}|")
    sedexpr+=(-e "s|^net\.core\.default_qdisc = .*|net.core.default_qdisc = ${QDISC_TARGET}|")
    if [ "$SSAI0" -eq 1 ]; then
        sedexpr+=(-e "s|^net\.ipv4\.tcp_slow_start_after_idle = .*|net.ipv4.tcp_slow_start_after_idle = 0|")
    fi
    emit_params | sed "${sedexpr[@]}"
}

param_keys() {
    emit_params | sed -n 's/^[[:space:]]*\([A-Za-z0-9_.-]\{1,\}\)[[:space:]]*=.*/\1/p'
}

# 冲突键正则（含历史拼写错误的别名）
# 注意 1: 用 [.] 表达字面点号，不要用 \. ——因为该串经 awk -v 传入时
#         反斜杠会被当作字符串转义处理（awk 会告警并降级为"任意字符"）。
# 注意 2: sysctl 配置文件同样接受 / 分隔写法（net/ipv4/tcp_ecn = 1），
#         两种形式都要纳入，否则这类残留行会逃过清理。
key_pattern() {
    local out="" k s
    while IFS= read -r k; do
        [ -n "$k" ] || continue
        s=${k//./[.]}
        out="${out:+$out|}${s}"
        case "$k" in *.*) out="${out}|${k//./\/}" ;; esac
    done < <( { param_keys; printf '%s\n' "net.ipv4.somaxconn"; } )
    printf '%s' "$out"
}

# ----------------------------------------------------------------------------
# 环境探测
# ----------------------------------------------------------------------------
require_root() {
    [ "$(id -u)" -eq 0 ] || die "需要 root 权限运行：sudo bash $0 $*"
}

detect_env() {
    KREL=$(uname -r)
    KMAJ=${KREL%%.*}
    KMAJ=${KMAJ%%[!0-9]*}
    rest=${KREL#*.}; KMIN=${rest%%.*}
    KMIN=${KMIN%%[!0-9]*}
    [ -z "$KMAJ" ] && KMAJ=0
    [ -z "$KMIN" ] && KMIN=0

    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release 2>/dev/null || true
        OS_PRETTY=${PRETTY_NAME:-unknown}
    else
        OS_PRETTY="unknown"
    fi

    HAVE_SYSTEMD=0
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        HAVE_SYSTEMD=1
    fi

    info "系统: ${OS_PRETTY}  内核: ${KREL}  systemd: ${HAVE_SYSTEMD}"
    if [ "$KMAJ" -lt 4 ] || { [ "$KMAJ" -eq 4 ] && [ "$KMIN" -lt 9 ]; }; then
        warn "内核 < 4.9，主线的 BBR 不可用，将退化为 cubic"
    fi
}

probe_bbr() {
    modprobe tcp_bbr >/dev/null 2>&1 || true
    local avail
    avail=$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || echo "")
    case " $avail " in
        *" bbr "*) CC_TARGET="bbr"; return 0 ;;
    esac

    # 有些机器装了 bbrplus/bbr3 之类的第三方模块，主线 bbr 反而没有
    warn "当前内核的可用拥塞控制算法中没有 bbr：[$avail]"
    case " $avail " in
        *" cubic "*) CC_TARGET="cubic" ;;
        *) CC_TARGET=$(printf '%s' "$avail" | awk 'NR==1{print $1}') ;;
    esac
    [ -z "$CC_TARGET" ] && CC_TARGET="cubic"
    DEGRADED=1
    warn "拥塞控制退化为 ${CC_TARGET}；如需 BBR 请确认内核 >= 4.9 且 tcp_bbr 模块存在"
    return 1
}

default_devs() {
    local devs
    devs=$(ip -o route show default 2>/dev/null \
        | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); break}}' \
        | sort -u)
    if [ -z "$devs" ]; then
        devs=$(ip -o link show up 2>/dev/null \
            | awk -F': ' '$2!="lo" && $2!=""{print $2; exit}')
    fi
    printf '%s\n' "$devs"
}

# ----------------------------------------------------------------------------
# qdisc：default_qdisc 只对新建队列生效，必须显式重建
# ----------------------------------------------------------------------------
qdisc_install() {
    command -v tc >/dev/null 2>&1 || { warn "未找到 tc（iproute2），跳过 qdisc 重建"; QDISC_FAIL=1; return 1; }
    modprobe sch_fq >/dev/null 2>&1 || true

    local dev kind classes h rc any=0
    for dev in $(default_devs); do
        case "$dev" in ""|lo) continue ;; esac
        [ -e "/sys/class/net/$dev" ] || continue
        any=1
        kind=$(tc qdisc show dev "$dev" 2>/dev/null | awk 'NR==1{print $2}')

        if [ "$kind" = "fq" ]; then
            ok "$dev: 根队列已是 fq，无需重建"
            continue
        fi

        if [ "$kind" = "mq" ] || [ "$kind" = "mqprio" ]; then
            classes=$(tc class show dev "$dev" 2>/dev/null | awk '$1=="class"{print $3}')
            rc=0
            if [ -n "$classes" ]; then
                for h in $classes; do
                    case "$h" in :*) h="0$h" ;; esac
                    tc qdisc replace dev "$dev" parent "$h" fq 2>/dev/null || rc=1
                done
            else
                rc=1
            fi
            if [ "$rc" -eq 0 ]; then
                ok "$dev: 多队列设备已逐子队列替换为 fq（保持每队列独立）"
                continue
            fi
            warn "$dev: 多队列子类替换失败，回退为根队列替换"
        fi

        if tc qdisc replace dev "$dev" root fq 2>/dev/null; then
            ok "$dev: 根队列 ${kind:-未知} → fq"
        elif tc qdisc replace dev "$dev" root fq_codel 2>/dev/null; then
            QDISC_TARGET="fq_codel"
            warn "$dev: fq 不可用，回退 fq_codel（BBR 仍可用，但缺 pacing 辅助）"
        else
            err "$dev: qdisc 设置失败（当前 ${kind:-未知}）"
            QDISC_FAIL=1
        fi
    done

    [ "$any" -eq 0 ] && { warn "未识别到可用网卡，跳过 qdisc 重建"; QDISC_FAIL=1; }
    return 0
}

# ----------------------------------------------------------------------------
# 冲突清理
# ----------------------------------------------------------------------------
collect_sysctl_files() {
    local shopt_was_set=0
    shopt -q nullglob && shopt_was_set=1
    shopt -s nullglob

    local f real seen="" self
    self=$(readlink -f -- "$CONF_MAIN" 2>/dev/null || printf '%s' "$CONF_MAIN")
    for f in /etc/sysctl.conf /etc/sysctl.d/*.conf /run/sysctl.d/*.conf; do
        [ -f "$f" ] || continue
        real=$(readlink -f -- "$f" 2>/dev/null || printf '%s' "$f")
        [ "$real" = "$self" ] && continue
        case " $seen " in *" $real "*) continue ;; esac
        seen="$seen $real"
        printf '%s\n' "$f"
    done

    [ "$shopt_was_set" -eq 0 ] && shopt -u nullglob
    return 0
}

purge_conflicts() {
    [ "$DO_PURGE" -eq 1 ] || { info "已指定 --no-purge，跳过冲突清理"; return 0; }

    local pat files f tmp before after delta total=0 touched=0 bname bsrc
    pat=$(key_pattern)
    files=$(collect_sysctl_files)
    if [ -z "$files" ]; then
        info "未发现其它 sysctl 配置文件，无需清理"
        return 0
    fi

    backup_dir="${BACKUP_ROOT}/$(date +%Y%m%d-%H%M%S)"
    local need_backup=0

    while IFS= read -r f; do
        [ -n "$f" ] || continue
        tmp="${WORK}/purge.tmp"
        awk -v keys="$pat" -v mk="$MARKER" '
            BEGIN { n = split(keys, K, "|") }
            {
                line = $0
                if (line ~ "^[[:space:]]*#[[:space:]]*\\[bbr-override\\]") { print line; next }
                for (i = 1; i <= n; i++) {
                    if (line ~ ("^[[:space:]]*-?[[:space:]]*" K[i] "[[:space:]]*[=:]")) {
                        print mk " " line
                        next
                    }
                }
                print line
            }' "$f" > "$tmp" 2>/dev/null || { warn "解析失败，跳过：$f"; rm -f -- "$tmp"; continue; }

        if cmp -s -- "$f" "$tmp"; then rm -f -- "$tmp"; continue; fi

        if [ "$need_backup" -eq 0 ]; then
            mkdir -p -- "$backup_dir" || die "无法创建备份目录 $backup_dir"
            need_backup=1
        fi
        bname=$(printf '%s' "${f#/}" | tr '/' '_')
        # 备份实体文件而非符号链接本身：Debian 的 99-sysctl.conf 是 ../sysctl.conf
        # 的软链，若备份成链接，--restore 时相对目标在备份目录内并不存在。
        bsrc=$(readlink -f -- "$f" 2>/dev/null || printf '%s' "$f")
        if cp -a -- "$bsrc" "${backup_dir}/${bname}" 2>/dev/null; then
            printf '%s\t%s\n' "$f" "$bname" >> "${backup_dir}/manifest"
        fi

        before=$(grep -c "^[[:space:]]*#[[:space:]]*\[bbr-override\]" "$f" 2>/dev/null)
        [ -z "$before" ] && before=0
        # 用 cat > 写回，避免破坏 /etc/sysctl.conf 这类符号链接
        if cat -- "$tmp" > "$f" 2>/dev/null; then
            after=$(grep -c "^[[:space:]]*#[[:space:]]*\[bbr-override\]" "$f" 2>/dev/null)
            [ -z "$after" ] && after=0
            delta=$(( after - before ))
            total=$(( total + delta ))
            touched=$(( touched + 1 ))
            ok "清理冲突键 ${delta} 处：$f"
        else
            err "写回失败：$f"
        fi
        rm -f -- "$tmp"
    done <<< "$files"

    if [ "$total" -gt 0 ]; then
        ok "共清理 ${total} 处冲突键，涉及 ${touched} 个文件"
        info "原始文件已备份到 ${backup_dir}（可用 --restore 还原）"
    else
        info "其它配置文件中没有与本方案冲突的键"
        [ "$need_backup" -eq 1 ] && info "备份目录 ${backup_dir}"
    fi
    return 0
}

# ----------------------------------------------------------------------------
# 写配置
# ----------------------------------------------------------------------------
write_main_conf() {
    local tmp="${WORK}/main.conf"
    {
        echo "# ============================================================================="
        echo "#  TCP + BBR 优化（最终状态）  —— 由 tcp-bbr-optimize.sh 生成"
        echo "#  生成时间: $(date '+%Y-%m-%d %H:%M:%S')"
        echo "#  本文件名以 99-zz- 开头，排序在 /etc/sysctl.d/ 内其它文件之后；"
        echo "#  若需修改，请直接编辑本文件后执行: bash tcp-bbr-optimize.sh --apply"
        echo "#"
        echo "#  注意 1: 下列若干键在新内核中已不存在（如 tcp_tw_recycle、tcp_fack、"
        echo "#          tcp_low_latency、fs.pipe-max-size）。开机时 systemd-sysctl 会为它们"
        echo "#          各打一行 'No such file or directory' 提示，属预期行为，不影响其它键；"
        echo "#          本脚本自身的 --apply 路径会先行探测并静默跳过。"
        echo "#          保留这些行是为了内核升级后能自动生效。"
        echo "#  注意 2: 手工改值前请确认当前内核支持该键。"
        echo "# ============================================================================="
        echo
        echo "# ---- 文件描述符 / inotify / pipe ----"
        effective_params
    } > "$tmp" || die "生成配置失败"

    install -D -m 0644 -- "$tmp" "$CONF_MAIN" || die "写入 $CONF_MAIN 失败"
    ok "已写入 $CONF_MAIN"
}

write_modules_load() {
    # 只有内核确实提供 bbr 时才写这个文件。
    # 否则 systemd-modules-load.service 会在每次开机时报 "Module tcp_bbr not found"
    # 并把该单元标成 failed —— 一个纯属自找的告警。
    if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        printf 'tcp_bbr\n' > "$MODULES_FILE" || { warn "写入 $MODULES_FILE 失败"; return 1; }
        ok "已写入 $MODULES_FILE（开机加载 tcp_bbr）"
    else
        if [ -e "$MODULES_FILE" ]; then
            rm -f -- "$MODULES_FILE"
            warn "内核无 bbr 模块，已移除旧的 $MODULES_FILE，避免开机单元报错"
        else
            warn "内核无 bbr 模块，跳过 $MODULES_FILE"
        fi
    fi
}

write_limits() {
    [ "$DO_LIMITS" -eq 1 ] || return 0
    mkdir -p -- "${LIMITS_FILE%/*}" || return 1
    cat > "$LIMITS_FILE" <<'LIMITS_EOF'
* soft nofile 1048576
* hard nofile 1048576
* soft nproc 1048576
* hard nproc 1048576
* soft core 1048576
* hard core 1048576
* hard memlock unlimited
* soft memlock unlimited
LIMITS_EOF
    ok "已写入 $LIMITS_FILE（仅对 PAM 会话生效）"
}

# limits.conf 不作用于 systemd 服务；要让 nginx/mysql 这类服务真正拿到
# 1048576 个 fd，必须改 Manager 的 DefaultLimitNOFILE。默认不动，需显式开启。
write_systemd_limits() {
    [ "$DO_SYSLIMITS" -eq 1 ] || return 0
    mkdir -p -- "${SYSLIMITS_FILE%/*}" || return 1
    printf '[Manager]\nDefaultLimitNOFILE=1048576\n' > "$SYSLIMITS_FILE" || return 1
    ok "已写入 $SYSLIMITS_FILE（DefaultLimitNOFILE=1048576，重启后对新服务生效）"
}

write_applier() {
    cat > "$APPLIER" <<'APPLIER_EOF'
#!/bin/sh
# 由 tcp-bbr-optimize.sh 生成：把 99-zz-tcp-bbr-optimize.conf 里的每个键
# 重新写一遍，确保晚于其它任何 sysctl 加载路径生效。开机兜底单元调用它。
CONF=/etc/sysctl.d/99-zz-tcp-bbr-optimize.conf
[ -r "$CONF" ] || exit 0

# 先让系统的常规加载流程跑完（其它配置文件各归其位）
sysctl --system >/dev/null 2>&1 || true

# 再逐键覆盖：只写内核真实存在的键，避免刷屏报错
grep -vE '^[[:space:]]*(#|$)' "$CONF" | while IFS= read -r line; do
    key=${line%%=*}
    key=$(printf '%s' "$key" | tr -d '[:space:]')
    val=${line#*=}
    val=$(printf '%s' "$val" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [ -n "$key" ] || continue
    [ -e "/proc/sys/$(printf '%s' "$key" | tr '.' '/')" ] || continue
    sysctl -w "$key=$val" >/dev/null 2>&1 || true
done

# qdisc：default_qdisc 只影响新建队列，这里显式重建
# Debian 官方内核把 fq 编成模块（CONFIG_NET_SCH_FQ=m），先确保加载，
# 不依赖 netlink 创建 qdisc 时的隐式 request_module。
modprobe sch_fq >/dev/null 2>&1 || true
qd=$(sed -n 's/^net\.core\.default_qdisc[[:space:]]*=[[:space:]]*//p' "$CONF" | head -n 1 | tr -d '[:space:]')
[ -n "$qd" ] || qd=fq
for dev in $(ip -o route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'); do
    [ -e "/sys/class/net/$dev" ] || continue
    tc qdisc replace dev "$dev" root "$qd" 2>/dev/null \
        || tc qdisc replace dev "$dev" root fq_codel 2>/dev/null \
        || true
done

# 自检：拥塞控制与默认队列没落到位就以非 0 退出，
# 让 systemctl status / 监控能看到失败，而不是永远"成功"。
rc=0
cc_want=$(sed -n 's/^net\.ipv4\.tcp_congestion_control[[:space:]]*=[[:space:]]*//p' "$CONF" | head -n 1 | tr -d '[:space:]')
cc_have=$(tr -d '[:space:]' 2>/dev/null < /proc/sys/net/ipv4/tcp_congestion_control)
if [ -n "$cc_want" ] && [ "$cc_want" != "$cc_have" ]; then
    echo "tcp_congestion_control: want=$cc_want have=$cc_have" >&2
    rc=1
fi
qd_have=$(tr -d '[:space:]' 2>/dev/null < /proc/sys/net/core/default_qdisc)
if [ -n "$qd" ] && [ "$qd" != "$qd_have" ]; then
    echo "default_qdisc: want=$qd have=$qd_have" >&2
    rc=1
fi
exit $rc
APPLIER_EOF
    chmod 0755 -- "$APPLIER" || { warn "chmod $APPLIER 失败"; return 1; }
    ok "已生成 $APPLIER"
}

write_systemd_units() {
    cat > "$SVC_FILE" <<'SVC_EOF'
[Unit]
Description=Apply TCP/BBR tuning (final override)
Documentation=man:sysctl.d(5)
After=systemd-sysctl.service network-pre.target
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/tcp-bbr-optimize-apply
TimeoutStartSec=45

[Install]
WantedBy=multi-user.target
SVC_EOF
    ok "已写入 $SVC_FILE"

    if [ "$DO_TIMER" -eq 1 ]; then
        {
            printf '[Unit]\n'
            printf 'Description=Delayed re-apply of TCP/BBR tuning (catch late overrides by cloud-init/panel)\n\n'
            printf '[Timer]\n'
            printf 'OnBootSec=90s\n'
            printf 'AccuracySec=1s\n'
            # 可选的周期性强制执行：应对面板/脚本在运行期反复回写旧值
            [ "$DO_ENFORCE" -eq 1 ] && printf 'OnUnitActiveSec=30min\n'
            printf 'Unit=tcp-bbr-optimize.service\n\n'
            printf '[Install]\n'
            printf 'WantedBy=timers.target\n'
        } > "$TMR_FILE" || { warn "写入 $TMR_FILE 失败"; return 1; }
        if [ "$DO_ENFORCE" -eq 1 ]; then
            ok "已写入 $TMR_FILE（开机 90s 后重放，之后每 30 分钟强制校正一次）"
        else
            ok "已写入 $TMR_FILE（开机 90s 后重放一次）"
        fi
    fi
}

# ----------------------------------------------------------------------------
# 应用与校验
# ----------------------------------------------------------------------------
# 把配置文件解析成 "键<TAB>值" 流，供 apply / verify 共用
clean_params() {
    local conf="$1"
    [ -r "$conf" ] || return 1
    sed -e 's/[[:space:]]*#.*$//' "$conf" \
        | sed -e 's/^[[:space:]]*//' \
        | grep -v '^[[:space:]]*$' \
        | awk -F'=' '{
              k = $1
              v = substr($0, index($0, "=") + 1)
              gsub(/^[ \t]+|[ \t]+$/, "", k)
              gsub(/^[ \t]+|[ \t]+$/, "", v)
              if (k != "") printf "%s\t%s\n", k, v
          }'
}

apply_conf() {
    sysctl --system >/dev/null 2>&1 || true

    local conf="$CONF_MAIN"
    [ -r "$conf" ] || conf="${WORK}/main.conf"
    [ -r "$conf" ] || { err "找不到配置源，无法应用"; return 1; }

    local key val p
    FAILED_APPLY=()
    SKIPPED_KEYS=()
    while IFS=$'\t' read -r key val; do
        [ -n "$key" ] || continue
        p="/proc/sys/$(printf '%s' "$key" | tr '.' '/')"
        if [ ! -e "$p" ]; then
            SKIPPED_KEYS+=("$key")
            continue
        fi
        # 不使用 sysctl -q：procps 支持但并非所有实现都有，输出已重定向
        sysctl -w "$key=$val" >/dev/null 2>&1 || FAILED_APPLY+=("$key")
    done < <(clean_params "$conf")

    if [ "${#SKIPPED_KEYS[@]}" -gt 0 ]; then
        warn "内核不存在的键已跳过（${#SKIPPED_KEYS[@]} 个）：${SKIPPED_KEYS[*]}"
    fi
    if [ "${#FAILED_APPLY[@]}" -gt 0 ]; then
        err "写入失败的键（${#FAILED_APPLY[@]} 个）：${FAILED_APPLY[*]}"
    fi
    [ "${#FAILED_APPLY[@]}" -eq 0 ]
}

read_key() {
    local p="/proc/sys/${1//./\/}"
    [ -r "$p" ] || return 1
    tr -s '[:space:]' ' ' < "$p" | sed 's/^ //; s/ $//'
}

norm() { printf '%s' "$1" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }

verify_conf() {
    local conf="$CONF_MAIN"
    [ -r "$conf" ] || conf="${WORK}/main.conf"
    [ -r "$conf" ] || { err "找不到生效配置，无法校验"; return 1; }

    local pass=0 fail=0 skip=0 key val exp act
    printf '\n%s%-40s %-22s %-22s %s%s\n' "$BOLD" "SYSCTL KEY" "EXPECTED" "ACTUAL" "RESULT" "$C_0"
    printf '%s%s%s\n' "$C_D" "$RULE" "$C_0"

    while IFS=$'\t' read -r key val; do
        [ -n "$key" ] || continue

        if ! act=$(read_key "$key"); then
            printf '%-40s %-22s %-22s %s\n' "$key" "$val" "-" "${C_D}SKIP${C_0}"
            skip=$(( skip + 1 ))
            continue
        fi
        exp=$(norm "$val")
        if [ "$act" = "$exp" ]; then
            printf '%-40s %-22s %-22s %s\n' "$key" "$exp" "$act" "${C_G}PASS${C_0}"
            pass=$(( pass + 1 ))
        else
            printf '%-40s %-22s %-22s %s\n' "$key" "$exp" "$act" "${C_R}FAIL${C_0}"
            fail=$(( fail + 1 ))
        fi
    done < <(clean_params "$conf")

    printf '%s%s%s\n' "$C_D" "$RULE" "$C_0"
    printf 'PASS %d   FAIL %d   SKIP(内核不支持) %d\n' "$pass" "$fail" "$skip"

    # qdisc 单独看，因为它是运行时对象而非 /proc/sys 值
    local qexp qdev qkind qbad
    qexp=$(norm "$(sed -n 's/^net\.core\.default_qdisc[[:space:]]*=[[:space:]]*//p' "$conf" | head -n 1)")
    if [ -n "$qexp" ] && command -v tc >/dev/null 2>&1; then
        for qdev in $(default_devs); do
            case "$qdev" in ""|lo) continue ;; esac
            qkind=$(tc qdisc show dev "$qdev" 2>/dev/null | awk 'NR==1{print $2}')
            # 多队列设备根队列恒为 mq/mqprio，真正的排队规则挂在子队列上，
            # 此时应逐行检查子队列，而不是拿根队列类型去比
            case "$qkind" in
                mq|mqprio)
                    qbad=$(tc qdisc show dev "$qdev" 2>/dev/null \
                        | awk 'NR>1 && $2!="fq" && $2!="noqueue"{n++} END{print n+0}')
                    if [ "$qbad" -eq 0 ]; then
                        printf '%s[+]%s qdisc %s = %s（%d 个子队列均为 fq）\n' \
                            "$C_G" "$C_0" "$qdev" "$qkind" \
                            "$(tc qdisc show dev "$qdev" 2>/dev/null | awk 'END{print NR-1}')"
                    else
                        printf '%s[!]%s qdisc %s = %s，但有 %d 个子队列不是 fq（执行 --apply 可纠正）\n' \
                            "$C_Y" "$C_0" "$qdev" "$qkind" "$qbad"
                        fail=$(( fail + 1 ))
                    fi
                    ;;
                "$qexp")
                    printf '%s[+]%s qdisc %s = %s\n' "$C_G" "$C_0" "$qdev" "$qkind"
                    ;;
                *)
                    printf '%s[!]%s qdisc %s = %s（期望 %s，执行 --apply 可纠正）\n' \
                        "$C_Y" "$C_0" "$qdev" "${qkind:-none}" "$qexp"
                    fail=$(( fail + 1 ))
                    ;;
            esac
        done
    fi

    [ "$fail" -eq 0 ]
}

# ----------------------------------------------------------------------------
# 安装 / 卸载
# ----------------------------------------------------------------------------
install_boot_hooks() {
    [ "$HAVE_SYSTEMD" -eq 1 ] || { warn "无 systemd，跳过开机兜底单元"; return 1; }
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable tcp-bbr-optimize.service >/dev/null 2>&1 \
        && ok "已启用 tcp-bbr-optimize.service" \
        || warn "启用 service 失败"
    if [ "$DO_TIMER" -eq 1 ]; then
        systemctl enable tcp-bbr-optimize.timer >/dev/null 2>&1 \
            && ok "已启用 tcp-bbr-optimize.timer" \
            || warn "启用 timer 失败"
    fi
    return 0
}

do_uninstall() {
    require_root
    detect_env
    if [ "$HAVE_SYSTEMD" -eq 1 ]; then
        systemctl disable --now tcp-bbr-optimize.timer >/dev/null 2>&1 || true
        systemctl stop tcp-bbr-optimize.service >/dev/null 2>&1 || true
    fi
    local f
    for f in "$SVC_FILE" "$TMR_FILE" "$APPLIER" "$CONF_MAIN" "$MODULES_FILE" "$LIMITS_FILE" "$SYSLIMITS_FILE"; do
        if [ -e "$f" ]; then rm -f -- "$f"; ok "已删除 $f"; fi
    done
    if [ "$HAVE_SYSTEMD" -eq 1 ]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    warn "注意: 其它 sysctl 文件中被标记的冲突行仍处于注释状态，需执行 --restore 才会恢复。"
    info "已移除本方案。完整回滚：bash $0 --restore"
    return 0
}

do_restore() {
    require_root
    detect_env
    local latest
    latest=$(ls -1d "${BACKUP_ROOT}"/*/ 2>/dev/null | sort | tail -n 1)
    [ -n "$latest" ] || die "没有找到备份目录 ${BACKUP_ROOT}"
    latest=${latest%/}

    local n=0 orig name
    if [ -f "${latest}/manifest" ]; then
        while IFS=$'\t' read -r orig name; do
            [ -n "$orig" ] && [ -n "$name" ] || continue
            [ -f "${latest}/${name}" ] || continue
            [ -e "$orig" ] || continue
            # 用 cat 写回，保留 /etc/sysctl.conf 这类符号链接的原有结构
            if cat -- "${latest}/${name}" > "$orig" 2>/dev/null; then
                ok "已还原 $orig"
                n=$(( n + 1 ))
            else
                err "还原失败 $orig"
            fi
        done < "${latest}/manifest"
    fi

    if [ "$n" -eq 0 ]; then
        warn "备份目录中没有可用 manifest，改为就地去除冲突标记"
        local f
        for f in /etc/sysctl.conf /etc/sysctl.d/*.conf; do
            [ -f "$f" ] || continue
            sed -i 's|^#\[bbr-override\][[:space:]]\{1,\}||' -- "$f" 2>/dev/null && n=$(( n + 1 ))
        done
    fi

    sysctl --system >/dev/null 2>&1 || true
    ok "已还原 ${n} 处；备份源：$latest"
    return 0
}

do_install() {
    require_root
    [ -d "$WORK" ] || die "临时目录不可用"

    hdr "1/7 环境探测"
    detect_env
    probe_bbr || true

    hdr "2/7 运行时 qdisc 重建"
    qdisc_install

    hdr "3/7 生成并写入配置"
    write_main_conf
    write_modules_load
    write_limits
    write_systemd_limits

    hdr "4/7 清理冲突配置"
    purge_conflicts

    hdr "5/7 应用内核参数"
    apply_conf

    hdr "6/7 安装开机兜底"
    write_applier
    write_systemd_units
    install_boot_hooks

    hdr "7/7 校验"
    local rc=0
    verify_conf || rc=1

    hdr "结果"
    info "配置: $CONF_MAIN"
    if [ "$DO_TIMER" -eq 1 ]; then
        if [ "$DO_ENFORCE" -eq 1 ]; then
            info "兜底: service + timer（开机 90s 重放 + 每 30 分钟强制校正）"
        else
            info "兜底: service + timer（开机 90s 重放一次）"
        fi
    else
        info "兜底: service（仅开机一次）"
    fi
    [ "$DO_SYSLIMITS" -eq 1 ] && info "fd 上限: 已写入 systemd DefaultLimitNOFILE=1048576"
    [ "$DEGRADED" -eq 1 ] && warn "注意: BBR 未启用（退化算法 ${CC_TARGET}）"
    [ "$QDISC_FAIL" -eq 1 ] && warn "注意: qdisc 未完全按预期重建"
    if [ "$rc" -eq 0 ]; then
        ok "全部参数已按目标值生效"
    else
        err "存在未达成项，见上表 FAIL"
    fi
    printf '\n%s说明%s: 拥塞控制只影响新建连接；已有连接沿用旧算法，需要时重启相关服务。\n' "$BOLD" "$C_0"
    printf '%s说明%s: 本次无需重启机器；若是首次启用 BBR，建议重启一次以验证开机路径。\n' "$BOLD" "$C_0"
    return "$rc"
}

# ----------------------------------------------------------------------------
# 入口
# ----------------------------------------------------------------------------
usage() {
    cat <<'USAGE_EOF'
tcp-bbr-optimize.sh  —  Debian 11/12/13 上的 TCP + BBR 「最终状态」部署器

用法:
  bash tcp-bbr-optimize.sh                安装 + 立即应用 + 校验（默认）
  bash tcp-bbr-optimize.sh --check        只读校验，不修改系统
  bash tcp-bbr-optimize.sh --apply        仅重新应用（开机兜底单元内部调用）
  bash tcp-bbr-optimize.sh --print-conf   打印将要写入的配置
  bash tcp-bbr-optimize.sh --uninstall    移除本方案（保留备份）
  bash tcp-bbr-optimize.sh --restore      还原被注释掉的旧配置

选项:
  --no-purge        不清理 /etc/sysctl.conf 等文件中的冲突键
  --no-timer        不安装开机 90s 延时兜底 timer
  --no-limits       不写 /etc/security/limits.d/99-unlock.conf
  --systemd-limits  额外写 DefaultLimitNOFILE=1048576（让服务真正拿到 1M fd）
  --enforce         timer 改为周期性强制执行（开机 90s 后每 30 分钟校正一次）
  --ssai0           把 tcp_slow_start_after_idle 改为 0（偏离参考脚本）
  --quiet           精简输出

本脚本的需求来源与派生关系（完整说明见文件头部注释）:
  参考脚本  https://scripts.zeroteam.top/PortForwardGo/tcp.sh
  需求      保留参考脚本的参数优化内容，但必须能覆盖 VPS 上已有的其它
            TCP/BBR 优化，立即生效且重启不回退（目标 Debian 11/12/13）
  派生      61 项 sysctl 取值全部照搬参考脚本；差异仅在文件命名、
            加载方式与覆盖策略
USAGE_EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --check)      MODE="check" ;;
        --apply)      MODE="apply" ;;
        --print-conf) MODE="print" ;;
        --uninstall)  MODE="uninstall" ;;
        --restore)    MODE="restore" ;;
        --no-purge)   DO_PURGE=0 ;;
        --no-timer)   DO_TIMER=0 ;;
        --no-limits)  DO_LIMITS=0 ;;
        --systemd-limits) DO_SYSLIMITS=1 ;;
        --enforce)    DO_ENFORCE=1 ;;
        --ssai0)      SSAI0=1 ;;
        --quiet|-q)   QUIET=1 ;;
        -h|--help)    usage; exit 0 ;;
        *)            die "未知参数: $1（--help 查看用法）" ;;
    esac
    shift
done

# 非 root 也能跑 --check / --print-conf，其余模式需要 root
case "$MODE" in
    check|print) : ;;
    *)           require_root ;;
esac

# 临时目录：check/print 不需要，其余模式必须可用
if [ "$MODE" != "check" ] && [ "$MODE" != "print" ]; then
    WORK=$(mktemp -d 2>/dev/null || true)
    if [ -z "$WORK" ] || [ ! -d "$WORK" ]; then
        die "无法创建临时目录"
    fi
fi

case "$MODE" in
    print)
        printf '# ---- %s (预览，未写入磁盘) ----\n' "$CONF_MAIN"
        effective_params
        ;;
    check)
        detect_env
        verify_conf
        ;;
    apply)
        rc=0
        apply_conf || rc=1
        qdisc_install
        verify_conf || rc=1
        exit "$rc"
        ;;
    uninstall)
        do_uninstall
        ;;
    restore)
        do_restore
        ;;
    install)
        do_install
        ;;
esac
