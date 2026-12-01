#!/usr/bin/env bash
# bundle 变体的 smoke(在与镜像同架构的原生 runner 上执行):
#   pnpm 对运行用户可用、首次启动播种、插件全部激活、客户端包下发、todo-panel API 已挂载且受围栏保护、
#   再次启动不覆盖已有 profile。
#
#   ./ci/smoke-bundle.sh <image> [expected_version]
set -Eeuo pipefail

image="${1:?usage: smoke-bundle.sh <image> [expected_version]}"
expected_version="${2:-0.2.3-alpha.3}"
suffix="$$"
cid="dsh-bundle-smoke-${suffix}"
volume="dsh-bundle-smoke-home-${suffix}"
jar=""

cleanup() {
  docker rm -f "${cid}" >/dev/null 2>&1 || true
  docker volume rm "${volume}" >/dev/null 2>&1 || true
  [ -n "${jar}" ] && rm -f "${jar}"
  return 0
}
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

fail() { echo "::error::smoke-bundle: ${*}" >&2; exit 1; }
step() { printf '\n== %s\n' "${*}"; }

step "version"
got="$(timeout 120 docker run --rm "${image}" --version)"
[ "${got}" = "${expected_version}" ] || fail "dsh --version: expected ${expected_version}, got '${got}'"
echo "dsh ${got}"

step "paper-reading PDF toolchain (python + pdfplumber)"
docker exec "${cid}" sh -c 'python --version && python -c "import pdfplumber, pypdf"' \
  || fail "python/pdfplumber missing: paper-reading PDF extraction would fail with spawn python ENOENT"
step "pnpm usable by the runtime user"
got="$(timeout 120 docker run --rm --entrypoint pnpm "${image}" --version)"
[ "${got}" = "11.28.5" ] || fail "pnpm --version as node: expected 11.28.5, got '${got}'"
echo "pnpm ${got}"

start_container() {
  docker run -d --name "${cid}" \
    -p 127.0.0.1::3080 \
    --read-only \
    --tmpfs /tmp:rw,noexec,nosuid,nodev,size=512m \
    --tmpfs /workspace:rw,nosuid,nodev,size=512m,uid=1000,gid=1000 \
    --cap-drop ALL \
    --security-opt no-new-privileges:true \
    -v "${volume}:/home/node/.dsh" \
    "${image}" >/dev/null
  docker port "${cid}" 3080/tcp | head -1 | awk -F: '{ print $NF }'
}

wait_ready() {  # $1 = port; prints the launch token
  local port="$1" code="" token=""
  for _ in $(seq 1 120); do
    code="$(curl --silent --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:${port}/" || true)"
    token="$(docker logs "${cid}" 2>&1 | sed -n 's#^dsh web: http://127\.0\.0\.1:[0-9][0-9]*/?token=\([^ ]*\).*#\1#p' | tail -n 1 || true)"
    if [ "${code}" = "401" ] && [ -n "${token}" ]; then printf '%s' "${token}"; return 0; fi
    sleep 1
  done
  docker logs "${cid}" 2>&1 | tail -n 40 >&2 || true
  fail "web did not become ready (last code ${code:-none})"
}

step "first start seeds DSH_HOME"
port="$(start_container)"
token="$(wait_ready "${port}")"
base="http://127.0.0.1:${port}"
logs="$(docker logs "${cid}" 2>&1 || true)"
grep -q '首次启动' <<<"${logs}" || fail "seeding did not run on an empty DSH_HOME"
bundles="$(docker exec "${cid}" node -e 'console.log(require(process.env.DSH_HOME + "/profiles/web/package.json").dsh.profile.bundles.length)')"
[ "${bundles}" = "15" ] || fail "expected 15 bundles in the seeded profile, got ${bundles}"
docker exec "${cid}" sh -c 'test -f "$DSH_HOME/skills/tech-doc-style-chinese/SKILL.md" && test -f "$DSH_HOME/BUILD_INFO.json"' || fail "seeded DSH_HOME lacks the skill or BUILD_INFO.json"
echo "seeded 15 bundles + skill"

step "all plugins activated"
logs="$(docker logs "${cid}" 2>&1 || true)"
if grep -qE 'did not activate|pending \(waiting for service' <<<"${logs}"; then
  grep -E 'did not activate|pending \(waiting for service' <<<"${logs}" >&2 || true
  fail "some plugin did not activate"
fi
echo "no pending or failed plugin entries"

step "preset MCP rows are static and the panel survives enabling"
docker exec "${cid}" sh -c 'test -x /opt/dsh-mcp/run' || fail "/opt/dsh-mcp/run wrapper missing"
docker exec "${cid}" sh -c 'grep -q "command: /opt/dsh-mcp/run" "$DSH_HOME/profiles/web/cordis.patch.yml" && ! grep -vE "^[[:space:]]*#" "$DSH_HOME/profiles/web/cordis.patch.yml" | grep -qE ":[[:space:]]*!!js"' \
  || fail "seeded profile must reference the wrapper and carry no !!js expressions (comments excluded)"
