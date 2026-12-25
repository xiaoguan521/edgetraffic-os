#!/usr/bin/env bash
# 通用镜像默认以 syedge 运行 master 和 worker。独立版 Compose 显式选择 root-master，
# root 可直接校验和热加载配置，worker 仍以 syedge 运行。已发布配置须核对批准记录。
# CLI、启动和 HUP 共用目录准备逻辑。Agent 独立重试，不影响数据面。
set -euo pipefail

R="${SYEDGE_PREFIX:-/opt/syedge}"
R="${R%/}"
BIN="$R/sbin/syedge"

ETC_DIR="${SYEDGE_ETC_DIR:-/etc/syedge}"
ROOT_MASTER_MARKER="$ETC_DIR/root-master"
SUDOERS_FILE="${SYEDGE_SUDOERS_FILE:-/etc/sudoers.d/syedge-agent}"
CLI_LINK="${SYEDGE_CLI_LINK:-/usr/sbin/syedge}"
AGENT_RUN_DIR="${SYEDGE_AGENT_RUN_DIR:-/run/syedge-agent}"
STATE_DIR="$R/agent"
MACHINE_ID_FILE="${SYEDGE_MACHINE_ID_FILE:-$STATE_DIR/machine-id}"
CONF="$R/conf/current/syedge.conf"
ENTRYPOINT_SELF="${SYEDGE_ENTRYPOINT_SELF:-/usr/local/bin/entrypoint.sh}"
WRAPPER_BIN="${SYEDGE_WRAPPER_BIN:-/usr/libexec/syedge/syedge-wrapper}"

RUN_MODE="$(printf '%s' "${SYEDGE_RUN_MODE:-nonroot}" | tr '[:upper:]' '[:lower:]')"
case "$RUN_MODE" in
  root-master|nonroot) ;;
  *)
    echo "syedge entrypoint: unsupported SYEDGE_RUN_MODE='${SYEDGE_RUN_MODE:-}' (expected 'root-master' or 'nonroot')" >&2
    exit 2
    ;;
esac

IS_ROOT=0
if [[ "$(id -u)" -eq 0 ]]; then
  IS_ROOT=1
fi

is_safe_writable_dir() {
  local p="$1"
  [[ -n "$p" && "$p" == /* ]] || return 1
  [[ "$p" != *'$'* && "$p" != *$'\n'* && "$p" != *$'\r'* ]] || return 1
  case "$p" in
    */../*|*/..|*/./*|*/.) return 1 ;;
  esac
  while [[ "$p" != "/" && "$p" == */ ]]; do p="${p%/}"; done
  case "$p" in
    /|/bin|/sbin|/lib|/lib64|/usr|/usr/local|/etc|/proc|/sys|/dev|/boot|/root|/home|/opt|/srv|/mnt|/media|/tmp|/run|/var|/var/cache|/var/lib|/var/log|/var/run|/var/tmp)
      return 1 ;;
    /bin/*|/sbin/*|/lib/*|/lib64/*|/usr/*|/etc/*|/proc/*|/sys/*|/dev/*|/boot/*|/root/*)
      return 1 ;;
  esac
  case "$p/" in
    "$R/"|"$R/conf/"*|"$R/agent/"*|"$R/sbin/"*|"$R/modules/"*|"$R/versions/"*|"$R/share/"*|"$R/run/"*) return 1 ;;
  esac
  # 不对软链指向的配置、代码等路径递归修改权限。
  while [[ -n "$p" && "$p" != / ]]; do
    [[ ! -L "$p" ]] || return 1
    p="${p%/*}"
  done
  return 0
}

static_dir_prefix() {
  local target="$1"
  [[ "$target" == */* ]] || return 0
  local p="${target%/*}"
  while [[ -n "$p" && "$p" == *'$'* ]]; do
    [[ "$p" == */* ]] || { p=""; break; }
    p="${p%/*}"
  done
  printf '%s\n' "$p"
}

ensure_writable_dir() {
  local raw="$1" kind="${2:-cache}"
  [[ -n "$raw" ]] || return 0
  local p="$raw"
  if [[ "$p" != /* ]]; then
    p="$R/$p"
  fi
  while [[ "$p" == *//* ]]; do p="${p//\/\//\/}"; done
  while [[ "$p" != "/" && "$p" == */ ]]; do p="${p%/}"; done
  is_safe_writable_dir "$p" || return 0
  mkdir -p "$p" 2>/dev/null || return 0
  if [[ "$IS_ROOT" -eq 1 ]]; then
    if [[ "$RUN_MODE" == "nonroot" ]]; then
      chown -R syedge:syedge "$p" 2>/dev/null || true
    elif [[ "$kind" == "cache" ]]; then
      # 保留宿主机原有属主（如 root），同时让默认 syedge worker 可读写缓存与临时目录（并自愈历史 0700 root:root 子目录）
      chgrp -R syedge "$p" 2>/dev/null || true
      chmod -R g+rwX "$p" 2>/dev/null || true
    else
      # 日志目录仅对目录本身授 syedge 组写（不递归修改已有日志文件），支持动态变量 access_log 与 Lua 写日志
      chgrp syedge "$p" 2>/dev/null || true
      chmod g+rwx "$p" 2>/dev/null || true
    fi
  fi
}

