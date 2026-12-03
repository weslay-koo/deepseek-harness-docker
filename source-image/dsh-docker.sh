#!/usr/bin/env bash
# =============================================================================
# dsh-docker — 用源码构建的 DSH 镜像（无桌面）启动 Web，只在指定 IP 上暴露
#
# 设计约定：
#   1. 服务只绑一个具体 IP，不绑 0.0.0.0 —— 「只能通过该 IP 访问」
#   2. start = 后台容器运行；stop = 容器删除、端口释放、token 文件删除
#   3. 停止时收回 firewalld 放行（仅本脚本添加的规则）
#   4. 数据不随容器消失：dsh-home/（DSH_HOME）与 workspace/ 都在本目录
#
# 用法：
#   ./dsh-docker.sh start [-p PORT] [--tunnel]   # 后台启动并打印带 token 的登录链接
#   ./dsh-docker.sh stop
#   ./dsh-docker.sh status
#   ./dsh-docker.sh url                           # 重新打印登录链接
#   ./dsh-docker.sh log [-f]
#   ./dsh-docker.sh load                          # 从本目录的 tar 导入镜像（start 时会自动做）
#   ./dsh-docker.sh reset-profile                 # 备份并移走 profiles/packages/skills,下次 start 重新播种(bundle 镜像)
#   ./dsh-docker.sh upgrade-preset-plugins       # 把已有 profile 的预置插件对齐到镜像版本(本地补丁插件 + npm 预置插件),保留配置、会话与论文库
#
# 环境变量：
#   DSH_WEB_IP     绑定地址；未设置时取默认路由的源地址；--tunnel 时为 127.0.0.1
#   DSH_WEB_PORT   端口，默认 3080
#   DSH_IMAGE      镜像，默认 ghcr.io/weslay-koo/deepseek-harness-docker/dsh-source:<版本>-bundle-<arch>（版本 DSH_IMAGE_VERSION，arch 按 uname -m 推导）
#   DSH_MEM_LIMIT  内存上限，默认 2g
#   DSH_MCP_*         任何 DSH_MCP_ 前缀的变量设置后原样传入容器(自行添加 MCP 时用;镜像不内置 MCP)
#   DSH_NETWORK         bridge(默认)或 host(个别宿主机工具需要时才用)
#   DSH_SANDBOX        off(默认):容器安全基线,DSH 的 bash 工具需要 danger-full-access;
#                      bwrap:放开 seccomp 与命名空间能力,让 bubblewrap 沙箱可用(见 README「沙箱」一节)
#   DSH_TMP_SIZE        容器 /tmp 大小,默认 512m
#   DSH_PAPER_READING_TRUSTED_HOSTS  论文阅读 API 的放行地址（逗号分隔 host[:port]）；默认等于公布的地址，留空 = 仅回环
#   DSH_EXTRA_MOUNTS  额外挂载，空格分隔的 src:dst[:ro]，例如把 MCP 后端目录挂进容器
#   以上变量都可写进脚本同目录的 dsh-docker.env（每行 KEY=VALUE，启动时自动加载；见 dsh-docker.env.example）
# =============================================================================
set -Eeuo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 可选配置文件:同目录 dsh-docker.env(优先)或旧名 dsh-mcp.env;每行 KEY=VALUE,只放路径/参数,不要放密钥。
# 在所有默认值之前加载,文件里的设置即成为默认值;命令行参数仍然优先。
for _envfile in "$DIR/dsh-docker.env" "$DIR/dsh-mcp.env"; do
	if [[ -f $_envfile ]]; then
		set -a; . "$_envfile"; set +a
		printf '[dsh-docker] 已加载配置: %s\n' "$_envfile" >&2
		break
	fi
done
DSH_ARCH_DEFAULT="$(uname -m | sed -e 's/^x86_64$/amd64/' -e 's/^aarch64$/arm64/')"
IMAGE="${DSH_IMAGE:-ghcr.io/weslay-koo/deepseek-harness-docker/dsh-source:${DSH_IMAGE_VERSION:-0.2.3-alpha.3}-bundle-${DSH_ARCH_DEFAULT}}"
NAME="${DSH_CONTAINER_NAME:-dsh-source}"
MEM_LIMIT="${DSH_MEM_LIMIT:-2g}"
PIDS_LIMIT="${DSH_PIDS_LIMIT:-256}"
# 预置 MCP 定义按这些变量启用;设置了的才传进容器
MCP_ENV_VARS=(DSH_PAPER_READING_TRUSTED_HOSTS)   # 设置了的原样传入容器;所有 DSH_MCP_* 前缀的变量也会透传(自行添加 MCP 时用)


