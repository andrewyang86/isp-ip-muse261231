#!/usr/bin/env bash
# isp-proxy.sh
# VPS 节点链式代理 ISP 出口一键脚本
#
# 链路: 你的设备 -> VPS 节点(sing-box/Xray) -> 本机 ISP 通道 -> ISP 代理 -> 网站
# 网站看到的是 ISP IP,VPS 机房 IP 只暴露给 ISP 代理商。
#
# 它做三件事:
#   1. 在 VPS 本地输入 ISP 代理信息(协议/IP/端口/账号/密码,密码不回显,
#      只存在 VPS 本地 /etc/isp-proxy/,权限 600,不上传任何地方)
#   2. 用一个独立的 sing-box 小服务开本机通道 127.0.0.1:40006,
#      通道内经 ISP 出口做 DoH 解析(IPv4),DNS 与出口保持一致
#   3. 可选:自动把 sing-box / Xray 节点全部流量接上 ISP 通道
#      (改前自动备份,改后自动校验,校验失败自动还原;通道断了节点就断,
#       不会回落到 VPS 原始 IP)
#
# 与 WARP 脚本(wm/ww)的关系:互不修改对方。接入 ISP 前脚本会提醒暂停
# wm/ww 的自动刷 IP,否则 WARP 刷 IP 后会执行菜单 3 把节点抢回 WARP 出口。
# 菜单 8 可独立开启 Muse/Meta 域名 WARP 分流:本脚本自己确保官方
# cloudflare-warp 以 MASQUE 本地代理模式运行(127.0.0.1:40000),不依赖
# wm 的菜单、通道或后台刷 IP;其余流量仍走 ISP。想全部切回 WARP 仍跑
# wm 或 ww 的菜单 3。
#
# 适用: Debian / Ubuntu, root 运行, x86_64 或 arm64
# 用法: bash <(curl -fsSL <本脚本 raw 地址>)  或  ./isp-proxy.sh
set -uo pipefail

ISP_PORT="${ISP_PORT:-40006}"
STATE_DIR="${ISP_STATE_DIR:-/etc/isp-proxy}"
BIN_DIR="${ISP_BIN_DIR:-/usr/local/lib/isp-proxy}"
ROUTER_CONFIG="$STATE_DIR/router.json"
PROXY_FILE="$STATE_DIR/proxy.json"
SERVICE_NAME="${ISP_SERVICE:-isp-proxy-router}"
SCRIPT_URL="${ISP_SCRIPT_URL:-https://raw.githubusercontent.com/andrewyang86/isp-ip-muse261231/main/isp-proxy.sh}"
SHORTCUT_PATH="${ISP_SHORTCUT_PATH:-/usr/local/bin/isp}"
SYSTEMD_DIR="${ISP_SYSTEMD_DIR:-/etc/systemd/system}"
TAG="isp-proxy"
WARP_PORT="${ISP_WARP_PORT:-40000}"
SPLIT_FILE="$STATE_DIR/muse-warp-split"
# Muse 登录/聊天会经过 muse.ai 及 Meta 基础设施域名;整组走 WARP,
# 避免登录域名走 ISP、聊天域名走 WARP 时出口来回跳。
META_DOMAINS="muse.ai meta.com meta.ai facebook.com facebook.net fb.com fbcdn.net fbsbx.com instagram.com cdninstagram.com messenger.com whatsapp.com whatsapp.net threads.com threads.net"
# 部分 Muse 连接只带 IP、不带域名,SNI 也嗅不到,域名规则匹配不上会误走 ISP;
# 按 Meta(AS32934)地址段兜底,命中同样走 WARP。
META_CIDRS="31.13.24.0/21 31.13.64.0/18 45.64.40.0/22 57.141.0.0/16 57.142.0.0/16 57.143.0.0/16 57.144.0.0/16 57.145.0.0/16 57.146.0.0/16 57.147.0.0/16 57.148.0.0/16 57.149.0.0/16 66.220.144.0/20 69.63.176.0/20 69.171.224.0/19 74.119.76.0/22 103.4.96.0/22 129.134.0.0/16 157.240.0.0/16 173.252.64.0/18 179.60.192.0/22 185.60.216.0/22 204.15.20.0/22 2a03:2880::/29 2620:0:1c00::/40"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }
info()  { printf '%s\n' "$*"; }
die()   { red "错误: $*"; exit 1; }

ask() { # ask "提示" "默认值" -> 输出用户输入
  local prompt="$1" def="${2:-}" ans=""
  if [ -n "$def" ]; then
    read -r -p "$prompt [$def]: " ans || true
    printf '%s' "${ans:-$def}"
  else
    read -r -p "$prompt: " ans || true
    printf '%s' "$ans"
  fi
}

read_password() { # read_password 变量名:逐字读取,屏幕只显示 *,支持粘贴和退格
  local var_name="$1" char="" value=""
  printf '密码(可直接粘贴,屏幕显示 *): '
  while IFS= read -r -s -n 1 char; do
    case "$char" in
      ''|$'\n'|$'\r') break ;;
      $'\177'|$'\b')
        if [ -n "$value" ]; then
          value="${value%?}"
          printf '\b \b'
        fi
        ;;
      $'\033')
        # 忽略方向键等转义序列,避免把控制字符写进密码
        read -r -s -n 2 -t 0.01 _ 2>/dev/null || true
        ;;
      *)
        value+="$char"
        printf '*'
        ;;
    esac
  done
  printf '\n'
  printf -v "$var_name" '%s' "$value"
}

confirm() { # confirm "提示" -> 0=yes(默认是)
  local ans
  ans="$(ask "$1 (y/n)" "y")"
  case "$ans" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

confirm_no() { # confirm_no "提示" -> 0=yes(默认否)
  local ans
  ans="$(ask "$1 (y/n)" "n")"
  case "$ans" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

install_shortcut() { # 安装快捷命令 isp:以后 SSH 里输 isp 就打开本脚本菜单(每次拉最新版)
  [ "$(id -u)" = "0" ] || return 0
  [ -n "$SCRIPT_URL" ] || return 0
  local existing=""
  existing="$(command -v isp 2>/dev/null || true)"
  if [ -n "$existing" ] && [ "$existing" != "$SHORTCUT_PATH" ]; then
    yellow "快捷命令 isp 已被占用 ($existing),不覆盖;继续用一键命令运行本脚本。"
    return 0
  fi
  if [ -f "$SHORTCUT_PATH" ] && ! grep -q "isp-proxy shortcut" "$SHORTCUT_PATH" 2>/dev/null; then
    yellow "$SHORTCUT_PATH 已存在且不是本脚本的启动器,不覆盖。"
    return 0
  fi
  local is_new=1
  [ -f "$SHORTCUT_PATH" ] && is_new=0
  cat > "$SHORTCUT_PATH" <<EOF
#!/usr/bin/env bash
# isp-proxy shortcut: 打开 isp-proxy 脚本菜单(每次从 GitHub 拉最新版)
exec bash <(curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors $SCRIPT_URL) "\$@"
EOF
  chmod +x "$SHORTCUT_PATH"
  [ "$is_new" = "1" ] && green "快捷命令已安装:以后在 SSH 里直接输入 isp 回车,就能打开本脚本菜单。"
  return 0
}

remove_shortcut() {
  if [ -f "$SHORTCUT_PATH" ] && grep -q "isp-proxy shortcut" "$SHORTCUT_PATH" 2>/dev/null; then
    rm -f "$SHORTCUT_PATH"
    green "快捷命令 isp 已删除。"
  fi
}

require_root_debian() {
  [ "$(id -u)" = "0" ] || die "请用 root 运行"
  [ -r /etc/os-release ] || die "无法识别系统,本脚本只支持 Debian/Ubuntu"
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    debian|ubuntu) : ;;
    *) die "本脚本只支持 Debian/Ubuntu,当前系统: ${ID:-未知}" ;;
  esac
  command -v systemctl >/dev/null 2>&1 || die "未找到 systemd,无法继续"
  local pkgs=()
  command -v curl >/dev/null 2>&1 || pkgs+=(curl ca-certificates)
  command -v python3 >/dev/null 2>&1 || pkgs+=(python3)
  command -v tar >/dev/null 2>&1 || pkgs+=(tar)
  command -v ss >/dev/null 2>&1 || pkgs+=(iproute2)
  if [ "${#pkgs[@]}" -gt 0 ]; then
    info "正在安装缺少的基础工具: ${pkgs[*]}"
    apt-get update && apt-get install -y "${pkgs[@]}" \
      || die "安装基础工具失败: ${pkgs[*]}"
  fi
}

