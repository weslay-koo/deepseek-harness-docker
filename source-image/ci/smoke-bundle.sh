#!/usr/bin/env bash
# bundle 变体的 smoke(在与镜像同架构的原生 runner 上执行):
#   pnpm 对运行用户可用、首次启动播种、插件全部激活、客户端包下发、todo-panel API 已挂载且受围栏保护、
#   再次启动不覆盖已有 profile。
#
#   ./ci/smoke-bundle.sh <image> [expected_version]
set -Eeuo pipefail

image="${1:?usage: smoke-bundle.sh <image> [expected_version]}"
expected_version="${2:-0.3.0-rc.1}"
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
    "${image}" web --patch /opt/dsh-web.cordis.patch.yml --no-open \
      --public-url http://dsh.test:3080 --trusted-host dsh.test:3080 >/dev/null
  docker port "${cid}" 3080/tcp | head -1 | awk -F: '{ print $NF }'
}

wait_ready() {  # $1 = port; prints the launch token
  local port="$1" code="" token=""
  for _ in $(seq 1 120); do
    code="$(curl --silent --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:${port}/" || true)"
    token="$(docker logs "${cid}" 2>&1 | sed -n 's#^dsh web: http://[^/[:space:]][^/[:space:]]*/?token=\([^ ]*\).*#\1#p' | tail -n 1 || true)"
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
# 期望值取自预设清单本身,不写死数字:调整预设里的插件后这份冒烟测试无需同步修改。
preset_manifest="plugins/dsh-plugin-bundle/seed/profiles/web/package.json"
[ -f "${preset_manifest}" ] || fail "run this smoke from the repository root: ${preset_manifest} not found"
want_bundles="$(node -e 'console.log(require("./'"${preset_manifest}"'").dsh.profile.bundles.length)')"
bundles="$(docker exec "${cid}" node -e 'console.log(require(process.env.DSH_HOME + "/profiles/web/package.json").dsh.profile.bundles.length)')"
[ "${bundles}" = "${want_bundles}" ] || fail "expected ${want_bundles} bundles in the seeded profile, got ${bundles}"
docker exec "${cid}" sh -c 'test -f "$DSH_HOME/skills/tech-doc-style-chinese/SKILL.md" && test -f "$DSH_HOME/BUILD_INFO.json"' || fail "seeded DSH_HOME lacks the skill or BUILD_INFO.json"
echo "seeded ${want_bundles} bundles + skill"

step "all plugins activated"
# DSH 启动时的三类故障措辞(0.2.x 与 0.3.0-rc.1 一致,见 dsh-app-boot):
#   "N entry did not activate" / "pending (waiting for ...)"  插件加载后未能激活;
#   "disabling profile plugin <行>: <原因>"                   版本要求(engines.dsh)不接受当前 DSH,该行被停用;
#   "skipping profile bundle <包>: <原因>"                    整个 bundle 被跳过。
# 后两类在升级 DSH 后最常见,必须一并检查,否则缺少插件的镜像也会通过冒烟。
activated_pattern='did not activate|pending \(waiting for|disabling profile plugin|skipping profile bundle'
logs="$(docker logs "${cid}" 2>&1 || true)"
if grep -qE "${activated_pattern}" <<<"${logs}"; then
  grep -E "${activated_pattern}" <<<"${logs}" >&2 || true
  fail "some plugin did not activate or was refused (see lines above)"
fi
echo "no pending or failed plugin entries"

step "paper-search PDF toolchain (python + pdfplumber)"
docker exec "${cid}" sh -c 'python --version && python -c "import pdfplumber, pypdf"' \
  || fail "python/pdfplumber missing: paper-search PDF extraction would fail with spawn python ENOENT"

step "paper-search real PDF extraction (plugin extractPdfWithPython + fixture)"
# 用 @dsh-local/paper-search 自己的提取函数对夹具 PDF 做真实提取,并验证错误分类;只读 PDF,不调用模型,不写论文库。
docker exec "${cid}" sh -c 'PDF_SMOKE_DIR=/tmp PLUGIN_DIR="$DSH_HOME/profiles/web/node_modules/@dsh-local/paper-search" PDF_FILE=file:///opt/dsh-paper-reading/smoke-paper.pdf node /opt/dsh-paper-reading/pdf-smoke.mjs' \
  || fail "real PDF extraction smoke failed"
