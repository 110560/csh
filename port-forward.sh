cat > /root/port-forward.sh <<'EOF'
#!/bin/bash

set -e

echo "======================================"
echo "       VPS 端口转发配置工具"
echo "======================================"

# 1. 安装软件
echo "[1/5] 安装 iptables..."
apt update
DEBIAN_FRONTEND=noninteractive apt install -y iptables iptables-persistent

# 2. 检查 IPv4 转发
echo
echo "[2/5] 检查 IPv4 转发状态..."

IP_FORWARD=$(sysctl -n net.ipv4.ip_forward)

if [ "$IP_FORWARD" != "1" ]; then
    echo "检测到 IPv4 转发未开启，正在开启..."

    cat > /etc/sysctl.d/99-ip-forward.conf <<SYSCTL
net.ipv4.ip_forward=1
SYSCTL

    sysctl -w net.ipv4.ip_forward=1
    sysctl --system >/dev/null

    echo "IPv4 转发已开启并设置永久生效"
else
    echo "IPv4 转发已经开启"
fi

# 3. 输入监听端口
echo
echo "[3/5] 设置监听端口"
read -rp "请输入监听端口或范围 (例如 42891-44891): " LOCAL_PORT

if ! [[ "$LOCAL_PORT" =~ ^[0-9]+(-[0-9]+)?$ ]]; then
    echo "端口格式错误"
    exit 1
fi

# 4. 选择目标
echo
echo "[4/5] 选择转发目标"
echo "1. 远程服务器"
echo "2. 本机"
read -rp "请选择 [1/2]: " TARGET_MODE

case "$TARGET_MODE" in
    1)
        read -rp "请输入目标 IP: " TARGET_IP

        if ! [[ "$TARGET_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || ! python3 -c "import ipaddress; ipaddress.IPv4Address('$TARGET_IP')" 2>/dev/null; then
            echo "目标 IP 格式错误"
            exit 1
        fi
        ;;
    2)
        TARGET_IP="本机"
        ;;
    *)
        echo "选择错误"
        exit 1
        ;;
esac

read -rp "请输入目标端口: " TARGET_PORT

if ! [[ "$TARGET_PORT" =~ ^[0-9]+$ ]] || [ "$TARGET_PORT" -lt 1 ] || [ "$TARGET_PORT" -gt 65535 ]; then
    echo "目标端口错误"
    exit 1
fi

# 5. 选择协议
echo
echo "请选择转发协议"
echo "1. UDP"
echo "2. TCP"
echo "3. TCP + UDP"
read -rp "请选择 [1/2/3]: " PROTOCOL

case "$PROTOCOL" in
    1) PROTOCOLS=("udp") ;;
    2) PROTOCOLS=("tcp") ;;
    3) PROTOCOLS=("tcp" "udp") ;;
    *) echo "协议选择错误"; exit 1 ;;
esac

# 检查监听范围
if [[ "$LOCAL_PORT" == *-* ]]; then
    START=${LOCAL_PORT%-*}
    END=${LOCAL_PORT#*-}

    if [ "$START" -lt 1 ] || [ "$END" -gt 65535 ] || [ "$START" -gt "$END" ]; then
        echo "监听端口范围错误"
        exit 1
    fi
else
    if [ "$LOCAL_PORT" -lt 1 ] || [ "$LOCAL_PORT" -gt 65535 ]; then
        echo "监听端口错误"
        exit 1
    fi
fi

# 执行规则
echo
echo "[5/5] 正在配置转发..."

for PROTO in "${PROTOCOLS[@]}"; do

    if [ "$TARGET_MODE" = "1" ]; then

        iptables -t nat -C PREROUTING -p "$PROTO" --dport "$LOCAL_PORT" \
        -j DNAT --to-destination "$TARGET_IP:$TARGET_PORT" 2>/dev/null ||
        iptables -t nat -A PREROUTING -p "$PROTO" --dport "$LOCAL_PORT" \
        -j DNAT --to-destination "$TARGET_IP:$TARGET_PORT"

        iptables -t nat -C POSTROUTING -p "$PROTO" -d "$TARGET_IP" --dport "$TARGET_PORT" \
        -j MASQUERADE 2>/dev/null ||
        iptables -t nat -A POSTROUTING -p "$PROTO" -d "$TARGET_IP" --dport "$TARGET_PORT" \
        -j MASQUERADE

        iptables -C FORWARD -p "$PROTO" -d "$TARGET_IP" --dport "$TARGET_PORT" \
        -j ACCEPT 2>/dev/null ||
        iptables -I FORWARD -p "$PROTO" -d "$TARGET_IP" --dport "$TARGET_PORT" \
        -j ACCEPT

    else

        iptables -t nat -C PREROUTING -p "$PROTO" --dport "$LOCAL_PORT" \
        -j REDIRECT --to-ports "$TARGET_PORT" 2>/dev/null ||
        iptables -t nat -A PREROUTING -p "$PROTO" --dport "$LOCAL_PORT" \
        -j REDIRECT --to-ports "$TARGET_PORT"

    fi
done

netfilter-persistent save

echo
echo "======================================"
echo "          转发配置完成"
echo "======================================"
echo "监听端口: $LOCAL_PORT"
echo "转发目标: $TARGET_IP"
echo "目标端口: $TARGET_PORT"
echo "协议: $PROTOCOL"
echo
echo "查看 NAT 规则:"
echo "iptables -t nat -L -n -v"
echo
echo "查看 FORWARD 规则:"
echo "iptables -L FORWARD -n -v"
echo "======================================"
EOF

chmod +x /root/port-forward.sh
bash /root/port-forward.sh