# 生成 MCP/额外挂载的 docker run 参数(数组,避免值里的空格被拆开)
mcp_args() {
	MCP_ARGS=()
	local v spec src rest dst ro
	for v in "${MCP_ENV_VARS[@]}" $(compgen -e | grep -E '^DSH_MCP_' | sort); do
		# 显式传 NAME=value:-e NAME 只从进程环境取值,脚本内部赋值(未 export)的变量会传成空
		[[ -n ${!v:-} ]] && MCP_ARGS+=(-e "$v=${!v}")
	done
	for spec in ${DSH_EXTRA_MOUNTS:-}; do
		src="${spec%%:*}"; rest="${spec#*:}"; dst="${rest%%:*}"; ro=""
		[[ $rest == *:ro ]] && ro=",readonly"
		[[ -n $src && -n $dst ]] || die "DSH_EXTRA_MOUNTS 格式应为 src:dst[:ro]: $spec"
		MCP_ARGS+=(--mount "type=bind,src=${src},dst=${dst}${ro}")
	done
}
MCP_ARGS=()

TUNNEL=0
_rest=()
while (( $# )); do
	case "$1" in
	--tunnel) TUNNEL=1; shift ;;
	-p | --port)
		[[ -n ${2:-} ]] || { printf '错误: %s 需要一个端口值\n' "$1" >&2; exit 2; }
		PORT_WANT=$2; shift 2 ;;
	*) _rest+=("$1") && shift ;;
	esac
