# 从源码构建无桌面镜像

这个目录从**官方源码**构建 DSH 运行时镜像，不包含 Chromium、Xvfb、noVNC 与浏览器插件，适合 RK3568 这类无显示器、内存有限的 ARM64 设备。

## 为什么可行

上游 README 的「Run from source」就是标准流程：

```sh
git clone https://github.com/deepseek-ai/deepseek-harness.git
pnpm install
pnpm run build
pnpm dsh web
```

本目录把它固化成两阶段 Dockerfile：构建阶段按 tag 拉取源码、装依赖、执行 `pnpm run build`；构建后执行 `pnpm install --prod` 就地裁掉 devDependencies，运行阶段复制整棵运行树，配一个回环中继和最小工具集。

## 与社区镜像的差异

| 项 | 社区镜像 | 本镜像 |
| --- | --- | --- |
| 来源 | npm 发行物 | Git tag 源码构建 |
| 桌面 | Chromium + Xvfb + noVNC | 无 |
| Browser Use 插件 | 预装并 attach | 无 |
| 体积 | 约 4.6 GiB | 约 1.5 GiB 量级（slim 基础 + 生产依赖树；以实际构建为准） |
| 监听 | 回环 + TCP 中继 | 同左 |
| 健康检查 | 同时查 3080/6080/9222 | 只查 3080 的 401 |

## 前置条件

- 构建机内存 ≥ 8 GB（`tsc` 使用 `--max-old-space-size=8192`）；
- 磁盘 ≥ 10 GB（依赖、构建产物与镜像层）；
- Node 24.22.3 由基础镜像提供，不需要宿主机安装；
- 构建 arm64 推荐在原生 arm64 机器或 CI 上完成（本目录自带 GitHub Actions 工作流）；本机 qemu 模拟仅作应急，见「稳定构建路径」。
- **不建议在 RK3568 设备上构建**：4 GB 内存跑 `tsc` 会 OOM，A55 也慢。请在 PC 上构建后导入。

## 构建

```bash
# 本机架构
docker build -t dsh-source:0.2.3-alpha.2 .

# 或指定源码 tag 与运行镜像
docker build \
  --build-arg DSH_REF=dsh-v0.2.3-alpha.2 \
  --build-arg WITH_BUILD_TOOLS=1 \
  -t dsh-source:0.2.3-alpha.2 .

# ARM64 交叉构建
docker buildx build --platform linux/arm64 \
  -t dsh-source:0.2.3-alpha.2-arm64 --load .
```

构建完成后可离线转移到设备：

```bash
docker save dsh-source:0.2.3-alpha.2-arm64 | gzip -1 > dsh-source.tgz
scp dsh-source.tgz root@<设备>:/mnt/hdd/
ssh root@<设备> 'gunzip -c /mnt/hdd/dsh-source.tgz | docker load'
```

## 运行

```bash
export DSH_ZT_IP=10.147.17.5
export DSH_WORKSPACE=/mnt/hdd/dsh/workspace
export DSH_IMAGE=dsh-source:0.2.3-alpha.2
docker compose up -d
```

容器只发布到 ZeroTier 地址；`docker compose logs dsh | grep 'dsh web:'` 取登录地址。模型在设置页配置，或通过 `DEEPSEEK_API_KEY` 注入。

## 本目录的验证状态

已实测（本机 x86_64）：

| 项 | 结果 |
| --- | --- |
| 运行时装配 | 用等价依赖树构建镜像，`HEALTHCHECK` 为 `healthy` |
| 未认证访问 | 根路径 `401`，中继日志为 `172.x:3080 -> 127.0.0.1:3080` |
| 令牌换 Cookie | `303` + `dsh-auth-*`（30 天、HttpOnly、SameSite=Strict），带 Cookie 访问 `200` |
| 桌面 | 不存在 6080 监听，无 `/tmp/dsh-desktop` |
| 资源 | 空闲 304 MiB、20 进程、UID 1000 |
| 工作区 | 容器内以 1000:1000 写入成功 |
| 体积 | 早期装配方式实测：完整基础镜像版 2.76 GB、slim 版 1.35 GB；`pnpm install --prod` 方案以本次构建为准 |
| Dockerfile 静态检查 | `docker buildx build --check` 无告警（修复了 `FROM ${RUNTIME_IMAGE}` 的 ARG 作用域错误） |
| CI 工作流 | YAML 解析通过，使用原生 arm64 runner |

