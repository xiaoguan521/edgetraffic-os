#!/usr/bin/env bash
# 验证边缘节点容器入口脚本（demo/node/entrypoint.sh）在 nonroot（默认）、root-master（可选）
# 与非 root 容器启动下的行为，以及 dataplane/lua/install.sh 对 root-master 标记的兼容。
set -euo pipefail
unset SYEDGE_RUN_MODE
# macOS 的 /var 指向 /private/var。用实际路径，避免把临时目录当成配置里的软链。
export TMPDIR="$(cd "${TMPDIR:-/tmp}" && pwd -P)"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ENTRY="$ROOT/demo/node/entrypoint.sh"
LUA_INSTALL="$ROOT/dataplane/lua/install.sh"

fail=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1" >&2; fail=$((fail+1)); }

assert_contains() {
  local name="$1" file="$2" needle="$3"
  if grep -qF -- "$needle" "$file" 2>/dev/null; then
    ok "$name"
  else
    bad "$name（未在 $file 中找到: $needle）"
    cat "$file" >&2 || true
  fi
}

assert_not_contains() {
  local name="$1" file="$2" needle="$3"
  if grep -qF -- "$needle" "$file" 2>/dev/null; then
    bad "$name（不应在 $file 中出现: $needle）"
    cat "$file" >&2 || true
  else
    ok "$name"
  fi
}

# 构建隔离测试沙箱与 mock 工具（不触碰宿主机 /etc、/usr、/opt）
make_sandbox() {
  local dir="$1" mock_uid="${2:-0}"
  mkdir -p "$dir/bin" "$dir/etc/syedge" "$dir/etc/sudoers.d" "$dir/usr/sbin" "$dir/run/syedge-agent"
  mkdir -p "$dir/opt/syedge/sbin" "$dir/opt/syedge/conf/releases/r000000/conf.d"
  mkdir -p "$dir/opt/syedge/logs" "$dir/opt/syedge/cache" "$dir/opt/syedge/run" "$dir/opt/syedge/agent"
  mkdir -p "$dir/opt/syedge/versions" "$dir/opt/syedge/modules"
  ln -sfn releases/r000000 "$dir/opt/syedge/conf/current"
  printf '1234567890abcdef1234567890abcdef\n' > "$dir/etc/machine-id"

  cat > "$dir/opt/syedge/conf/releases/r000000/syedge.conf" <<CONF
worker_processes auto;
events { worker_connections 16; }
http {
    access_log $dir/custom_logs/sites/\$host.log;
    proxy_cache_path $dir/custom_cache/site1 levels=1:2 keys_zone=z1:1m;
}
CONF

  cp "$ROOT/dataplane/packaging/sudoers/syedge-agent" "$dir/etc/sudoers.d/syedge-agent"
  : > "$dir/trace.log"

  # mock id
  cat > "$dir/bin/id" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "-u" ]]; then echo "$mock_uid"; exit 0; fi
exec /usr/bin/id "\$@"
EOF
  chmod +x "$dir/bin/id"

  # mock chown / chgrp / chmod（记录调用，但对测试文件真实执行 chmod 以便检查权限，chown/chgrp 仅记录）
  cat > "$dir/bin/chown" <<EOF
#!/usr/bin/env bash
echo "chown \$*" >> "$dir/trace.log"
if [[ -e "$dir/ro-conf" && "\$*" == *"$dir/opt/syedge/conf"* ]]; then exit 1; fi
if [[ -e "$dir/no-chown" && "\$*" == *"$dir/opt/syedge/agent"* ]]; then exit 1; fi
exit 0
EOF
  cat > "$dir/bin/chgrp" <<EOF
#!/usr/bin/env bash
echo "chgrp \$*" >> "$dir/trace.log"
exit 0
EOF
  cat > "$dir/bin/chmod" <<EOF
