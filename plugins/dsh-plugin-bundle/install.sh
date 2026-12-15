#!/bin/sh
# =============================================================================
# dsh-plugin-bundle 安装器
#
# 供「另一个程序」在构建 Docker 镜像时非交互调用：装插件、铺 skill、做安全扫描。
# 不下载 DSH 本体，只依赖镜像里已有的 node + DSH CLI。
#
# 用法：
#   ./install.sh --prefix /opt/dsh-plugins            # 铺底座 + 装依赖（镜像构建期）
#   ./install.sh --prefix /opt/dsh-plugins --dry-run   # 只打印动作
#   ./install.sh --dsh-home /home/node/.dsh            # 直接装进运行用户的 DSH_HOME
#   ./install.sh --prefix ... --skip-scan              # 跳过出厂扫描（不推荐）
#
# 退出码：
#   0  成功          2  参数错误        3  找不到 DSH CLI / node
#   4  pnpm 安装失败  5  安全扫描命中
#
# 输出：成功时最后一行是 JSON（供调用方解析）
#   {"ok":true,"prefix":"...","deps":13,"bundles":15,"secrets":"clean"}
# =============================================================================
set -eu

PREFIX="/opt/dsh-plugins"
DSH_HOME_ARG=""
DRY_RUN=0
SKIP_SCAN=0
PNPM_VERSION="${DSH_PNPM_VERSION:-11.28.5}"

HERE="$(cd "$(dirname "$0")" && pwd)"
SEED="$HERE/seed"

usage() { sed -n '2,24p' "$0"; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix)      [ "$#" -ge 2 ] || { echo "错误: --prefix 需要值" >&2; exit 2; }; PREFIX="$2"; shift 2 ;;
    --prefix=*)    PREFIX="${1#*=}"; shift ;;
    --dsh-home)    [ "$#" -ge 2 ] || { echo "错误: --dsh-home 需要值" >&2; exit 2; }; DSH_HOME_ARG="$2"; shift 2 ;;
    --dsh-home=*)  DSH_HOME_ARG="${1#*=}"; shift ;;
    --dry-run)     DRY_RUN=1; shift ;;
    --skip-scan)   SKIP_SCAN=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

say() { printf '[plugin-bundle] %s\n' "$*" >&2; }
die() { say "错误: $*"; exit "${2:-1}"; }
run() { if [ "$DRY_RUN" = 1 ]; then printf '   [dry-run] %s\n' "$*" >&2; else "$@"; fi; }

# ---------------------------------------------------------------- 目标目录 ---
if [ -n "$DSH_HOME_ARG" ]; then
  TARGET="$DSH_HOME_ARG"
else
  TARGET="$PREFIX"
fi
PROFILE_DIR="$TARGET/profiles/web"
PACKAGES_DIR="$TARGET/packages"

# ---------------------------------------------------------------- 工具探测 ---
NODE_BIN="${DSH_NODE:-}"
if [ -z "$NODE_BIN" ]; then
  if command -v node >/dev/null 2>&1; then NODE_BIN="$(command -v node)"; fi
fi
[ -n "$NODE_BIN" ] || die "找不到 node（可用 DSH_NODE 指定）" 3

CLI_BIN="${DSH_CLI:-}"
if [ -z "$CLI_BIN" ]; then
  payload_sha="$(cat "${HOME:-/root}/.dsh/desktop/payloads/current" 2>/dev/null || true)"
  for candidate in \
    "/opt/dsh/apps/cli/lib/bin.js" \
    "/opt/dsh/apps/cli/bin.js" \
    "$TARGET/../apps/cli/lib/bin.js" \
    "${HOME:-/root}/.dsh/desktop/payloads/${payload_sha}/runtime/node_modules/@deepseek-ai/dsh/lib/bin.js" \
    "/root/.dsh/desktop/payloads/${payload_sha}/runtime/node_modules/@deepseek-ai/dsh/lib/bin.js"
  do
    [ -n "$candidate" ] && [ -f "$candidate" ] && CLI_BIN="$candidate" && break
  done
fi
if [ -z "$CLI_BIN" ]; then
  if [ "$DRY_RUN" = 1 ]; then
    say "警告: 找不到 DSH CLI（dry-run 继续；真实安装需可用 DSH_CLI 指定）"
  else
    die "找不到 DSH CLI（可用 DSH_CLI 指定 /opt/dsh/apps/cli/lib/bin.js）" 3
  fi
fi

say "node=$NODE_BIN"
say "dsh cli=$CLI_BIN"
say "目标=$TARGET"

# ---------------------------------------------------------------- 铺设底座 ---
say "[1/4] 铺设 profile 模板 / 插件包 / skill"
run mkdir -p "$TARGET" "$PROFILE_DIR" "$PACKAGES_DIR" "$TARGET/skills"
run cp -a "$SEED/packages/." "$PACKAGES_DIR/"
run cp -a "$SEED/skills/." "$TARGET/skills/"
run cp -a "$SEED/profiles/web/." "$PROFILE_DIR/"
# MANIFEST 随镜像分发:upgrade-preset-plugins 从 <prefix>/MANIFEST.json 读取 retiredPlugins(早期预置、现已停用的插件),
# 据此把这类插件与用户自装的区分开。只把预设清单复制进去,不含方案包的脚本与文档。
run cp -a "$HERE/MANIFEST.json" "$TARGET/MANIFEST.json"