done
if (( ${#_rest[@]} )); then set -- "${_rest[@]}"; else set --; fi

if (( TUNNEL )); then BIND_IP="${DSH_WEB_IP:-127.0.0.1}"; else
	BIND_IP="${DSH_WEB_IP:-$(ip -4 route get 1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }')}"
	[[ -n $BIND_IP ]] || die "无法自动检测绑定地址，请设置 DSH_WEB_IP（或写入 dsh-docker.env）"
fi
BIND_PORT="${PORT_WANT:-${DSH_WEB_PORT:-3080}}"

STATE_DIR="$DIR/run"
URLFILE="$STATE_DIR/dsh-docker.url"
FWFLAG="$STATE_DIR/firewall-opened"
HOME_DIR="$DIR/dsh-home"
WS_DIR="$DIR/workspace"
FIREWALL_ZONE="${DSH_WEB_FW_ZONE:-public}"
AUTHORITY="${BIND_IP}:${BIND_PORT}"

# 论文阅读 API 默认只接受回环请求;这里默认放行脚本公布的地址(与传给 DSH 的 --trusted-host 一致)。
# 设 DSH_PAPER_READING_TRUSTED_HOSTS="" 可恢复仅回环。
DSH_PAPER_READING_TRUSTED_HOSTS="${DSH_PAPER_READING_TRUSTED_HOSTS-$AUTHORITY}"

say() { printf '[dsh-docker] %s\n' "$*" >&2; }
die() { say "错误: $*"; exit 1; }

# ---------------------------------------------------------------- 前置检查 ---
ensure_dirs() {
	mkdir -p "$STATE_DIR" "$HOME_DIR" "$WS_DIR"
	chmod 700 "$STATE_DIR"
	# 容器以 UID 1000 运行：首次创建时交给 1000；已有数据只提示
	if [[ $EUID -eq 0 ]]; then
		local d
		for d in "$HOME_DIR" "$WS_DIR"; do
			if [[ -z $(ls -A "$d" 2>/dev/null) ]]; then
				chown 1000:1000 "$d"
			elif [[ $(stat -c %u "$d") != 1000 ]]; then
				say "提示: $d 的属主不是 1000，容器内可能无法写入（chown -R 1000:1000 $d）"
			fi
		done
	else
		say "提示: 非 root 运行，请自行保证 $HOME_DIR 与 $WS_DIR 对 UID 1000 可写"
	fi
}

ensure_image() {
	if docker image inspect "$IMAGE" >/dev/null 2>&1; then return 0; fi
	local tar
	for tar in "$DIR"/dsh-source_*bundle*amd64.tar "$DIR"/dsh-source_*amd64.tar "$DIR"/dsh-source_*.tar; do
		[[ -f $tar ]] || continue
		say "导入镜像: $tar"
		docker load -i "$tar" >/dev/null
		docker image inspect "$IMAGE" >/dev/null 2>&1 && return 0
	done
	die "镜像不在本机：docker pull $IMAGE（或把 docker save 的 tar 放到 $DIR）"
}

preflight() {
	command -v docker >/dev/null || die "缺少命令: docker"
	docker info >/dev/null 2>&1 || die "docker 守护进程不可用"
	command -v ss >/dev/null || die "缺少命令: ss"
	ensure_image

	if [[ $BIND_IP != 127.0.0.1 ]]; then
		ip -4 -o addr show | awk -v ip="$BIND_IP" '{split($4, a, "/"); if (a[1] == ip) found = 1} END {exit !found}' ||
			die "$BIND_IP 不在本机任何网卡上（网卡未插 / IP 变了？）"
	fi

	if docker container inspect "$NAME" >/dev/null 2>&1; then
		die "容器 $NAME 已存在，先执行 $0 stop"
	fi
	if ss -Hltn "sport = :$BIND_PORT" | grep -q .; then
		say "端口 $BIND_PORT 已被占用："
		ss -Hltnp "sport = :$BIND_PORT" >&2 || true
		die "端口 $BIND_PORT 被占用，可换端口：DSH_WEB_PORT=3081 $0 start"
	fi
}

# ------------------------------------------------------------------ 防火墙 ---
firewall_open() {
	[[ $BIND_IP == 127.0.0.1 ]] && return 0   # 回环不过防火墙
	command -v firewall-cmd >/dev/null || return 0
	firewall-cmd --state >/dev/null 2>&1 || return 0
	if firewall-cmd --zone="$FIREWALL_ZONE" --query-port="$BIND_PORT/tcp" >/dev/null 2>&1; then
		say "防火墙: $FIREWALL_ZONE 已放行 $BIND_PORT/tcp（非本脚本添加，停止时不收回）"
		return 0
	fi
	firewall-cmd --zone="$FIREWALL_ZONE" --add-port="$BIND_PORT/tcp" >/dev/null ||
		die "firewalld 放行 $BIND_PORT/tcp 失败"
	: >"$FWFLAG"
	say "防火墙: 已在 $FIREWALL_ZONE 临时放行 $BIND_PORT/tcp"
}

firewall_close() {
	[[ -f $FWFLAG ]] || return 0
	command -v firewall-cmd >/dev/null || { rm -f "$FWFLAG"; return 0; }
	firewall-cmd --zone="$FIREWALL_ZONE" --remove-port="$BIND_PORT/tcp" >/dev/null 2>&1 || true
	rm -f "$FWFLAG"
	say "防火墙: 已收回 $BIND_PORT/tcp"
}

# -------------------------------------------------------------------- 启停 ---
# 网络模式:bridge(默认,发布 BIND_IP:PORT)或 host(DSH_NETWORK=host)。
# host 模式用于 Vivado:2023.2 的 WebTalk 主机信息采集在容器网络命名空间里会 abort(glibc realloc 非法指针),
# 只有 host 网络下综合才能跑通。host 模式下中继按接口名只绑定 BIND_IP 所在网卡,不暴露其他地址。
image_ready() {
	docker image inspect "$IMAGE" >/dev/null 2>&1
}

# 归属护栏:容器标签记录它由哪个数据目录管理,避免误删/误用同名的其他实例(2026-12-01 实测曾误删生产容器)
# 启动后自检沙箱后端,提示 bash 工具需要哪种权限模式(只读探测,不改变配置)
sandbox_report() {
	local probe
	probe=$(docker exec "$NAME" sh -c 'bwrap --ro-bind / / --dev /dev --unshare-pid --proc /proc --die-with-parent -- true >/dev/null 2>&1 && printf bwrap-ok || printf bwrap-unavailable; printf " "; /opt/dsh/native/system/packages/linux-$(uname -m | sed "s/x86_64/x64/; s/aarch64/arm64/")/bin/landlock-run --probe >/dev/null 2>&1 && printf landlock-ok || printf landlock-unavailable' 2>/dev/null || true)
	case $probe in
		*bwrap-ok*) say "沙箱: bubblewrap 可用,workspace-write 模式可用" ;;
		*landlock-ok*) say "沙箱: bubblewrap 不可用,但内核 Landlock 可用,workspace-write 模式可用" ;;
		*) say "沙箱: bubblewrap 与 Landlock 都不可用 —— DSH 的 bash 工具需要 danger-full-access(会话权限),或用 DSH_SANDBOX=bwrap 启动(见 README「沙箱」)" ;;
	esac
}