未在本机跑完：`pnpm install --frozen-lockfile` 与 `pnpm run build` 的全量执行（网络过慢中断），构建阶段仍以 CI 结果为准。首次构建请预留 20–40 分钟并观察 OOM。

### 为什么不用 pnpm deploy

首版 Dockerfile 用 `pnpm --filter @deepseek-ai/dsh --prod deploy /out` 装配运行时，CI 在部署步骤失败。本地复现确认了两个叠加原因：

1. **EXDEV**：Docker 分层文件系统下，`/src` 的文件来自只读下层，pnpm 尝试把它们硬链接到 `/out`，跨层硬链接不被允许；其它挂载组合（如 bind mount）也会触发同样的跨设备错误。
2. **ERR_PNPM_IGNORED_BUILDS**：共享锁文件部署失败后会回退到 legacy deploy，而合成的部署工程不继承工作区的 `allowBuilds`，`@deepseek-ai/dsh-subprocess-local` 的安装脚本被视为未授权构建脚本，在 `strictDepBuilds` 下直接报错退出。

改用标准安装语义后还遇到第三个问题：生产闭包不含 desktop 等开发依赖，它们对应的 `patchedDependencies` 变成「未使用补丁」，pnpm 默认按错误处理。上游的生产部署（Python SDK 运行时）同样显式加 `--config.allow-unused-patches=true`，这里照做。

现在改用标准安装语义：构建完成后执行 `pnpm install --prod --frozen-lockfile` 就地裁剪 devDependencies，再把整棵运行树复制进镜像，入口指向 `/opt/dsh/apps/cli/lib/bin.js`。这条路径不涉及跨层硬链接，也完整继承 `allowBuilds`。

## 稳定构建路径

本机 x86_64 通过 qemu 模拟构建 arm64 虽然可行，但会让构建吃掉数小时 CPU 与内存，不适合与主机其他业务共存。推荐下面两条路径，都不影响开发机：

| 路径 | 占用主机 | 预计时间 | 说明 |
| --- | --- | --- | --- |
| GitHub Actions 原生 arm64 runner | 无 | 30–60 分钟 | 本目录 `ci/github-actions.yml`，无需 qemu |
| ARM 真机 / 云 ARM 实例 | 无（对开发机） | 30–60 分钟 | 8 GB 内存即可，构建后 `docker save` 导入 |
| 本机 qemu 模拟（应急） | CPU 数小时、内存 8 GB+ | 3–6 小时 | 不推荐，见下文 |

### 费用

GitHub Actions 对**公开仓库**的标准托管 runner 免费且不限分钟，`ubuntu-24.04-arm` 属于标准 arm64 runner，因此公开仓库这套构建不产生费用。

**私有仓库**按分钟消耗账户额度（2026-11 口径）：

| 计划 | 每月额度 | 标准 Linux arm64 单价 |
| --- | --- | --- |
| Free | $12 | $0.005/分钟 |
| Pro / Team | $18 | $0.005/分钟 |
| Enterprise Cloud | $300 | $0.005/分钟 |

一次构建按 30–60 分钟算：免费仓库为 0；私有仓库约 $0.15–0.30，Free 额度大约够 40 次/月。分钟按每个 job 向上取整。

还有两个隐性成本：

- **runner 规格**：私有仓库的标准 arm64 是 2 vCPU / 8 GB，而 `tsc` 使用 8 GB 堆，容易 OOM；公开仓库是 4 vCPU / 16 GB。私有仓库要更稳，需要 Team/Enterprise 的 arm64 larger runner（额外计费）。
- **存储**：GHCR 镜像约 1.3 GB。公开仓库的公开包免费；私有包超出 500 MB 免费额度后约 $0.25/GB·月。GHA 缓存每仓库 10 GB 内不额外计费。