docker exec "${cid}" sh -c 'grep -q "\"version\": *\"[0-9]" "$DSH_HOME/BUILD_INFO.json"' || fail "BUILD_INFO.json lacks a non-empty bundle version"
# 先捕获再 grep:pipefail 下 `docker logs | grep -q` 会因 grep 提前关闭管道让 docker logs 以 SIGPIPE 退出
logs="$(docker logs "${cid}" 2>&1)"; grep -q '\[dsh-seed\]' <<<"${logs}" || fail "seeding entrypoint did not run its startup checks"
echo "BUILD_INFO version + startup checks present"
step "office toolchain (fonts, poppler, python libs, bubblewrap)"
# 见 dsh-office-missing-components-docker-guide:Office 任务依赖字体、Poppler、Python 创作库与沙箱工具链。
docker exec "${cid}" sh -c '
  set -e
  mkdir -p /tmp/fontconfig-cache
  n=$(fc-list :lang=zh 2>/dev/null | wc -l); [ "$n" -gt 0 ] || { echo "no CJK font"; exit 1; }
  if fc-list :lang=zh 2>&1 >/dev/null | grep -q "Fontconfig error"; then echo "fontconfig reports errors (no writable cache dir)"; exit 1; fi
  for f in "Microsoft YaHei" Arial Calibri Consolas; do fc-match "$f" | grep -q "\." || { echo "fc-match failed: $f"; exit 1; }; done
  pdfinfo -v 2>&1 </dev/null | head -n1 | grep -qi "^pdfinfo version"; pdftoppm -v 2>&1 </dev/null | head -n1 | grep -qi "^pdftoppm version"
  bwrap --version; file -b /usr/bin/bwrap | grep -qi elf
  python -c "import docx, pptx, openpyxl, lxml; print(\"office libs: pptx\", pptx.__version__, \"openpyxl\", openpyxl.__version__, \"lxml\", lxml.__version__)"
  python -c "import pdfplumber, pypdf; print(\"pdf libs still ok: pdfplumber\", pdfplumber.__version__)"
' || fail "office toolchain check failed"
echo "cjk fonts + poppler + bubblewrap + python libs present"

step "office CJK smoke (docx/pptx -> pdf -> text)"
docker exec "${cid}" sh -c 'OFFICE_SMOKE_DIR=/tmp/office-smoke sh /opt/dsh-paper-reading/office-smoke.sh' \
  || fail "office CJK conversion smoke failed"
echo "CJK text survives DOCX/PPTX -> PDF"

step "client bundles served"
jar="$(mktemp)"
code="$(curl --silent --output /dev/null --cookie-jar "${jar}" --write-out '%{http_code}' "${base}/?token=${token}")"
[ "${code}" = "303" ] || fail "token exchange returned ${code}"
index="$(curl --silent --cookie "${jar}" "${base}/")"
for id in dsh-todo-panel dsh-better-sidebar dsh-context dsh-mnemon @liustack/modsearch @nanmicoder/dsh-agent-teams @hyzyn/dsh-codegraph @civilization/dsh-drawio @dsh-local/paper-search @dsh-local/paper-reader-host dsh-mcp-status; do
  grep -q "\"id\":\"${id}\"" <<<"${index}" || fail "client bundle missing from boot manifest: ${id}"
done
echo "client bundle ids present in the boot manifest"

step "paper-search reading API: logged-in 200, anonymous 401, cross-site 403"
# @dsh-local/paper-search 的论文阅读接口没有自带的回环围栏,改用 DSH 的登录鉴权:
# 已登录会话必须 200,未登录必须 401,跨站 Origin 必须 403。
ps_api="${base}/api/paper-search/reading/papers"
ps_logged="$(curl --silent --output /dev/null --cookie "${jar}" -H "Origin: ${base}" --write-out '%{http_code}' "${ps_api}")"
ps_anon="$(curl --silent --output /dev/null -H "Origin: ${base}" --write-out '%{http_code}' "${ps_api}")"
ps_cross="$(curl --silent --output /dev/null --cookie "${jar}" -H 'Origin: http://evil.test' --write-out '%{http_code}' "${ps_api}")"
[ "${ps_logged}" = "200" ] || fail "paper-search reading API with a session returned ${ps_logged} (expected 200)"
[ "${ps_anon}" = "401" ] || fail "paper-search reading API without a session returned ${ps_anon} (expected 401)"
[ "${ps_cross}" = "403" ] || fail "paper-search reading API with a cross-site Origin returned ${ps_cross} (expected 403)"
echo "logged-in=${ps_logged} anonymous=${ps_anon} cross-site=${ps_cross}"

step "better-sidebar file tree API works (plugin matches the host connection API)"
# dsh-better-sidebar 0.32.1 的围栏调用 connection.requestRejection(0.2.2-rc.2 起已移除),所有 /sidebar/api/* 都会
# 变成空正文的 400,右侧边栏「文件」面板打不开 md。插件版本与宿主不匹配时这里会失败。
sb_post() { curl --silent --cookie "${jar}" -H "Origin: ${base}" -H 'Content-Type: application/json' -m 15 --data "$2" "${base}/sidebar/api/$1"; }
sb_post session.cwd '{"sessionId":"smoke"}' | grep -q '"ok":true' || fail "sidebar session.cwd failed: $(sb_post session.cwd '{"sessionId":"smoke"}' | head -c 200)"
sb_post fs.trees '{"sessionId":"smoke","paths":["/workspace"]}' | grep -q '"levels"' || fail "sidebar fs.trees failed (plugin/host API mismatch?): $(sb_post fs.trees '{"sessionId":"smoke","paths":["/workspace"]}' | head -c 200)"
echo "sidebar session.cwd + fs.trees ok"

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
