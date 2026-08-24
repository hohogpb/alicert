#!/usr/bin/env bash
set -Eeuo pipefail

#
# issue-https-cert.sh
#
# Ubuntu / Debian
# Nginx + acme.sh + Let's Encrypt + Aliyun DNS-01
#
# 用法：
#   ./issue-https-cert.sh example.com
#
# 默认申请：
#   example.com
#   www.example.com
#   *.example.com
#
# 必须设置：
#   export Ali_Key="..."
#   export Ali_Secret="..."
#
# 可选：
#   export ACME_EMAIL="you@example.com"
#   export ACME_WWW=1
#   export ACME_WILDCARD=1
#   export CERT_DIR="/etc/nginx/ssl"
#   export RELOADCMD="systemctl reload nginx"
#   export ACME_SH="/root/.acme.sh/acme.sh"
#

SCRIPT_NAME="$(basename "$0")"

###############################################################################
# 基础配置
###############################################################################

DOMAIN="${1:-}"

CERT_DIR="${CERT_DIR:-/etc/nginx/ssl}"

ACME_EMAIL="${ACME_EMAIL:-}"

ACME_WWW="${ACME_WWW:-0}"
ACME_WILDCARD="${ACME_WILDCARD:-1}"

ACME_HOME="${ACME_HOME:-$HOME/.acme.sh}"
ACME_SH_BIN="${ACME_SH:-$ACME_HOME/acme.sh}"

###############################################################################
# 日志
###############################################################################

log() {
    printf '[INFO] %s\n' "$*"
}

warn() {
    printf '[WARN] %s\n' "$*" >&2
}

error() {
    printf '[ERROR] %s\n' "$*" >&2
}

die() {
    error "$*"
    exit 1
}

###############################################################################
# 错误处理
###############################################################################

on_error() {
    local exit_code=$?
    local line_no=$1

    error "脚本执行失败。"
    error "line: ${line_no}"
    error "exit code: ${exit_code}"

    exit "$exit_code"
}

trap 'on_error $LINENO' ERR

###############################################################################
# usage
###############################################################################

usage() {
    cat <<'EOF'

Let's Encrypt HTTPS certificate installer

用法：

  ./issue-https-cert.sh <domain>

示例：

  export Ali_Key="LTAIxxxxxxxx"
  export Ali_Secret="xxxxxxxx"

  ./issue-https-cert.sh example.com


推荐：

  export ACME_EMAIL="admin@example.com"
  export Ali_Key="LTAIxxxxxxxx"
  export Ali_Secret="xxxxxxxx"

  ./issue-https-cert.sh example.com


默认申请：

  example.com
  www.example.com
  *.example.com


关闭 www：

  ACME_WWW=0 ./issue-https-cert.sh example.com


关闭 wildcard：

  ACME_WILDCARD=0 ./issue-https-cert.sh example.com


自定义证书目录：

  CERT_DIR="/opt/certs" ./issue-https-cert.sh example.com


Docker nginx：

  RELOADCMD='docker compose exec -T nginx nginx -s reload' \
    ./issue-https-cert.sh example.com


环境变量：

  Ali_Key
      阿里云 AccessKey ID

  Ali_Secret
      阿里云 AccessKey Secret

  ACME_EMAIL
      Let's Encrypt 账户邮箱

  ACME_WWW
      是否申请 www 子域名
      默认：1

  ACME_WILDCARD
      是否申请 wildcard
      默认：1

  CERT_DIR
      证书输出目录
      默认：/etc/nginx/ssl

  RELOADCMD
      证书续期后执行的 reload 命令

  ACME_SH
      acme.sh 可执行文件路径


输出：

  /etc/nginx/ssl/example.com.key
  /etc/nginx/ssl/example.com.fullchain.cer

EOF
}

###############################################################################
# 参数
###############################################################################

if [[ -z "$DOMAIN" || "$DOMAIN" == "-h" || "$DOMAIN" == "--help" ]]; then
    usage
    exit 0
fi

###############################################################################
# 检查 Bash
###############################################################################

if [[ -z "${BASH_VERSION:-}" ]]; then
    die "必须使用 bash 执行此脚本。"
fi

###############################################################################
# 检查 root
###############################################################################

if [[ "${EUID}" -ne 0 ]]; then
    die "请使用 root 运行此脚本，例如：

  sudo $SCRIPT_NAME $DOMAIN
"
fi

###############################################################################
# 检查系统
###############################################################################

if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release

    log "OS: ${PRETTY_NAME:-unknown}"
else
    warn "无法检测 /etc/os-release。"
fi

###############################################################################
# 检查域名
###############################################################################

if [[ "$DOMAIN" =~ [[:space:]] ]]; then
    die "域名不能包含空格：$DOMAIN"