port_owner() {
  ss -lntp 2>/dev/null | awk -v p=":$1" '$4 ~ p"$" {print}' | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | head -n1
}

# ---------- ISP 通道(sing-box 小服务) ----------

singbox_version_ok() { # $1 = binary
  local v major minor
  v="$("$1" version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+' | head -n1)"
  [ -n "$v" ] || return 1
  major="${v%%.*}"; minor="${v##*.}"
  [ "$major" -gt 1 ] || { [ "$major" = "1" ] && [ "$minor" -ge 12 ]; }
}

ensure_router_binary() {
  mkdir -p "$BIN_DIR" "$STATE_DIR"
  chmod 700 "$STATE_DIR" 2>/dev/null || true
  if [ -x "$BIN_DIR/sing-box" ] && singbox_version_ok "$BIN_DIR/sing-box"; then
    return 0
  fi
  if command -v sing-box >/dev/null 2>&1 && singbox_version_ok "$(command -v sing-box)"; then
    cp "$(command -v sing-box)" "$BIN_DIR/sing-box"
    chmod +x "$BIN_DIR/sing-box"
    return 0
  fi
  info "未找到可用的 sing-box,正在下载官方最新版(只用于 ISP 通道,不影响你的节点)..."
  local arch tag ver url tmp
  case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "不支持的架构: $(uname -m)" ;;
  esac
  tag="$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest \
        | grep -m1 '"tag_name"' | cut -d'"' -f4)"
  [ -n "$tag" ] || die "获取 sing-box 最新版本失败"
  ver="${tag#v}"
  url="https://github.com/SagerNet/sing-box/releases/download/$tag/sing-box-$ver-linux-$arch.tar.gz"
  tmp="$(mktemp -d)"
  curl -fsSL "$url" -o "$tmp/sb.tar.gz" || die "下载 sing-box 失败: $url"
  tar -xzf "$tmp/sb.tar.gz" -C "$tmp" || die "解压 sing-box 失败"
  install -m 0755 "$tmp/sing-box-$ver-linux-$arch/sing-box" "$BIN_DIR/sing-box" \
    || die "安装 sing-box 失败"
  rm -rf "$tmp"
  green "已安装 sing-box $tag 到 $BIN_DIR/sing-box"
}

# 从 PROXY_FILE 生成通道配置。账号密码经 python 写 JSON,避免特殊字符转义问题;
# 生成的 router.json 含密码,权限 600。
write_router_config() {
  [ -f "$PROXY_FILE" ] || { red "还没有保存 ISP 代理信息,请先选菜单 1 输入。"; return 1; }
  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR" 2>/dev/null || true
  local split=0
  [ -f "$SPLIT_FILE" ] && split=1
  PROXY_FILE="$PROXY_FILE" ROUTER_CONFIG="$ROUTER_CONFIG" ISP_PORT="$ISP_PORT" \
  WARP_PORT="$WARP_PORT" MUSE_WARP_SPLIT="$split" META_DOMAINS="$META_DOMAINS" META_CIDRS="$META_CIDRS" python3 - <<'PYEOF'
import json, os, sys
with open(os.environ["PROXY_FILE"], encoding="utf-8") as f:
    p = json.load(f)
proto = p["protocol"]; host = p["host"]; port = int(p["port"])
user = p.get("username", ""); password = p.get("password", "")
if proto == "socks5":
    outbound = {"type": "socks", "tag": "isp-out", "server": host,
                "server_port": port, "version": "5"}
else:
    outbound = {"type": "http", "tag": "isp-out", "server": host,
                "server_port": port}
if user:
    outbound["username"] = user
    outbound["password"] = password
split = os.environ.get("MUSE_WARP_SPLIT") == "1"
meta_domains = os.environ.get("META_DOMAINS", "").split()
dns_servers = [
    {"type": "https", "tag": "dns-isp", "server": "1.1.1.1", "detour": "isp-out"}
]
outbounds = [outbound,
             {"type": "direct", "tag": "direct"},
             {"type": "block", "tag": "block"}]
# 先 sniff:节点核心转交过来的可能是 IP 而不是域名(客户端已解析/FakeIP),
# 不嗅探 SNI 的话下面的域名分流规则匹配不到,Muse 会误走 ISP。
rules = [{"action": "sniff"},
         {"ip_is_private": True, "outbound": "direct"}]
if split:
    # Muse/Meta 域名:经 WARP 出口 DoH 解析(优先 IPv6),再走 WARP 双栈。
    # 解析器看到 WARP IP,不会看到 VPS 原始 IP。
    dns_servers.append(
        {"type": "https", "tag": "dns-warp", "server": "1.1.1.1", "detour": "warp-out"})
    outbounds.append(
        {"type": "socks", "tag": "warp-out", "server": "127.0.0.1",
         "server_port": int(os.environ["WARP_PORT"]), "version": "5"})
    rules.append({"domain_suffix": meta_domains, "action": "resolve",
                  "server": "dns-warp", "strategy": "prefer_ipv6"})
    rules.append({"domain_suffix": meta_domains, "outbound": "warp-out"})
    # 其余域名先经 ISP 出口 DoH 解析(只取 IPv4,解析器看到 ISP IP),
    # 解析后再查 Meta 地址段:目标是未收录域名时,ip_cidr 在解析前
    # 匹配不到 IP,不这样排会误走 ISP。
    rules.append({"action": "resolve", "server": "dns-isp",
                  "strategy": "ipv4_only"})
    meta_cidrs = os.environ.get("META_CIDRS", "").split()
    if meta_cidrs:
        rules.append({"ip_cidr": meta_cidrs, "outbound": "warp-out"})
else:
    # 其余域名在通道内经 ISP 出口 DoH 解析,只取 IPv4(ISP 出口是 IPv4),
    # 解析器看到的是 ISP IP,不会看到 VPS 原始 IP
    rules.append({"action": "resolve", "server": "dns-isp",
                  "strategy": "ipv4_only"})
rules.append({"outbound": "isp-out"})
cfg = {
    "log": {"level": "warn"},
    "dns": {"servers": dns_servers},
    "inbounds": [
        {"type": "socks", "tag": "in-isp", "listen": "127.0.0.1",
         "listen_port": int(os.environ["ISP_PORT"])}
    ],
    "outbounds": outbounds,
    "route": {"rules": rules, "final": "block",
              # sing-box 1.14 起必填;只作兜底,分流/ISP 域名都有显式 resolve 规则
              "default_domain_resolver": {"server": "dns-isp", "strategy": "ipv4_only"}},
}
tmp = os.environ["ROUTER_CONFIG"] + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(tmp, 0o600)
os.replace(tmp, os.environ["ROUTER_CONFIG"])
PYEOF
}

