#!/usr/bin/env bash
# magpie 一键部署（Ubuntu 24.04 + Docker + Caddy）
#
#   sudo bash install.sh                                  打开菜单，按提示一步步安装（推荐）
#   sudo bash install.sh install --domain ai.example.com  全自动安装
#   sudo bash install.sh install --local                  不用域名，只监听本机（SSH 隧道访问）
#   sudo bash install.sh update | backup | restore | info | uninstall
#
# 可选参数 / 环境变量：
#   --official           改用上游镜像 ghcr.io/yetone/magpie:latest（不含你 fork 里的改动）
#   CF_API_TOKEN=xxx     域名托管在 Cloudflare 时，自动创建 A 记录（仅 DNS，不开代理）
#   FORK_IMAGE=...       换镜像地址（默认由 fork 的 GitHub Actions 编译；VPS 上从不编译）
set -Eeuo pipefail

RAW_URL="https://raw.githubusercontent.com/Eystasy/magpie/main/deploy/install.sh"
FORK_IMAGE="${FORK_IMAGE:-ghcr.io/eystasy/magpie:edge}"
OFFICIAL_IMAGE="ghcr.io/yetone/magpie:latest"

APP_DIR="/opt/magpie"
CONFIG_DIR="$APP_DIR/config"
ENV_FILE="$APP_DIR/magpie.env"       # 容器环境变量（含网页 key）
STATE_FILE="$APP_DIR/install.state"  # 域名、镜像来源、当前镜像
KEY_FILE="/root/magpie-gateway-key.txt"
BACKUP_DIR="/var/backups/magpie"
CMD_FILE="/usr/local/bin/magpie"
CADDYFILE="/etc/caddy/Caddyfile"
SITE="/etc/caddy/conf.d/magpie.caddy"
CADDY_CF_ENV="/etc/caddy/magpie-cloudflare.env"
CADDY_CF_DROPIN="/etc/systemd/system/caddy.service.d/magpie-cloudflare.conf"
CADDY_BIN="/usr/bin/caddy"
CADDY_RELEASE="https://github.com/Eystasy/notes-app/releases/download/caddy-cloudflare"
NGINX_SITE="/etc/nginx/sites-available/magpie"
NGINX_LINK="/etc/nginx/sites-enabled/magpie"
LE_CF_INI="/etc/letsencrypt/magpie-cloudflare.ini"
NAME="magpie"
OLD_SWAP="/swapfile-magpie-build"   # 旧版脚本编译时用的临时 swap

DOMAIN=""
MODE=""            # fork | official
PROXY=""           # caddy | nginx | other
TLS_MODE="http"    # http | dns
UI=""              # web | api
IMAGE=""

say()  { printf '\n\033[1;36m[magpie] %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m注意：%s\033[0m\n' "$*" >&2; }
fail() { printf '\n\033[1;31m错误：%s\033[0m\n' "$*" >&2; exit 1; }

state_get() { [[ -f "$STATE_FILE" ]] && sed -n "s/^$1=//p" "$STATE_FILE" | head -n1 || true; }
save_state() {
  printf 'DOMAIN=%s\nMODE=%s\nIMAGE=%s\nPROXY=%s\nTLS_MODE=%s\nUI=%s\n' \
    "$DOMAIN" "$MODE" "$IMAGE" "$PROXY" "$TLS_MODE" "$UI" > "$STATE_FILE"
}
load_state() {
  [[ -f "$STATE_FILE" ]] || fail '没有检测到已安装的 magpie，请先选 1-3 安装。'
  DOMAIN=$(state_get DOMAIN); MODE=$(state_get MODE); IMAGE=$(state_get IMAGE)
  PROXY=$(state_get PROXY); PROXY=${PROXY:-caddy}
  TLS_MODE=$(state_get TLS_MODE); TLS_MODE=${TLS_MODE:-http}
  UI=$(state_get UI); UI=${UI:-web}
}

