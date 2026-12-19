#!/usr/bin/env bash
#
# TCP 端口转发一键安装脚本
# 每次运行创建一个独立转发：本机监听端口 -> 目标域名/IP:端口。
# 支持在同一台机器上运行多次；每个监听端口生成一个独立的 systemd 服务。
# 用法：
#   bash tcp-forwarder.sh                       # 交互输入（本机端口默认 666）
#   bash tcp-forwarder.sh 666 08100901.xyz 443  # 依次为：本机端口 目标域名/IP 目标端口
# 支持常见使用 systemd 的 Linux 发行版。
#
set -Eeuo pipefail

LISTEN_PORT=""
TARGET_HOST=""
TARGET_PORT=""
SERVICE_NAME=""
SERVICE_FILE=""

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

# 可选参数：$1 本机监听端口，$2 目标域名/IP，$3 目标端口。
LISTEN_PORT="${1:-}"
TARGET_HOST="${2:-}"
TARGET_PORT="${3:-}"

if [[ -z "$LISTEN_PORT" ]]; then
    read -r -p "请输入本机监听端口（默认 666，直接回车使用 666）： " LISTEN_PORT
fi
LISTEN_PORT="${LISTEN_PORT//[[:space:]]/}"
LISTEN_PORT="${LISTEN_PORT:-666}"
[[ "$LISTEN_PORT" =~ ^[0-9]{1,5}$ ]] || fail "本机监听端口必须是 1 到 65535 之间的数字。"
(( LISTEN_PORT >= 1 && LISTEN_PORT <= 65535 )) || fail "本机监听端口范围必须是 1 到 65535。"

SERVICE_NAME="tcp-forwarder-${LISTEN_PORT}"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

if [[ -z "$TARGET_HOST" ]]; then
    read -r -p "请输入目标域名或 IP（例如 08100901.xyz）： " TARGET_HOST
fi
TARGET_HOST="${TARGET_HOST//[[:space:]]/}"
[[ -n "$TARGET_HOST" ]] || fail "目标域名/IP 不能为空。"
valid_host "$TARGET_HOST" || fail "域名/IP 格式不正确。请只输入域名或 IPv4，不要输入 http://、https:// 或路径。"

if [[ -z "$TARGET_PORT" ]]; then
    read -r -p "请输入目标端口（例如 443）： " TARGET_PORT
fi
TARGET_PORT="${TARGET_PORT//[[:space:]]/}"
[[ "$TARGET_PORT" =~ ^[0-9]{1,5}$ ]] || fail "目标端口必须是 1 到 65535 之间的数字。"
(( TARGET_PORT >= 1 && TARGET_PORT <= 65535 )) || fail "目标端口范围必须是 1 到 65535。"

# 检查本机监听端口是否已被其他程序占用。
if command -v ss >/dev/null 2>&1; then
    if ss -lntH "( sport = :${LISTEN_PORT} )" | grep -q .; then
        fail "本机 TCP ${LISTEN_PORT} 端口已被占用。请先停止占用该端口的程序（可用 ss -lntp 查看），或换一个本机端口。"
    fi
elif command -v netstat >/dev/null 2>&1; then
    if netstat -lnt 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${LISTEN_PORT}$"; then
        fail "本机 TCP ${LISTEN_PORT} 端口已被占用。请先停止占用该端口的程序（可用 netstat -lntp 查看），或换一个本机端口。"
    fi
fi

install_socat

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
    ok "TCP 转发服务已启动，并已设置开机自启。"
else
    systemctl --no-pager --full status "${SERVICE_NAME}.service" || true
    fail "服务启动失败，请查看上方错误和日志。"
fi

printf '\n'
printf '%s\n' "================ 配置完成 ================"
printf '服务名称：%s\n' "$SERVICE_NAME"
printf '监听地址：本机所有 IPv4/IPv6 接口的 TCP %s 端口（由 socat 默认监听行为决定）\n' "$LISTEN_PORT"
printf '转发目标：%s:%s\n' "$TARGET_HOST" "$TARGET_PORT"
printf '开机自启：已启用\n'
printf '\n'
printf '%s\n' "常用管理命令："
printf '查看状态： systemctl status %s\n' "$SERVICE_NAME"
printf '查看日志： journalctl -u %s -f\n' "$SERVICE_NAME"
printf '重启服务： systemctl restart %s\n' "$SERVICE_NAME"
printf '停止服务： systemctl stop %s\n' "$SERVICE_NAME"
printf '\n'
printf '%s\n' "提示：再次运行本脚本并换一个本机端口，可添加更多转发。"
printf '\n'