label_matches() {
	[[ $(docker inspect -f '{{index .Config.Labels "dsh-docker.data-dir"}}' "$NAME" 2>/dev/null) == "$DIR" ]]
}
# 沙箱后端参数。DSH 在 Linux 上按 bubblewrap → Landlock 探测沙箱后端;两者都不可用时 bash 工具拒绝执行
# workspace-write 模式(SANDBOX_UNAVAILABLE),只能用 danger-full-access。
#   off  (默认) 保持安全基线:--cap-drop ALL、no-new-privileges、Docker 默认 seccomp。镜像里装有 bubblewrap,
#        但在这种基线下它无法创建命名空间/挂载 proc;Landlock 是否可用取决于宿主内核(容器与宿主共享内核)。
#   bwrap 放开运行时限制:保留 no-new-privileges,加回 CAP_SYS_ADMIN/SYS_CHROOT/SETUID/SETGID/NET_ADMIN,
#        seccomp 用允许 unshare/clone/mount 的配置(DSH_SANDBOX_SECCOMP,缺省则 unconfined)。
#        这是明显的权限放宽,只在对模型可信、工作区已隔离的部署上使用。
SANDBOX_ARGS=()
sandbox_args() {
	if [[ ${DSH_SANDBOX:-off} == bwrap ]]; then
		local seccomp=()
		if [[ -n ${DSH_SANDBOX_SECCOMP:-} ]]; then
			[[ -f $DSH_SANDBOX_SECCOMP ]] || die "DSH_SANDBOX_SECCOMP 不存在: $DSH_SANDBOX_SECCOMP"
			seccomp=(--security-opt "seccomp=${DSH_SANDBOX_SECCOMP}")
		else
			seccomp=(--security-opt seccomp=unconfined)
		fi
		SANDBOX_ARGS=(
			--cap-drop ALL --cap-add SYS_ADMIN --cap-add SYS_CHROOT --cap-add SETUID --cap-add SETGID --cap-add NET_ADMIN
			--security-opt no-new-privileges:true "${seccomp[@]}"
		)
	else
		SANDBOX_ARGS=(--cap-drop ALL --security-opt no-new-privileges:true)
	fi
}

NET_ARGS=()
net_args() {
	if [[ "${DSH_NETWORK:-bridge}" == host && $TUNNEL -eq 0 ]]; then
		local iface
		iface=$(ip -4 -o addr show | awk -v ip="$BIND_IP" 'index($4, ip "/") == 1 {print $2; exit}')
		[[ -n $iface ]] || die "DSH_NETWORK=host 但找不到持有 ${BIND_IP} 的网卡"
		NET_ARGS=(--network host -e "DSH_WEB_RELAY_INTERFACE=${iface}")
	else
		NET_ARGS=(-p "${BIND_IP}:${BIND_PORT}:3080")
	fi
}

launch() {
	mcp_args
	net_args
	sandbox_args
	# DSH 在容器内只监听 127.0.0.1:3080，由入口脚本的中继在容器网卡上转发；
	# 非回环地址访问必须声明 --public-url 与 --trusted-host，否则 Host 围栏返回 403。
	docker run -d --name "$NAME" \
		--restart unless-stopped --label "dsh-docker.data-dir=$DIR" \
		"${NET_ARGS[@]}" \
		--mount type=bind,src="$HOME_DIR",dst=/home/node/.dsh \
		--mount type=bind,src="$WS_DIR",dst=/workspace \
		--read-only \
		--tmpfs "/tmp:rw,noexec,nosuid,nodev,size=${DSH_TMP_SIZE:-512m}" \
		--shm-size 256m \
		"${SANDBOX_ARGS[@]}" \
		--pids-limit "$PIDS_LIMIT" \
		--memory "$MEM_LIMIT" \
		"${MCP_ARGS[@]}" \
		"$IMAGE" \
		web --patch /opt/dsh-web.cordis.patch.yml --no-open \
		--public-url "http://$AUTHORITY" --trusted-host "$AUTHORITY" >/dev/null
}

