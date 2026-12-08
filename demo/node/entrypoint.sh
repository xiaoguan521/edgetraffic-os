#!/usr/bin/env bash
# 边缘节点容器入口（单文件自包含）：
#  1. 首次启动写入初始版本 r000000，自动准备并授权配置中的临时/缓存/日志目录，
#     然后以非 root 用户 syedge（仅带 CAP_NET_BIND_SERVICE）启动数据面；
#  2. 启动时将 /usr/sbin/syedge 软链原地替换为指向本脚本 --cli 的包装脚本（原生二进制 $R/sbin/syedge 保持不变），
#     确保 docker exec 默认以 root 执行 syedge -t / -s reload 时自动准备目录并降权为 syedge，避免产生 0700 root:root 目录；
#  3. 捕获 SIGHUP（docker compose kill -s HUP syedge）：先准备目录并执行 -t 校验，通过后无中断热加载（-s reload）；
#     捕获 SIGUSR1（docker compose kill -s USR1 syedge）：重新打开日志文件（-s reopen）；
#     捕获 SIGTERM/SIGINT：优雅排空退出（-s quit）；
#  4. 按 SYEDGE_LOG_ROTATE（默认 daily）以 syedge 用户后台自动轮转日志（SYEDGE_LOG_KEEP=14、SYEDGE_LOG_MAX_MB=256，设为 off 关闭）；
#  5. 注册完成后以 syedge-agent 用户自动运行 agent（提权只经 sudo + syedge-wrapper）。
set -euo pipefail

R="${SYEDGE_PREFIX:-/opt/syedge}"
R="${R%/}"
BIN="$R/sbin/syedge"

is_safe_writable_dir() {
  local p="$1"
  [[ -n "$p" && "$p" == /* ]] || return 1
  [[ "$p" != *'$'* && "$p" != *$'\n'* && "$p" != *$'\r'* ]] || return 1
  case "$p" in
    */../*|*/..|../*|..) return 1 ;;
  esac
  while [[ "$p" != "/" && "$p" == */ ]]; do p="${p%/}"; done
  case "$p" in
    /|/bin|/sbin|/lib|/lib64|/usr|/usr/local|/etc|/proc|/sys|/dev|/boot|/root|/home|/opt|/srv|/mnt|/media|/tmp|/run|/var|/var/cache|/var/lib|/var/log|/var/run|/var/tmp)
      return 1 ;;
    /bin/*|/sbin/*|/lib/*|/lib64/*|/usr/*|/etc/*|/proc/*|/sys/*|/dev/*|/boot/*|/root/*)
      return 1 ;;
  esac
  if [[ "$p" == "$R" || "$p" == "$R/conf" || "$p" == "$R/conf/"* || "$p" == "$R/agent" || "$p" == "$R/agent/"* || "$p" == "$R/sbin" || "$p" == "$R/sbin/"* || "$p" == "$R/modules" || "$p" == "$R/modules/"* || "$p" == "$R/share" || "$p" == "$R/share/"* ]]; then
    return 1
  fi
  return 0
}

ensure_syedge_dir() {
  local raw="$1"
  [[ -n "$raw" ]] || return 0
  local p="$raw"
  if [[ "$p" != /* ]]; then
    p="$R/$p"
  fi
  while [[ "$p" == *//* ]]; do p="${p//\/\//\/}"; done
  while [[ "$p" != "/" && "$p" == */ ]]; do p="${p%/}"; done
  is_safe_writable_dir "$p" || return 0
  if [[ -L "$p" ]]; then
    return 0
  fi
  if mkdir -p "$p" 2>/dev/null; then
    chown -R syedge:syedge "$p" 2>/dev/null || true
  fi
}

scan_conf_file() {
  local f="$1"
  [[ -f "$f" && -r "$f" ]] || return 0
  local line kw target
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    kw="${line%%[[:space:]]*}"
    case "$kw" in
      client_body_temp_path|proxy_temp_path|fastcgi_temp_path|uwsgi_temp_path|scgi_temp_path|proxy_cache_path|fastcgi_cache_path|uwsgi_cache_path|scgi_cache_path)
        target="${line#"$kw"}"
        target="${target#"${target%%[![:space:]]*}"}"
        target="${target%%[[:space:];#]*}"
        target="${target%\"}" ; target="${target#\"}"
        target="${target%\'}" ; target="${target#\'}"
        ensure_syedge_dir "$target"
        ;;
      access_log|error_log)
        target="${line#"$kw"}"
        target="${target#"${target%%[![:space:]]*}"}"
        target="${target%%[[:space:];#]*}"
        target="${target%\"}" ; target="${target#\"}"
        target="${target%\'}" ; target="${target#\'}"
        case "$target" in
          ""|off|stderr|syslog:*|/dev/*) ;;
          *)
            if [[ "$target" == */* ]]; then
              ensure_syedge_dir "${target%/*}"
            fi
            ;;
        esac
        ;;
    esac
  done < "$f"
}

prepare_writable_dirs() {
  local extra_conf="${1:-}"
  mkdir -p "$R/run" "$R/logs" "$R/cache/client_temp" "$R/cache/proxy_temp" "$R/cache/fastcgi_temp" "$R/cache/uwsgi_temp" "$R/cache/scgi_temp" 2>/dev/null || true
  chown -R syedge:syedge "$R/run" "$R/logs" "$R/cache" 2>/dev/null || true
  if [[ -d "$R/conf" ]]; then
    chgrp -R syedge "$R/conf" 2>/dev/null || true
    chmod -R g+rX "$R/conf" 2>/dev/null || true
  fi
  local cur=""
  if [[ -e "$R/conf/current" ]]; then
    cur="$(readlink -f "$R/conf/current" 2>/dev/null || echo "$R/conf/current")"
  fi
  if [[ -n "$cur" && -d "$cur" ]]; then
    local f
    while IFS= read -r -d '' f; do
      scan_conf_file "$f"
    done < <(find "$cur" -maxdepth 4 -type f -name '*.conf' -print0 2>/dev/null || true)
  fi
  if [[ -n "$extra_conf" && -f "$extra_conf" ]]; then
    scan_conf_file "$extra_conf"
  fi
}