#!/usr/bin/env bash
echo "chmod \$*" >> "$dir/trace.log"
/bin/chmod "\$@" 2>/dev/null || true
EOF
  cat > "$dir/bin/visudo" <<EOF
#!/usr/bin/env bash
echo "visudo \$*" >> "$dir/trace.log"
exit 0
EOF
  cat > "$dir/bin/setpriv" <<EOF
#!/usr/bin/env bash
echo "setpriv \$*" >> "$dir/trace.log"
if [[ -e "$dir/ro-conf" && "\$*" == *"test -w $dir/opt/syedge/conf"* ]]; then exit 1; fi
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == "--" ]]; then shift; break; fi
  shift
done
exec "\$@"
EOF
  cat > "$dir/bin/syedge-agent" <<EOF
#!/usr/bin/env bash
echo "syedge-agent \$*" >> "$dir/trace.log"
case "\${1:-}" in
  check-root-config)
    [[ ! -e "$dir/deny-root" ]] || exit 1
    ;;
  rotate-logs)
    trap 'exit 0' TERM INT
    while true; do sleep 0.2; done
    ;;
  run)
    [[ ! -e "$dir/fail-agent" ]] || exit 1
    trap 'exit 0' TERM INT
    while true; do sleep 0.2; done
    ;;
  *)
    exit 0
    ;;
esac
EOF
  cat > "$dir/opt/syedge/sbin/syedge" <<EOF
#!/usr/bin/env bash
echo "syedge \$*" >> "$dir/trace.log"
if [[ "\${1:-}" == "-v" ]]; then echo "SyEdge version: SyEdge/1.30.6"; fi
exit 0
EOF
  chmod +x "$dir/bin/chown" "$dir/bin/chgrp" "$dir/bin/chmod" "$dir/bin/visudo" "$dir/bin/setpriv" "$dir/bin/syedge-agent" "$dir/opt/syedge/sbin/syedge"
}