install_router_service() {
  local owner
  owner="$(port_owner "$ISP_PORT")"
  if [ -n "$owner" ] && [ "$owner" != "sing-box" ]; then
    die "端口 $ISP_PORT 已被进程 $owner 占用,请先停掉它再运行本脚本"
  fi
  cat > "/etc/systemd/system/$SERVICE_NAME.service" <<EOF
[Unit]
Description=ISP proxy egress channel (127.0.0.1:$ISP_PORT)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$BIN_DIR/sing-box run -c $ROUTER_CONFIG
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
  systemctl restart "$SERVICE_NAME" || die "启动 ISP 通道服务失败: journalctl -u $SERVICE_NAME -n 50"
  sleep 2
  systemctl is-active --quiet "$SERVICE_NAME" \
    || die "ISP 通道服务未运行: journalctl -u $SERVICE_NAME -n 50"
  green "ISP 通道已就绪: socks5://127.0.0.1:$ISP_PORT"
}

# ---------- Muse/Meta WARP 分流(菜单 8,独立于 wm) ----------

warp_masque_ok() {
  curl -s --max-time 5 --socks5-hostname "127.0.0.1:$WARP_PORT" \
    https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on'
}

# 确保官方 cloudflare-warp 以 MASQUE 本地代理模式运行。已在运行就直接复用,
# 不重连、不换出口;没装才安装,没注册才注册。不依赖 wm 的菜单和后台刷 IP。
ensure_warp_masque() {
  if warp_masque_ok; then
    green "WARP MASQUE 已在运行 (127.0.0.1:$WARP_PORT),直接复用,不重连。"
    return 0
  fi
  if ! command -v warp-cli >/dev/null 2>&1; then
    info "未检测到官方 WARP 客户端,正在安装..."
    command -v gpg >/dev/null 2>&1 || {
      apt-get update && apt-get install -y gnupg || die "安装 gnupg 失败"
    }
    mkdir -p /usr/share/keyrings
    curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
      | gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg \
      || die "下载 Cloudflare 软件源密钥失败"
    local codename
    codename="$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}")"
    [ -n "$codename" ] || die "无法识别系统版本代号,无法添加 Cloudflare 软件源"
    case "$codename" in
      bookworm|trixie|jammy|noble|resolute) : ;;
      lunar|mantic|oracular|plucky|questing) codename=noble ;;
      forky|sid) codename=trixie ;;
      *) yellow "未确认 Cloudflare 官方源是否支持 $codename,先按此代号尝试" ;;
    esac
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $codename main" \
      > /etc/apt/sources.list.d/cloudflare-client.list
    if ! apt-get update; then
      rm -f /etc/apt/sources.list.d/cloudflare-client.list
      die "apt-get update 失败,已移除刚添加的 Cloudflare 软件源"
    fi
    apt-get install -y cloudflare-warp || die "安装 cloudflare-warp 失败"
  fi
  systemctl enable --now warp-svc >/dev/null 2>&1 || die "启动 warp-svc 服务失败"
  sleep 2
  if ! warp-cli --accept-tos registration show >/dev/null 2>&1; then
    info "正在注册新的 WARP 账户..."
    warp-cli --accept-tos registration new \
      || die "WARP 注册失败,稍等几分钟再试(可能被限速)"
  fi
  # 先断开再改设置,确保 proxy 模式在 connect 之前生效,不接管整机路由
  warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
  warp-cli --accept-tos tunnel protocol set MASQUE || die "切换 MASQUE 协议失败"
  warp-cli --accept-tos mode proxy || die "切换本地代理模式失败"
  warp-cli --accept-tos proxy port "$WARP_PORT" || die "设置代理端口失败"
  warp-cli --accept-tos connect || die "WARP 连接失败"
  local i
  for i in $(seq 1 15); do
    if warp_masque_ok; then
      green "WARP MASQUE 已连接 (127.0.0.1:$WARP_PORT)。"
      return 0
    fi
    sleep 2
  done
  die "WARP 连接超时,请运行 warp-cli status 查看状态"
}

# 判断某个核心是否已把全部流量接到 ISP 通道:输出 wired / notwired / notfound
core_isp_state() { # $1=singbox|xray
  local cfg
  cfg="$(detect_config "$1" || true)"
  [ -n "$cfg" ] && [ -f "$cfg" ] || { printf 'notfound'; return 0; }
  CORE="$1" CFG="$cfg" TAG="$TAG" python3 - <<'PYEOF'
import json, os
try:
    with open(os.environ["CFG"], encoding="utf-8") as f:
        cfg = json.load(f)
except Exception:
    print("notfound"); raise SystemExit
tag = os.environ["TAG"]
if os.environ["CORE"] == "singbox":
    wired = (cfg.get("route") or {}).get("final") == tag
else:
    rules = (cfg.get("routing") or {}).get("rules", [])
    wired = any(r.get("network") == "tcp,udp" and r.get("outboundTag") == tag
                for r in rules)
print("wired" if wired else "notwired")
PYEOF
}

# 菜单 8 前置检查:ISP 代理已保存、通道已运行、节点已切换到 ISP 通道。
# 分流只在 ISP 通道内部生效;节点没接进来,开了分流设备也感觉不到。
muse_split_preflight() {
  if [ ! -f "$PROXY_FILE" ]; then
    red "还没有执行过 ISP 代理输入:请先选菜单 1 输入并测试,再选菜单 3 把节点切到 ISP 通道,最后回来选菜单 8。"
    return 1
  fi
  green "前置检查:ISP 代理已保存(菜单 1 已执行)。"
  local ip=""
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    ip="$(channel_egress_ip)"
  fi
  if [ -n "$ip" ]; then
    green "前置检查:ISP 通道运行中,当前出口 IP: $ip"
  else
    yellow "前置检查:ISP 通道未运行或拿不到出口 IP。先选菜单 4 测试,或菜单 1 重新输入。"
    confirm_no "仍要继续操作分流吗?(ISP 通道不通时,除 Muse 外的流量也上不了网)" || return 1
  fi
  local sb_state xr_state wired=0
  sb_state="$(core_isp_state singbox)"
  xr_state="$(core_isp_state xray)"
  [ "$sb_state" = "wired" ] && wired=$((wired + 1))
  [ "$xr_state" = "wired" ] && wired=$((wired + 1))
  if [ "$sb_state" = "wired" ] && [ "$xr_state" = "wired" ]; then
    green "前置检查:sing-box 和 Xray 都已切换到 ISP 通道(菜单 3 已执行)。"
  elif [ "$wired" -eq 1 ]; then
    yellow "前置检查:只有一个核心已切换到 ISP 通道(sing-box=$sb_state,Xray=$xr_state)。"
    yellow "没接进来的那个核心走的节点,分流不会生效;建议先选菜单 3 两个都接。"
    confirm_no "仍要继续吗?" || return 1
  else
    yellow "前置检查:sing-box 和 Xray 都还没切换到 ISP 通道(sing-box=$sb_state,Xray=$xr_state)。"
    yellow "分流只在 ISP 通道内部生效,节点没接进来,设备感觉不到。建议先选菜单 3 接入。"
    confirm_no "仍要继续开启分流吗?(之后选菜单 3 接入即可生效)" || return 1
  fi
  return 0
}

