#!/bin/sh
# upgrade-preset-plugins 的第 2 步,在容器内执行(POSIX sh)。
# 目标:把已有 profile 的预置插件对齐到镜像版本,**默认不联网**。
#
# 为什么不 pnpm install:设备的网络往往很慢或不通,pnpm 对 registry 的请求可能每个耗时数分钟,
# 失败还会留下“package.json 已声明新版本、node_modules 仍是旧版本”的半成品。
# 镜像的预设里已经有装好的 node_modules(hoisted 布局),直接同步即可。
#
# 判据:profile 的 package.json 里有、而镜像预设里没有的依赖 = 用户自装插件。
#   - 没有用户自装插件:整体采用镜像预设的 node_modules / pnpm-workspace.yaml / package.json,完全离线。
#   - 有用户自装插件:预置部分用镜像的副本,然后只对这些自装包执行一次 pnpm install(需要联网;
#     失败则回滚并以非零退出)。
#
# 用法: sh -s -- <容器内备份目录>   (备份目录里有第 1 步保存的 profile-package.json)
# 环境: SEED=/opt/dsh-plugins  H=/home/node/.dsh
set -eu
bk="$1"
P="$H/profiles/web"; S="$SEED/profiles/web"

# 1) 分析 profile 与预设的依赖差异,写一份小报告(避免用管道/命令替换解析 node 的多行输出)
node -e '
  const fs = require("fs");
  const [S, P, out] = process.argv.slice(1);
  const seed = JSON.parse(fs.readFileSync(S + "/package.json", "utf8")).dependencies || {};
  const prof = JSON.parse(fs.readFileSync(P + "/package.json", "utf8"));
  const deps = prof.dependencies || {};
  const user = Object.entries(deps).filter(([n]) => !(n in seed));
  const changed = Object.entries(deps).filter(([n, v]) => n in seed && String(v) !== String(seed[n])).map(([n, v]) => n + ": " + v + " -> " + seed[n]);
  fs.writeFileSync(out, JSON.stringify({ user, changed }));
' "$S" "$P" /tmp/upgrade-report.json
node -e '
  const r = JSON.parse(require("fs").readFileSync("/tmp/upgrade-report.json", "utf8"));
  for (const c of r.changed) console.log("[upgrade] " + c);
  console.log("[upgrade] 用户自装依赖: " + (r.user.length ? r.user.map(x => x[0]).join(", ") : "(无)"));
'
user_deps=$(node -e 'console.log(JSON.stringify(JSON.parse(require("fs").readFileSync("/tmp/upgrade-report.json","utf8")).user))')

# 2) 整体同步镜像预设的 node_modules 与 pnpm-workspace.yaml(镜像内已是目标版本,且 store 已按 seed-entrypoint 的规则对齐过)
rm -rf "$P/node_modules.new"; cp -a "$S/node_modules" "$P/node_modules.new"
rm -rf "$P/node_modules"; mv "$P/node_modules.new" "$P/node_modules"
cp -a "$S/pnpm-workspace.yaml" "$P/pnpm-workspace.yaml"

# 3) package.json:预设声明的版本为准,再合并回用户自装的依赖项(保留 profile 的其余字段)
node -e '
  const fs = require("fs");
  const [S, P, user] = process.argv.slice(1);
  const seed = JSON.parse(fs.readFileSync(S + "/package.json", "utf8"));
  const prof = JSON.parse(fs.readFileSync(P + "/package.json", "utf8"));
  prof.dependencies = { ...seed.dependencies, ...Object.fromEntries(JSON.parse(user)) };
  // 预设的 dsh.profile.bundles 等字段以 profile 现有为准,不从预设覆盖
  fs.writeFileSync(P + "/package.json", JSON.stringify(prof, null, 2) + "\n");
' "$S" "$P" "$user_deps"

# 4) 有用户自装插件时,只为它们补装依赖(需要联网);没有则完全离线
if [ "$user_deps" != "[]" ]; then
  echo "[upgrade] 存在用户自装插件,为其执行 pnpm install(需要访问 registry)"
  # CI=true:预置部分刚被替换,pnpm 会要求确认是否重建 node_modules;脚本没有终端可以应答,
  # 否则 pnpm 以 ERR_PNPM_ABORTED_REMOVE_MODULES_DIR_NO_TTY 中止。
  if (cd "$P" && CI=true pnpm install --no-frozen-lockfile --reporter=append-only > /tmp/upgrade-pnpm.log 2>&1); then
    grep -vE '^\s*$|Progress' /tmp/upgrade-pnpm.log | tail -n 8
  else
    grep -vE '^\s*$|Progress' /tmp/upgrade-pnpm.log | tail -n 30
    cp -a "$bk/profile-package.json" "$P/package.json" 2>/dev/null || true
    echo "[upgrade] pnpm install 失败(见上方日志)。已恢复原 package.json;按上方日志中的错误处理" >&2
    exit 1
  fi
fi

# 5) 硬性断言:每个预置 npm 插件在 profile 里的实际版本必须等于镜像预设声明的版本
node -e '
  const fs = require("fs");
  const [S, P] = process.argv.slice(1);
  const seed = JSON.parse(fs.readFileSync(S + "/package.json", "utf8")).dependencies || {};
  const bad = [];
  for (const [name, want] of Object.entries(seed)) {
    const pj = P + "/node_modules/" + name + "/package.json";
    if (!fs.existsSync(pj)) { bad.push(name + ": not installed"); continue; }
    // file: 规格(tar 包)无法与已安装版本比对,只检查它确实装上了
    if (/^file:/i.test(String(want))) continue;
    const got = JSON.parse(fs.readFileSync(pj, "utf8")).version;
    if (String(got) !== String(want)) bad.push(name + ": installed " + got + ", expected " + want);
  }
  if (bad.length) { console.error("[upgrade] 版本不一致:\n  " + bad.join("\n  ")); process.exit(1); }
  const bs = JSON.parse(fs.readFileSync(P + "/node_modules/dsh-better-sidebar/package.json", "utf8")).version;
  console.log("[upgrade] 预置插件版本与镜像一致(dsh-better-sidebar " + bs + ")");
' "$S" "$P" || { echo "[upgrade] 失败:部分预置插件版本与镜像不一致" >&2; exit 1; }