run_case_root_master() {
  echo "== 用例 1：显式 root-master 模式（启动、SIGHUP、SIGUSR1、接入控制台、退出）"
  local d; d=$(mktemp -d)
  make_sandbox "$d" 0
  # 模拟从旧版 nonroot 容器升级：/usr/sbin/syedge 原本是包装脚本
  printf '#!/usr/bin/env bash\necho old-wrapper\n' > "$d/usr/sbin/syedge"
  chmod +x "$d/usr/sbin/syedge"

  env PATH="$d/bin:$PATH" SYEDGE_RUN_MODE=root-master \
    SYEDGE_PREFIX="$d/opt/syedge" \
    SYEDGE_ETC_DIR="$d/etc/syedge" \
    SYEDGE_SUDOERS_FILE="$d/etc/sudoers.d/syedge-agent" \
    SYEDGE_CLI_LINK="$d/usr/sbin/syedge" \
    SYEDGE_AGENT_RUN_DIR="$d/run/syedge-agent" \
    SYEDGE_MACHINE_ID_FILE="$d/etc/machine-id" \
    SYEDGE_ENTRYPOINT_SELF="$ENTRY" \
    python3 -c 'import os, signal, sys; signal.signal(signal.SIGHUP, signal.SIG_DFL); os.execvp("bash", ["bash", sys.argv[1]])' "$ENTRY" > "$d/stdout.log" 2> "$d/stderr.log" &
  local pid=$!

  for _ in $(seq 1 50); do
    grep -q 'syedge started:' "$d/stdout.log" 2>/dev/null && grep -q 'rotate-logs' "$d/trace.log" 2>/dev/null && break
    sleep 0.1
  done

  assert_contains "启动日志包含 syedge started:" "$d/stdout.log" "syedge started:"
  if [[ -f "$d/etc/syedge/root-master" ]]; then ok "写入 root-master 标记文件"; else bad "缺少 root-master 标记文件"; fi
  assert_contains "sudoers 切换为 ALL=(root)" "$d/etc/sudoers.d/syedge-agent" "ALL=(root)"
  assert_not_contains "sudoers 不再残留 ALL=(syedge)" "$d/etc/sudoers.d/syedge-agent" "ALL=(syedge)"
  if grep -q -- "--cli" "$d/usr/sbin/syedge"; then
    ok "/usr/sbin/syedge 使用带目录准备的命令行入口"
  else
    bad "/usr/sbin/syedge 未安装 --cli 包装脚本"
  fi
  assert_not_contains "master 启动不经 setpriv 降权为 syedge" "$d/trace.log" "setpriv --reuid=syedge"
  assert_contains "直接调用原生 syedge 启动" "$d/trace.log" "syedge -p $d/opt/syedge -e $d/opt/syedge/logs/error.log -c $d/opt/syedge/conf/current/syedge.conf"
  assert_contains "日志轮转直接以 root 启动" "$d/trace.log" "syedge-agent rotate-logs -prefix $d/opt/syedge"
  if grep -Eq "^(chown|chgrp|chmod) .*$d/opt/syedge/conf" "$d/trace.log"; then
    bad "独立模式不应修改 conf 目录属主或权限"
    cat "$d/trace.log" >&2
  else
    ok "独立模式不修改 conf 目录属主与权限"
  fi
  assert_contains "代码目录归属 root:root" "$d/trace.log" "chown root:root $d/opt/syedge/sbin $d/opt/syedge/modules"

  if [[ -d "$d/custom_logs/sites" ]]; then ok "动态变量 access_log 自动创建静态父目录"; else bad "未创建动态 access_log 静态父目录"; fi
  if [[ -d "$d/custom_cache/site1" ]]; then ok "自定义 proxy_cache_path 自动创建目录"; else bad "未创建自定义 proxy_cache_path 目录"; fi
  assert_contains "日志父目录仅目录本身赋 syedge 组写（不递归）" "$d/trace.log" "chgrp syedge $d/custom_logs/sites"
  assert_contains "缓存目录赋 syedge 组可读写" "$d/trace.log" "chgrp -R syedge $d/custom_cache/site1"

  # 实际执行 CLI 包装脚本，校验运行中新加的相对路径和动态日志路径。
  local r="$d/opt/syedge"
  printf '%s\n' 'access_log logs/new/access.log;' > "$r/conf/current/conf.d/new.conf"
  env PATH="$d/bin:$PATH" SYEDGE_RUN_MODE=root-master SYEDGE_PREFIX="$r" "$d/usr/sbin/syedge" -t
  [[ -d "$r/logs/new" ]] || bad "-t 未准备新日志目录"
  printf '%s\n' 'access_log logs/new2/$host.log;' >> "$r/conf/current/conf.d/new.conf"
  env PATH="$d/bin:$PATH" SYEDGE_RUN_MODE=root-master SYEDGE_PREFIX="$r" "$d/usr/sbin/syedge" -s reload
  [[ -d "$r/logs/new2" ]] || bad "-s reload 未准备动态日志目录"
  printf '%s\n' 'access_log logs/extra/access.log;' > "$r/other.conf"
  env PATH="$d/bin:$PATH" SYEDGE_RUN_MODE=root-master SYEDGE_PREFIX="$r" "$d/usr/sbin/syedge" -t -c other.conf
  [[ -d "$r/logs/extra" ]] || bad "-c 未准备额外配置的日志目录"
  assert_contains "额外配置也经过授权检查" "$d/trace.log" "check-root-config $r/other.conf"
  touch "$d/deny-root"
  if env PATH="$d/bin:$PATH" SYEDGE_RUN_MODE=root-master SYEDGE_PREFIX="$r" "$d/usr/sbin/syedge" -t; then
    bad "CLI 不应接受未批准的 root 配置"
  fi
  kill -HUP "$pid"
  for _ in $(seq 1 30); do
    grep -q 'reload aborted' "$d/stderr.log" && break
    sleep 0.1
  done
  assert_contains "未获批准的 HUP 被拒绝" "$d/stderr.log" "reload aborted"
  assert_not_contains "被拒绝的 HUP 不调用原生命令" "$d/trace.log" "syedge -p $r -e $r/logs/error.log -c $r/conf/current/syedge.conf -s reload"
  rm -f "$d/deny-root"

  # SIGHUP 热重载与 SIGUSR1 reopen
  kill -HUP "$pid"
  for _ in $(seq 1 30); do
    grep -q 'syedge reloaded cleanly' "$d/stdout.log" 2>/dev/null && break
    sleep 0.1
  done
  assert_contains "SIGHUP 触发热重载" "$d/trace.log" "syedge -p $r -e $r/logs/error.log -c $r/conf/current/syedge.conf -s reload"

  kill -USR1 "$pid"
  for _ in $(seq 1 30); do
    grep -q -- '-s reopen' "$d/trace.log" 2>/dev/null && break
    sleep 0.1
  done
  assert_contains "SIGUSR1 触发 reopen" "$d/trace.log" "-s reopen"

  # 模拟后续接入控制台：写入 node.json
  printf '{"node_id":"n1"}\n' > "$d/opt/syedge/agent/node.json"
  for _ in $(seq 1 40); do
    grep -q 'syedge-agent run' "$d/trace.log" 2>/dev/null && break
    sleep 0.1
  done
  assert_not_contains "注册不递归接管配置和私钥" "$d/trace.log" "chown -R syedge-agent:syedge $d/opt/syedge/conf"
  assert_not_contains "观察接入保留已有配置目录属主" "$d/trace.log" "chown syedge-agent:syedge $d/opt/syedge/conf"
  assert_contains "接入控制台后以 syedge-agent 运行 agent" "$d/trace.log" "setpriv --reuid=syedge-agent --regid=syedge --init-groups -- syedge-agent run"

  kill -TERM "$pid"
  wait "$pid" || true
  assert_contains "SIGTERM 优雅执行 -s quit" "$d/trace.log" "-s quit"
  rm -rf "$d"
}