toggle_muse_split() { # 菜单 8
  require_root_debian
  muse_split_preflight || { info "已取消,回到菜单"; return 1; }
  ensure_router_binary
  if [ -f "$SPLIT_FILE" ]; then
    yellow "当前 Muse/Meta 分流: 已开启(Muse 走 WARP,其余走 ISP)。"
    confirm_no "关闭分流,让 Muse 也走 ISP 吗?" || { info "保持开启,回到菜单"; return 0; }
    rm -f "$SPLIT_FILE"
    write_router_config || return 1
    "$BIN_DIR/sing-box" check -c "$ROUTER_CONFIG" \
      || { red "通道配置校验失败,请把上面的报错发给作者"; return 1; }
    install_router_service
    green "Muse/Meta 分流已关闭,全部流量走 ISP。"
    return 0
  fi
  info "开启后:Muse/Meta 相关域名走 WARP 双栈出口(优先 IPv6),其余流量继续走 ISP。"
  info "本脚本自己确保官方 WARP 客户端运行,不依赖 wm 的菜单、通道和自动刷 IP;"
  info "WARP 已在运行时直接复用,不重连、不换出口。wm 的自动刷 IP 仍建议暂停,"
  info "否则它刷完会执行菜单 3,把全部节点流量抢回 WARP。"
  confirm "开启 Muse/Meta WARP 分流吗?" || { info "已取消,回到菜单"; return 0; }
  ensure_warp_masque
  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
  : > "$SPLIT_FILE"; chmod 600 "$SPLIT_FILE"
  if ! write_router_config || ! "$BIN_DIR/sing-box" check -c "$ROUTER_CONFIG"; then
    rm -f "$SPLIT_FILE"
    write_router_config || true
    red "分流配置生成/校验失败,已恢复为不分流。"
    return 1
  fi
  install_router_service
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
    --socks5-hostname "127.0.0.1:$ISP_PORT" https://muse.ai/ 2>/dev/null || true)"
  if [ -n "$code" ] && [ "$code" != "000" ]; then
    green "Muse/Meta 分流已开启,muse.ai 经通道可达 (HTTP $code)。"
  else
    yellow "分流已开启,但 muse.ai 自检无响应;先实际打开 Muse 试试,不行选菜单 8 关闭。"
  fi
}

# ---------- 测试 ----------

# 直接测上游 ISP 代理(保存前)。凭据写进权限 600 的临时 curl 配置,不进进程参数。
direct_test() { # 使用全局 P_PROTOCOL P_HOST P_PORT P_USER P_PASS;输出出口 IP
  local tmp ip
  tmp="$(mktemp)"; chmod 600 "$tmp"
  P_PROTOCOL="$P_PROTOCOL" P_HOST="$P_HOST" P_PORT="$P_PORT" \
  P_USER="$P_USER" P_PASS="$P_PASS" CURL_CFG="$tmp" python3 - <<'PYEOF'
import os
from urllib.parse import quote
proto = os.environ["P_PROTOCOL"]; host = os.environ["P_HOST"]; port = os.environ["P_PORT"]
user = os.environ.get("P_USER", ""); password = os.environ.get("P_PASS", "")
scheme = "socks5h" if proto == "socks5" else "http"
auth = ""
if user:
    auth = quote(user, safe="") + ":" + quote(password, safe="") + "@"
url = f"{scheme}://{auth}{host}:{port}"
with open(os.environ["CURL_CFG"], "w", encoding="utf-8") as f:
    f.write('proxy = "' + url.replace("\\", "\\\\").replace('"', '\\"') + '"\n')
PYEOF
  ip="$(curl -s --max-time 15 -K "$tmp" https://api.ipify.org 2>/dev/null || true)"
  rm -f "$tmp"
  printf '%s' "$ip"
}

channel_egress_ip() {
  curl -s --max-time 12 --socks5-hostname "127.0.0.1:$ISP_PORT" \
    https://api.ipify.org 2>/dev/null || true
}

youtube_test() { # 安卓客户端未登录播放+视频流检测(与 WARP 脚本同一套,>64KB 取流)
  local page parsed status reason stream_url stream_result stream_code stream_size
  TEST_FAIL=0
  page="$(curl -s --compressed --max-time 15 \
    -H 'Content-Type: application/json' \
    -H 'User-Agent: com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip' \
    -H 'X-YouTube-Client-Name: 3' \
    -H 'X-YouTube-Client-Version: 20.10.38' \
    --data '{"context":{"client":{"clientName":"ANDROID","clientVersion":"20.10.38","androidSdkVersion":34,"hl":"en","gl":"US"}},"videoId":"aqz-KE-bpKQ"}' \
    -x "socks5h://127.0.0.1:$ISP_PORT" \
    'https://www.youtube.com/youtubei/v1/player?prettyPrint=false' 2>/dev/null || true)"
  if [ -z "$page" ]; then
    TEST_FAIL=1; yellow "[ISP出口] YouTube安卓端: 无响应,不能判断是否被标记"; return 0
  fi
  parsed="$(printf '%s' "$page" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print(""); print(""); print(""); raise SystemExit
p = d.get("playabilityStatus") or {}
formats = (d.get("streamingData") or {}).get("adaptiveFormats") or []
url = next((f.get("url", "") for f in formats if f.get("url")), "")
print(p.get("status", ""))
print((p.get("reason", "") or "").replace(chr(10), " "))
print(url)
' 2>/dev/null || true)"
  status="$(printf '%s\n' "$parsed" | sed -n '1p')"
  reason="$(printf '%s\n' "$parsed" | sed -n '2p')"
  stream_url="$(printf '%s\n' "$parsed" | sed -n '3p')"
  if printf '%s' "$reason" | grep -qi 'not a bot'; then
    TEST_FAIL=1; yellow "[ISP出口] YouTube安卓端: 被要求登录确认不是机器人,此出口被标记"; return 0
  fi
  if [ "$status" != "OK" ]; then
    TEST_FAIL=1
    if [ -n "$status" ]; then
      yellow "[ISP出口] YouTube安卓端: 播放状态 $status,不能确认可正常播放"
    else
      yellow "[ISP出口] YouTube安卓端: 未拿到播放状态,不能判断是否被标记"
    fi
    return 0
  fi
  if [ -z "$stream_url" ]; then
    TEST_FAIL=1; yellow "[ISP出口] YouTube安卓端: 播放状态 OK,但未拿到视频流地址,不能确认可播放"; return 0
  fi
  stream_result="$(curl -sL -o /dev/null -w '%{http_code} %{size_download}' --max-time 15 \
    -H 'User-Agent: com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip' \
    -r "0-$((65536 + RANDOM % 65536))" -x "socks5h://127.0.0.1:$ISP_PORT" "$stream_url" 2>/dev/null || true)"
  stream_code="${stream_result%% *}"
  stream_size="${stream_result##* }"
  if { [ "$stream_code" = "200" ] || [ "$stream_code" = "206" ]; } && [ "${stream_size:-0}" -gt 0 ] 2>/dev/null; then
    green "[ISP出口] YouTube安卓端: 可正常播放 (未登录,已取到 ${stream_size} 字节视频流)"
  else
    TEST_FAIL=1; yellow "[ISP出口] YouTube安卓端: 播放状态 OK,但视频流获取失败 (HTTP ${stream_code:-无响应})"
  fi
}

test_egress() {
  local ip
  ip="$(channel_egress_ip)"
  if [ -n "$ip" ]; then
    green "[ISP出口] 出口 IP: $ip"
  else
    red "[ISP出口] 拿不到出口 IP:通道未运行,或 ISP 代理不通/账号不对/未加白名单。"
    yellow "先选菜单 1 重新输入并测试;节点配置不会被这次测试改动。"
    return 1
  fi
  youtube_test
  if [ "${TEST_FAIL:-1}" = "0" ]; then
    green "检测通过(未登录安卓端;登录官方 App 是否弹验证码还与账号/设备有关,实际使用为准)。"
  else
    yellow "检测风险:这个 ISP 出口可能已被 YouTube 标记,或只是临时波动。可以稍后再测一次;长期如此就考虑换一个 IP。"
  fi
  return 0
}

speed_test() {
  confirm_no "测速会经 ISP 出口下载约 10MB(按流量计费的套餐会消耗流量),继续吗?" || return 0
  local result code speed mbps
  result="$(curl -sL -o /dev/null -w '%{http_code} %{speed_download}' --max-time 60 \
    -x "socks5h://127.0.0.1:$ISP_PORT" \
    'https://speed.cloudflare.com/__down?bytes=10000000' 2>/dev/null || true)"
  code="${result%% *}"; speed="${result##* }"
  if [ "$code" = "200" ] && [ -n "$speed" ]; then
    mbps="$(awk -v s="$speed" 'BEGIN { printf "%.1f", s * 8 / 1000000 }')"
    green "[ISP出口] 下载速度约 ${mbps} Mbps (10MB 测试,单次结果仅供参考)"
  else
    yellow "[ISP出口] 测速失败 (HTTP ${code:-无响应}),不代表出口不能用。"
  fi
}

