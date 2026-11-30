#!/bin/sh
# 无桌面镜像的入口:web 模式下先起回环中继,再交给 dsh。
set -u

# 安装根目录;pnpm deploy 的输出在 /opt/dsh,测试时可覆盖。
DSH_ROOT="${DSH_ROOT:-/opt/dsh/apps/cli}"

dsh_pid=""
relay_pid=""

is_web=0
if [ "${1:-}" = web ] || { [ "${1:-}" = --profile ] && [ "${2:-}" = web ]; }; then
  is_web=1
fi
for argument in "$@"; do
  case "${argument}" in
    --help|-h|--version|--dump-config|--dump-config-schema) is_web=0 ;;
  esac
done

cleanup() {
  trap - INT TERM HUP
  if [ -n "${dsh_pid}" ]; then
    kill -TERM "${dsh_pid}" 2>/dev/null || true
  fi
  if [ -n "${relay_pid}" ]; then
    kill -TERM "${relay_pid}" 2>/dev/null || true
  fi
  [ -n "${dsh_pid}" ] && wait "${dsh_pid}" 2>/dev/null || true
  [ -n "${relay_pid}" ] && wait "${relay_pid}" 2>/dev/null || true
}

handle_signal() {
  cleanup
  exit 143
}
trap handle_signal INT TERM HUP

if [ "${is_web}" = 1 ]; then
  node /opt/dsh-web-relay.cjs "$$" "$@" &
  relay_pid=$!
fi

# --expose-internals 只给 dsh 主进程:HMR 配置监听需要它,不要通过 NODE_OPTIONS 传播。
node --expose-internals "${DSH_ROOT}/lib/bin.js" "$@" &
dsh_pid=$!

wait "${dsh_pid}"
status=$?
cleanup
exit "${status}"