run_case_nonroot() {
  echo "== 用例 2：默认 nonroot 模式（向后兼容）"
  local d; d=$(mktemp -d)
  make_sandbox "$d" 0
  # 模拟从 root-master 切回 nonroot：预先存在标记和 ALL=(root)
  touch "$d/etc/syedge/root-master"
  sed 's/ALL=(syedge)/ALL=(root)/g' "$d/etc/sudoers.d/syedge-agent" > "$d/etc/sudoers.d/syedge-agent.tmp"
  mv "$d/etc/sudoers.d/syedge-agent.tmp" "$d/etc/sudoers.d/syedge-agent"

  env PATH="$d/bin:$PATH" \
    SYEDGE_PREFIX="$d/opt/syedge" \
    SYEDGE_ETC_DIR="$d/etc/syedge" \
    SYEDGE_SUDOERS_FILE="$d/etc/sudoers.d/syedge-agent" \
    SYEDGE_CLI_LINK="$d/usr/sbin/syedge" \
    SYEDGE_AGENT_RUN_DIR="$d/run/syedge-agent" \
    SYEDGE_MACHINE_ID_FILE="$d/etc/machine-id" \
    SYEDGE_ENTRYPOINT_SELF="$ENTRY" \
    bash "$ENTRY" > "$d/stdout.log" 2> "$d/stderr.log" &
  local pid=$!

  for _ in $(seq 1 50); do
    grep -q 'syedge started:' "$d/stdout.log" 2>/dev/null && grep -q 'rotate-logs' "$d/trace.log" 2>/dev/null && break
    sleep 0.1
  done

  if [[ ! -e "$d/etc/syedge/root-master" ]]; then ok "nonroot 模式移除 root-master 标记"; else bad "nonroot 模式残留 root-master 标记"; fi
  assert_contains "nonroot 模式 sudoers 恢复为 ALL=(syedge)" "$d/etc/sudoers.d/syedge-agent" "ALL=(syedge)"
  assert_not_contains "nonroot 模式 sudoers 无 ALL=(root)" "$d/etc/sudoers.d/syedge-agent" "ALL=(root)"
  if [[ -f "$d/usr/sbin/syedge" && ! -L "$d/usr/sbin/syedge" ]]; then
    ok "nonroot 模式安装 /usr/sbin/syedge --cli 包装脚本"
  else
    bad "nonroot 模式未安装 --cli 包装脚本"
  fi
  assert_contains "nonroot 模式 master 经 setpriv 降权运行" "$d/trace.log" "setpriv --reuid=syedge --regid=syedge --init-groups --inh-caps=+net_bind_service --ambient-caps=+net_bind_service -- $d/opt/syedge/sbin/syedge"
  assert_contains "nonroot 模式日志轮转以 syedge 运行" "$d/trace.log" "setpriv --reuid=syedge --regid=syedge --init-groups -- syedge-agent rotate-logs -prefix $d/opt/syedge"

  kill -TERM "$pid"
  wait "$pid" || true
  rm -rf "$d"
}

