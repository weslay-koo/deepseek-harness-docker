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
# 预置 MCP 的真实命令与后端环境来自容器环境变量;这里按服务器写成 /tmp/dsh-mcp/<name>.env,
# 供包装脚本 /opt/dsh-mcp-run 读取。profile 里的 MCP 行因此可以保持静态配置(不含 !!js 表达式)。
render_mcp_env() {
  dir="${DSH_MCP_ENV_DIR:-/tmp/dsh-mcp}"
  mkdir -p "$dir" && chmod 700 "$dir"
  q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
  for name in vivado rea; do
    up=$(printf '%s' "$name" | tr 'a-z' 'A-Z')
    command=$(eval "printf '%s' \"\${DSH_MCP_${up}_COMMAND:-}\"")
    args=$(eval "printf '%s' \"\${DSH_MCP_${up}_ARGS:-}\"")
    if [ -z "$command" ]; then rm -f "$dir/${name}.env"; continue; fi
    {
      printf 'COMMAND=%s\n' "$(q "$command")"
      printf 'ARGS=%s\n' "$(q "$args")"
      case "$name" in
        vivado)
          printf 'export VIVADO_PATH=%s\n' "$(q "${VIVADO_PATH:-}")"
          printf 'export VIVADO_MCP_LOG_DIR=%s\n' "$(q "${DSH_MCP_VIVADO_LOG_DIR:-/tmp/vivado-mcp-logs}")" ;;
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
