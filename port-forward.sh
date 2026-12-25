
#!/usr/bin/env bash
# VPS 端口转发管理脚本
# 支持 UDP / TCP / TCP+UDP
# 支持远程 DNAT 和本机 REDIRECT
# 更新脚本时直接覆盖，不自动备份

set -Eeuo pipefail

SCRIPT="/root/port-forward.sh"
IPTABLES="iptables"

# ---------- 基础检查 ----------

if [[ $EUID -ne 0 ]]; then
    echo "请使用 root 用户运行。"
    exit 1
fi

if ! command -v iptables >/dev/null 2>&1; then
    echo "未找到 iptables，请先安装 iptables。"
    exit 1
fi

# ---------- 颜色 ----------

RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
NC='\033[0m'

info() { echo -e "${GREEN}[信息]${NC} $*"; }
warn() { echo -e "${YELLOW}[提示]${NC} $*"; }
error() { echo -e "${RED}[错误]${NC} $*"; }

# ---------- 输入校验 ----------

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] &&
        (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

parse_ports() {
    local input="$1"
    local prefix="$2"
    local start end

    if [[ "$input" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        start="${BASH_REMATCH[1]}"
        end="${BASH_REMATCH[2]}"
    elif [[ "$input" =~ ^[0-9]+$ ]]; then
        start="$input"
        end="$input"
    else
        return 1
    fi

    valid_port "$start" || return 1
    valid_port "$end" || return 1

    start=$((10#$start))
    end=$((10#$end))

    (( start <= end )) || return 1

    printf -v "${prefix}_START" '%s' "$start"
    printf -v "${prefix}_END" '%s' "$end"
    printf -v "${prefix}_IPT" '%s' \
        "$([[ $start -eq $end ]] && echo "$start" || echo "$start:$end")"
}

valid_ip() {
    python3 - "$1" <<'PY'
import ipaddress, sys
try:
    ipaddress.IPv4Address(sys.argv[1])
except Exception:
    sys.exit(1)
PY
}

# ---------- 持久化 ----------

save_rules() {
    if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save
        info "已使用 netfilter-persistent 保存规则。"
    else
        mkdir -p /etc/iptables
        iptables-save > /etc/iptables/rules.v4
        warn "已保存到 /etc/iptables/rules.v4。"
        warn "请确认系统启动时会恢复该文件中的规则。"
    fi
}

# ---------- IP 转发检查 ----------

check_ip_forward() {
    local value
    value=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)

    if [[ "$value" != "1" ]]; then
        error "当前 net.ipv4.ip_forward=0"
        echo "远程转发需要先执行："
        echo "sysctl -w net.ipv4.ip_forward=1"
        echo "如需永久生效，请配置 /etc/sysctl.conf。"
        return 1
    fi
}

# ---------- 协议 ----------

choose_protocol() {
    echo
    echo "请选择转发协议："
    echo "1. UDP"
    echo "2. TCP"
    echo "3. TCP + UDP"
    read -rp "选择 [1-3]: " PROTOCOL_CHOICE

    case "$PROTOCOL_CHOICE" in
        1) PROTOCOLS=(udp) ;;
        2) PROTOCOLS=(tcp) ;;
        3) PROTOCOLS=(tcp udp) ;;
        *) error "无效选择"; return 1 ;;
    esac
}

# ---------- 添加本机转发 ----------

add_local() {
    echo
    read -rp "请输入监听端口或范围（例如 24500-24650）: " LOCAL_INPUT
    parse_ports "$LOCAL_INPUT" LOCAL || {
        error "监听端口格式错误"
        return 1
    }

    read -rp "请输入本机目标端口: " TARGET_PORT
    valid_port "$TARGET_PORT" || {
        error "目标端口无效"
        return 1
    }
    TARGET_PORT=$((10#$TARGET_PORT))

    choose_protocol || return 1

    local COMMENT="pf-local-${LOCAL_START}-${LOCAL_END}-${TARGET_PORT}"
    local changed=0

    for proto in "${PROTOCOLS[@]}"; do
        if iptables -t nat -C PREROUTING \
            -p "$proto" --dport "$LOCAL_IPT" \
            -m comment --comment "$COMMENT-$proto" \
            -j REDIRECT --to-ports "$TARGET_PORT" 2>/dev/null; then
            warn "$proto 规则已存在，跳过。"
            continue
        fi

        iptables -t nat -A PREROUTING \
            -p "$proto" --dport "$LOCAL_IPT" \
            -m comment --comment "$COMMENT-$proto" \
            -j REDIRECT --to-ports "$TARGET_PORT"

        info "已添加 $proto 本机转发规则。"
        changed=1
    done

    (( changed )) && save_rules
}

# ---------- 添加远程转发 ----------

add_remote() {
    echo
    read -rp "请输入监听端口或范围（例如 24500-24650）: " LOCAL_INPUT
    parse_ports "$LOCAL_INPUT" LOCAL || {
        error "监听端口格式错误"
        return 1
    }

    read -rp "请输入远程目标 IPv4: " TARGET_IP
    valid_ip "$TARGET_IP" || {
        error "目标 IPv4 地址无效"
        return 1
    }

    read -rp "请输入远程目标端口: " TARGET_PORT
    valid_port "$TARGET_PORT" || {
        error "目标端口无效"
        return 1
    }
    TARGET_PORT=$((10#$TARGET_PORT))

    choose_protocol || return 1
    check_ip_forward || return 1

    local COMMENT="pf-remote-${LOCAL_START}-${LOCAL_END}-${TARGET_IP}-${TARGET_PORT}"
    local changed=0

    for proto in "${PROTOCOLS[@]}"; do
        local DNAT_COMMENT="$COMMENT-dnat-$proto"
        local FWD_COMMENT="$COMMENT-fwd-$proto"
        local RET_COMMENT="$COMMENT-ret-$proto"
        local NAT_COMMENT="$COMMENT-nat-$proto"

        # DNAT
        if ! iptables -t nat -C PREROUTING \
            -p "$proto" --dport "$LOCAL_IPT" \
            -m comment --comment "$DNAT_COMMENT" \
            -j DNAT --to-destination "$TARGET_IP:$TARGET_PORT" 2>/dev/null; then

            iptables -t nat -A PREROUTING \
                -p "$proto" --dport "$LOCAL_IPT" \
                -m comment --comment "$DNAT_COMMENT" \
                -j DNAT --to-destination "$TARGET_IP:$TARGET_PORT"
            changed=1
        fi

        # 允许转发到目标服务器
        if ! iptables -C FORWARD \
            -p "$proto" -d "$TARGET_IP" --dport "$TARGET_PORT" \
            -m conntrack --ctstate NEW,ESTABLISHED,RELATED \
            -m comment --comment "$FWD_COMMENT" \
            -j ACCEPT 2>/dev/null; then

            iptables -A FORWARD \
                -p "$proto" -d "$TARGET_IP" --dport "$TARGET_PORT" \
                -m conntrack --ctstate NEW,ESTABLISHED,RELATED \
                -m comment --comment "$FWD_COMMENT" \
                -j ACCEPT
            changed=1
        fi

        # 允许返回流量
        if ! iptables -C FORWARD \
            -p "$proto" -s "$TARGET_IP" --sport "$TARGET_PORT" \
            -m conntrack --ctstate ESTABLISHED,RELATED \
            -m comment --comment "$RET_COMMENT" \
            -j ACCEPT 2>/dev/null; then

            iptables -A FORWARD \
                -p "$proto" -s "$TARGET_IP" --sport "$TARGET_PORT" \
                -m conntrack --ctstate ESTABLISHED,RELATED \
                -m comment --comment "$RET_COMMENT" \
                -j ACCEPT
            changed=1
        fi

        # MASQUERADE
        if ! iptables -t nat -C POSTROUTING \
            -p "$proto" -d "$TARGET_IP" --dport "$TARGET_PORT" \
            -m comment --comment "$NAT_COMMENT" \
            -j MASQUERADE 2>/dev/null; then

            iptables -t nat -A POSTROUTING \
                -p "$proto" -d "$TARGET_IP" --dport "$TARGET_PORT" \
                -m comment --comment "$NAT_COMMENT" \
                -j MASQUERADE
            changed=1
        fi

        info "已配置 $proto 远程转发规则。"
    done

    (( changed )) && save_rules
}

# ---------- 查看规则 ----------

show_rules() {
    echo
    echo "========== NAT PREROUTING =========="
    iptables -t nat -L PREROUTING -n -v --line-numbers
    echo
    echo "========== NAT POSTROUTING =========="
    iptables -t nat -L POSTROUTING -n -v --line-numbers
    echo
    echo "========== FORWARD =========="
    iptables -L FORWARD -n -v --line-numbers
}

# ---------- 删除本脚本规则 ----------

delete_rules() {
    echo
    echo "请输入要删除的规则备注关键词。"
    echo "例如：pf-local 或 pf-remote"
    read -rp "关键词: " keyword

    [[ -n "$keyword" ]] || {
        error "关键词不能为空"
        return 1
    }

    local table chain
    local changed=0

    for table in nat filter; do
        if [[ "$table" == "nat" ]]; then
            chains=(PREROUTING POSTROUTING)
        else
            chains=(FORWARD)
        fi

        for chain in "${chains[@]}"; do
            while IFS= read -r line; do
                [[ "$line" == *"--comment $keyword"* ]] || continue

                local rule
                rule=$(sed -E 's/^-A /-D /' <<< "$line")

                if [[ "$table" == "nat" ]]; then
                    iptables -t nat $rule
                else
                    iptables $rule
                fi

                changed=1
            done < <(iptables -t "$table" -S "$chain" 2>/dev/null || true)
        done
    done

    if (( changed )); then
        save_rules
        info "匹配规则已删除。"
    else
        warn "没有找到匹配规则。"
    fi
}

# ---------- 主菜单 ----------

while true; do
    echo
    echo "================================"
    echo "       VPS 端口转发管理"
    echo "================================"
    echo "1. 添加远程服务器转发"
    echo "2. 添加本机端口转发"
    echo "3. 查看现有规则"
    echo "4. 删除转发规则"
    echo "0. 退出"
    echo "================================"

    read -rp "请选择操作: " choice

    case "$choice" in
        1) add_remote ;;
        2) add_local ;;
        3) show_rules ;;
        4) delete_rules ;;
        0) exit 0 ;;
        *) error "无效选择" ;;
    esac
done
