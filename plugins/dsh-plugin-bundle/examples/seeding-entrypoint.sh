#!/bin/sh
# 首次启动：把镜像内置的插件底座铺到 DSH_HOME，然后交给原入口。
# 已有 profiles/web/package.json 时不动（保留用户配置）。
set -eu
SEED="${DSH_SEED:-/opt/dsh-plugins}"
DSH_HOME="${DSH_HOME:-/home/node/.dsh}"

if [ ! -f "$DSH_HOME/profiles/web/package.json" ]; then
  echo "[dsh-seed] 首次启动：铺开插件底座 -> $DSH_HOME"
  mkdir -p "$DSH_HOME"
  cp -a "$SEED/profiles" "$DSH_HOME/"
  [ -d "$SEED/skills" ] && { mkdir -p "$DSH_HOME/skills"; cp -a "$SEED/skills/." "$DSH_HOME/skills/"; }
else
  echo "[dsh-seed] 已存在 profile，跳过 seeding"
fi

exec /usr/local/bin/dsh-entrypoint "$@"