wait_ready() {
	local deadline=$(( SECONDS + 120 )) url="" code
	while (( SECONDS < deadline )); do
		if [[ $(docker container inspect -f '{{.State.Status}}' "$NAME" 2>/dev/null) != running ]]; then
			say "启动失败，日志尾部："
			docker logs "$NAME" 2>&1 | tail -n 30 >&2 || true
			return 1
		fi
		url=$(docker logs "$NAME" 2>&1 | grep -o 'http://[^[:space:]]*token=[A-Za-z0-9_-]*' | head -1 || true)
		code=$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' -m 3 "http://$AUTHORITY/" || true)
		if [[ -n $url && $code == 401 ]]; then break; fi
		sleep 1
	done
	[[ -n $url ]] || { say "120s 内没拿到登录链接"; return 1; }
	[[ $code == 401 ]] || { say "http://$AUTHORITY/ 返回 ${code:-无响应}（期望 401）"; return 1; }
	LOGIN_URL=$url
	printf '%s\n' "$LOGIN_URL" >"$URLFILE"
	chmod 600 "$URLFILE"
}

verify_bind() {
	local addrs
	addrs=$(ss -Hltn "sport = :$BIND_PORT" | awk '{print $4}' | sort -u)
	if ! grep -qxF "$BIND_IP:$BIND_PORT" <<<"$addrs"; then
		say "监听地址不符合预期：${addrs:-<无监听>}"
		return 1
	fi
	local forbid="(\*|\[::\]|0\.0\.0\.0):$BIND_PORT"
	[[ $BIND_IP == 127.0.0.1 ]] || forbid="(127\.0\.0\.1|$forbid)"
	if grep -qxE "$forbid" <<<"$addrs"; then
		say "端口出现在非目标地址上：$addrs"
		return 1
	fi
}

cleanup() {
	docker rm -f "$NAME" >/dev/null 2>&1 || true
	firewall_close
	rm -f "$URLFILE"
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		ss -Hltn "sport = :$BIND_PORT" | grep -q . || break
		sleep 0.3
	done
	if ss -Hltn "sport = :$BIND_PORT" | grep -q .; then
		say "警告: $BIND_PORT 仍被占用"
	else
		say "已停止：容器已删除，端口 $BIND_PORT 已释放，token 文件已删除（dsh-home/ 与 workspace/ 保留）"
	fi
}

print_access() {
	if [[ $BIND_IP == 127.0.0.1 ]]; then
		say "模式: SSH 隧道（只绑回环，局域网完全不可达）"
		say "在客户端建立隧道："
		printf '  ssh -L %s:127.0.0.1:%s %s@%s\n' "$BIND_PORT" "$BIND_PORT" "$(id -un)" "$(hostname -I 2>/dev/null | awk '{print $1}')" >&2
		say "隧道建立后，浏览器打开："
	else
		say "监听: $AUTHORITY （仅此地址）"
		say "登录链接（首次访问必须带 token）:"
	fi
	printf '  %s\n' "$LOGIN_URL" >&2
	say "登录后 Cookie 保留 30 天，日常直接访问 http://$AUTHORITY/"
	say "提示: 若浏览器/curl 配了代理，请把 $BIND_IP 加入直连(bypass)列表"
	say "数据: $HOME_DIR（DSH_HOME）、$WS_DIR（工作区）；日志: docker logs $NAME"
}

# ------------------------------------------------------------------ 子命令 ---
cmd_start() {
	if [[ $(docker container inspect -f '{{.State.Status}}' "$NAME" 2>/dev/null || true) != "" ]] && ! label_matches && [[ ${DSH_FORCE:-0} != 1 ]]; then
		die "存在同名容器 $NAME，但它不是由本目录（$DIR）启动的；确认后用 DSH_FORCE=1 覆盖"
	fi
	trap cleanup EXIT INT TERM HUP
	ensure_dirs
	preflight
	firewall_open
	launch
	if ! wait_ready || ! verify_bind; then exit 1; fi
	trap - EXIT INT TERM HUP
	print_access
	sandbox_report
	say "后台运行中；停止：$0 stop；状态：$0 status"
}

