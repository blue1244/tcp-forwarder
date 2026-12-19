#!/usr/bin/env bash
#
# TCP 端口转发一键安装脚本（交互式多转发）
# 运行后按提示依次输入：本机监听端口、目标域名/IP、目标端口。
# 每个本机端口生成一个独立的 systemd 服务；可以连续添加多条，直接回车结束。
# 支持常见使用 systemd 的 Linux 发行版。
#
set -Eeuo pipefail

info() { printf '\033[1;34m[信息]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[成功]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[提示]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || fail "请使用 root 运行：sudo bash $0"

command -v systemctl >/dev/null 2>&1 || fail "未检测到 systemctl。本脚本目前要求使用 systemd 的 Linux 系统（不支持 Docker 容器内无 systemd、OpenRC 或 BSD）。"
systemctl is-system-running >/dev/null 2>&1 || {
    state="$(systemctl is-system-running 2>/dev/null || true)"
    [[ "$state" == "degraded" ]] || fail "systemd 当前不可正常使用（状态：${state:-unknown}）。"
}

# 安装 socat：按系统可用的包管理器自动选择。
install_socat() {
    if command -v socat >/dev/null 2>&1; then
        ok "已安装 socat"
        return
    fi

    info "正在检测包管理器并安装 socat..."
    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y socat
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y socat
    elif command -v yum >/dev/null 2>&1; then
        yum install -y socat
    elif command -v zypper >/dev/null 2>&1; then
        zypper --non-interactive install socat
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm socat
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache socat
    else
        fail "未找到受支持的包管理器（apt/dnf/yum/zypper/pacman/apk）。请先手动安装 socat 后重新运行。"
    fi

    command -v socat >/dev/null 2>&1 || fail "socat 安装后仍无法找到，请检查系统软件源。"
    ok "socat 安装完成"
}

valid_host() {
    local host="$1"
    # 接受 IPv4 或普通 DNS 主机名；有意不接受 URL、路径、空格和 IPv6 字面量。
    [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
    [[ "$host" != *..* ]] || return 1
    [[ ${#host} -le 253 ]] || return 1
    return 0
}

valid_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] || return 1
    (( 10#$port >= 1 && 10#$port <= 65535 )) || return 1
    return 0
}

port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -lntH "( sport = :${port} )" | grep -q .
    elif command -v netstat >/dev/null 2>&1; then
        netstat -lnt 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}$"
    else
        return 1
    fi
}

install_socat

declare -a ADDED=()
added=0

while true; do
    if ! read -r -p "请输入本机监听端口（例如 666；直接回车结束）： " LISTEN_PORT; then
        break
    fi
    LISTEN_PORT="${LISTEN_PORT//[[:space:]]/}"
    if [[ -z "$LISTEN_PORT" ]]; then
        break
    fi
    if ! valid_port "$LISTEN_PORT"; then
        warn "本机监听端口必须是 1 到 65535 之间的数字。"
        continue
    fi
    LISTEN_PORT="$((10#$LISTEN_PORT))"
    if port_in_use "$LISTEN_PORT"; then
        warn "本机 TCP ${LISTEN_PORT} 端口已被占用。请先停止占用它的服务，或换一个本机端口。"
        continue
    fi

    while true; do
        if ! read -r -p "请输入目标域名或 IP（例如 08100901.xyz）： " TARGET_HOST; then
            break 2
        fi
        TARGET_HOST="${TARGET_HOST//[[:space:]]/}"
        if [[ -z "$TARGET_HOST" ]]; then
            warn "目标域名/IP 不能为空。"
            continue
        fi
        if ! valid_host "$TARGET_HOST"; then
            warn "域名/IP 格式不正确。请只输入域名或 IPv4，不要输入 http://、https:// 或路径。"
            continue
        fi
        break
    done

    while true; do
        if ! read -r -p "请输入目标端口（例如 443）： " TARGET_PORT; then
            break 2
        fi
        TARGET_PORT="${TARGET_PORT//[[:space:]]/}"
        if ! valid_port "$TARGET_PORT"; then
            warn "目标端口必须是 1 到 65535 之间的数字。"
            continue
        fi
        TARGET_PORT="$((10#$TARGET_PORT))"
        break
    done

    SERVICE_NAME="tcp-forwarder-${LISTEN_PORT}"
    SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

    # 生成 systemd 服务。目标字段已做严格字符校验，避免写入任意命令。
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=TCP port forwarding ${LISTEN_PORT} to ${TARGET_HOST}:${TARGET_PORT}
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/socat TCP-LISTEN:${LISTEN_PORT},reuseaddr,fork TCP:${TARGET_HOST}:${TARGET_PORT},connect-timeout=10
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

    chmod 644 "$SERVICE_FILE"
    systemctl daemon-reload
    systemctl enable --now "${SERVICE_NAME}.service"
    sleep 1

    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        ok "已添加转发：${LISTEN_PORT} -> ${TARGET_HOST}:${TARGET_PORT}（服务：${SERVICE_NAME}）"
        ADDED+=("${SERVICE_NAME}: ${LISTEN_PORT} -> ${TARGET_HOST}:${TARGET_PORT}")
        added=$((added + 1))
    else
        systemctl --no-pager --full status "${SERVICE_NAME}.service" || true
        warn "服务启动失败：${SERVICE_NAME}。本次继续处理其他转发。"
    fi

    printf '\n'
done

printf '\n'
if (( added == 0 )); then
    warn "本次没有添加任何转发。"
else
    ok "本次共添加 ${added} 条转发："
    for item in "${ADDED[@]}"; do
        printf '  %s\n' "$item"
    done
    printf '\n'
    printf '%s\n' "管理某个服务："
    printf '  systemctl status tcp-forwarder-<本机端口>\n'
    printf '  journalctl -u tcp-forwarder-<本机端口> -f\n'
fi
printf '\n'
