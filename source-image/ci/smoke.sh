#!/usr/bin/env bash
# 在与镜像同架构的原机 runner 上执行 smoke:版本、回环配置、Landlock 启动器、node-pty、
# Web 认证链(401 → token → 303 → 200)、headless 无密钥时的失败方式。
#
#   ./ci/smoke.sh <image> [expected_version] [require_landlock:0|1]
#
# require_landlock=1 时,landlock-run 缺失视为失败;默认只告警。
set -Eeuo pipefail

image="${1:?usage: smoke.sh <image> [expected_version] [require_landlock]}"
expected_version="${2:-0.2.3-alpha.3}"
require_landlock="${3:-0}"
cid="dsh-source-smoke-$$"

cleanup() { docker rm -f "${cid}" >/dev/null 2>&1 || true; }
trap cleanup EXIT INT TERM
# 刚推送的镜像在 GHCR 上可能有传播延迟:带重试地拉取
pull_with_retry() {
  local attempt
  docker image inspect "${image}" >/dev/null 2>&1 && return 0   # 本机已有(--load)则不拉
  for attempt in $(seq 1 24); do
    if docker pull "${image}" >/dev/null 2>&1; then return 0; fi
    sleep 5
  done
  docker pull "${image}" >/dev/null
}
pull_with_retry

fail() { echo "::error::smoke: ${*}" >&2; exit 1; }
step() { printf '\n== %s\n' "${*}"; }

step "version"
got="$(timeout 120 docker run --rm "${image}" --version)"
[ "${got}" = "${expected_version}" ] || fail "dsh --version: expected ${expected_version}, got '${got}'"
echo "dsh ${got}"

step "dump-config keeps the loopback listener"
# 先捕获再匹配:pipefail 下 `cmd | grep -q` 会因 grep 提前退出让 cmd 收到 SIGPIPE 而误判失败
config="$(timeout 180 docker run --rm "${image}" web --patch /opt/dsh-web.cordis.patch.yml --dump-config 2>/dev/null || true)"
grep -qE "host: '?127\.0\.0\.1'?" <<<"${config}" || fail "webserver host is not 127.0.0.1"
echo "webserver.config.host = 127.0.0.1"

step "Landlock launcher"
launcher="$(docker run --rm --entrypoint sh "${image}" -c \
  'for f in /opt/dsh/native/system/packages/linux-*/bin/landlock-run; do [ -x "$f" ] && { printf "%s" "$f"; exit 0; }; done; exit 1' 2>/dev/null || true)"
if [ -n "${launcher}" ]; then
  echo "launcher: ${launcher}"
  docker run --rm --entrypoint sh "${image}" -c "ls -l '${launcher}'"
elif [ "${require_landlock}" = "1" ]; then
  fail "landlock-run is missing"
else
  echo "::warning::landlock-run is missing; sandbox falls back to SANDBOX_UNAVAILABLE on Landlock kernels"
fi

step "node-pty"
timeout 120 docker run --rm --entrypoint node "${image}" -e '
  const { execSync } = require("node:child_process");
  const path = require("node:path");
  const manifest = execSync("find /opt/dsh -type f -path \"*/node_modules/node-pty/package.json\" | head -1").toString().trim();
  if (!manifest) { console.error("node-pty not found under /opt/dsh"); process.exit(1); }
  const pty = require(path.dirname(manifest));
  const child = pty.spawn("/bin/sh", ["-lc", "printf PTY_OK"], { name: "xterm", cols: 80, rows: 24, cwd: "/workspace", env: process.env });
  let output = "";
  child.onData(data => { output += data; });
  child.onExit(event => {
    if (event.exitCode !== 0 || output.trim() !== "PTY_OK") { console.error("pty output:", JSON.stringify(output)); process.exit(1); }
    console.log("node-pty", require(path.join(path.dirname(manifest), "package.json")).version, "OK");
  });
'

step "Web auth chain"
docker run -d --name "${cid}" \
  -p 127.0.0.1::3080 \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid,nodev,size=512m \
  --tmpfs /workspace:rw,nosuid,nodev,size=512m,uid=1000,gid=1000 \
  --tmpfs /home/node/.dsh:rw,nosuid,nodev,size=512m,uid=1000,gid=1000 \
  --cap-drop ALL \
  --security-opt no-new-privileges:true \
  "${image}" >/dev/null
port="$(docker port "${cid}" 3080/tcp | head -1 | awk -F: '{ print $NF }')"
base="http://127.0.0.1:${port}"
code=""
token=""
for _ in $(seq 1 90); do
  code="$(curl --silent --output /dev/null --write-out '%{http_code}' "${base}/" || true)"
  token="$(docker logs "${cid}" 2>&1 | sed -n 's#^dsh web: http://127\.0\.0\.1:[0-9][0-9]*/?token=\([^ ]*\).*#\1#p' | tail -n 1 || true)"
  if [ "${code}" = "401" ] && [ -n "${token}" ]; then break; fi
  sleep 1
done
[ "${code}" = "401" ] || { docker logs "${cid}" 2>&1 | tail -n 30 >&2 || true; fail "unauthenticated GET / returned ${code:-none}"; }
[ -n "${token}" ] || fail "no launch token in container logs"
echo "unauthenticated GET / -> 401"
jar="$(mktemp)"
trap 'rm -f "${jar}"; cleanup' EXIT INT TERM
code="$(curl --silent --output /dev/null --cookie-jar "${jar}" --write-out '%{http_code}' "${base}/?token=${token}")"
[ "${code}" = "303" ] || fail "token exchange returned ${code}"
code="$(curl --silent --output /dev/null --cookie "${jar}" --write-out '%{http_code}' "${base}/")"
[ "${code}" = "200" ] || fail "authenticated GET / returned ${code}"
echo "token -> 303 + cookie; cookie -> 200"

step "headless without credentials"
set +e
out="$(timeout 180 docker run --rm "${image}" --profile headless "say hi" 2>&1)"
rc=$?
set -e
if [ "${rc}" != "1" ] || ! grep -q "MISSING_CREDENTIAL" <<<"${out}"; then
  fail "headless expected exit 1 with MISSING_CREDENTIAL, got rc=${rc}: $(head -c 300 <<<"${out}")"
fi
echo "exit 1 with MISSING_CREDENTIAL, as expected"

printf '\nsmoke passed for %s\n' "${image}"
