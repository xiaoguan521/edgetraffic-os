#!/usr/bin/env bash
# 边缘节点容器入口（单文件自包含）：
#  1. 默认采用 root-master 模式（SYEDGE_RUN_MODE=root-master，与传统 Web 服务器容器一致）：
#     - master 以 root 运行（可直接读取宿主机 0600 root:root 证书与配置，不强制降权）；
#     - worker 默认按编译期 --user=syedge 降权为 syedge，也支持在 syedge.conf 中通过 user 指令自行调整；
#     - /usr/sbin/syedge 保持指向原生二进制 $R/sbin/syedge 的软链，运维以 root 执行 syedge -t / -s reload 与直调 $R/sbin/syedge 行为一致；
#     - 独立模式下不递归修改宿主机挂载 ./conf 属主（支持 :ro 只读挂载），仅自动创建缺失的日志/缓存父目录并确保 syedge 组可写；
#     - 自动写入 /etc/syedge/root-master 并同步 7 行 sudoers 为 ALL=(root)，后续接入控制台时 agent 与 wrapper 开箱即用；
#  2. 可选 SYEDGE_RUN_MODE=nonroot（严格非 root 模式，向后兼容）：
#     - master 与 worker 均以 syedge（仅带 CAP_NET_BIND_SERVICE）运行，/usr/sbin/syedge 安装 --cli 包装脚本；
#  3. 捕获 SIGHUP（docker compose kill -s HUP syedge）：准备目录并执行 -t 校验，通过后无中断热加载（-s reload）；
#     捕获 SIGUSR1（docker compose kill -s USR1 syedge）：重新打开日志文件（-s reopen）；
#     捕获 SIGTERM/SIGINT：优雅排空退出（-s quit）；
#  4. 按 SYEDGE_LOG_ROTATE（默认 daily）后台自动轮转日志（SYEDGE_LOG_KEEP=14、SYEDGE_LOG_MAX_MB=256，设为 off 关闭）；
#  5. 注册完成后自动授权 conf/agent 目录并以 syedge-agent 用户运行 agent（提权只经 sudo + syedge-wrapper）。
set -euo pipefail

R="${SYEDGE_PREFIX:-/opt/syedge}"
R="${R%/}"
BIN="$R/sbin/syedge"

ETC_DIR="${SYEDGE_ETC_DIR:-/etc/syedge}"
ROOT_MASTER_MARKER="$ETC_DIR/root-master"
SUDOERS_FILE="${SYEDGE_SUDOERS_FILE:-/etc/sudoers.d/syedge-agent}"
CLI_LINK="${SYEDGE_CLI_LINK:-/usr/sbin/syedge}"
AGENT_RUN_DIR="${SYEDGE_AGENT_RUN_DIR:-/run/syedge-agent}"
MACHINE_ID_FILE="${SYEDGE_MACHINE_ID_FILE:-/etc/machine-id}"
ENTRYPOINT_SELF="${SYEDGE_ENTRYPOINT_SELF:-/usr/local/bin/entrypoint.sh}"
WRAPPER_BIN="${SYEDGE_WRAPPER_BIN:-/usr/libexec/syedge/syedge-wrapper}"

RUN_MODE="$(printf '%s' "${SYEDGE_RUN_MODE:-root-master}" | tr '[:upper:]' '[:lower:]')"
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
  if [[ -L "$p" ]]; then
    return 0
  fi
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
      if [[ -d "$R/conf" ]]; then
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

# --cli 入口：仅在 nonroot 模式下由 /usr/sbin/syedge 包装脚本调用，避免 root 执行 -t / -s reload 时污染目录属主
if [[ "${1:-}" == "--cli" ]]; then
  shift
  for arg in "$@"; do
    case "$arg" in
      -v|-V|-h|-\?) exec "$BIN" "$@" ;;
    esac
  done
  if [[ "$IS_ROOT" -eq 1 && "$RUN_MODE" == "nonroot" ]]; then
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

# nonroot 模式：原地将 /usr/sbin/syedge 软链替换为包装脚本（先 rm 再写，绝不覆盖 $R/sbin/syedge 原生二进制）
install_cli_wrapper() {
  if [[ -L "$CLI_LINK" || ! -f "$CLI_LINK" ]]; then
    rm -f "$CLI_LINK"
    cat > "$CLI_LINK" <<EOF
#!/usr/bin/env bash
exec "$ENTRYPOINT_SELF" --cli "\$@"
EOF
    chmod 0755 "$CLI_LINK"
  fi
}