mcp_get() { curl --silent --cookie "${mcp_jar}" -H "Origin: ${base}" -m 15 "${base}/api/dsh-mcp-status/servers"; }
mcp_post() { curl --silent --cookie "${mcp_jar}" -H "Origin: ${base}" -H 'Content-Type: application/json' -m 15 --data "$2" "${base}/api/dsh-mcp-status/$1"; }
mcp_jar="$(mktemp)"; trap 'rm -f "${mcp_jar}" "${jar}"; cleanup' EXIT INT TERM
code="$(curl --silent --output /dev/null --cookie-jar "${mcp_jar}" --write-out '%{http_code}' "${base}/?token=${token}")"
[ "${code}" = "303" ] || fail "token exchange returned ${code}"
servers="$(mcp_get)"
mcp_check() { python3 -c "$1" <<<"${servers}" || fail "$2"; }
grep -q '"id":"mcp-rea"' <<<"${servers}" || fail "mcp-rea row missing from /servers: $(head -c 200 <<<"${servers}")"
mcp_check 'import json,sys
d=json.loads(sys.stdin.read()); rows={s["id"]:s for s in d.get("servers",[])}
assert d.get("ok") is True, d
for i in ("mcp-rea",):
    s=rows[i]; assert s["disabled"] is True and isinstance(s.get("target"),str), s' "the preset MCP row must start disabled with a string target"
echo "preset row disabled, target is a string"
# 面板开关 = 用户操作:启用后 /servers 必须仍然可用,且 command 是普通字符串(不能是 {__jsExpr} 对象)
mcp_post toggle '{"id":"mcp-rea","enabled":true}' | grep -q '"ok":true' || fail "toggle(mcp-rea, enabled) failed"
sleep 6
servers="$(mcp_get)"
mcp_check 'import json,sys
d=json.loads(sys.stdin.read()); rows={s["id"]:s for s in d.get("servers",[])}
s=rows["mcp-rea"]; assert s["disabled"] is False, s
assert s["detail"]["command"]=="/opt/dsh-mcp/run", s["detail"]
assert isinstance(s.get("target"),str) and "[object Object]" not in s["target"], s["target"]
print("enabled:", s["state"], "| reason:", str(s.get("reason",""))[:120])' "after enabling mcp-rea the servers API must stay healthy with plain config"
mcp_post toggle '{"id":"mcp-rea","enabled":false}' | grep -q '"ok":true' || fail "toggle(mcp-rea, disabled) failed"
echo "panel API survived an enable/disable cycle"

step "client bundles served"
jar="$(mktemp)"
code="$(curl --silent --output /dev/null --cookie-jar "${jar}" --write-out '%{http_code}' "${base}/?token=${token}")"
[ "${code}" = "303" ] || fail "token exchange returned ${code}"
index="$(curl --silent --cookie "${jar}" "${base}/")"
for id in dsh-todo-panel dsh-paper-reading dsh-better-sidebar dsh-context dsh-mnemon @liustack/modsearch @nanmicoder/dsh-agent-teams @hyzyn/dsh-codegraph @civilization/dsh-drawio dsh-mcp-status; do
  grep -q "\"id\":\"${id}\"" <<<"${index}" || fail "client bundle missing from boot manifest: ${id}"
done
echo "10 client bundle ids present in the boot manifest"

step "todo-panel API mounted and fenced"
code="$(curl --silent --output /dev/null --cookie "${jar}" --write-out '%{http_code}' -H "Origin: ${base}" "${base}/todo/api")"
[ "${code}" = "405" ] || fail "GET /todo/api with session: expected 405 (method-error), got ${code}"
code="$(curl --silent --output /dev/null --cookie "${jar}" --write-out '%{http_code}' -H 'Origin: http://evil.example' "${base}/todo/api")"
[ "${code}" = "403" ] || fail "GET /todo/api with cross-site Origin: expected 403, got ${code}"
echo "mounted (405 on GET), cross-site Origin rejected (403)"

step "runtime pnpm add works in the seeded profile (UI plugin install path)"
# 构建期 store 在 /opt/pnpm(已删),运行期 pnpm 的默认 store 在 $HOME 下;入口脚本必须把二者对齐到 $DSH_HOME/pnpm-store,
# 否则 UI 装插件报 ERR_PNPM_UNEXPECTED_STORE(2026-12-01 实测)。
docker exec "${cid}" sh -c 'grep -q "\"storeDir\": \"$DSH_HOME/pnpm-store/v11\"" "$DSH_HOME/profiles/web/node_modules/.modules.yaml" && test "$(cd "$DSH_HOME/profiles/web" && pnpm store path)" = "$DSH_HOME/pnpm-store/v11"' \
  || fail "pnpm store is not aligned: $(docker exec "${cid}" sh -c 'cd "$DSH_HOME/profiles/web" && pnpm store path; grep -o "\"storeDir\": \"[^\"]*\"" node_modules/.modules.yaml' 2>&1 | tr '\n' ' ')"
docker exec "${cid}" sh -c "cd \"\$DSH_HOME/profiles/web\" && pnpm add is-positive@1.0.0 --reporter=append-only 2>&1 | tail -n 3 && test -f node_modules/is-positive/package.json" \
  || fail "pnpm add failed in the running container"
echo "pnpm add succeeded in the running container"

step "second start keeps the existing profile"
docker rm -f "${cid}" >/dev/null
port="$(start_container)"
wait_ready "${port}" >/dev/null
logs="$(docker logs "${cid}" 2>&1 || true)"
grep -q '跳过 seeding' <<<"${logs}" || fail "seeding should be skipped when a profile exists"
echo "seeding skipped on second start"

printf '\nsmoke-bundle passed for %s\n' "${image}"