run_case_invalid_mode() {
  echo "== 用例 3：非法 SYEDGE_RUN_MODE 快速失败"
  local d; d=$(mktemp -d)
  make_sandbox "$d" 0
  if env PATH="$d/bin:$PATH" SYEDGE_RUN_MODE=bogus SYEDGE_PREFIX="$d/opt/syedge" bash "$ENTRY" >/dev/null 2>"$d/stderr.log"; then
    bad "非法 SYEDGE_RUN_MODE 应该失败"
  else
    assert_contains "非法模式给出清晰提示" "$d/stderr.log" "SYEDGE_RUN_MODE"
  fi
  rm -rf "$d"
}

run_case_nonroot_container_uid() {
  echo "== 用例 4：docker run --user <非root> 启动容器"
  local d; d=$(mktemp -d)
  make_sandbox "$d" 1000
  # 父路径不可用，独立运行不应依赖系统服务的锁目录。
  mv "$d/run" "$d/old-run"
  touch "$d/run"
  env PATH="$d/bin:$PATH" \
    SYEDGE_PREFIX="$d/opt/syedge" \
    SYEDGE_ETC_DIR="$d/etc/syedge" \
    SYEDGE_SUDOERS_FILE="$d/etc/sudoers.d/syedge-agent" \
    SYEDGE_CLI_LINK="$d/usr/sbin/syedge" \
    SYEDGE_AGENT_RUN_DIR="$d/run/syedge-agent" \
    SYEDGE_MACHINE_ID_FILE="$d/etc/machine-id" \
    SYEDGE_ENTRYPOINT_SELF="$ENTRY" \
    python3 -c 'import os, signal, sys; signal.signal(signal.SIGHUP, signal.SIG_DFL); os.execvp("bash", ["bash", sys.argv[1]])' "$ENTRY" > "$d/stdout.log" 2> "$d/stderr.log" &
  local pid=$!

  for _ in $(seq 1 50); do
    grep -q 'syedge started:' "$d/stdout.log" 2>/dev/null && break
    sleep 0.1
  done

  assert_not_contains "非 root 容器不调用 setpriv" "$d/trace.log" "setpriv"
  assert_not_contains "非 root 容器不调用 chown" "$d/trace.log" "chown"
  if [[ ! -e "$d/etc/syedge/root-master" ]]; then ok "非 root 容器不写 root-master 标记"; else bad "非 root 容器不应写 root-master 标记"; fi
  assert_contains "非 root 容器直接启动 syedge" "$d/trace.log" "syedge -p $d/opt/syedge"

  kill -TERM "$pid"
  wait "$pid" || true
  rm -rf "$d"
}