# 本包用相对规格 file:../../packages/*.tgz（profile 在 <prefix>/profiles/web）
# 因此不需要改写路径，prefix 可任意指定。
say "  profile → $PROFILE_DIR"

# @dsh-local/paper-reader 由三个 tar 包 + 一个 bundle 层组成。bundle 层只负责登记这三行并依赖这三个包；
# 它的依赖路径必须指向 tar 包的最终位置，所以在这里按 <prefix> 的绝对路径现场生成。
# 不能用相对规格：bundle 层自身的 node_modules 目录在 pnpm 安装后才存在，相对路径解析不到 packages/。
if [ "$DRY_RUN" = 0 ]; then
  READER_PKGS="$PACKAGES_DIR/paper-reader"
  READER_BUNDLE="$PACKAGES_DIR/paper-reader-bundle-0.1.4.tgz"
  rm -rf "$PACKAGES_DIR/.reader-src"; mkdir -p "$PACKAGES_DIR/.reader-src/package"
  cp "$SEED/paper-reader.patch.yml" "$PACKAGES_DIR/.reader-src/package/cordis.patch.yml"
  {
    echo '{'
    echo '  "name": "@dsh-local/paper-reader",'
    echo '  "version": "0.1.4",'
    echo '  "private": true,'
    echo '  "type": "module",'
    echo '  "dsh": { "bundle": { "patch": "./cordis.patch.yml" } },'
    echo '  "dependencies": {'
    echo "    \"@dsh-local/paper-reader-host\": \"file:$READER_PKGS/dsh-local-paper-reader-host-0.1.4.tgz\","
    echo "    \"@dsh-local/paper-reader-library\": \"file:$READER_PKGS/dsh-local-paper-reader-library-0.1.4.tgz\","
    echo "    \"@dsh-local/paper-reader-pdf\": \"file:$READER_PKGS/dsh-local-paper-reader-pdf-0.1.4.tgz\""
    echo '  }'
    echo '}'
  } > "$PACKAGES_DIR/.reader-src/package/package.json"
  tar -czf "$READER_BUNDLE" -C "$PACKAGES_DIR/.reader-src" package
  rm -rf "$PACKAGES_DIR/.reader-src"
  say "  paper-reader bundle 层 → $READER_BUNDLE"
fi

# ---------------------------------------------------------------- 装依赖 ------
say "[2/4] 安装插件依赖（pnpm $PNPM_VERSION）"
if [ "$DRY_RUN" = 1 ]; then
  say "   [dry-run] cd $PROFILE_DIR && pnpm install"
else
  export PNPM_HOME="${PNPM_HOME:-/opt/pnpm}"
  export PATH="$PNPM_HOME:${HOME:-/root}/.dsh/tools/bin:$PATH"
  if command -v corepack >/dev/null 2>&1; then
    corepack prepare "pnpm@$PNPM_VERSION" --activate >/dev/null 2>&1 || true
    corepack enable >/dev/null 2>&1 || true
  fi
  command -v pnpm >/dev/null 2>&1 || die "pnpm 不可用（镜像需带 corepack 或 pnpm）" 4
  ( cd "$PROFILE_DIR" && pnpm install --no-frozen-lockfile ) || die "pnpm install 失败" 4
  rm -rf "$PROFILE_DIR/node_modules/.cache" "$PROFILE_DIR/pnpm-lock.yaml"
  say "  node_modules 包数: $(ls "$PROFILE_DIR/node_modules" 2>/dev/null | wc -l)"
fi

# ---------------------------------------------------------------- 安全扫描 ---
say "[3/4] 安全扫描（凭据 / 主机路径 / 明文 key）"
SCAN_TARGET="$TARGET"
[ "$DRY_RUN" = 1 ] && SCAN_TARGET="$SEED"
if [ "$SKIP_SCAN" = 1 ]; then
  say "   已跳过（--skip-scan）"
else
  sh "$HERE/scripts/scan-secrets.sh" "$SCAN_TARGET" || die "安全扫描命中，中止" 5
fi

# ---------------------------------------------------------------- 元数据 ------
say "[4/4] 写 BUILD_INFO.json"
if [ "$DRY_RUN" = 0 ]; then
  DEPS=$("$NODE_BIN" -e 'console.log(Object.keys(require(process.argv[1]).dependencies).length)' "$PROFILE_DIR/package.json")
  BUNDLES=$("$NODE_BIN" -e 'console.log(require(process.argv[1]).dsh.profile.bundles.length)' "$PROFILE_DIR/package.json")
  cat > "$TARGET/BUILD_INFO.json" <<EOF
{"schemaVersion":1,"version":"$(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "$HERE/MANIFEST.json" | head -n 1)","bundle":"dsh-plugin-bundle","installedAt":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","target":"$TARGET","deps":$DEPS,"bundles":$BUNDLES,"pnpm":"$PNPM_VERSION","secrets":"clean"}
EOF
else
  DEPS=$("$NODE_BIN" -e 'console.log(Object.keys(require(process.argv[1]).dependencies).length)' "$SEED/profiles/web/package.json")
  BUNDLES=$("$NODE_BIN" -e 'console.log(require(process.argv[1]).dsh.profile.bundles.length)' "$SEED/profiles/web/package.json")
fi

printf '{"ok":true,"prefix":"%s","deps":%s,"bundles":%s,"secrets":"%s"}\n' \
  "$TARGET" "$DEPS" "$BUNDLES" "$([ "$SKIP_SCAN" = 1 ] && echo skipped || echo clean)"