# root-master 模式：确保 /usr/sbin/syedge 是指向原生二进制的纯软链
restore_cli_symlink() {
  if [[ ! -L "$CLI_LINK" || "$(readlink "$CLI_LINK" 2>/dev/null || true)" != "$BIN" ]]; then
    rm -f "$CLI_LINK"
    ln -s "$BIN" "$CLI_LINK"
  fi
}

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

LOG_DIR="$R/logs"; CACHE_DIR="$R/cache"; STATE_DIR="$R/agent"; RUN_DIR="$R/run"
# 每个容器模拟一台独立的服务器：将 machine-id 持久化在 STATE_DIR 中，
# 挂载 ./agent 卷后重建或升级容器时主机标识与节点证书均保持不变。
mkdir -p "$RUN_DIR" "$AGENT_RUN_DIR" "$LOG_DIR" "$CACHE_DIR" "$STATE_DIR" "$R/versions" "$R/modules"
if [[ ! -s "$STATE_DIR/machine-id" ]]; then
  if [[ -s "$MACHINE_ID_FILE" ]]; then
    cp "$MACHINE_ID_FILE" "$STATE_DIR/machine-id"
  elif [[ -r /proc/sys/kernel/random/uuid ]]; then
    tr -d '-' < /proc/sys/kernel/random/uuid > "$STATE_DIR/machine-id"
  else
    printf '00000000000000000000000000000000\n' > "$STATE_DIR/machine-id"
  fi
fi
cp "$STATE_DIR/machine-id" "$MACHINE_ID_FILE" 2>/dev/null || true

if [[ ! -e "$R/conf/current" ]]; then
  mkdir -p "$R/conf/releases"
  syedge-agent bootstrap -wrapper "$WRAPPER_BIN"
fi

if [[ "$IS_ROOT" -eq 1 ]]; then
  if [[ "$RUN_MODE" == "root-master" ]]; then
    mkdir -p "$ETC_DIR"
    printf '# 容器 root-master 模式（entrypoint.sh 写入）。设置 SYEDGE_RUN_MODE=nonroot 可切回非 root 主进程模式\n' > "$ROOT_MASTER_MARKER"
    chown 0:0 "$ROOT_MASTER_MARKER"
    chmod 0644 "$ROOT_MASTER_MARKER"
    sync_sudoers root
    restore_cli_symlink
    # master 以 root 运行：代码目录必须归 root:root，防止 worker 篡改二进制或动态模块
    chown root:root "$R/sbin" "$R/modules" 2>/dev/null || true
    chown -R root:root "$R/versions" 2>/dev/null || true
  else
    rm -f "$ROOT_MASTER_MARKER"
    sync_sudoers syedge
    chown -R syedge-agent:syedge "$R/conf" "$AGENT_RUN_DIR" "$STATE_DIR"
    chmod 0750 "$STATE_DIR"
    chown -R syedge:syedge "$RUN_DIR" "$LOG_DIR" "$CACHE_DIR" "$R/versions"
    chown syedge:syedge "$R/sbin" "$R/modules"   # wrapper 热升级时在其中切换软链
    chgrp -R syedge "$R/conf" && chmod -R g+rX "$R/conf"
    install_cli_wrapper
  fi
else
  echo "syedge entrypoint: running as non-root uid=$(id -u), skipping root setup"
fi

prepare_writable_dirs

asyedge() {
  if [[ "$IS_ROOT" -eq 1 && "$RUN_MODE" == "nonroot" ]]; then
    setpriv --reuid=syedge --regid=syedge --init-groups \
      --inh-caps=+net_bind_service --ambient-caps=+net_bind_service -- "$BIN" -p "$R" -e "$LOG_DIR/error.log" -c "$R/conf/current/syedge.conf" "$@"
  else
    "$BIN" -p "$R" -e "$LOG_DIR/error.log" -c "$R/conf/current/syedge.conf" "$@"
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

start_log_rotator
echo "syedge started: $("$BIN" -v 2>&1) (mode=$RUN_MODE)"

until [[ -f "$STATE_DIR/node.json" || "$stopping" -eq 1 ]]; do
  sleep 2 &
  wait $! || true
done

if [[ "$stopping" -eq 1 ]]; then
  exit 0
fi

echo "node enrolled, starting syedge-agent"
if [[ "$IS_ROOT" -eq 1 ]]; then
  chown -R syedge-agent:syedge "$R/conf" "$AGENT_RUN_DIR" "$STATE_DIR"
  chmod 0750 "$STATE_DIR"
  setpriv --reuid=syedge-agent --regid=syedge --init-groups -- syedge-agent run &
else
  syedge-agent run &
fi
agent_pid=$!

while kill -0 "$agent_pid" 2>/dev/null; do
  wait "$agent_pid" || true
done