# ---------- 输入/更换 ISP 代理(菜单 1) ----------

input_proxy() {
  require_root_debian
  if [ -f "$PROXY_FILE" ]; then
    yellow "已有保存的 ISP 代理。重新输入会替换它并重启 ISP 通道;"
    yellow "如果节点正接在 ISP 通道上,重启瞬间会短暂断开。"
    confirm "继续重新输入吗?" || { info "已取消,回到菜单"; return 0; }
  fi
  info "选择商家提供的代理协议:"
  info "  1) SOCKS5 (推荐,支持 UDP 的话 YouTube 等可用 QUIC)"
  info "  2) HTTP (只能走 TCP,能用但可能慢一点)"
  case "$(ask "请输入序号" "1")" in
    2) P_PROTOCOL=http ;;
    *) P_PROTOCOL=socks5 ;;
  esac
  P_HOST="$(ask "ISP 代理 IP 或域名" "")"
  P_HOST="$(printf '%s' "$P_HOST" | tr -d '[:space:]')"
  [ -n "$P_HOST" ] || { red "IP/域名不能为空,已取消"; return 1; }
  P_PORT="$(ask "端口" "")"
  case "$P_PORT" in
    ''|*[!0-9]*) red "端口必须是数字,已取消"; return 1 ;;
  esac
  if [ "$P_PORT" -lt 1 ] || [ "$P_PORT" -gt 65535 ]; then
    red "端口超出范围,已取消"; return 1
  fi
  P_USER="$(ask "账号(没有账号直接回车)" "")"
  P_PASS=""
  if [ -n "$P_USER" ]; then
    read_password P_PASS
  fi
  info "你输入的是: 协议=$P_PROTOCOL  地址=$P_HOST:$P_PORT  账号=${P_USER:-无}"
  info "正在直接测试这个 ISP 代理(还没保存,也没改节点)..."
  local ip
  ip="$(direct_test)"
  if [ -n "$ip" ]; then
    green "测试通过,ISP 出口 IP: $ip"
    if [ "$ip" != "$P_HOST" ]; then
      info "(出口 IP 与代理入口地址不同是正常的,很多商家入口和出口不是同一个 IP。)"
    fi
  else
    red "测试失败:连不上,或账号密码不对,或商家要求 IP 白名单而 VPS 的公网 IP 还没加进去。"
    yellow "先核对商家给的信息;白名单认证的,去商家后台把本机公网 IP 加上再试。"
    confirm_no "仍要保存并启动通道吗?(节点不会自动接入)" || { info "未保存,回到菜单"; return 1; }
  fi
  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
  P_PROTOCOL="$P_PROTOCOL" P_HOST="$P_HOST" P_PORT="$P_PORT" \
  P_USER="$P_USER" P_PASS="$P_PASS" PROXY_FILE="$PROXY_FILE" python3 - <<'PYEOF'
import json, os
data = {"protocol": os.environ["P_PROTOCOL"], "host": os.environ["P_HOST"],
        "port": int(os.environ["P_PORT"]), "username": os.environ.get("P_USER", ""),
        "password": os.environ.get("P_PASS", "")}
tmp = os.environ["PROXY_FILE"] + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(tmp, 0o600)
os.replace(tmp, os.environ["PROXY_FILE"])
PYEOF
  P_PASS=""
  ensure_router_binary
  write_router_config || return 1
  "$BIN_DIR/sing-box" check -c "$ROUTER_CONFIG" \
    || { red "通道配置校验失败,请把上面的报错发给作者"; return 1; }
  install_router_service
  echo
  test_egress || true
  echo
  green "ISP 通道已保存并启动,节点尚未接入。选菜单 3 一键把 sing-box+Xray 全部流量切到 ISP 出口。"
}

# ---------- 节点配置接入 ----------

core_exe_match() { # $1=singbox|xray $2=进程名(basename)
  if [ "$1" = "singbox" ]; then
    case "$2" in sing-box*) return 0 ;; *) return 1 ;; esac
  else
    case "$2" in xray*|v2ray*) return 0 ;; *) return 1 ;; esac
  fi
}