run_case_lua_install_root_master() {
  echo "== 用例 5：dataplane/lua/install.sh 在 root-master 模式下不把 modules 交给 syedge"
  if grep -q 'root-master' "$LUA_INSTALL"; then
    ok "dataplane/lua/install.sh 已检查 root-master 标记"
  else
    bad "dataplane/lua/install.sh 未检查 /etc/syedge/root-master，会错误把 modules 目录 chown 给 syedge"
  fi
}

run_case_cli_and_ro_conf() {
  echo "== 用例 6：只读 conf 挂载（root-master）与 --cli 行为校验"
  local d; d=$(mktemp -d)
  make_sandbox "$d" 0
  # 模拟只读挂载的 ./conf
  /bin/chmod -R a-w "$d/opt/syedge/conf"
  touch "$d/ro-conf" "$d/fail-agent" "$d/opt/syedge/agent/node.json"

  env SYEDGE_RUN_MODE=root-master PATH="$d/bin:$PATH" \
    SYEDGE_PREFIX="$d/opt/syedge" \
    SYEDGE_ETC_DIR="$d/etc/syedge" \
    SYEDGE_SUDOERS_FILE="$d/etc/sudoers.d/syedge-agent" \
    SYEDGE_CLI_LINK="$d/usr/sbin/syedge" \
    SYEDGE_AGENT_RUN_DIR="$d/run/syedge-agent" \
    SYEDGE_MACHINE_ID_FILE="$d/etc/machine-id" \
    SYEDGE_ENTRYPOINT_SELF="$ENTRY" \
    bash "$ENTRY" > "$d/stdout.log" 2> "$d/stderr.log" &
  local pid=$!

  for _ in $(seq 1 50); do
    grep -q 'syedge started:' "$d/stdout.log" 2>/dev/null && break
    sleep 0.1
  done
  assert_contains "只读 conf 挂载下 root-master 正常启动" "$d/stdout.log" "syedge started:"
  for _ in $(seq 1 35); do
    grep -q 'syedge-agent run' "$d/trace.log" 2>/dev/null && break
    sleep 0.1
  done
  sleep 0.15
  assert_contains "只读配置提示托管发布需要写权限" "$d/stderr.log" "observation only"
  assert_contains "只读配置仍启动观察用的 agent" "$d/trace.log" "syedge-agent run"
  kill -0 "$pid" 2>/dev/null || bad "只读配置或 agent 退出不应终止数据面入口"
  kill -TERM "$pid" 2>/dev/null || true
  wait "$pid" || true

  # 校验 --cli 在 root-master 下不降权、在 nonroot 下才降权
  : > "$d/trace.log"
  env PATH="$d/bin:$PATH" SYEDGE_RUN_MODE=root-master SYEDGE_PREFIX="$d/opt/syedge" bash "$ENTRY" --cli -t
  assert_not_contains "root-master 下 --cli 不经 setpriv 降权" "$d/trace.log" "setpriv"
  assert_contains "root-master 下 --cli 直接执行原生二进制" "$d/trace.log" "syedge -t"

  : > "$d/trace.log"
  env PATH="$d/bin:$PATH" SYEDGE_RUN_MODE=nonroot SYEDGE_PREFIX="$d/opt/syedge" bash "$ENTRY" --cli -t
  assert_contains "nonroot 下 --cli 经 setpriv 降权为 syedge" "$d/trace.log" "setpriv --reuid=syedge"

  /bin/chmod -R u+w "$d/opt/syedge/conf"
  rm -rf "$d"
}