### GitHub Actions（推荐）

把 `ci/github-actions.yml` 放到仓库的 `.github/workflows/`，并保证 `source-image/` 在同级目录：

```bash
mkdir -p .github/workflows
cp source-image/ci/github-actions.yml .github/workflows/build-dsh-source-image.yml
git add .github/workflows/build-dsh-source-image.yml source-image
git commit -m "build: add arm64 image workflow" && git push
```

在 Actions 页面手动运行 `Build DSH source image (arm64)`，填 `dsh_ref` 与 `image_tag`。工作流使用 `ubuntu-24.04-arm` 原生 runner，构建并推送到：

```
ghcr.io/<owner>/<repo>/dsh-source:<tag>
```

包默认私有，需要公开时在包的设置里改，或在设备上 `docker login ghcr.io` 后拉取。

### ARM 真机 / 云 ARM

```bash
git clone https://github.com/deepseek-ai/deepseek-harness.git
cd deepseek-harness && git checkout dsh-v0.2.3-alpha.2
# 把 source-image/ 放到仓库根目录后
docker build -f source-image/Dockerfile -t dsh-source:0.2.3-alpha.2-arm64 source-image

docker save dsh-source:0.2.3-alpha.2-arm64 | gzip -1 > dsh.tgz
scp dsh.tgz root@<设备>:/mnt/hdd/ && ssh root@<设备> 'gunzip -c /mnt/hdd/dsh.tgz | docker load'
```

### 本机 qemu 模拟（应急）

只有在没有 arm64 机器、也不便用 CI 时才考虑。它会长时间占用 CPU，并需要一次性注册 binfmt：

```bash
docker run --privileged --rm tonistiigi/binfmt --install arm64
docker run --rm --platform linux/arm64 alpine:3.20 uname -m       # aarch64
docker buildx build --platform linux/arm64 -t dsh-source:arm64 --load .
docker run --privileged --rm tonistiigi/binfmt --uninstall arm64  # 用完撤销
```

实测：同一段 CPU 循环，arm64 模拟 2636 ms，原生 189 ms，约 14 倍慢；`tsc` 属于 CPU 密集任务，按此估算整条构建 3–6 小时。binfmt 注册写在 `/proc`，重启后失效。

## 产物在哪里

构建成功后有两个产物，都不在仓库文件里：

1. **Actions Artifacts**：打开对应的运行页面，底部 **Artifacts** 区域下载 `dsh-source-<tag>.tgz`，这是 `docker save` 出来的压缩镜像，保留 14 天。设备上 `gunzip -c dsh-source-<tag>.tgz | docker load` 即可。
2. **GHCR**：`ghcr.io/<owner>/<repo>/dsh-source:<tag>`。包默认私有，在个人主页的 **Packages** 标签或仓库右侧 Packages 里能看到；设备上需要 `docker login ghcr.io` 或用 PAT 拉取。

注意：仓库自带的 `CI` 工作流只做构建与测试，不产出镜像；它变绿不代表镜像已经生成。判断镜像是否成功，要看 `Build DSH source image (arm64)` 这个工作流，以及运行页面里是否出现 Artifacts。

## 验证


```bash
docker run --rm --entrypoint node dsh-source:0.2.3-alpha.2 /opt/dsh/apps/cli/lib/bin.js --version
curl -s -o /dev/null -w '%{http_code}\n' http://<zt-ip>:3080/     # 401
docker stats --no-stream dsh                                     # 空闲约 0.5 GiB
```

## 已知限制

- 构建依赖网络；`pnpm install` 拉取整棵 monorepo，慢网络下可能十几分钟。
- 运行阶段只带生产依赖，Agent 若需要编译器，用 `WITH_BUILD_TOOLS=1` 重新构建。
- 沙箱能力取决于宿主内核，与本镜像无关：OpenWrt 上通常只能 `danger-full-access`。
- 升级就是改 `DSH_REF` 重新构建；数据卷保持不变。