detect_running_config() { # $1=singbox|xray,从正在运行的进程命令行里找配置路径
  local core="$1" d exe base cfg dir cwd a i
  local -a args=()
  for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] || continue
    args=()
    mapfile -d '' -t args < "$d/cmdline" 2>/dev/null || continue
    [ "${#args[@]}" -gt 0 ] || continue
    exe="${args[0]}"; base="${exe##*/}"
    core_exe_match "$core" "$base" || continue
    case "$exe" in */isp-proxy/*) continue ;; esac
    cfg=""; dir=""
    for ((i=1; i<${#args[@]}; i++)); do
      a="${args[$i]}"
      case "$a" in
        -c|-config|--config) cfg="${args[$((i+1))]:-}" ;;
        -c=*|-config=*|--config=*) cfg="${a#*=}" ;;
        -C|--config-dir) dir="${args[$((i+1))]:-}" ;;
        -C=*|--config-dir=*) dir="${a#*=}" ;;
      esac
    done
    cwd="$(readlink "$d/cwd" 2>/dev/null || true)"
    if [ -n "$cfg" ]; then
      case "$cfg" in /*) ;; *) [ -n "$cwd" ] && cfg="$cwd/$cfg" ;; esac
      case "$cfg" in */isp-proxy/*) continue ;; esac
      [ -f "$cfg" ] && { printf '%s' "$cfg"; return 0; }
    fi
    if [ -n "$dir" ]; then
      case "$dir" in /*) ;; *) [ -n "$cwd" ] && dir="$cwd/$dir" ;; esac
      local name
      for name in config.json sb.json xray.json; do
        [ -f "$dir/$name" ] && { printf '%s' "$dir/$name"; return 0; }
      done
    fi
  done
  return 1
}

detect_running_binary() { # $1=singbox|xray $2=配置文件路径
  local core="$1" cfg="${2:-}" d exe base a hit
  local -a args=()
  for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] || continue
    args=()
    mapfile -d '' -t args < "$d/cmdline" 2>/dev/null || continue
    [ "${#args[@]}" -gt 0 ] || continue
    exe="${args[0]}"; base="${exe##*/}"
    case "$exe" in */isp-proxy/*) continue ;; esac
    hit=0
    if [ -n "$cfg" ]; then
      for a in "${args[@]}"; do [ "$a" = "$cfg" ] && { hit=1; break; }; done
    fi
    [ "$hit" = "1" ] || core_exe_match "$core" "$base" || continue
    local real
    real="$(readlink "$d/exe" 2>/dev/null || true)"
    [ -n "$real" ] && [ -x "$real" ] && { printf '%s' "$real"; return 0; }
    [ -x "$exe" ] && { printf '%s' "$exe"; return 0; }
  done
  return 1
}

detect_running_service() { # $1=singbox|xray,从运行进程的 cgroup 里找 systemd 服务名
  local core="$1" d exe base svc
  local -a args=()
  for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] && [ -r "$d/cgroup" ] || continue
    args=()
    mapfile -d '' -t args < "$d/cmdline" 2>/dev/null || continue
    [ "${#args[@]}" -gt 0 ] || continue
    exe="${args[0]}"; base="${exe##*/}"
    core_exe_match "$core" "$base" || continue
    case "$exe" in */isp-proxy/*) continue ;; esac
    svc="$(grep -oE '[A-Za-z0-9_.@-]+\.service' "$d/cgroup" 2>/dev/null | grep -v "^$SERVICE_NAME\.service$" | head -n 1)"
    [ -n "$svc" ] && { printf '%s' "${svc%.service}"; return 0; }
  done
  return 1
}

detect_config() { # $1=singbox|xray,先查运行进程,再查常见路径
  local found
  found="$(detect_running_config "$1" || true)"
  [ -n "$found" ] && { printf '%s' "$found"; return 0; }
  local candidates=()
  if [ "$1" = "singbox" ]; then
    candidates=(/etc/sing-box/config.json /usr/local/etc/sing-box/config.json \
                "$HOME/sing-box/config.json" /etc/s-box/sb.json \
                /root/agsbx/sb.json "$HOME/agsbx/sb.json")
  else
    candidates=(/usr/local/etc/xray/config.json /etc/xray/config.json \
                /usr/local/x-ui/bin/config.json /etc/v2ray/config.json \
                /root/agsbx/xr.json "$HOME/agsbx/xr.json")
  fi
  local c
  for c in "${candidates[@]}"; do
    [ -f "$c" ] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

restart_core_service() { # $1=singbox|xray $2=auto 时不询问直接重启
  local svc=""
  svc="$(detect_running_service "$1" || true)"
  if [ -z "$svc" ]; then
    if [ "$1" = "singbox" ]; then
      systemctl list-unit-files 2>/dev/null | grep -q '^sing-box\.service' && svc=sing-box
    else
      if systemctl list-unit-files 2>/dev/null | grep -q '^xray\.service'; then svc=xray
      elif systemctl list-unit-files 2>/dev/null | grep -q '^v2ray\.service'; then svc=v2ray; fi
    fi
  fi
  if [ -n "$svc" ]; then
    if [ "${2:-}" = "auto" ] || confirm "重启 $svc 服务使配置生效?"; then
      systemctl restart "$svc" && green "$svc 已重启" || red "$svc 重启失败: journalctl -u $svc -n 50"
    fi
  else
    yellow "未检测到对应的 systemd 服务,请手动重启你的节点核心"
  fi
}

# Xray v26.12.22 起拒绝 socks 出站的嵌套 settings.servers 写法,改用扁平
# settings.address/port;扁平写法 v26.11.9 已接受。按本机 xray 版本选写法。
xray_flat_settings() { # $1=配置文件路径,输出 1=扁平 0=旧写法
  local bin="" ver=""
  bin="$(detect_running_binary xray "$1" || true)"
  [ -z "$bin" ] && command -v xray >/dev/null 2>&1 && bin="$(command -v xray)"
  [ -n "$bin" ] || { echo 0; return; }
  ver="$("$bin" version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)"
  [ -n "$ver" ] || { echo 0; return; }
  if [ "$(printf '%s\n%s\n' "26.11.9" "$ver" | sort -V | head -n1)" = "26.11.9" ]; then
    echo 1
  else
    echo 0
  fi
}

validate_config() { # $1=singbox|xray $2=cfg;0=通过或无二进制跳过(会说明)
  local core="$1" cfg="$2" bin=""
  bin="$(detect_running_binary "$core" "$cfg" || true)"
  if [ "$core" = "singbox" ]; then
    [ -z "$bin" ] && command -v sing-box >/dev/null 2>&1 && bin="$(command -v sing-box)"
    [ -z "$bin" ] && [ -x "$BIN_DIR/sing-box" ] && bin="$BIN_DIR/sing-box"
    if [ -n "$bin" ]; then
      "$bin" check -c "$cfg" || return 1
      green "配置校验通过: $cfg"
    else
      yellow "配置已写入(未找到 sing-box 二进制,未经核心校验): $cfg"
    fi
  else
    [ -z "$bin" ] && command -v xray >/dev/null 2>&1 && bin="$(command -v xray)"
    if [ -n "$bin" ]; then
      "$bin" run -test -config "$cfg" >/dev/null 2>&1 || "$bin" -test -config "$cfg" >/dev/null 2>&1
      [ $? -eq 0 ] || return 1
      green "配置校验通过: $cfg"
    else
      yellow "配置已写入(未找到 xray 二进制,未经核心校验): $cfg"
    fi
  fi
  return 0
}

# patch_config <singbox|xray> <config_path>:全部流量 -> ISP 通道
patch_config() {
  local core="$1" cfg="$2"
  [ -f "$cfg" ] || { red "配置文件不存在: $cfg"; return 1; }
  local backup="$cfg.bak-isp-$(date +%Y%m%d%H%M%S)"
  cp -a "$cfg" "$backup" || { red "备份失败: $cfg"; return 1; }
  info "已备份: $backup"
  local xray_flat=0
  [ "$core" = "xray" ] && xray_flat="$(xray_flat_settings "$cfg")"

  if ! CORE="$core" CFG="$cfg" XRAY_FLAT="$xray_flat" ISP_PORT="$ISP_PORT" TAG="$TAG" python3 - <<'PYEOF'
import json, os, sys
core = os.environ["CORE"]; cfg_path = os.environ["CFG"]; tag = os.environ["TAG"]
port = int(os.environ["ISP_PORT"])
xray_flat = os.environ.get("XRAY_FLAT") == "1"
try:
    with open(cfg_path, encoding="utf-8") as f:
        cfg = json.load(f)
except Exception as e:
    print(f"配置不是标准 JSON(可能带注释),脚本不敢自动改: {e}", file=sys.stderr)
    sys.exit(2)

if core == "singbox":
    outbounds = cfg.setdefault("outbounds", [])
    outbounds[:] = [o for o in outbounds if o.get("tag") != tag]
    if not any(o.get("tag") == "direct" for o in outbounds):
        outbounds.append({"type": "direct", "tag": "direct"})
    outbounds.append({"type": "socks", "tag": tag, "server": "127.0.0.1",
                      "server_port": port, "version": "5"})
    route = cfg.setdefault("route", {})
    rules = route.setdefault("rules", [])
    # final 只是兜底:前面的 direct / warp 通道 / agsbx warp-out 等旧规则会先截流,
    # 必须清掉。只保留前置动作(sniff/hijack-dns/reject)、私网直连和无 outbound 规则。
    # resolve 动作也清掉:域名要原样进 ISP 通道,由通道内经 ISP 出口解析(IPv4);
    # 在节点核心先解析会用本地 DNS 且可能拿到 IPv6 地址,ISP IPv4 出口接不住。
    def keep_rule(r):
        if r.get("action") in ("sniff", "hijack-dns", "reject"):
            return True
        if r.get("ip_is_private") is True and r.get("outbound") == "direct":
            return True
        return "outbound" not in r and r.get("action") != "resolve"
    rules[:] = [r for r in rules if keep_rule(r)]
    idx = 0
    while idx < len(rules) and rules[idx].get("action") in ("sniff", "hijack-dns"):
        idx += 1
    if not any(r.get("ip_is_private") is True and r.get("outbound") == "direct" for r in rules):
        rules.insert(idx, {"ip_is_private": True, "outbound": "direct"})
    route["final"] = tag
else:  # xray
    outbounds = cfg.setdefault("outbounds", [])
    outbounds[:] = [o for o in outbounds if o.get("tag") != tag]
    if not any(o.get("tag") == "direct" for o in outbounds):
        outbounds.append({"tag": "direct", "protocol": "freedom"})
    settings = ({"address": "127.0.0.1", "port": port} if xray_flat
                else {"servers": [{"address": "127.0.0.1", "port": port}]})
    outbounds.append({"tag": tag, "protocol": "socks", "settings": settings})
    routing = cfg.setdefault("routing", {})
    # IPOnDemand 会让 Xray 用本地 DNS 先解析域名(泄露 VPS 原 IP),恢复 AsIs
    if routing.get("domainStrategy") == "IPOnDemand":
        routing["domainStrategy"] = "AsIs"
    rules = routing.setdefault("rules", [])
    rules[:] = [r for r in rules if r.get("outboundTag") != tag]
    idx = 0
    while idx < len(rules) and (rules[idx].get("outboundTag") == "api"
                                or "api" in (rules[idx].get("inboundTag") or [])):
        idx += 1
    private_rule = {"type": "field",
                    "ip": ["127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12",
                           "192.168.0.0/16", "::1/128"],
                    "outboundTag": "direct"}
    if private_rule in rules:
        rules.remove(private_rule)
    rules.insert(idx, private_rule)
    # 全量规则排在旧规则前面,后面的旧规则不会再被匹配到(切回 WARP 时 wm/ww 会重写)
    rules.insert(idx + 1, {"type": "field", "network": "tcp,udp", "outboundTag": tag})

with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("配置已写入")
PYEOF
  then
    red "写入配置失败,已还原备份"
    cp -a "$backup" "$cfg"
    return 1
  fi
  if ! validate_config "$core" "$cfg"; then
    red "配置校验失败,已自动还原备份: $backup"
    cp -a "$backup" "$cfg"
    return 1
  fi
  return 0
}

unpatch_config() { # $1=singbox|xray $2=cfg:删 ISP 接入,恢复 VPS 原出口
  local core="$1" cfg="$2"
  [ -f "$cfg" ] || { red "配置文件不存在: $cfg"; return 1; }
  local backup="$cfg.bak-unisp-$(date +%Y%m%d%H%M%S)"
  cp -a "$cfg" "$backup" && green "已备份: $backup"
  if ! CORE="$core" CFG="$cfg" TAG="$TAG" python3 - <<'PYEOF'
import json, os, sys
core, cfg_path, tag = os.environ["CORE"], os.environ["CFG"], os.environ["TAG"]
try:
    with open(cfg_path, encoding="utf-8") as f:
        cfg = json.load(f)
except Exception as e:
    print(f"配置不是标准 JSON(可能带注释),脚本无法自动修改: {e}", file=sys.stderr)
    sys.exit(1)
cfg["outbounds"] = [o for o in cfg.get("outbounds", []) if o.get("tag") != tag]
if core == "singbox":
    route = cfg.setdefault("route", {})
    route["rules"] = [r for r in route.get("rules", []) if r.get("outbound") != tag]
    if route.get("final") == tag:
        route["final"] = "direct"
else:
    routing = cfg.setdefault("routing", {})
    routing["rules"] = [r for r in routing.get("rules", [])
                        if r.get("outboundTag") != tag]
with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("ISP 接入已移除")
PYEOF
  then
    red "修改配置失败,已还原备份"
    cp -a "$backup" "$cfg"
    return 1
  fi
  if ! validate_config "$core" "$cfg"; then
    red "配置校验失败,已自动还原备份: $backup"
    cp -a "$backup" "$cfg"
    return 1
  fi
  green "已恢复 VPS 原出口: $cfg"
  return 0
}

check_channel_before_patch() {
  local ip try
  ip=""
  for try in 1 2; do
    ip="$(channel_egress_ip)"
    [ -n "$ip" ] && break
    sleep 2
  done
  if [ -z "$ip" ]; then
    red "ISP 通道 127.0.0.1:$ISP_PORT 测试失败:拿不到出口 IP,先不接入,节点配置保持原样。"
    yellow "选菜单 1 检查 ISP 代理信息,或选菜单 4 看测试结果。"
    confirm_no "仍要把节点接入 ISP 通道吗?(接入后节点可能连不上)"
    return $?
  fi
  green "ISP 通道测试通过,出口 IP: $ip"
  return 0
}

# WARP 后台刷 IP 还在不在:看它的定时器,不看状态目录。
# wm/ww 卸载后会保留 /etc/warp-* 目录(IP 历史记录),但定时器会被删掉,
# 只看目录的话卸载后还会多余地提醒暂停。
warp_monitor_installed() { # $1=masque|wireguard
  local unit="warp-$1-ip-monitor.timer"
  [ -f "$SYSTEMD_DIR/$unit" ] && return 0
  systemctl is-enabled --quiet "$unit" 2>/dev/null
}

# 接入 ISP 前提醒暂停 wm/ww 自动刷 IP,否则它们刷完会执行菜单 3 抢回节点
maybe_pause_warp() {
  local kind d name unpaused="" pause_dirs=""
  for kind in masque wireguard; do
    warp_monitor_installed "$kind" || continue
    d="/etc/warp-$kind"
    [ -f "$d/paused" ] && continue
    case "$kind" in
      masque) name="wm(MASQUE)" ;;
      *) name="ww(WireGuard)" ;;
    esac
    unpaused="$unpaused $name"
    pause_dirs="$pause_dirs $d"
  done
  [ -n "$unpaused" ] || return 0
  yellow "检测到 WARP 脚本还在自动刷 IP:$unpaused"
  yellow "不暂停的话,它刷 IP 后会自动执行菜单 3,把节点出口抢回 WARP。"
  if confirm "现在暂停它的自动刷 IP 吗?(WARP 通道保持运行,随时可跑 wm/ww 菜单 3 切回;恢复刷 IP 用 wm/ww 菜单 4)"; then
    for d in $pause_dirs; do
      mkdir -p "$d" && : > "$d/paused"
    done
    green "已暂停 WARP 自动刷 IP。"
  else
    yellow "未暂停:节点出口之后可能被 WARP 自动刷 IP 抢回去,到时跑 isp 菜单 3 切回来,或去 wm/ww 菜单 4 暂停。"
  fi
}

patch_flow() { # $1=singbox|xray $2=quick 时自动重启,不再询问
  local core="$1" label cfg
  [ "$core" = "singbox" ] && label="sing-box" || label="Xray"
  if [ "$core" = "xray" ] && systemctl is-active --quiet x-ui 2>/dev/null; then
    yellow "检测到 3x-ui 面板正在运行:面板会覆盖手动改的 config.json。"
    yellow "请改在面板里操作:Xray 设置 -> 出站规则添加 socks 出站 127.0.0.1:$ISP_PORT,再在路由规则里把全部流量指向它。"
    confirm "仍然要脚本直接改配置文件吗?" || return 0
  fi
  cfg="$(detect_config "$core" || true)"
  if [ -n "$cfg" ]; then
    green "已自动检测到 $label 配置: $cfg"
  else
    yellow "未自动检测到 $label 配置(进程未运行或路径不常见)"
    cfg="$(ask "请输入 $label 配置文件路径(直接回车跳过)" "")"
  fi
  [ -n "$cfg" ] || { yellow "跳过 $label"; return 1; }
  if [ "${2:-}" = "quick" ]; then
    patch_config "$core" "$cfg" && restart_core_service "$core" auto
  else
    patch_config "$core" "$cfg" && restart_core_service "$core"
  fi
}

quick_wire() { # 菜单 3
  require_root_debian
  [ -f "$PROXY_FILE" ] || { red "还没有 ISP 代理信息,请先选菜单 1 输入。"; return 1; }
  if ! systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    yellow "ISP 通道服务未运行,正在启动..."
    ensure_router_binary
    write_router_config || return 1
    install_router_service
  fi
  check_channel_before_patch || { yellow "已取消接入,节点配置未改动。"; return 1; }
  maybe_pause_warp
  patch_flow singbox quick
  patch_flow xray quick
  echo
  green "完成:sing-box + Xray 全部流量已切到 ISP 出口(私网地址仍直连)。"
  [ -f "$SPLIT_FILE" ] && green "Muse/Meta 分流保持开启:这些域名走 WARP,其余走 ISP。"
  green "想全部切回 WARP:跑 wm 或 ww 的菜单 3;想恢复 VPS 原出口:选本菜单 7。"
}

stepwise_wire() { # 菜单 2
  require_root_debian
  [ -f "$PROXY_FILE" ] || { red "还没有 ISP 代理信息,请先选菜单 1 输入。"; return 1; }
  check_channel_before_patch || { yellow "已取消接入,节点配置未改动。"; return 1; }
  maybe_pause_warp
  info "接入哪个核心?(全部流量都走 ISP 出口)"
  info "  1) sing-box"
  info "  2) Xray"
  info "  3) 两个都接"
  case "$(ask "请输入序号" "3")" in
    1) patch_flow singbox ;;
    2) patch_flow xray ;;
    *) patch_flow singbox; patch_flow xray ;;
  esac
}

unwire_all() { # 菜单 7
  require_root_debian
  yellow "解除后节点恢复 VPS 原始出口,网站会直接看到 VPS 机房 IP。"
  yellow "如果只是想切回 WARP,不用解除:直接跑 wm 或 ww 的菜单 3。"
  confirm_no "确定解除 ISP 接入、恢复 VPS 原出口吗?" || { info "已取消,回到菜单"; return 0; }
  local core label cfg
  for core in singbox xray; do
    [ "$core" = "singbox" ] && label="sing-box" || label="Xray"
    cfg="$(detect_config "$core" || true)"
    if [ -n "$cfg" ] && [ -f "$cfg" ] && grep -q "\"$TAG\"" "$cfg"; then
      info "解除 $label 的 ISP 接入 ($cfg)..."
      unpatch_config "$core" "$cfg" && restart_core_service "$core" auto
    else
      info "$label 未接 ISP 通道,跳过"
    fi
  done
}

uninstall_all() { # 菜单 5
  require_root_debian
  yellow "卸载会:先解除节点 ISP 接入(恢复 VPS 原出口,网站将看到机房 IP),"
  yellow "再停掉 ISP 通道,并删除保存的 ISP 账号密码和 isp 快捷命令。"
  yellow "如果想切回 WARP,请先跑 wm 或 ww 菜单 3,再回来卸载。"
  confirm_no "确定卸载吗?" || { info "已取消,回到菜单"; return 0; }
  local core label cfg
  for core in singbox xray; do
    [ "$core" = "singbox" ] && label="sing-box" || label="Xray"
    cfg="$(detect_config "$core" || true)"
    if [ -n "$cfg" ] && [ -f "$cfg" ] && grep -q "\"$TAG\"" "$cfg"; then
      info "检测到 $label 配置接了 ISP 通道 ($cfg),先解除接入..."
      if unpatch_config "$core" "$cfg"; then
        restart_core_service "$core" auto
      else
        yellow "$label 配置解除失败,已保留原配置;卸载后请用备份文件还原并重启核心"
      fi
    fi
  done
  systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$SERVICE_NAME.service"
  systemctl daemon-reload >/dev/null 2>&1 || true
  rm -rf "$STATE_DIR" "$BIN_DIR"
  remove_shortcut
  green "已卸载 ISP 通道,保存的账号密码已删除,节点已恢复 VPS 原出口。"
}

show_status() { # 菜单 6
  info "ISP 通道: 127.0.0.1:$ISP_PORT"
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    green "通道服务: 运行中"
  else
    yellow "通道服务: 未运行(选菜单 1 输入/更换代理,或菜单 3 会自动启动)"
  fi
  if [ -f "$PROXY_FILE" ]; then
    PROXY_FILE="$PROXY_FILE" python3 - <<'PYEOF'
import json, os
with open(os.environ["PROXY_FILE"], encoding="utf-8") as f:
    p = json.load(f)
print(f"已保存代理: {p['protocol']} {p['host']}:{p['port']} 账号={p.get('username') or '无'}(密码不显示)")
PYEOF
  else
    yellow "已保存代理: 无(选菜单 1 输入)"
  fi
  local ip
  ip="$(channel_egress_ip)"
  [ -n "$ip" ] && green "当前 ISP 出口 IP: $ip" || yellow "当前 ISP 出口 IP: 获取失败"
  if [ -f "$SPLIT_FILE" ]; then
    if warp_masque_ok; then
      green "Muse/Meta 分流: 已开启,WARP 通道正常 (127.0.0.1:$WARP_PORT)"
    else
      yellow "Muse/Meta 分流: 已开启,但 WARP 通道无响应(选菜单 8 关开一次可修复)"
    fi
  else
    info "Muse/Meta 分流: 未开启(选菜单 8 开启,Muse 走 WARP,其余走 ISP)"
  fi
  local core label cfg
  for core in singbox xray; do
    [ "$core" = "singbox" ] && label="sing-box" || label="Xray"
    cfg="$(detect_config "$core" || true)"
    if [ -z "$cfg" ] || [ ! -f "$cfg" ]; then
      info "$label: 未检测到配置"
      continue
    fi
    CORE="$core" CFG="$cfg" TAG="$TAG" LABEL="$label" python3 - <<'PYEOF'
import json, os
core, tag, label = os.environ["CORE"], os.environ["TAG"], os.environ["LABEL"]
try:
    with open(os.environ["CFG"], encoding="utf-8") as f:
        cfg = json.load(f)
except Exception:
    print(f"{label}: 配置不是标准 JSON,无法判断出口")
    raise SystemExit
if core == "singbox":
    final = (cfg.get("route") or {}).get("final", "")
    print(f"{label}: 全部流量出口 = {final or '未设置(默认第一个出站)'}"
          + (" (ISP 通道)" if final == tag else ""))
else:
    rules = (cfg.get("routing") or {}).get("rules", [])
    catch = next((r.get("outboundTag", "") for r in rules
                  if r.get("network") == "tcp,udp"), "")
    print(f"{label}: 全量规则出口 = {catch or '无全量规则'}"
          + (" (ISP 通道)" if catch == tag else ""))
PYEOF
  done
  local kind d name
  for kind in masque wireguard; do
    warp_monitor_installed "$kind" || continue
    d="/etc/warp-$kind"
    case "$kind" in masque) name="wm(MASQUE)" ;; *) name="ww(WireGuard)" ;; esac
    if [ -f "$d/paused" ]; then
      info "$name 自动刷 IP: 已暂停"
    else
      yellow "$name 自动刷 IP: 工作中(刷完会抢回节点,接入 ISP 前建议暂停)"
    fi
  done
}

main_menu() {
  install_shortcut
  while true; do
  echo "==============================================="
  echo "  VPS 节点链式代理 ISP 出口脚本"
  echo "  ISP 通道: 127.0.0.1:$ISP_PORT (设备 -> VPS 节点 -> ISP -> 网站)"
  echo "==============================================="
  echo "  1) 输入/更换 ISP 代理并测试 (只保存+启动通道,不接入节点)"
  echo "  2) 只改节点配置接入 (sing-box / Xray,全部流量走 ISP)"
  echo "  3) 快捷接入 (测通后 sing-box + Xray 全部流量切 ISP,自动重启)"
  echo "  4) 测试 ISP 出口 (出口 IP + YouTube 安卓端,可选测速)"
  echo "  5) 卸载 (自动先解除接入,再停通道并删账号密码)"
  echo "  6) 查看当前状态 (通道/出口/两个核心现在走哪个出口)"
  echo "  7) 解除节点 ISP 接入,恢复 VPS 原出口 (保留 ISP 通道)"
  echo "  8) Muse/Meta WARP 分流开关 (Muse 走 WARP,其余走 ISP;独立于 wm)"
  echo "  0) 退出"
  case "$(ask "请输入序号" "3")" in
    1) input_proxy ;;
    2) stepwise_wire ;;
    3) quick_wire ;;
    4) require_root_debian; test_egress && speed_test ;;
    5) uninstall_all ;;
    6) show_status ;;
    7) unwire_all ;;
    8) toggle_muse_split ;;
    0) info "已退出"; break ;;
    *) yellow "无效序号,请重新选择" ;;
  esac
  echo
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main_menu
fi
