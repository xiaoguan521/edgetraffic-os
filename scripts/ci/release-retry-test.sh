#!/usr/bin/env bash
# 在本地模拟 gh，直接执行发布步骤。首次 edit 失败，换空工作目录仅重跑 publish。
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export ASSETS="$tmp/assets" GITHUB_STEP_SUMMARY="$tmp/summary"
export GITHUB_REPOSITORY=test/project GITHUB_REF_TYPE=tag RELEASE=vtest VERSION=test REGISTRY=test TAG=test
mkdir -p "$ASSETS" "$tmp/bin"
printf 'aaa  node-amd64\n' > "$ASSETS/SHA256SUMS.amd64"
printf 'bbb  node-arm64\n' > "$ASSETS/SHA256SUMS.arm64"
cat "$ASSETS"/SHA256SUMS.* > "$tmp/expected"
cat > "$tmp/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -eu
[[ $1 == release ]]
case "$2" in
  download) cp "$ASSETS/$7" . ;;
  upload) cp "$7" "$ASSETS/" ;;
  delete-asset) rm "$ASSETS/$6" ;;
  edit)
    if [[ ! -e "$ASSETS/attempted" ]]; then
      touch "$ASSETS/attempted"
      exit 1
    fi
    touch "$ASSETS/published" ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:/usr/bin:/bin"
awk '/^      - name: publish checksums and release$/ {found=1; next}
     found && /^        run: \|$/ {body=1; next}
     body && /^          / {print substr($0,11); next}
     body && NF {exit}' "$root/.github/workflows/release.yml" |
  sed 's/[$]{{ needs.meta.outputs.stable }}/true/g' > "$tmp/publish.sh"
if RUNNER_TEMP="$tmp/first" bash -eo pipefail "$tmp/publish.sh"; then
  echo 'expected first publish attempt to fail' >&2
  exit 1
fi
[[ -f "$ASSETS/attempted" && -f "$ASSETS/SHA256SUMS.amd64" && -f "$ASSETS/SHA256SUMS.arm64" ]]
RUNNER_TEMP="$tmp/retry" bash -eo pipefail "$tmp/publish.sh"
cmp "$tmp/expected" "$ASSETS/SHA256SUMS"
[[ -f "$ASSETS/published" && ! -e "$ASSETS/SHA256SUMS.amd64" && ! -e "$ASSETS/SHA256SUMS.arm64" ]]
echo 'publish retry passed'
