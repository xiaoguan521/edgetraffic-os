#!/usr/bin/env bash
# 在原生 Docker runner 上验证发布镜像。可通过第三个参数指定升级前的本地镜像。
set -euo pipefail
image="${1:?node image}"
prefix="${2:?installation prefix}"
previous="${3:-$image}"
container="" conf="" state=""
cleanup() {
  if [[ -n "$container" ]]; then
    docker logs "$container" >&2 || true
    docker rm -f "$container" >/dev/null || true
  fi
  if [[ -n "$conf" ]]; then docker volume rm "$conf" >/dev/null; fi
  if [[ -n "$state" ]]; then docker volume rm "$state" >/dev/null; fi
}
trap cleanup EXIT
inside() { docker exec "$container" "$@"; }
await_log() {
  for _ in $(seq 1 60); do
    if docker logs "$container" 2>&1 | grep -F "$1" >/dev/null; then return 0; fi
    [[ "$(docker inspect -f '{{.State.Running}}' "$container")" == true ]] || break
    sleep 0.5
  done
  echo "missing log: $1" >&2
  return 1
}
start_node() {
  container=$(docker run -d --network none "$@")
  await_log 'syedge started:'
  inside curl -fsS http://127.0.0.1:8081/__syedge_status >/dev/null
}
finish_node() {
  docker stop -t 15 "$container" >/dev/null
  docker rm "$container" >/dev/null
  container=""
}
check_users() {
  local processes
  processes=$(inside ps -eo user=,args=)
  grep -Eq "^$1[[:space:]]+.*master process" <<<"$processes"
  grep -Eq '^syedge[[:space:]]+.*worker process' <<<"$processes"
}
wait_response() {
  for _ in $(seq 1 40); do
    if [[ "$(inside curl -fs -H 'Host: smoke.test' http://127.0.0.1:18080/ || true)" == "$1" ]]; then return 0; fi
    sleep 0.25
  done
  echo "missing response $1" >&2
  return 1
}
docker run --network none --rm --entrypoint syedge "$image" -v
for mode in nonroot root-master user; do
  echo "testing $mode"
  case "$mode" in
    nonroot) start_node "$image" ;;
    root-master) start_node -e SYEDGE_RUN_MODE=root-master "$image" ;;
    user) start_node --user syedge "$image"; [[ "$(inside id -u)" != 0 ]] ;;
  esac
  if [[ "$mode" == root-master ]]; then
    inside test -f /etc/syedge/root-master
    check_users root
  else
    inside test ! -e /etc/syedge/root-master
    check_users syedge
  fi
  id=$(inside cat "$prefix/agent/machine-id")
  [[ "$id" =~ ^[0-9a-f]{32}$ && "$id" != 00000000000000000000000000000000 && "$id" != "${last_id:-}" ]]
  last_id=$id
  dir="$prefix/conf/current/conf.d"
  inside mkdir -p "$dir"
  docker exec -i "$container" tee "$dir/smoke.conf" >/dev/null <<EOF
server {
    listen 127.0.0.1:18080;
    root $prefix/html;
    access_log logs/static/access.log;
    access_log logs/sites/\$host.log;
    return 200 "first";
}
EOF
  if [[ "$mode" == root-master ]]; then
    # 运维通过 root 导入的 TLS 私钥只允许主进程读取。
    key="$prefix/conf/current/smoke.key"
    inside openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
      -subj /CN=smoke.test -keyout "$key" -out "$prefix/conf/current/smoke.crt"
    inside chmod 0600 "$key"
    docker exec -i "$container" tee "$dir/tls.conf" >/dev/null <<EOF
server {
    listen 127.0.0.1:18443 ssl;
    ssl_certificate smoke.crt;
    ssl_certificate_key smoke.key;
    return 200 "tls";
}
EOF
  fi
  inside syedge -t
  inside test -d "$prefix/logs/static"
  inside sed -i 's|logs/sites/|logs/cli/|' "$dir/smoke.conf"
  inside syedge -s reload
  wait_response first
  inside test -s "$prefix/logs/cli/smoke.test.log"
  inside sed -i 's/first/second/;s|logs/cli/|logs/hup/|' "$dir/smoke.conf"
  docker kill -s HUP "$container" >/dev/null
  await_log 'syedge reloaded cleanly'
  wait_response second
  inside test -s "$prefix/logs/hup/smoke.test.log"
  if [[ "$mode" == root-master ]]; then
    [[ "$(inside stat -c '%u:%g:%a' "$key")" == 0:0:600 ]]
    [[ "$(inside curl -kfsS https://127.0.0.1:18443/)" == tls ]]
    check_users root
    inside touch "$prefix/conf/current/SYEDGE-LEGACY.json"
    if inside syedge -t || inside syedge -s reload; then
      echo "unapproved native configuration accepted by CLI" >&2
      exit 1
    fi
    docker kill -s HUP "$container" >/dev/null
    await_log 'reload aborted'
    wait_response second
    inside rm "$prefix/conf/current/SYEDGE-LEGACY.json"
  fi
  finish_node
done

# 原卷重建，保留配置、证书属主和机器标识。用无效的测试身份模拟 Agent 异常退出。
conf=$(docker volume create)
state=$(docker volume create)
volumes=(-v "$conf:$prefix/conf" -v "$state:$prefix/agent")
start_node "${volumes[@]}" "$previous"
saved_id=$(inside cat "$prefix/agent/machine-id")
key="$prefix/conf/current/test.key"
inside touch "$key"
inside chmod 0600 "$key"
owner=$(inside stat -c '%u:%g:%a' "$key")
finish_node
for mode in root-master nonroot; do
  echo "testing read-only upgrade ($mode)"
  start_node -v "$conf:$prefix/conf:ro" -v "$state:$prefix/agent" -e SYEDGE_RUN_MODE="$mode" "$image"
  [[ "$saved_id" == "$(inside cat "$prefix/agent/machine-id")" ]]
  if [[ "$mode" == root-master ]]; then inside touch "$prefix/agent/node.json"; fi
  await_log 'observation only'
  await_log 'agent unavailable'
  [[ "$(inside stat -c '%u:%g:%a' "$key")" == "$owner" ]]
  inside curl -fsS http://127.0.0.1:8081/__syedge_status >/dev/null
  [[ "$(docker inspect -f '{{.RestartCount}}' "$container")" == 0 ]]
  finish_node
done
echo 'node image smoke passed'