port_busy() { [[ -n "$(ss -Hltn "sport = :$1" 2>/dev/null)" ]]; }
container_exists() { docker container inspect "$NAME" >/dev/null 2>&1; }

# ---------- 环境准备 ----------
install_deps() {
  say '安装系统依赖'
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y ca-certificates curl openssl python3 iproute2
  command -v docker >/dev/null || fail '没有找到 docker。'
  docker info >/dev/null 2>&1 || systemctl start docker || fail 'Docker 服务没有运行。'
}

# 清理旧版脚本在本机编译时留下的东西
cleanup_old_build() {
  if [[ -f "$OLD_SWAP" ]]; then
    swapoff "$OLD_SWAP" 2>/dev/null || true
    rm -f "$OLD_SWAP" || warn "$OLD_SWAP 仍在使用，重启后可手动删除。"
  fi
  rm -rf "$APP_DIR/src" "$APP_DIR/src.new"
}

# 得到要运行的镜像，结果写入 IMAGE
prepare_image() {
  local ref="$FORK_IMAGE"
  [[ "$MODE" != official ]] || ref="$OFFICIAL_IMAGE"
  say "拉取镜像：$ref"
  docker pull "$ref" || fail "拉取镜像失败。请确认 GitHub 上的 Docker 工作流已成功跑完，并且 magpie 镜像包已设为 Public。现有服务未改动。"
  # 固定到本次拉到的版本，更新失败时才能回到旧版本
  IMAGE="magpie-$MODE:$(date +%Y%m%d%H%M%S)"
  docker tag "$ref" "$IMAGE"
}

# ---------- 容器 ----------
write_env() {
  local key=""
  [[ -f "$ENV_FILE" ]] && key=$(sed -n 's/^MAGPIE_WEB_KEY=//p' "$ENV_FILE")
  [[ -n "$key" ]] || key=$(openssl rand -hex 24)
  local public="http://127.0.0.1:3425"
  [[ -z "$DOMAIN" ]] || public="https://$DOMAIN"
  (umask 077; printf 'MAGPIE_WEB_KEY=%s\nMAGPIE_PUBLIC_URL=%s\n' "$key" "$public" > "$ENV_FILE")
  # 不设置 MAGPIE_TRUST_PROXY：经过反向代理的请求必须带网关密钥
}

# 端口只发布在 127.0.0.1，公网只能经由反向代理访问
run_container() {
  local ports=(-p 127.0.0.1:3425:3425) cmd=(serve)
  if [[ "$UI" == web ]]; then
    ports+=(-p 127.0.0.1:3430:3430)
    cmd=(web --addr 0.0.0.0:3430 --no-open)
  fi
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --restart unless-stopped \
    "${ports[@]}" \
    --env-file "$ENV_FILE" \
    --log-opt max-size=10m --log-opt max-file=3 \
    -v "$CONFIG_DIR:/config" \
    "$1" "${cmd[@]}" >/dev/null
}