fi

if [[ "$DOMAIN" == *"/"* ]]; then
    die "域名格式错误：$DOMAIN"
fi

if [[ "$DOMAIN" != *.* ]]; then
    die "请输入完整域名，例如：example.com"
fi

###############################################################################
# 检查环境变量
###############################################################################

if [[ -z "${Ali_Key:-}" ]]; then
    die "未设置 Ali_Key。

例如：

  export Ali_Key=\"LTAIxxxxxxxx\"
"
fi

if [[ -z "${Ali_Secret:-}" ]]; then
    die "未设置 Ali_Secret。

例如：

  export Ali_Secret=\"xxxxxxxx\"
"
fi

###############################################################################
# 检查依赖
###############################################################################

install_packages() {
    local packages=()

    command -v curl >/dev/null 2>&1 || packages+=("curl")
    command -v openssl >/dev/null 2>&1 || packages+=("openssl")
    command -v tar >/dev/null 2>&1 || packages+=("tar")

    if (( ${#packages[@]} == 0 )); then
        return
    fi

    log "缺少依赖：${packages[*]}"

    if command -v apt-get >/dev/null 2>&1; then
        log "正在安装依赖：${packages[*]}"

        export DEBIAN_FRONTEND=noninteractive

        apt-get update
        apt-get install -y "${packages[@]}"
    else
        die "当前系统没有 apt-get，请手动安装：${packages[*]}"
    fi
}

install_packages

###############################################################################
# 检查 curl
###############################################################################

command -v curl >/dev/null 2>&1 || die "未找到 curl。"

###############################################################################
# 检查 nginx
###############################################################################

NGINX_AVAILABLE=0

if command -v nginx >/dev/null 2>&1; then
    NGINX_AVAILABLE=1
    log "nginx: $(nginx -v 2>&1)"
elif [[ -d "/etc/nginx" ]]; then
    warn "未找到 nginx 命令，但 /etc/nginx 存在。"
    warn "将继续执行证书申请。"
else
    warn "未检测到 nginx。"
    warn "如果只是申请证书，可以继续。"
fi

###############################################################################
# 创建证书目录
###############################################################################

mkdir -p "$CERT_DIR"

chmod 755 "$CERT_DIR"

log "Certificate directory: $CERT_DIR"

###############################################################################
# 安装 acme.sh
###############################################################################

install_acme_sh() {

    log "acme.sh not found."

    log "Installing acme.sh..."

    local installer="/tmp/acme-install.sh"

    rm -f "$installer"

    log "Downloading acme.sh installer..."

    curl \
        --fail \
        --show-error \
        --silent \
        --location \
        --retry 3 \
        --connect-timeout 15 \
        --max-time 120 \
        "https://get.acme.sh" \
        -o "$installer"

    chmod 700 "$installer"

    log "Running acme.sh installer..."

    if [[ -n "$ACME_EMAIL" ]]; then

        bash "$installer" email="$ACME_EMAIL"

    else

        bash "$installer"

    fi

    rm -f "$installer"

    ACME_SH_BIN="$ACME_HOME/acme.sh"
}

if [[ ! -x "$ACME_SH_BIN" ]]; then
    install_acme_sh
fi

###############################################################################
# 检查 acme.sh
###############################################################################

if [[ ! -x "$ACME_SH_BIN" ]]; then

    error "未找到 acme.sh："
    error "$ACME_SH_BIN"

    error ""
    error "可以手动测试："
    error ""
    error "  curl -fsSL https://get.acme.sh -o /tmp/acme-install.sh"
    error "  bash /tmp/acme-install.sh"

    exit 2
fi

log "acme.sh: $ACME_SH_BIN"

ACME_VERSION="$("$ACME_SH_BIN" --version 2>/dev/null || true)"

if [[ -n "$ACME_VERSION" ]]; then
    log "$ACME_VERSION"
fi

###############################################################################
# 设置 Let's Encrypt
###############################################################################

log "Setting default CA: Let's Encrypt"

"$ACME_SH_BIN" \
    --set-default-ca \
    --server letsencrypt

###############################################################################
# 设置申请参数
###############################################################################

ISSUE_ARGS=(
    --issue
    -d "$DOMAIN"
    --dns dns_ali
)

###############################################################################
# www
###############################################################################

if [[ "$ACME_WWW" == "1" ]]; then

    log "Add domain: www.$DOMAIN"

    ISSUE_ARGS+=(
        -d "www.$DOMAIN"
    )

fi

###############################################################################
# wildcard
###############################################################################

if [[ "$ACME_WILDCARD" == "1" ]]; then

    log "Add wildcard: *.$DOMAIN"

    ISSUE_ARGS+=(
        -d "*.$DOMAIN"
    )

fi

###############################################################################
# 显示签发目标
###############################################################################

log "Certificate domains:"

printf '  - %s\n' "$DOMAIN"

if [[ "$ACME_WWW" == "1" ]]; then
    printf '  - %s\n' "www.$DOMAIN"
fi

if [[ "$ACME_WILDCARD" == "1" ]]; then
    printf '  - %s\n' "*.$DOMAIN"
fi

###############################################################################
# 签发证书
###############################################################################

log "Issuing certificate using Aliyun DNS-01..."

"$ACME_SH_BIN" "${ISSUE_ARGS[@]}"

###############################################################################
# 证书路径
###############################################################################

KEY_PATH="$CERT_DIR/$DOMAIN.key"

FULLCHAIN_PATH="$CERT_DIR/$DOMAIN.fullchain.cer"

CA_PATH="$CERT_DIR/$DOMAIN.ca.cer"

CERT_PATH="$CERT_DIR/$DOMAIN.cer"

###############################################################################
# Reload nginx command
###############################################################################

DEFAULT_RELOADCMD=""

if [[ -n "${RELOADCMD:-}" ]]; then

    DEFAULT_RELOADCMD="$RELOADCMD"

elif command -v systemctl >/dev/null 2>&1 \
    && systemctl list-unit-files nginx.service >/dev/null 2>&1; then

    DEFAULT_RELOADCMD="systemctl reload nginx"

elif command -v service >/dev/null 2>&1; then

    DEFAULT_RELOADCMD="service nginx reload"

elif command -v nginx >/dev/null 2>&1; then

    DEFAULT_RELOADCMD="nginx -s reload"

fi

###############################################################################
# 安装证书
###############################################################################

INSTALL_ARGS=(
    --install-cert
    -d "$DOMAIN"
    --key-file "$KEY_PATH"
    --fullchain-file "$FULLCHAIN_PATH"
)

if [[ -n "$DEFAULT_RELOADCMD" ]]; then

    log "Reload command: $DEFAULT_RELOADCMD"

    INSTALL_ARGS+=(
        --reloadcmd "$DEFAULT_RELOADCMD"
    )

else

    warn "未找到 nginx reload 命令。"

fi

###############################################################################
# 安装
###############################################################################

log "Installing certificate..."

"$ACME_SH_BIN" "${INSTALL_ARGS[@]}"

###############################################################################
# 权限
###############################################################################

if [[ -f "$KEY_PATH" ]]; then
    chmod 600 "$KEY_PATH"
fi

if [[ -f "$FULLCHAIN_PATH" ]]; then
    chmod 644 "$FULLCHAIN_PATH"
fi

if [[ -f "$CERT_PATH" ]]; then
    chmod 644 "$CERT_PATH"
fi

if [[ -f "$CA_PATH" ]]; then
    chmod 644 "$CA_PATH"
fi

###############################################################################
# 检查证书
###############################################################################

if [[ ! -f "$KEY_PATH" ]]; then
    die "证书私钥不存在：$KEY_PATH"
fi

if [[ ! -f "$FULLCHAIN_PATH" ]]; then
    die "fullchain 证书不存在：$FULLCHAIN_PATH"
fi

###############################################################################
# 检查证书信息
###############################################################################

log "Certificate information:"

openssl x509 \
    -in "$FULLCHAIN_PATH" \
    -noout \
    -subject \
    -issuer \
    -dates \
    2>/dev/null || true

###############################################################################
# 检查 nginx 配置
###############################################################################

if [[ "$NGINX_AVAILABLE" == "1" ]]; then

    log "Testing nginx configuration..."

    if nginx -t; then

        log "nginx configuration OK."

    else

        warn "nginx configuration test failed."
        warn "证书已经安装，但 nginx 配置存在问题。"

    fi

fi

###############################################################################
# 完成
###############################################################################

echo

printf '============================================================\n'
printf ' HTTPS certificate installed successfully\n'
printf '============================================================\n'
printf '\n'

printf 'Domain:\n'
printf '  %s\n\n' "$DOMAIN"

printf 'Private key:\n'
printf '  %s\n\n' "$KEY_PATH"

printf 'Full chain:\n'
printf '  %s\n\n' "$FULLCHAIN_PATH"

if [[ "$ACME_WWW" == "1" ]]; then
    printf 'WWW:\n'
    printf '  www.%s\n\n' "$DOMAIN"
fi

if [[ "$ACME_WILDCARD" == "1" ]]; then
    printf 'Wildcard:\n'
    printf '  *.%s\n\n' "$DOMAIN"
fi

printf '============================================================\n'
printf ' Auto renewal is managed by acme.sh\n'
printf '============================================================\n'
printf '\n'