run_case_denied_start_and_identity() {
  echo "== 用例 7：启动前拒绝未批准的配置，机器标识随卷持久化"
  local d r id first=""
  for _ in 1 2; do
    d=$(mktemp -d)
    make_sandbox "$d"
    r="$d/opt/syedge"
    touch "$d/deny-root"
    printf '%032d\n' 0 > "$r/agent/machine-id"
    for _ in 1 2; do
      env PATH="$d/bin:$PATH" SYEDGE_RUN_MODE=root-master SYEDGE_PREFIX="$r" \
        SYEDGE_ETC_DIR="$d/etc/syedge" SYEDGE_SUDOERS_FILE="$d/etc/sudoers.d/syedge-agent" \
        SYEDGE_CLI_LINK="$d/usr/sbin/syedge" SYEDGE_MACHINE_ID_FILE="$r/agent/machine-id" \
        SYEDGE_AGENT_RUN_DIR="$d/run/syedge-agent" SYEDGE_ENTRYPOINT_SELF="$ENTRY" \
        bash "$ENTRY" > "$d/stdout.log" 2> "$d/stderr.log" &
      local pid=$!
      for _ in $(seq 1 30); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
      done
      if kill -0 "$pid" 2>/dev/null; then
        bad "未批准的配置不应启动"
        kill -TERM "$pid"
      fi
      if wait "$pid"; then bad "启动检查未返回失败"; fi
      assert_contains "root 启动先检查配置" "$d/trace.log" "check-root-config $r/conf/current/syedge.conf"
      assert_not_contains "拒绝时不做 root 语法校验" "$d/trace.log" "syedge -p"
      id="$(cat "$r/agent/machine-id")"
      [[ "$id" =~ ^[0-9a-f]{32}$ && "$id" != 00000000000000000000000000000000 ]] || bad "没有生成有效 machine-id"
      if [[ -e "$d/first" ]]; then
        cmp -s "$r/agent/machine-id" "$d/first" || bad "同一卷重建 machine-id 变化"
      else
        cp "$r/agent/machine-id" "$d/first"
      fi
    done
    [[ "$first" != "$id" ]] || bad "不同卷共用 machine-id"
    first="$id"
    rm -rf "$d"
  done
}

run_case_agent_setup_failure() {
  echo "== 用例 8：宿主机身份卷拒绝修改属主时，Agent 重试，数据面继续运行"
  local d pid
  d=$(mktemp -d)
  make_sandbox "$d"
  touch "$d/no-chown" "$d/opt/syedge/agent/node.json"
  env PATH="$d/bin:$PATH" SYEDGE_RUN_MODE=root-master SYEDGE_PREFIX="$d/opt/syedge" \
    SYEDGE_ETC_DIR="$d/etc/syedge" SYEDGE_SUDOERS_FILE="$d/etc/sudoers.d/syedge-agent" \
    SYEDGE_CLI_LINK="$d/usr/sbin/syedge" SYEDGE_AGENT_RUN_DIR="$d/run/syedge-agent" \
    SYEDGE_MACHINE_ID_FILE="$d/opt/syedge/agent/machine-id" SYEDGE_ENTRYPOINT_SELF="$ENTRY" \
    bash "$ENTRY" > "$d/stdout.log" 2> "$d/stderr.log" &
  pid=$!
  for _ in $(seq 1 50); do
    kill -0 "$pid" 2>/dev/null || break
    grep -q 'agent unavailable' "$d/stderr.log" && break
    sleep 0.1
  done
  assert_contains "权限错误时数据面仍启动" "$d/stdout.log" "syedge started:"
  assert_contains "权限错误时单独重试 agent" "$d/stderr.log" "agent unavailable"
  assert_not_contains "准备失败不得用 root 运行 agent" "$d/trace.log" "syedge-agent run"
  kill -TERM "$pid" 2>/dev/null || true
  wait "$pid" || true
  rm -rf "$d"
}

run_case_root_master
run_case_nonroot
run_case_invalid_mode
run_case_nonroot_container_uid
run_case_lua_install_root_master
run_case_cli_and_ro_conf
run_case_denied_start_and_identity
run_case_agent_setup_failure

echo "---- $fail failed"
[[ "$fail" -eq 0 ]]
