#!/usr/bin/env bash
set -euo pipefail

#
# issue-https-cert.sh
#
# 目标
#   用“只传一个域名”的方式，自动签发并安装 Let’s Encrypt 证书。
#
# 工作方式（仅 Aliyun DNS-01，无需开放端口）
#   本脚本强制使用 acme.sh 的 DNS-01（dns_ali）方式签发证书。
#   适用于阿里云服务器部署、且域名 DNS 托管在阿里云的场景。
#
# 你只需要传一个域名，但必须提前设置环境变量：
#   export Ali_Key="..."
#   export Ali_Secret="..."
#
# 可选：申请通配符证书（*.example.com）：
#   export ACME_WILDCARD=1
#
# 可选：同时把 www 子域名加入同一张证书（www.example.com）：
#   export ACME_WWW=1
#
# 文件输出位置
#   - 默认：/etc/nginx/ssl/<域名>.key 和 /etc/nginx/ssl/<域名>.fullchain.cer
#   - 可选：可用 CERT_DIR 覆盖输出目录
#
# 注意
#   本脚本面向“宿主机安装了 nginx 的场景”，会检查 nginx 是否存在；
#   若你是 Docker 方式运行 nginx，可以通过 CERT_DIR 覆盖为项目目录（例如 ./certs），
#   并自行配置容器挂载。


usage() {
  cat <<'USAGE'
用法：
  ./scripts/issue-https-cert.sh <域名>

它会做什么：
  - 用 acme.sh 通过 Aliyun DNS-01（dns_ali）方式签发证书（不依赖 80/443 端口）
  - 安装输出：/etc/nginx/ssl/<域名>.key 和 /etc/nginx/ssl/<域名>.fullchain.cer

前置条件：
  - 域名 DNS 托管在阿里云
  - 需要设置环境变量：Ali_Key、Ali_Secret

可选环境变量：
  - ACME_EMAIL：安装 acme.sh 时使用的邮箱（推荐设置）
  - ACME_SH：   acme.sh 可执行文件路径（默认：~/.acme.sh/acme.sh）
  - CERT_DIR：   覆盖证书输出目录（默认：/etc/nginx/ssl）
  - RELOADCMD：  安装/续期后执行的命令（用于 reload nginx；不设置则自动尝试 systemctl/service/nginx）
  - ACME_WWW：   是否把 www 子域名加入同一张证书（1 表示开启）
  - ACME_WILDCARD：是否申请通配符证书（1 表示开启，仅 dns_ali 模式支持）

示例：
  ACME_EMAIL=me@example.com ./scripts/issue-https-cert.sh h-player.com
  # Aliyun DNS-01（不依赖端口），只传域名
  export Ali_Key="***"
  export Ali_Secret="***"
  ./scripts/issue-https-cert.sh h-player.com

  # Aliyun DNS-01 + 通配符
  export Ali_Key="***"
  export Ali_Secret="***"
  export ACME_WILDCARD=1
  ./scripts/issue-https-cert.sh h-player.com

  # Aliyun DNS-01 + www + 通配符（同一张证书包含主域名、www、*）
  export Ali_Key="***"
  export Ali_Secret="***"
  export ACME_WWW=1
  export ACME_WILDCARD=1
  ./scripts/issue-https-cert.sh h-player.com

  # 如果你用的是 Docker / 自定义目录，可覆盖输出目录（示例：输出到项目 ./certs）
  export CERT_DIR="$(pwd)/certs"
  ./scripts/issue-https-cert.sh h-player.com

  RELOADCMD='docker compose -f docker-compose.prod.yml -f docker-compose.prod.https.yml exec -T web nginx -s reload' \
    ./scripts/issue-https-cert.sh h-player.com
USAGE
}

# 唯一必填参数：一个主域名（apex domain），例如：example.com
# 说明：本脚本使用 Aliyun DNS-01（dns_ali），因此可以申请通配符证书（*.example.com）。
DOMAIN="${1:-}"
if [[ -z "$DOMAIN" || "$DOMAIN" == "-h" || "$DOMAIN" == "--help" ]]; then
  usage
  exit 1
fi

# 根据脚本所在路径推算仓库根目录，避免依赖当前工作目录。
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 允许通过环境变量覆盖目录。默认写入宿主机 nginx 目录。
CERT_DIR="${CERT_DIR:-/etc/nginx/ssl}"

ACME_WILDCARD="${ACME_WILDCARD:-0}"
ACME_WWW="${ACME_WWW:-0}"

# acme.sh 默认安装在 ~/.acme.sh；如果你自行管理位置，可以用 ACME_SH 覆盖。
ACME_SH_BIN="${ACME_SH:-$HOME/.acme.sh/acme.sh}"

# 先检查 nginx 是否存在（本脚本目标是把证书安装到 /etc/nginx/ssl）。
# 说明：只检查 nginx 是否安装/目录是否存在；不判断是否正在运行。
if ! command -v nginx >/dev/null 2>&1 && [[ ! -d "/etc/nginx" ]]; then
  echo "ERROR: 未检测到 nginx（或 /etc/nginx 不存在）。" >&2
  echo "请先安装 nginx，然后再运行本脚本。" >&2
  echo >&2
  echo "Ubuntu/Debian：sudo apt-get update && sudo apt-get install -y nginx" >&2
  echo "CentOS/RHEL：  sudo yum install -y nginx" >&2
  echo "Alma/Rocky：   sudo dnf install -y nginx" >&2
  exit 3
