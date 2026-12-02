#!/bin/sh
# 首次启动:把镜像内置的插件底座铺到 DSH_HOME,然后交给原入口。
# 已有 profiles/web/package.json 时不动(保留用户配置与会话)。
set -eu
SEED="${DSH_SEED:-/opt/dsh-plugins}"
DSH_HOME="${DSH_HOME:-/home/node/.dsh}"

if [ ! -f "$DSH_HOME/profiles/web/package.json" ]; then
  echo "[dsh-seed] 首次启动:铺开插件底座 -> $DSH_HOME" >&2
  mkdir -p "$DSH_HOME"
  cp -a "$SEED/profiles" "$DSH_HOME/"
  cp -a "$SEED/packages" "$DSH_HOME/" 2>/dev/null || true
  if [ -d "$SEED/skills" ]; then mkdir -p "$DSH_HOME/skills"; cp -a "$SEED/skills/." "$DSH_HOME/skills/"; fi
  cp -a "$SEED/BUILD_INFO.json" "$DSH_HOME/" 2>/dev/null || true
else
  echo "[dsh-seed] 已存在 profile,跳过 seeding" >&2
fi

# pnpm store 对齐(每次启动,幂等)。构建期 install.sh 用 PNPM_HOME=/opt/pnpm 安装,node_modules/.modules.yaml 记下的
# store 是 /opt/pnpm/store/v11,而镜像随后删掉了 /opt/pnpm;运行期 HOME=/workspace、PNPM_HOME 未设,pnpm 算出的
# store 变成 ~/.local/share/pnpm/store/v11,与 .modules.yaml 不一致 → ERR_PNPM_UNEXPECTED_STORE,UI 装插件必失败。
# 这里把 store 统一放到 $DSH_HOME/pnpm-store(可写、随数据持久化),并让三处元数据指向同一路径:
#   node_modules/.modules.yaml 的 storeDir、.pnpm-workspace-state-v1.json 的项目路径、pnpm-workspace.yaml 的 storeDir。
align_pnpm_store() {
  profile="$DSH_HOME/profiles/web"
  [ -f "$profile/package.json" ] || return 0
  store="$DSH_HOME/pnpm-store"
  mkdir -p "$store/v11"
  # 1) profile 级 pnpm 设置:storeDir = $DSH_HOME/pnpm-store(pnpm 10+ 从 pnpm-workspace.yaml 读设置)
  if grep -qE '^storeDir:' "$profile/pnpm-workspace.yaml" 2>/dev/null; then
    sed -i -E "s#^storeDir:.*#storeDir: $store#" "$profile/pnpm-workspace.yaml"
  else
    printf '\nstoreDir: %s\n' "$store" >> "$profile/pnpm-workspace.yaml"
  fi
  # 2) node_modules 元数据
  if [ -f "$profile/node_modules/.modules.yaml" ]; then
    if command -v python3 >/dev/null 2>&1; then
      python3 - "$profile" "$store" "$DSH_HOME" <<'PYEOF' || true
import json, os, sys
profile, store, home = sys.argv[1], sys.argv[2], sys.argv[3]
m = os.path.join(profile, "node_modules/.modules.yaml")
try:
    d = json.load(open(m, encoding="utf-8"))
except Exception:
    sys.exit(0)
if d.get("storeDir") != f"{store}/v11":
    d["storeDir"] = f"{store}/v11"
    json.dump(d, open(m, "w", encoding="utf-8"), indent=2)
s = os.path.join(profile, "node_modules/.pnpm-workspace-state-v1.json")
if os.path.exists(s):
    t = open(s, encoding="utf-8").read().replace("/opt/dsh-plugins/profiles/web", f"{home}/profiles/web")
    open(s, "w", encoding="utf-8").write(t)
PYEOF
    else
      sed -i -E 's#"storeDir": *"[^"]*"#"storeDir": "'"$store"'/v11"#' "$profile/node_modules/.modules.yaml"
    fi
  fi
}
align_pnpm_store

# 启动期轻量预检(以运行用户):论文阅读的 PDF 提取依赖 python + pdfplumber。失败只告警,不阻止 DSH 启动,
# 也不覆盖镜像原有的 HEALTHCHECK;真正的构建期硬性检查在 Dockerfile 里。
if ! python -c 'import pdfplumber, pypdf' >/dev/null 2>&1; then
  echo "[dsh-seed] 警告: python/pdfplumber 不可用,论文阅读的 PDF 提取将失败(PYTHON_ENOENT 或 PYTHON_DEP_MISSING)" >&2
fi

# 预置插件版本提示:已有 profile 不会随镜像自动升级插件代码(保留用户配置与会话)。
# 镜像内置的 BUILD_INFO 版本与 profile 里的不一致时,提示两条升级路径:
#   upgrade-preset-plugins —— 只替换本地补丁插件、tar 包与 Skill,不动配置、会话和论文库
#   reset-profile          —— 完全重新播种(会重置 UI 侧的插件开关与模型设置)
build_info_version() { sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "$1" 2>/dev/null | head -n 1; }
if [ -f "$SEED/BUILD_INFO.json" ] && [ -f "$DSH_HOME/BUILD_INFO.json" ]; then
  seed_v=$(build_info_version "$SEED/BUILD_INFO.json"); home_v=$(build_info_version "$DSH_HOME/BUILD_INFO.json")
  if [ -n "$seed_v" ] && [ "$seed_v" != "$home_v" ]; then
    echo "[dsh-seed] 提示: 镜像内置预置插件为 ${seed_v},当前 profile 为 ${home_v:-未知};已有 profile 不会自动升级插件代码。" >&2
    echo "[dsh-seed]       执行 dsh-docker.sh upgrade-preset-plugins(保留配置与会话)或 reset-profile(完全重新播种)" >&2
  fi
fi

exec /usr/local/bin/dsh-entrypoint "$@"
