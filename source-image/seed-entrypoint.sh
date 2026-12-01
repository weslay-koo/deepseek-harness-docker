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
# 预置 MCP(rea)的真实命令与后端环境来自容器环境变量;这里按服务器写成 /tmp/dsh-mcp/<name>.env,
# 供包装脚本 /opt/dsh-mcp-run 读取。profile 里的 MCP 行因此可以保持静态配置(不含 !!js 表达式)。
render_mcp_env() {
  dir="${DSH_MCP_ENV_DIR:-/tmp/dsh-mcp}"
  mkdir -p "$dir" && chmod 700 "$dir"
  q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
  for name in rea; do
    up=$(printf '%s' "$name" | tr 'a-z' 'A-Z')
    command=$(eval "printf '%s' \"\${DSH_MCP_${up}_COMMAND:-}\"")
    args=$(eval "printf '%s' \"\${DSH_MCP_${up}_ARGS:-}\"")
    if [ -z "$command" ]; then rm -f "$dir/${name}.env"; continue; fi
    {
      printf 'COMMAND=%s\n' "$(q "$command")"
      printf 'ARGS=%s\n' "$(q "$args")"
      case "$name" in
        rea)
          printf 'export GHIDRA_INSTALL_DIR=%s\n' "$(q "${GHIDRA_INSTALL_DIR:-}")"
          printf 'export JAVA_HOME=%s\n' "$(q "${JAVA_HOME:-}")" ;;
      esac
    } > "$dir/${name}.env"
    chmod 600 "$dir/${name}.env"
    echo "[dsh-seed] MCP backend configured: ${name}"
  done
}
render_mcp_env

exec /usr/local/bin/dsh-entrypoint "$@"