healthy() {
  local i
  for ((i = 0; i < 60; i++)); do
    if docker exec "$NAME" /magpie healthcheck >/dev/null 2>&1 &&
       { [[ "$UI" != web ]] || curl -s -o /dev/null --max-time 2 http://127.0.0.1:3430/; }; then
      return 0
    fi
    sleep 1
  done
  return 1
}

upstream_port() { if [[ "$UI" == web ]]; then echo 3430; else echo 3425; fi; }

# ---------- DNS 与 Caddy ----------
cf_dns_record() {
  say '配置 Cloudflare DNS 解析'
  CF_API_TOKEN="$CF_API_TOKEN" python3 - "$DOMAIN" <<'PY'
import json, os, sys, urllib.parse, urllib.request
api = 'https://api.cloudflare.com/client/v4'
domain = sys.argv[1]

def call(method, path, body=None):
    req = urllib.request.Request(api + path, method=method,
        data=json.dumps(body).encode() if body else None,
        headers={'Authorization': 'Bearer ' + os.environ['CF_API_TOKEN'], 'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=20) as res:
        return json.load(res)['result']

try:
    labels = domain.split('.')
    for i in range(len(labels) - 1):
        zones = call('GET', '/zones?name=' + '.'.join(labels[i:]))
        if zones:
            break
    else:
        sys.exit('这个 Token 找不到 %s 所在的 Zone。' % domain)
    base = '/zones/%s/dns_records' % zones[0]['id']
    text = urllib.request.urlopen('https://1.1.1.1/cdn-cgi/trace', timeout=20).read().decode()
    ip = dict(l.split('=', 1) for l in text.splitlines() if '=' in l)['ip']
    if ':' in ip:
        sys.exit('只检测到 IPv6 地址，请手动添加 AAAA 记录。')
    records = call('GET', base + '?name=' + urllib.parse.quote(domain))
    a = [r for r in records if r['type'] in ('A', 'CNAME')]
    if not a:
        call('POST', base, {'type': 'A', 'name': domain, 'content': ip, 'ttl': 1, 'proxied': False})
        print('已创建解析：%s -> %s' % (domain, ip))
    elif len(a) == 1 and a[0]['type'] == 'A' and a[0]['content'] == ip:
        print('解析已指向本机。')
    else:
        sys.exit('%s 已有指向别处的记录，为避免影响其他服务，请到 Cloudflare 手动处理。' % domain)
except OSError as e:
    sys.exit('访问 Cloudflare 失败：%s' % e)
PY
}

ensure_caddy() {
  command -v caddy >/dev/null && return 0
  if port_busy 80 || port_busy 443; then
    fail '80/443 端口已被占用（可能是 Nginx 或 Docker 里的代理），请改选 Nginx 或“其他/自行管理”。'
  fi
  say '安装 Caddy'
  apt-get install -y debian-keyring debian-archive-keyring apt-transport-https gnupg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
  apt-get update
  apt-get install -y caddy
}

# DNS 验证需要带 Cloudflare 模块的 Caddy：下载 notes-app 发布的预编译版本，不在本机编译
ensure_caddy_cloudflare() {
  caddy list-modules 2>/dev/null | grep -q '^dns.providers.cloudflare' && return 0
  say '下载带 Cloudflare DNS 模块的 Caddy'
  local arch tmp
  arch=$(dpkg --print-architecture)
  case "$arch" in amd64|arm64) ;; *) fail "不支持的架构：$arch" ;; esac
  tmp=$(mktemp -d)
  curl -fsSL "$CADDY_RELEASE/caddy-linux-$arch" -o "$tmp/caddy-linux-$arch" &&
    curl -fsSL "$CADDY_RELEASE/SHA256SUMS" -o "$tmp/SHA256SUMS" &&
    (cd "$tmp" && sha256sum --check --ignore-missing --status SHA256SUMS) ||
    fail '下载或校验 Caddy 失败，请稍后重试，或改用“输入域名（HTTP 验证）”。'
  cp -a "$CADDY_BIN" "$CADDY_BIN.bak-$(date +%s)"
  install -m 755 "$tmp/caddy-linux-$arch" "$CADDY_BIN"
  apt-mark hold caddy || true
  rm -rf "$tmp"
}

caddy_validate() (
  # 站点配置可能引用 Cloudflare Token 环境变量
  set -a
  [[ ! -f /etc/caddy/cloudflare.env ]] || . /etc/caddy/cloudflare.env
  [[ ! -f "$CADDY_CF_ENV" ]] || . "$CADDY_CF_ENV"
  set +a
  caddy validate --adapter caddyfile --config "$CADDYFILE"
)

# 只写本项目的站点文件，不改其他站点；校验失败就还原
configure_caddy() {
  ensure_caddy
  local tls=""
  if [[ "$TLS_MODE" == dns ]]; then
    ensure_caddy_cloudflare
  fi
  say '配置 Caddy'
  install -d -m 755 /etc/caddy/conf.d
  if [[ "$TLS_MODE" == dns ]]; then
    # 单独的变量名和文件，不覆盖其他项目的 Token
    (umask 077; printf 'MAGPIE_CF_API_TOKEN=%q\n' "$CF_API_TOKEN" > "$CADDY_CF_ENV")
    mkdir -p "$(dirname "$CADDY_CF_DROPIN")"
    printf '[Service]\nEnvironmentFile=%s\n' "$CADDY_CF_ENV" > "$CADDY_CF_DROPIN"
    systemctl daemon-reload
    tls=$'\ttls {\n\t\tdns cloudflare {env.MAGPIE_CF_API_TOKEN}\n\t\tresolvers 1.1.1.1 1.0.0.1\n\t\tpropagation_delay 30s\n\t\tpropagation_timeout -1\n\t}'
  fi
  touch "$CADDYFILE"
  local bak_main bak_site=""
  bak_main="$CADDYFILE.bak-$(date +%s)"
  cp -a "$CADDYFILE" "$bak_main"
  if [[ -f "$SITE" ]]; then bak_site="$SITE.bak-$(date +%s)"; cp -a "$SITE" "$bak_site"; fi

  grep -Eq '^[[:space:]]*import[[:space:]]+(/etc/caddy/)?conf\.d/' "$CADDYFILE" ||
    printf '\nimport conf.d/*.caddy\n' >> "$CADDYFILE"
  # 网页端口同时转发 /v1 等网关接口，所以只需反代一个端口
  cat > "$SITE" <<CADDY
$DOMAIN {
$tls
	reverse_proxy 127.0.0.1:$(upstream_port) {
		# 模型回复是流式的，收到就立即转发
		flush_interval -1
	}
}
CADDY

  if ! caddy_validate; then
    cp -a "$bak_main" "$CADDYFILE"
    if [[ -n "$bak_site" ]]; then cp -a "$bak_site" "$SITE"; else rm -f "$SITE"; fi
    fail "Caddy 配置校验失败，已还原。请检查 $DOMAIN 是否已在别处配置。"
  fi
  systemctl enable caddy >/dev/null 2>&1 || true
  # 重启而不是重载：新的二进制和环境变量重启后才生效
  systemctl restart caddy
}

configure_nginx() {
  if ! command -v nginx >/dev/null; then
    ! port_busy 80 && ! port_busy 443 || fail '80/443 端口已被占用，请改选 Caddy 或“其他/自行管理”。'
  fi
  say '配置 Nginx'
  apt-get install -y nginx certbot
  local listen='listen 80;' redirect=''
  if [[ "$TLS_MODE" == dns ]]; then
    apt-get install -y python3-certbot-dns-cloudflare
    install -d -m 700 "$(dirname "$LE_CF_INI")"
    (umask 077; printf 'dns_cloudflare_api_token = %s\n' "$CF_API_TOKEN" > "$LE_CF_INI")
    certbot certonly --non-interactive --agree-tos --register-unsafely-without-email \
      --dns-cloudflare --dns-cloudflare-credentials "$LE_CF_INI" --deploy-hook 'systemctl reload nginx' -d "$DOMAIN" ||
      fail '证书申请失败。'
    listen="listen 443 ssl; ssl_certificate /etc/letsencrypt/live/$DOMAIN/fullchain.pem; ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;"
    redirect="server { listen 80; server_name $DOMAIN; return 301 https://\$host\$request_uri; }"
  else
    apt-get install -y python3-certbot-nginx
  fi
  cat > "$NGINX_SITE" <<NGINX
$redirect
server {
  $listen
  server_name $DOMAIN;
  client_max_body_size 100m;
  location / {
    proxy_pass http://127.0.0.1:$(upstream_port);
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$http_connection;
    proxy_buffering off;
    proxy_read_timeout 3600s;
  }
}
NGINX
  ln -sfn "$NGINX_SITE" "$NGINX_LINK"
  if ! nginx -t; then
    rm -f "$NGINX_LINK"
    fail "Nginx 配置校验失败，已停用本站点。请检查 $NGINX_SITE"
  fi
  systemctl enable nginx >/dev/null 2>&1 || true
  systemctl restart nginx
  if [[ "$TLS_MODE" == http ]]; then
    certbot --nginx --non-interactive --agree-tos --register-unsafely-without-email --redirect -d "$DOMAIN" ||
      fail '证书申请失败，请确认域名已解析到本机并放行 80/443。'
  fi
}

# 移除本项目的反向代理配置
remove_proxy_sites() {
  if [[ -f "$SITE" || -f "$CADDY_CF_ENV" ]]; then
    rm -f "$SITE" "$CADDY_CF_ENV" "$CADDY_CF_DROPIN"
    systemctl daemon-reload
    ! systemctl is-active --quiet caddy 2>/dev/null || systemctl restart caddy || warn 'Caddy 重启失败。'
  fi
  if [[ -f "$NGINX_SITE" ]]; then
    rm -f "$NGINX_SITE" "$NGINX_LINK" "$LE_CF_INI"
    ! systemctl is-active --quiet nginx 2>/dev/null || systemctl reload nginx || warn 'Nginx 重载失败。'
  fi
}

open_firewall() {
  if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
    ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
  fi
}

# ---------- 快捷命令与信息 ----------
# 把脚本存一份到本机，以后输入 magpie 打开菜单；传 latest 时先取仓库里的最新版
install_command() {
  local self="${BASH_SOURCE[0]:-}" new="$APP_DIR/install.sh.new"
  if [[ "${1:-}" != latest && -f "$self" ]]; then
    [[ "$self" -ef "$APP_DIR/install.sh" ]] || install -m 700 "$self" "$APP_DIR/install.sh"
  elif curl -fsSL "$RAW_URL" -o "$new" && [[ -s "$new" ]] && bash -n "$new"; then
    install -m 700 "$new" "$APP_DIR/install.sh"
  else
    warn '没能下载安装脚本，沿用现有版本。'
  fi
  rm -f "$new"
  [[ -f "$APP_DIR/install.sh" ]] || return 0
  if [[ -e "$CMD_FILE" ]] && ! grep -q 'magpie-deploy-shortcut' "$CMD_FILE" 2>/dev/null; then
    warn "$CMD_FILE 已被其他程序占用，跳过快捷命令；请用 bash $APP_DIR/install.sh"
    return 0
  fi
  cat > "$CMD_FILE" <<CMD
#!/usr/bin/env bash
# magpie-deploy-shortcut
exec bash $APP_DIR/install.sh "\$@"
CMD
  chmod 755 "$CMD_FILE"
}

show_info() {
  load_state
  local key
  key=$(sed -n 's/^MAGPIE_WEB_KEY=//p' "$ENV_FILE")
  say '访问信息（链接和密钥都不要发给别人）'
  local api="http://127.0.0.1:3425" web="http://127.0.0.1:3430"
  if [[ -n "$DOMAIN" && "$PROXY" != other ]]; then
    api="https://$DOMAIN"; web="https://$DOMAIN"
  elif [[ -n "$DOMAIN" ]]; then
    api="https://$DOMAIN"; web="https://$DOMAIN"
    echo "请在你自己的反向代理里把 $DOMAIN 转发到 127.0.0.1:$(upstream_port)（开启 HTTPS、关闭缓冲）。"
  else
    echo '先在自己电脑上开 SSH 隧道：ssh -L 3430:127.0.0.1:3430 -L 3425:127.0.0.1:3425 root@服务器IP'
  fi
  if [[ "$UI" == web ]]; then
    echo "网页管理：$web/?k=$key"
  else
    echo '未部署网页管理，用命令添加供应商：docker exec -it magpie magpie provider add --help'
  fi
  echo "OpenAI 兼容接口：$api/v1"
  echo "Anthropic / Gemini 接口：$api"
  if [[ -s "$KEY_FILE" ]]; then
    echo "网关密钥（作为 API Key 使用）：$(cat "$KEY_FILE")"
    echo "（保存在 $KEY_FILE；如果在网页里删除或轮换过，以网页为准）"
  fi
  echo
  docker ps --filter "name=^/${NAME}$" --format '容器状态：{{.Status}}（镜像 {{.Image}}）'
}

create_gateway_key() {
  [[ ! -s "$KEY_FILE" ]] || return 0
  local out key
  out=$(docker exec "$NAME" magpie gateway-key add "vps-default" 2>&1) || true
  key=$(grep -o 'sk-magpie-key-[A-Za-z0-9_-]*' <<<"$out" | head -n1 || true)
  if [[ -z "$key" ]]; then
    warn "自动生成网关密钥失败，请在网页“网关 → 网关密钥”里添加。输出：$out"
    return 0
  fi
  (umask 077; printf '%s\n' "$key" > "$KEY_FILE")
}

# ---------- 操作 ----------
ask_choice() {
  local prompt="$1"; shift
  local choice option
  while true; do
    read -r -p "$prompt" choice || return 1
    for option in "$@"; do
      [[ "$choice" == "$option" ]] && { printf '%s' "$choice"; return 0; }
    done
    echo '选项无效，请重新输入。' >&2
  done
}

# 菜单里选了 1-3 之后的提问
ask_install_options() {
  local choice
  say '选择 TLS 验证方式'
  choice=$(ask_choice $'  1. 输入域名（HTTP 验证）\n  2. 输入 Cloudflare API Token（DNS 验证）\n  0. 退出\n请输入编号：' 0 1 2)
  [[ "$choice" != 0 ]] || exit 0
  if [[ "$choice" == 1 ]]; then
    TLS_MODE=http
    if [[ "$PROXY" == other ]]; then
      read -r -p '请输入域名（直接回车 = 只本机访问，用 SSH 隧道）：' DOMAIN
    else
      read -r -p '请输入域名（例如 magpie.example.com）：' DOMAIN
      [[ -n "$DOMAIN" ]] || fail '域名不能为空。'
    fi
  else
    TLS_MODE=dns
    read -r -s -p '请输入 Cloudflare API Token（需要 Zone:DNS:Edit 权限）：' CF_API_TOKEN; echo
    [[ -n "$CF_API_TOKEN" ]] || fail 'Cloudflare API Token 不能为空。'
    read -r -p '请输入网站域名（需托管在 Cloudflare，解析记录会自动创建）：' DOMAIN
    [[ -n "$DOMAIN" ]] || fail '域名不能为空。'
  fi

  say '选择安装内容'
  choice=$(ask_choice $'  1. 仅部署 API 网关\n  2. 部署 API 网关 + 网页管理（推荐）\n  0. 退出\n请输入编号：' 0 1 2)
  [[ "$choice" != 0 ]] || exit 0
  if [[ "$choice" == 1 ]]; then UI=api; else UI=web; fi
}

do_install() {
  [[ -n "$MODE" ]] || MODE=$(state_get MODE)
  [[ "$MODE" == official ]] || MODE=fork
  PROXY=${PROXY:-caddy}; UI=${UI:-web}
  DOMAIN=${DOMAIN,,}
  if [[ -n "$DOMAIN" ]]; then
    [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]] || fail '域名格式不正确（不要带 https:// 和斜杠）。'
    if grep -rqsF "$DOMAIN" /etc/caddy/conf.d --include='*.caddy' --exclude=magpie.caddy; then
      fail "$DOMAIN 似乎已被其他站点使用（/etc/caddy/conf.d/），请换一个子域名。"
    fi
  fi
  cleanup_old_build
  install_deps
  if ! container_exists; then
    ! port_busy 3425 && ! port_busy 3430 || fail '端口 3425 或 3430 已被占用。'
  fi
  if [[ -n "$DOMAIN" && -n "${CF_API_TOKEN:-}" ]]; then cf_dns_record || fail 'DNS 解析配置失败。'; fi

  install -d -m 755 "$APP_DIR"
  prepare_image
  install -d -m 700 "$CONFIG_DIR"
  chown -R 65532:65532 "$CONFIG_DIR"   # 镜像内的 nonroot 用户
  write_env

  say '启动容器'
  run_container "$IMAGE"
  healthy || { docker logs --tail 50 "$NAME" || true; fail '服务没有通过健康检查，日志见上。'; }
  save_state
  create_gateway_key

  # 换过代理方式时，先清掉另一种的站点配置
  if [[ "$PROXY" != caddy && -f "$SITE" ]] || [[ "$PROXY" != nginx && -f "$NGINX_SITE" ]]; then
    remove_proxy_sites
  fi
  case "$PROXY" in
    caddy) configure_caddy; open_firewall ;;
    nginx) configure_nginx; open_firewall ;;
  esac
  install_command
  say '安装完成'
  show_info
  [[ -z "$DOMAIN" || "$TLS_MODE" == dns ]] || echo "提示：请确认 $DOMAIN 已解析到本机。"
  [[ "$PROXY" == other ]] || echo '提示：云厂商安全组需要放行 80/443。'
  echo '以后用 root 输入 magpie 打开管理菜单。'
}