scan_conf_file() {
  local f="$1"
  [[ -f "$f" && -r "$f" ]] || return 0
  local line kw target parent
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
        ensure_writable_dir "$target" cache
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
            parent="$(static_dir_prefix "$target")"
            if [[ -n "$parent" ]]; then
              ensure_writable_dir "$parent" log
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
  if [[ "$IS_ROOT" -eq 1 ]]; then
    if [[ "$RUN_MODE" == "nonroot" ]]; then
      chown -R syedge:syedge "$R/run" "$R/logs" "$R/cache" 2>/dev/null || true
      if [[ -d "$R/conf" && -w "$R/conf" ]]; then
        chgrp -R syedge "$R/conf" 2>/dev/null || true
        chmod -R g+rX "$R/conf" 2>/dev/null || true
      fi
    else
      ensure_writable_dir "$R/logs" log
      ensure_writable_dir "$R/cache" cache
    fi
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

check_config() {
  if [[ "$IS_ROOT" -eq 1 && "$RUN_MODE" == root-master ]]; then
    syedge-agent check-root-config "$1" "$STATE_DIR"
  fi
}

# 两种运行模式都通过同一个 CLI 入口，绝不覆盖原生二进制。
install_cli_wrapper() {
  rm -f "$CLI_LINK"
  cat > "$CLI_LINK" <<EOF
#!/usr/bin/env bash
exec "$ENTRYPOINT_SELF" --cli "\$@"
EOF
  chmod 0755 "$CLI_LINK"
}

# 镜像中预留 --user syedge 所需的目录，代码和系统目录保持 root 所有。
if [[ "${1:-}" == --init-image ]]; then
  install -d -o syedge -g syedge -m 0750 "$R"/{run,logs,cache,agent,conf,conf/releases}
  install_cli_wrapper
  exit 0
fi

if [[ "${1:-}" == --cli ]]; then
  shift
  if [[ $# -eq 1 ]]; then
    case "$1" in -v|-V|-h|-\?) exec "$BIN" "$@" ;; esac
  fi
  prefix="$R"
  extra_conf=""
  prev=""
  for arg in "$@"; do
    case "$prev" in
      -c) extra_conf="$arg" ;;
      -p) prefix="$arg" ;;
      -e|-g|-s) ;;
      *)
        case "$arg" in
          -c|-p|-e|-g|-s) prev="$arg"; continue ;;
          -c?*) extra_conf="${arg#-c}" ;;
          -p?*) prefix="${arg#-p}" ;;
        esac
        ;;
    esac
    prev=""
  done
  # reload 的接收方会重新打开 current，即使发送方另行指定了 -c。
  check_config "$CONF"
  if [[ -n "$extra_conf" || "$prefix" != "$R" ]]; then
    extra_conf="${extra_conf:-conf/current/syedge.conf}"
    [[ "$extra_conf" == /* ]] || extra_conf="$prefix/$extra_conf"
    check_config "$extra_conf"
  fi
  prepare_writable_dirs "$extra_conf"
  if [[ "$IS_ROOT" -eq 1 && "$RUN_MODE" == nonroot ]]; then
    exec setpriv --reuid=syedge --regid=syedge --init-groups \
      --inh-caps=+net_bind_service --ambient-caps=+net_bind_service -- "$BIN" "$@"
  fi
  exec "$BIN" "$@"
fi

# 同步 /etc/sudoers.d/syedge-agent 中 7 条允许命令的执行身份（root 或 syedge），经 visudo 校验后原子替换
sync_sudoers() {
  local runas="$1"
  [[ -f "$SUDOERS_FILE" ]] || return 0
  local tmp="$SUDOERS_FILE.new"
  sed -E "s/ALL=\([^)]+\)/ALL=($runas)/g" "$SUDOERS_FILE" > "$tmp"
  if cmp -s "$SUDOERS_FILE" "$tmp"; then
    rm -f "$tmp"
    return 0
  fi
  chmod 0440 "$tmp"
  if ! visudo -cf "$tmp" >/dev/null 2>&1; then
    sed -i.bak '/^Defaults:[^[:space:]]* !requiretty$/d' "$tmp"
    rm -f "$tmp.bak"
    if ! visudo -cf "$tmp" >/dev/null 2>&1; then
      echo "syedge entrypoint: warning: visudo validation failed for $SUDOERS_FILE" >&2
      rm -f "$tmp"
      return 1
    fi
  fi
  mv -f "$tmp" "$SUDOERS_FILE"
}

LOG_DIR="$R/logs"
mkdir -p "$R/run" "$LOG_DIR" "$R/cache" "$STATE_DIR"
if [[ "$IS_ROOT" -eq 1 ]]; then
  mkdir -p "$R/versions" "$R/modules"
  # 注册命令可能先于后台 agent 写入凭据，先收回构建时为 --user 预留的权限。
  if ! chown syedge-agent:syedge "$STATE_DIR" || ! chmod 0750 "$STATE_DIR"; then
    echo "syedge entrypoint: cannot set agent volume permissions. Will retry when enrolled" >&2
  fi
fi

# 注册命令和后台 agent 都直接读取持久卷。不同容器不继承镜像的机器标识。
init_machine_id() {
  local file="$STATE_DIR/machine-id" id="" tmp
  if [[ -s "$file" ]]; then
    id="$(cat "$file")"
  fi
  if [[ ! "$id" =~ ^[0-9a-fA-F]{32}$ || "$id" == 00000000000000000000000000000000 ]]; then
    if ! id="$(od -An -N16 -tx1 /dev/urandom | tr -d '[:space:]')" || [[ ! "$id" =~ ^[0-9a-f]{32}$ ]]; then
      echo "syedge entrypoint: no random machine ID available, reporting unknown host" >&2
      return 0
    fi
    tmp="$(mktemp "$file.XXXXXX")"
    printf '%s\n' "$id" > "$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$file"
  fi
  if [[ ! "$file" -ef "$MACHINE_ID_FILE" ]] && ! cp "$file" "$MACHINE_ID_FILE"; then
    echo "syedge entrypoint: cannot synchronize machine ID to $MACHINE_ID_FILE" >&2
  fi
}
init_machine_id

if [[ ! -e "$R/conf/current" ]]; then
  mkdir -p "$R/conf/releases"
  if [[ "$IS_ROOT" -eq 1 ]]; then
    # 仅初始化空卷时为未来的发布准备两级目录，不改已有配置或密钥。
    if ! chown syedge-agent:syedge "$R/conf" "$R/conf/releases"; then
      echo "syedge entrypoint: could not prepare conf for managed deployments, continuing standalone" >&2
    fi
  fi
  syedge-agent bootstrap -wrapper "$WRAPPER_BIN"
fi

check_config "$CONF"
if [[ "$IS_ROOT" -eq 1 ]]; then
  install_cli_wrapper
  if [[ "$RUN_MODE" == root-master ]]; then
    mkdir -p "$ETC_DIR"
    printf '# SYEDGE_RUN_MODE=root-master\n' > "$ROOT_MASTER_MARKER"
    chown 0:0 "$ROOT_MASTER_MARKER"
    chmod 0644 "$ROOT_MASTER_MARKER"
    sync_sudoers root
    chown root:root "$R/sbin" "$R/modules"
    chown -R root:root "$R/versions"
  else
    rm -f "$ROOT_MASTER_MARKER"
    sync_sudoers syedge
    chown -R syedge:syedge "$R/versions"
    chown syedge:syedge "$R/sbin" "$R/modules"   # wrapper 热升级时在其中切换软链
  fi
else
  echo "syedge entrypoint: running as non-root uid=$(id -u), skipping root setup"
fi

prepare_writable_dirs

asyedge() {
  if [[ "$IS_ROOT" -eq 1 && "$RUN_MODE" == "nonroot" ]]; then
    setpriv --reuid=syedge --regid=syedge --init-groups \
      --inh-caps=+net_bind_service --ambient-caps=+net_bind_service -- "$BIN" -p "$R" -e "$LOG_DIR/error.log" -c "$CONF" "$@"
  else
    "$BIN" -p "$R" -e "$LOG_DIR/error.log" -c "$CONF" "$@"
  fi
}

asyedge -t -q
asyedge

agent_pid=""
rotator_pid=""
stopping=0

start_log_rotator() {
  local mode="${SYEDGE_LOG_ROTATE:-daily}"
  case "$mode" in
    ""|[Oo][Ff][Ff]) return 0 ;;
  esac
  if [[ "$IS_ROOT" -eq 1 && "$RUN_MODE" == "nonroot" ]]; then
    setpriv --reuid=syedge --regid=syedge --init-groups -- syedge-agent rotate-logs -prefix "$R" &
  else
    syedge-agent rotate-logs -prefix "$R" &
  fi
  rotator_pid=$!
}

reload_syedge() {
  echo "SIGHUP received: preparing writable dirs and testing config..."
  if check_config "$CONF" && prepare_writable_dirs && asyedge -t && asyedge -s reload; then
    echo "syedge reloaded cleanly"
  else
    echo "syedge reload aborted: check or signal failed (live workers untouched)" >&2
  fi
}

reopen_syedge() {
  echo "SIGUSR1 received: reopening log files..."
  check_config "$CONF" && asyedge -s reopen || true
}

stop_all() {
  stopping=1
  if [[ -n "$rotator_pid" ]]; then
    kill "$rotator_pid" 2>/dev/null || true
  fi
  check_config "$CONF" && asyedge -s quit || true
  if [[ -n "$agent_pid" ]]; then
    kill "$agent_pid" 2>/dev/null || true
  fi
  exit 0
}

trap 'reload_syedge' HUP
trap 'reopen_syedge' USR1
trap 'stop_all' TERM INT

start_log_rotator
echo "syedge started: $("$BIN" -v 2>&1) (mode=$RUN_MODE)"

until [[ -f "$STATE_DIR/node.json" || "$stopping" -eq 1 ]]; do
  sleep 2 &
  wait $! || true
done

if [[ "$stopping" -eq 1 ]]; then
  exit 0
fi

# 配置只读时仍允许观察接入。托管发布只需能建版本、切换 current，
# 不递归更改已有配置和证书的属主。
prepare_agent() {
  [[ "$IS_ROOT" -eq 1 ]] || return 0
  mkdir -p "$AGENT_RUN_DIR" || return 1
  chown -R syedge-agent:syedge "$AGENT_RUN_DIR" "$STATE_DIR" || return 1
  chmod 0750 "$STATE_DIR" || return 1
  local dir
  for dir in "$R/conf" "$R/conf/releases"; do
    if [[ -L "$dir" ]] || ! setpriv --reuid=syedge-agent --regid=syedge --init-groups -- test -w "$dir"; then
      echo "syedge entrypoint: observation only. Managed deployments require syedge-agent write access to $dir" >&2
      break
    fi
  done
}

echo "node enrolled, starting syedge-agent"
agent_ready=0
while :; do
  if [[ "$agent_ready" -eq 1 ]] || prepare_agent; then
    agent_ready=1
    if [[ "$IS_ROOT" -eq 1 ]]; then
      setpriv --reuid=syedge-agent --regid=syedge --init-groups -- syedge-agent run &
    else
      syedge-agent run &
    fi
    agent_pid=$!
    # wait 也会因 HUP / USR1 中断，确保不会同时启动两个 agent。
    while kill -0 "$agent_pid" 2>/dev/null; do
      wait "$agent_pid" || true
    done
    agent_pid=""
  fi
  echo "syedge entrypoint: agent unavailable, retrying in 5s. Data plane remains running" >&2
  sleep 5 &
  wait $! || true
done