# --cli 入口：供 /usr/sbin/syedge 包装脚本调用，避免 root 执行 -t / -s reload 时污染目录属主
if [[ "${1:-}" == "--cli" ]]; then
  shift
  for arg in "$@"; do
    case "$arg" in
      -v|-V|-h|-\?) exec "$BIN" "$@" ;;
    esac
  done
  if [[ "$(id -u)" -eq 0 ]]; then
    extra_conf=""
    prev=""
    for arg in "$@"; do
      if [[ "$prev" == "-c" ]]; then
        extra_conf="$arg"
        break
      fi
      prev="$arg"
    done
    prepare_writable_dirs "$extra_conf"
    exec setpriv --reuid=syedge --regid=syedge --init-groups \
      --inh-caps=+net_bind_service --ambient-caps=+net_bind_service -- "$BIN" "$@"
  fi
  exec "$BIN" "$@"
fi

# 原地将 /usr/sbin/syedge 软链替换为包装脚本（先 rm 再写，绝不覆盖 $R/sbin/syedge 原生二进制）
install_cli_wrapper() {
  if [[ -L /usr/sbin/syedge || ! -f /usr/sbin/syedge ]]; then
    rm -f /usr/sbin/syedge
    cat > /usr/sbin/syedge <<'EOF'
#!/usr/bin/env bash
exec /usr/local/bin/entrypoint.sh --cli "$@"
EOF
    chmod 0755 /usr/sbin/syedge
  fi
}

LOG_DIR="$R/logs"; CACHE_DIR="$R/cache"; STATE_DIR="$R/agent"; RUN_DIR="$R/run"
# 每个容器模拟一台独立的服务器：将 machine-id 持久化在 STATE_DIR 中，
# 挂载 ./agent 卷后重建或升级容器时主机标识与节点证书均保持不变。
mkdir -p "$RUN_DIR" /run/syedge-agent "$LOG_DIR" "$CACHE_DIR" "$STATE_DIR" "$R/conf/releases"
if [[ ! -s "$STATE_DIR/machine-id" ]]; then
  if [[ -s /etc/machine-id ]]; then
    cp /etc/machine-id "$STATE_DIR/machine-id"
  else
    tr -d '-' < /proc/sys/kernel/random/uuid > "$STATE_DIR/machine-id"
  fi
fi
cp "$STATE_DIR/machine-id" /etc/machine-id
chown -R syedge-agent:syedge "$R/conf" /run/syedge-agent "$STATE_DIR"
chmod 0750 "$STATE_DIR"

if [[ ! -e "$R/conf/current" ]]; then
  syedge-agent bootstrap -wrapper /usr/libexec/syedge/syedge-wrapper
  chown -R syedge-agent:syedge "$R/conf"
fi
mkdir -p "$R/versions" "$R/modules"
chown -R syedge:syedge "$RUN_DIR" "$LOG_DIR" "$CACHE_DIR" "$R/versions"
chown syedge:syedge "$R/sbin" "$R/modules"   # wrapper 热升级时在其中切换软链
chgrp -R syedge "$R/conf" && chmod -R g+rX "$R/conf"

install_cli_wrapper
prepare_writable_dirs

asyedge() {
  setpriv --reuid=syedge --regid=syedge --init-groups \
    --inh-caps=+net_bind_service --ambient-caps=+net_bind_service -- "$BIN" -p "$R" -e "$LOG_DIR/error.log" -c "$R/conf/current/syedge.conf" "$@"
}

asyedge -t -q
asyedge
echo "syedge started: $("$BIN" -v 2>&1)"

agent_pid=""
rotator_pid=""
stopping=0

start_log_rotator() {
  local mode="${SYEDGE_LOG_ROTATE:-daily}"
  case "$mode" in
    ""|[Oo][Ff][Ff]) return 0 ;;
  esac
  setpriv --reuid=syedge --regid=syedge --init-groups -- syedge-agent rotate-logs -prefix "$R" &
  rotator_pid=$!
}

start_log_rotator

reload_syedge() {
  echo "SIGHUP received: preparing writable dirs and testing config..."
  prepare_writable_dirs
  if asyedge -t; then
    asyedge -s reload
    echo "syedge reloaded cleanly"
  else
    echo "syedge reload aborted: config test failed (live workers untouched)" >&2
  fi
}

reopen_syedge() {
  echo "SIGUSR1 received: reopening log files..."
  asyedge -s reopen || true
}

stop_all() {
  stopping=1
  if [[ -n "$rotator_pid" ]]; then
    kill "$rotator_pid" 2>/dev/null || true
  fi
  asyedge -s quit || true
  if [[ -n "$agent_pid" ]]; then
    kill "$agent_pid" 2>/dev/null || true
  fi
  exit 0
}

trap 'reload_syedge' HUP
trap 'reopen_syedge' USR1
trap 'stop_all' TERM INT

until [[ -f "$STATE_DIR/node.json" || "$stopping" -eq 1 ]]; do
  sleep 2 &
  wait $! || true
done

chown -R syedge-agent:syedge "$STATE_DIR"
echo "node enrolled, starting syedge-agent"
setpriv --reuid=syedge-agent --regid=syedge --init-groups -- syedge-agent run &
agent_pid=$!

while kill -0 "$agent_pid" 2>/dev/null; do
  wait "$agent_pid" || true
done