fi

# 签发前确保证书输出目录存在。
# 如果输出到 /etc/nginx/ssl，一般需要 root 权限（建议用 sudo 运行脚本）。
if [[ "$CERT_DIR" == "/etc/nginx/ssl" || "$CERT_DIR" == /etc/nginx/ssl/* ]]; then
  if [[ "${EUID:-$(id -u)}" != "0" ]]; then
    echo "ERROR: 目标目录是 $CERT_DIR，通常需要 root 权限写入。" >&2
    echo "Hint: 请使用 sudo 运行，例如：sudo ./scripts/issue-https-cert.sh $DOMAIN" >&2
    exit 4
  fi
fi

mkdir -p "$CERT_DIR"

# 如果系统里还没有 acme.sh，就尝试安装。
# 这里做轻量处理：只要有 curl，就走官方安装脚本。
if [[ ! -x "$ACME_SH_BIN" ]]; then
  if command -v curl >/dev/null 2>&1; then
    # ACME_EMAIL 非必填但强烈建议设置：用于 Let’s Encrypt 账户通知。
    # 不设置也能安装，但可能不会注册邮箱信息。
    curl https://get.acme.sh | sh -s "email=${ACME_EMAIL:-}" || true
  else
    echo "ERROR: 未找到 curl；请手动安装 acme.sh。" >&2
    exit 2
  fi
  ACME_SH_BIN="$HOME/.acme.sh/acme.sh"
fi

# 如果仍然找不到 acme.sh，则直接失败（避免后续输出误导信息）。
if [[ ! -x "$ACME_SH_BIN" ]]; then
  echo "ERROR: 未找到 acme.sh：$ACME_SH_BIN" >&2
  echo "Hint: 可尝试执行：curl https://get.acme.sh | sh -s email=you@example.com" >&2
  exit 2
fi

# 确保默认 CA 是 Let’s Encrypt。
# 这一步是幂等的，重复执行不会有副作用。
"$ACME_SH_BIN" --set-default-ca --server letsencrypt >/dev/null || true

# 签发（或续期）证书（Aliyun DNS-01）。
# 需要提前设置：Ali_Key / Ali_Secret
if [[ -z "${Ali_Key:-}" || -z "${Ali_Secret:-}" ]]; then
  echo "ERROR: 未设置 Ali_Key / Ali_Secret，无法使用 Aliyun DNS-01（dns_ali）模式。" >&2
  echo "Hint: export Ali_Key=...; export Ali_Secret=..." >&2
  exit 2
fi

ISSUE_ARGS=(--issue -d "$DOMAIN" --dns dns_ali)

# 把 www 子域名加入同一张证书（可选）。
if [[ "$ACME_WWW" == "1" ]]; then
  ISSUE_ARGS+=(-d "www.$DOMAIN")
fi

# 通配符证书（可选）。
if [[ "$ACME_WILDCARD" == "1" ]]; then
  ISSUE_ARGS+=(-d "*.$DOMAIN")
fi

"$ACME_SH_BIN" "${ISSUE_ARGS[@]}"

# 将证书安装到固定路径，便于 nginx 配置引用：
# - <domain>.key：私钥
# - <domain>.fullchain.cer：服务器证书 + 中间证书链
KEY_PATH="$CERT_DIR/$DOMAIN.key"
FULLCHAIN_PATH="$CERT_DIR/$DOMAIN.fullchain.cer"

# 默认自动生成 reload 命令：
# - 优先 systemd（systemctl reload nginx）
# - 其次 SysV（service nginx reload/force-reload）
# - 最后直接调用 nginx -s reload
#
# 说明：acme.sh 会把 reloadcmd 记录下来，用于后续自动续期后的 reload。
DEFAULT_RELOADCMD=""
if command -v systemctl >/dev/null 2>&1; then
  DEFAULT_RELOADCMD="systemctl reload nginx"
elif command -v service >/dev/null 2>&1; then
  # force-reload 在部分发行版上更可靠
  DEFAULT_RELOADCMD="service nginx reload || service nginx force-reload"
elif command -v nginx >/dev/null 2>&1; then
  DEFAULT_RELOADCMD="nginx -s reload"
fi

INSTALL_ARGS=(
  --install-cert
  -d "$DOMAIN"
  --key-file "$KEY_PATH"
  --fullchain-file "$FULLCHAIN_PATH"
)

# 可选：证书安装/续期后执行的命令。
# 常见用途：reload nginx 以加载新的证书。
if [[ -n "${RELOADCMD:-}" ]]; then
  INSTALL_ARGS+=(--reloadcmd "$RELOADCMD")
elif [[ -n "$DEFAULT_RELOADCMD" ]]; then
  INSTALL_ARGS+=(--reloadcmd "$DEFAULT_RELOADCMD")
fi

# 执行安装（以及可选的 reload）。
"$ACME_SH_BIN" "${INSTALL_ARGS[@]}"

# 最终输出：保持简洁，但明确告诉你证书文件在哪里。
echo
printf 'OK: issued & installed certs for %s\n' "$DOMAIN"
printf ' - key:       %s\n' "$KEY_PATH"
printf ' - fullchain: %s\n' "$FULLCHAIN_PATH"
