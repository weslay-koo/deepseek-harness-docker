#!/bin/sh
# 出厂扫描：命中即失败，阻止凭据与用户信息进入镜像。
# 用法: sh scan-secrets.sh [目标目录]        默认 /opt/dsh-plugins
set -u
TARGET="${1:-/opt/dsh-plugins}"
# shellcheck disable=SC2086
EX="--exclude-dir=node_modules --exclude-dir=.git --exclude-dir=.pnpm-store"
FAIL=0

report() { echo "  ✗ $1"; FAIL=1; }

echo "[scan] 目标: $TARGET"

# ① 凭据文件（跳过依赖目录）
for name in .credentials.yaml credentials.yaml .env .netrc id_rsa id_ed25519; do
  hit=$(find "$TARGET" \( -name node_modules -o -name .git -o -name .pnpm-store \) -prune -o -name "$name" -print 2>/dev/null | head -3)
  [ -n "$hit" ] && report "发现凭据文件: $hit"
done

# ② 常见密钥形态（只在非依赖文件里找）
if grep -rIqE $EX '(sk-[A-Za-z0-9]{16,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16})' "$TARGET" 2>/dev/null; then
  report "疑似真实密钥（sk- / ghp_ / AKIA 形态）"
  grep -rInE $EX '(sk-[A-Za-z0-9]{16,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16})' "$TARGET" 2>/dev/null | head -5
fi

# ③ 主机路径 / 账号标识
# 通用规则只放与具体主机无关的模式(本机 DSH 桌面版目录、私钥目录)。
# 每台主机自己的路径/网关域名/账号标识写进同目录的 scan-secrets.local(每行一个扩展正则,
# 已被 .gitignore 忽略,不要提交),扫描时自动并入;本仓库不应出现任何主机专属标识。
LOCAL_RULES="$(dirname "$0")/scan-secrets.local"
HOST_MARKERS='(/root/\.dsh|\.ssh/)'
if [ -f "$LOCAL_RULES" ]; then
  extra=$(grep -vE '^\s*(#|$)' "$LOCAL_RULES" | paste -sd'|' -)
  [ -n "$extra" ] && HOST_MARKERS="(${HOST_MARKERS#(}|${extra})"
fi
if grep -rIqE $EX "$HOST_MARKERS" "$TARGET" 2>/dev/null; then
  report "发现主机路径或账号标识(规则: 通用 + ${LOCAL_RULES})"
  grep -rInE $EX "$HOST_MARKERS" "$TARGET" 2>/dev/null | head -5
fi

# ④ 明文 key（只看配置文件，且要求 apiKey 后有值）
if grep -rIqE $EX --include='*.yml' --include='*.yaml' --include='*.json' \
     "api[_-]?key['\"]?[[:space:]]*:[[:space:]]*['\"]?[A-Za-z0-9_-]{12,}" "$TARGET" 2>/dev/null; then
  report "配置里出现明文 apiKey 值（应只用 apiKeyEnv 引用名）"
  grep -rInE $EX --include='*.yml' --include='*.yaml' --include='*.json' \
     "api[_-]?key['\"]?[[:space:]]*:[[:space:]]*['\"]?[A-Za-z0-9_-]{12,}" "$TARGET" 2>/dev/null | head -5
fi

# ⑤ 私钥块
if grep -rIq $EX 'BEGIN [A-Z ]*PRIVATE KEY' "$TARGET" 2>/dev/null; then
  report "发现私钥内容"
fi

if [ "$FAIL" = 0 ]; then
  echo "[scan] ✓ 未发现凭据或用户信息"
else
  echo "[scan] ✗ 存在风险项，构建中止"
fi
exit "$FAIL"
