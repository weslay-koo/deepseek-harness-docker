# 从源码构建 DSH 镜像（双架构）

从上游源码树按 **commit** 构建 DeepSeek Harness 运行时镜像，不含 Chromium、Xvfb、noVNC 与浏览器插件。`linux/amd64` 用于本机验证 Web 端；`linux/arm64` 用于 RK3568 等无桌面设备。

当前基线：`dsh-v0.2.3-alpha.3`（`841f76d3c51966375ebed9b25512ebce4ac02079`），`pnpm@11.28.5`，Node `24.22.3`。

## 流水线

工作流：仓库根的 `.github/workflows/build-dsh-source-image.yml`（本目录 `ci/github-actions.yml` 是同一内容的可移植模板）。

| job | 内容 |
| --- | --- |
| `plan` | 解析输入：上游 commit、镜像 tag、是否强制要求 Landlock 启动器 |
| `build`（矩阵） | `amd64` 在 `ubuntu-24.04`、`arm64` 在 `ubuntu-24.04-arm` 原生构建并推送单架构 tag，然后在同一台 runner 上执行 `ci/smoke.sh` |
| `merge` | `docker buildx imagetools create` 合并成多架构 tag |

触发：`push` 到 `dsh-source-image` 分支且改动 `source-image/**` 或工作流文件；或 `workflow_dispatch` 手动指定 commit 与 tag。

产物（GHCR，本分支上可覆盖；设备侧按 digest 固定）：

```
ghcr.io/<owner>/<repo>/dsh-source:<version>-amd64
ghcr.io/<owner>/<repo>/dsh-source:<version>-arm64
ghcr.io/<owner>/<repo>/dsh-source:<version>        # 多架构清单
```

## 构建参数

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `DSH_REF` | `841f76d3…` | 上游 commit；按 commit 浅取，不跟随可移动的 tag |
| `DSH_VERSION` | `0.2.3-alpha.3` | 构建期校验 `dsh --version` 必须等于它 |
| `WITH_LANDLOCK` | `1` | 额外执行 `build:native` 产出 `landlock-run`（需 `musl-tools`）；失败只告警 |
| `WITH_BUILD_TOOLS` | `0` | 运行时是否带 `build-essential`；设备侧保持 `0` |

基础镜像按 digest 固定；`pnpm install --frozen-lockfile`；保留完整依赖树，不做 `--prod` 裁剪。

## Landlock 启动器

上游 `pnpm run build` 的原生步骤带 `--host-addon-only`，只编译 flock 插件，不产出 `landlock-run`。本 Dockerfile 追加 `pnpm -C native/system run build:native` 来编译它（静态 musl，需 `musl-gcc`）。没有 `landlock-run` 时，有 Landlock 的内核上沙箱会落到 `SANDBOX_UNAVAILABLE`，只能用 `danger-full-access`；没有 Landlock 的内核（如官方 OpenWrt 固件）无论有没有它都只能 `danger-full-access`。

## smoke（`ci/smoke.sh`）

在与镜像同架构的机器上执行：`./ci/smoke.sh <image> [expected_version] [require_landlock:0|1]`。检查 `--version`、回环监听配置、`landlock-run` 是否存在、`node-pty` 能否 spawn、Web 认证链（`401` → token → `303` + Cookie → `200`）、headless 无密钥时返回 `MISSING_CREDENTIAL`。

## 本机运行（amd64）

```bash
docker pull ghcr.io/<owner>/<repo>/dsh-source:0.2.3-alpha.3-amd64

mkdir -p /srv/dsh/workspace && chown 1000:1000 /srv/dsh/workspace
docker run -d --name dsh-source \
  -p 127.0.0.1:3080:3080 \
  -v dsh-source-home:/home/node/.dsh \
  -v /srv/dsh/workspace:/workspace \
  --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=512m \
  --cap-drop ALL --security-opt no-new-privileges:true \
  ghcr.io/<owner>/<repo>/dsh-source:0.2.3-alpha.3-amd64
docker logs dsh-source 2>&1 | grep 'dsh web:'     # 取带 token 的登录地址
```

镜像内 DSH 只监听 `127.0.0.1:3080`，由入口脚本的 TCP 中继在容器网卡上转发。从非回环地址访问时要传 `--public-url http://<ip>:<port> --trusted-host <ip>:<port>`，否则 Host 围栏返回 `403`。`compose.yaml` 是只绑 ZeroTier 地址的示例。