cmd_stop() {
	if [[ $(docker container inspect -f '{{.State.Status}}' "$NAME" 2>/dev/null || true) != "" ]] && ! label_matches && [[ ${DSH_FORCE:-0} != 1 ]]; then
		die "容器 $NAME 不是由本目录（$DIR）启动的，拒绝删除；确认后用 DSH_FORCE=1 $0 stop"
	fi
	if ! docker container inspect "$NAME" >/dev/null 2>&1 && [[ ! -f $URLFILE && ! -f $FWFLAG ]]; then
		say "未在运行"
		return 0
	fi
	cleanup
}

cmd_status() {
	local state health addrs
	state=$(docker container inspect -f '{{.State.Status}}' "$NAME" 2>/dev/null || true)
	state=${state:-absent}
	health=$(docker container inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' "$NAME" 2>/dev/null || true)
	health=${health:-n/a}
	addrs=$(ss -Hltn "sport = :$BIND_PORT" | awk '{print $4}' | sort -u | paste -sd, -)
	printf '容器: %s（健康: %s）\n监听: %s\n镜像: %s\n' "$state" "$health" "${addrs:-<none>}" "$IMAGE"
	[[ -f $URLFILE ]] && printf '登录链接: %s\n' "$(cat "$URLFILE")"
	[[ -f $FWFLAG ]] && echo "防火墙: 本脚本临时放行中"
	local v on=()
	for v in "${MCP_ENV_VARS[@]}" $(compgen -e | grep -E '^DSH_MCP_' | sort); do [[ -n ${!v:-} ]] && on+=("$v"); done
	printf 'MCP 变量: %s\n' "${on[*]:-未设置}"
	return 0
}

cmd_url() {
	[[ -f $URLFILE ]] || die "没有登录链接（服务未运行）"
	cat "$URLFILE"
}

cmd_log() {
	if [[ ${1:-} == -f ]]; then docker logs -f "$NAME" 2>&1; else docker logs "$NAME" 2>&1 | tail -n "${LINES:-60}"; fi
}

cmd_load() {
	ensure_image
	docker image inspect "$IMAGE" --format '镜像就绪: {{.RepoTags}} {{.Size}} bytes ({{.Architecture}})'
}

# 升级已有 profile 里的预置插件代码(镜像同时修了插件代码的版本用这条)。
# 只替换本地补丁插件目录(dsh-paper-reading、dsh-todo-panel)、tar 包与 Skill;
# 不动 package.json、cordis.patch.yml、凭据、会话和论文库。npm 预置插件的更新交给 DSH 自己的插件管理器。
cmd_upgrade_preset_plugins() {
	[[ -f $HOME_DIR/profiles/web/package.json ]] || die "没有可升级的 profile（$HOME_DIR）"
	image_ready || die "镜像不在本地：$IMAGE（先 docker pull 或 start 一次）"
	local stamp backup
	stamp="$(date +%Y%m%d-%H%M%S)"; backup="$HOME_DIR/.backup-before-upgrade-$stamp"
	say "以 uid 1000 执行；旧插件目录与 profile package.json 先备份到 $backup"
	# $backup 是宿主机路径;容器里 DSH_HOME 挂在 /home/node/.dsh,备份目录要换算成容器内路径
	local backup_in_container="/home/node/.dsh/${backup#"$HOME_DIR"/}"
	# 1) 本地补丁插件目录、tar 包、Skill：直接用镜像内置的副本替换
	docker run --rm --entrypoint sh \
		--mount "type=bind,src=$HOME_DIR,dst=/home/node/.dsh" \
		"$IMAGE" -c '
			set -eu
			SEED=/opt/dsh-plugins; H=/home/node/.dsh; bk="$1"
			mkdir -p "$bk"
			ver() { sed -n "s/.*\"version\": *\"\([^\"]*\)\".*/\1/p" "$1" 2>/dev/null | head -n 1; }
			for pkg in dsh-paper-reading dsh-todo-panel; do
				src="$SEED/profiles/web/node_modules/$pkg"; dst="$H/profiles/web/node_modules/$pkg"
				[ -d "$src" ] || continue
				if [ -d "$dst" ]; then mkdir -p "$bk/$pkg"; cp -a "$dst/." "$bk/$pkg/"; fi
				rm -rf "$dst.new"; cp -a "$src" "$dst.new"; rm -rf "$dst"; mv "$dst.new" "$dst"
				echo "[upgrade] $pkg: $(ver "$bk/$pkg/package.json" 2>/dev/null || echo 无) -> $(ver "$dst/package.json")"
			done
			[ -d "$SEED/packages" ] && { mkdir -p "$H/packages"; cp -a "$SEED/packages/." "$H/packages/"; }
			if [ -d "$SEED/skills" ]; then mkdir -p "$H/skills"; cp -a "$SEED/skills/." "$H/skills/"; fi
			cp -a "$SEED/BUILD_INFO.json" "$H/BUILD_INFO.json" 2>/dev/null || true
			[ -f "$H/profiles/web/package.json" ] && cp -a "$H/profiles/web/package.json" "$bk/profile-package.json"
		' sh "$backup_in_container"
	# 2) npm 预置插件:把 profile 的 package.json 对齐到镜像预设里声明的版本(只动预设有且 profile 也有的包;
	#    用户自己额外安装的插件不改),然后在该 profile 里 pnpm install。需要网络访问 registry。
	docker run --rm --entrypoint sh \
		--mount "type=bind,src=$HOME_DIR,dst=/home/node/.dsh" \
		"$IMAGE" -c '
			set -eu
			SEED=/opt/dsh-plugins; H=/home/node/.dsh
			P="$H/profiles/web"; S="$SEED/profiles/web"
			pnpm --version >/dev/null 2>&1 || true
			changed=$(node -e "
				const fs = require(\"fs\");
				const seed = JSON.parse(fs.readFileSync(\"$S/package.json\", \"utf8\")).dependencies || {};
				const prof = JSON.parse(fs.readFileSync(\"$P/package.json\", \"utf8\"));
				const deps = prof.dependencies ||= {};
				let n = 0;
				for (const [name, want] of Object.entries(seed)) {
					if (!(name in deps) || String(deps[name]) === String(want)) continue;
					console.log(\"[upgrade] \" + name + \": \" + deps[name] + \" -> \" + want); deps[name] = want; n++;
				}
				if (n) fs.writeFileSync(\"$P/package.json\", JSON.stringify(prof, null, 2) + \"\\n\");
				process.exit(n ? 0 : 3);
			") || { echo "[upgrade] npm 预置插件版本已与镜像一致，无需 pnpm install"; exit 0; }
			echo "$changed"
			echo "[upgrade] 运行 pnpm install 以应用版本变化（需要访问 registry）"
			(cd "$P" && pnpm install --no-frozen-lockfile --reporter=append-only 2>&1 | grep -vE "^\s*$|Progress" | tail -n 8)
			node -e "const fs=require(\"fs\");const p=\"$P/node_modules/dsh-better-sidebar/package.json\";if(fs.existsSync(p))console.log(\"[upgrade] dsh-better-sidebar now:\",JSON.parse(fs.readFileSync(p,\"utf8\")).version)"
		'
	say "完成。若容器正在运行，执行 stop && start 使新代码生效"
}

cmd_reset_profile() {
	if docker container inspect "$NAME" >/dev/null 2>&1; then
		say "容器 $NAME 正在运行,先执行: $0 stop"
		exit 1
	fi
	local moved=()
	local stamp backup
	stamp="$(date +%Y%m%d-%H%M%S)"
	backup="$HOME_DIR/.backup-before-reseed-$stamp"
	mkdir -p "$backup"
	for d in profiles packages skills; do
		if [[ -e $HOME_DIR/$d ]]; then
			mv "$HOME_DIR/$d" "$backup/$d"
			moved+=("$d")
		fi
	done
	if (( ${#moved[@]} == 0 )); then
		rmdir "$backup" 2>/dev/null || true
		say "没有可移走的 profile/packages/skills,下次 start 会直接播种"
	else
		say "已移走: ${moved[*]} -> $backup"
		say "凭据(.credentials.yaml)、会话(sessions/)、存储(storages/)未动;下次 start 时镜像内置的插件底座会重新播种"
	fi
}

LOGIN_URL=""
case "${1:-}" in
	start) shift; cmd_start ;;
	stop) shift; cmd_stop ;;
	status) shift; cmd_status ;;
	url) shift; cmd_url ;;
	log) shift; cmd_log "$@" ;;
	load) shift; cmd_load ;;
	reset-profile) shift; cmd_reset_profile ;;
	upgrade-preset-plugins) shift; cmd_upgrade_preset_plugins ;;
	*) die "未知子命令: ${1:-}（可用: start|stop|status|url|log|load|reset-profile|upgrade-preset-plugins）" ;;
esac