# 停容器后打包，保证 SQLite 数据一致
make_backup() {
  [[ -d "$CONFIG_DIR" ]] || fail '没有找到数据目录。'
  install -d -m 700 "$BACKUP_DIR"
  local out was=false ok=true
  out="$BACKUP_DIR/magpie-$(date +%F-%H%M%S).tar.gz"
  [[ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null || true)" != true ]] || was=true
  [[ "$was" != true ]] || docker stop "$NAME" >/dev/null
  # cache 目录可重新下载，不备份
  (umask 077; tar -C "$APP_DIR" --exclude='config/cache' -czf "$out" config magpie.env) || ok=false
  [[ "$was" != true ]] || docker start "$NAME" >/dev/null
  [[ "$ok" == true ]] || { rm -f "$out"; fail '备份失败。'; }
  echo "备份完成：$out（内含账号和密钥，请妥善保管）"
}

do_restore() {
  load_state
  local files=() f i choice answer old
  for f in "$BACKUP_DIR"/*.tar.gz; do if [[ -f "$f" ]]; then files+=("$f"); fi; done
  [[ ${#files[@]} -gt 0 ]] || fail "$BACKUP_DIR 里没有备份。"
  for i in "${!files[@]}"; do printf '%d. %s\n' "$((i + 1))" "${files[$i]}"; done
  read -r -p '输入要恢复的编号（0 取消）：' choice || return 0
  [[ "$choice" =~ ^[1-9][0-9]{0,3}$ ]] && ((choice <= ${#files[@]})) || { echo '已取消。'; return 0; }
  read -r -p '当前数据会被覆盖，确认请输入大写 RESTORE：' answer || return 0
  [[ "$answer" == RESTORE ]] || { echo '已取消。'; return 0; }
  f="${files[$((choice - 1))]}"
  tar -tzf "$f" >/dev/null || fail '备份文件已损坏。'
  docker stop "$NAME" >/dev/null 2>&1 || true
  old="$APP_DIR/config.before-restore-$(date +%s)"
  mv "$CONFIG_DIR" "$old"
  tar -C "$APP_DIR" -xzf "$f"
  chown -R 65532:65532 "$CONFIG_DIR"
  run_container "$IMAGE"   # 重建容器，让备份里的网页 key 生效
  healthy || fail "恢复后服务未就绪。原数据保存在 $old"
  echo "恢复完成。原数据保存在 $old，确认无误后可删除。"
}

do_update() {
  load_state
  local previous="$IMAGE" img
  install_deps
  prepare_image          # 先拉取成功，再动线上服务
  say '备份数据'
  make_backup
  say '切换到新版本'
  if ! { run_container "$IMAGE" && healthy; }; then
    warn '新版本启动失败，换回旧版本。'
    docker logs --tail 50 "$NAME" || true
    run_container "$previous" && healthy || fail '旧版本也没有启动成功，请查看 docker logs magpie。'
    fail '更新失败，已换回旧版本。如数据异常，可用菜单里的“恢复”。'
  fi
  save_state
  # 只保留当前和上一个镜像
  for img in $(docker images --format '{{.Repository}}:{{.Tag}}' | grep -E '^magpie-(fork|official):' || true); do
    [[ "$img" == "$IMAGE" || "$img" == "$previous" ]] || docker rmi "$img" >/dev/null 2>&1 || true
  done
  install_command latest
  say '更新完成'
}

do_uninstall() {
  say '卸载 magpie'
  echo "将删除容器、镜像、$APP_DIR（含账号、密钥、用量数据）和 magpie 的反向代理配置。"
  echo "Docker、Caddy、Nginx 和 $BACKUP_DIR 会保留。"
  local answer img
  read -r -p '确认卸载请输入大写 DELETE：' answer || return 0
  [[ "$answer" == DELETE ]] || { echo '已取消。'; return 0; }
  [[ ! -d "$CONFIG_DIR" || ! -f "$ENV_FILE" ]] || make_backup   # 备份失败会中止
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  for img in $(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -E '^magpie-(fork|official):' || true); do
    docker rmi "$img" >/dev/null 2>&1 || true
  done
  remove_proxy_sites
  rm -f "$SITE".bak-*
  if grep -qs 'magpie-deploy-shortcut' "$CMD_FILE"; then rm -f "$CMD_FILE"; fi
  rm -rf "$APP_DIR" "$KEY_FILE"
  say '卸载完成'
}

usage() { sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

main() {
  local action=""
  while (($#)); do
    case "$1" in
      install|update|backup|restore|info|uninstall) action="$1" ;;
      --domain) [[ -n "${2:-}" ]] || fail '--domain 后面要写域名。'; DOMAIN="$2"; shift; action="${action:-install}" ;;
      --local) PROXY=other; action="${action:-install}" ;;
      --official) MODE=official ;;
      -h|--help) usage; return 0 ;;
      *) fail "未知参数：$1" ;;
    esac
    shift
  done
  [[ $EUID -eq 0 ]] || fail '请使用 root 运行：sudo bash install.sh'
  command -v apt-get >/dev/null || fail '仅支持 Ubuntu / Debian。'

  # 不带 --domain / --local 时走菜单
  if [[ -z "$action" || ( "$action" == install && -z "$DOMAIN" && "$PROXY" != other ) ]]; then
    cat <<'BANNER'
                               _      
 _ __ ___   __ _  __ _ _ __   (_) ___ 
| '_ ` _ \ / _` |/ _` | '_ \  | |/ _ \
| | | | | | (_| | (_| | |_) | | |  __/
|_| |_| |_|\__,_|\__, | .__/  |_|\___|
                 |___/|_|             

magpie 一键部署
BANNER
    say '选择操作（安装请选 Web 服务管理方式）'
    local choice
    choice=$(ask_choice $'  1. Caddy（推荐）\n  2. Nginx\n  3. 其他/自行管理\n  4. 卸载 magpie\n  5. 备份数据\n  6. 恢复数据\n  7. 查看访问链接和密钥\n  8. 一键更新（沿用现有配置）\n  0. 退出\n请输入编号：' 0 1 2 3 4 5 6 7 8) || return 0
    case "$choice" in
      1) action=install; PROXY=caddy ;; 2) action=install; PROXY=nginx ;; 3) action=install; PROXY=other ;;
      4) action=uninstall ;; 5) action=backup ;; 6) action=restore ;; 7) action=info ;; 8) action=update ;;
      *) return 0 ;;
    esac
    [[ "$action" != install ]] || ask_install_options
  fi

  case "$action" in
    install) do_install ;;
    update) do_update ;;
    info) show_info ;;
    backup) make_backup ;;
    restore) do_restore ;;
    uninstall) do_uninstall ;;
  esac
}

# 整个脚本读完才执行：更新时覆盖脚本文件也不受影响
main "$@"; exit
