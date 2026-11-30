# 从源码构建无桌面镜像

这个目录从**官方源码**构建 DSH 运行时镜像，不包含 Chromium、Xvfb、noVNC 与浏览器插件，适合 RK3568 这类无显示器、内存有限的 ARM64 设备。

## 最终实现

1. 按 **commit** 浅取上游源码（标签可移动，commit 不可变）；
2. `pnpm install --frozen-lockfile` + `pnpm run build`；
3. `pnpm --filter @deepseek-ai/dsh --prod deploy /out` 只带生产依赖，得到自包含目录；
4. 运行阶段 `COPY /out`，配回环 TCP 中继与最小工具集。

两个基础镜像、上游源码与 GitHub Actions 都按 digest/SHA 固定，见「安全边界」。

## 与社区镜像的差异

| 项 | 社区镜像 | 本镜像 |
| --- | --- | --- |
| 来源 | npm 发行物 | Git commit 源码构建 |
| 桌面 | Chromium + Xvfb + noVNC | 无 |
| Browser Use 插件 | 预装并 attach | 无 |
| 体积 | 约 4.6 GiB | 约 1.2–1.5 GiB（以构建产物为准） |
| 监听 | 回环 + TCP 中继 | 同左 |
| 健康检查 | 同时查 3080/6080/9222 | 只查 3080 的 401 |

## 前置条件

- 构建机内存 ≥ 8 GB（`tsc` 使用 `--max-old-space-size=8192`）；
- 磁盘 ≥ 10 GB；
- 构建 arm64 推荐原生 arm64 机器或 CI（本目录自带工作流），本机 qemu 模拟仅作应急。

## 构建

```bash
# 本机架构
docker build -t dsh-source:0.2.3-alpha.2-arm64 .

# ARM64 交叉构建（需 qemu/binfmt，或直接在 arm64 机器上构建）
docker buildx build --platform linux/arm64 \
  -t dsh-source:0.2.3-alpha.2-arm64 --load .
```

离线转移到设备：

```bash
docker save dsh-source:0.2.3-alpha.2-arm64 | gzip -1 > dsh-source.tgz
scp dsh-source.tgz root@<设备>:/mnt/hdd/
ssh root@<设备> 'gunzip -c /mnt/hdd/dsh-source.tgz | docker load'
```

## 运行

```bash
export DSH_ZT_IP=10.147.17.5
export DSH_WORKSPACE=/mnt/hdd/dsh/workspace
export DSH_IMAGE=dsh-source:0.2.3-alpha.2-arm64
docker compose up -d --no-build
docker compose logs dsh | grep 'dsh web:'
```

## 产物在哪里

构建成功后有两个产物，都不在仓库文件里：

1. **Actions Artifacts**：运行页面底部下载 `dsh-source-<tag>.tgz`（`docker save` 的压缩镜像，保留 14 天）；
2. **GHCR**：`ghcr.io/<owner>/<repo>/dsh-source:<tag>`。包默认私有，公开后设备可直接 `docker pull`。

仓库自带的 `CI` 工作流只做构建与测试，不产出镜像；它变绿不代表镜像已生成，要看 `Build DSH source image (arm64)`。

## 稳定构建路径

| 路径 | 占用主机 | 预计时间 | 说明 |
| --- | --- | --- | --- |
| GitHub Actions 原生 arm64 runner | 无 | 10–20 分钟 | `ci/github-actions.yml`，免费（公开仓库） |
| ARM 真机 / 云 ARM 实例 | 无（对开发机） | 10–20 分钟 | 构建后 `docker save` 导入 |
| 本机 qemu 模拟（应急） | CPU 数小时 | 3–6 小时 | 不推荐，实测约 14 倍慢 |

工作流把构建日志在失败时推到 `ci-logs` 分支，便于在无法下载 job 日志的环境里排查。

## 安全边界

这个镜像是**公开仓库 + GitHub Actions** 构建的。公开意味着任何人都能读、fork、开 PR，但不等于能写：

- 只有对 `main` 有写权限的账号能改代码或触发构建；陌生人只能提交 PR，合并需要仓库所有者；
- 本工作流只监听 `push` 与 `workflow_dispatch`，**不监听 `pull_request`**，所以外部 PR 不会执行它；
- 仓库自带的 `ci.yml` 会在 PR 上运行，但来自 fork 的 PR 拿到的是只读 `GITHUB_TOKEN`，没有 secrets，不能推送或窃取凭据。

供应链固定：

- 上游源码按 **commit** 获取，不跟随可移动的 tag；
- 两个基础镜像按 **digest** 固定；
- Actions 按 **commit SHA** 固定（`checkout`、`setup-buildx`、`login`、`upload-artifact`）；
- pnpm 使用 lockfile 与完整性校验，`allowBuilds` 是审查过的白名单。

镜像本身不含密钥：Dockerfile 不 `COPY` 任何 `.env`，构建参数里没有 secret，`DSH_HOME` 在运行时挂载。

仍需注意：

- 如果仓库添加了协作者，或账号/SSH key/Token 泄露，攻击者可以直接推恶意代码；建议开启分支保护、要求 PR 审核、定期清理协作者与 SSH key；
- GHCR 包公开可拉取是预期行为；写入需要 `packages: write`，用 digest 引用可避免同名标签被覆盖；
- 任何构建都可能引入依赖漏洞，建议定期更新基础镜像 digest、Action SHA 与上游 commit；
- 运行时的暴露面取决于你的部署（DSH 令牌、ZeroTier、是否开桌面），与镜像来源无关。

## 本目录的验证状态

| 项 | 结果 |
| --- | --- |
| 完整安装树版本 | 构建成功（run 46348701620），Artifact 1.01 GiB，GHCR 可匿名拉取 |
| 生产部署版本 | 换成 `pnpm deploy` + pnpmfile + copy 导入，体积更小，构建结果以最新运行为准 |
| Dockerfile 静态检查 | `docker buildx build --check` 无告警 |
| CI 工作流 | YAML 解析通过，Actions 固定到 commit SHA |

## 已知限制

- 构建依赖网络；`pnpm install` 拉取整棵 monorepo，慢网络下时间较长。
- 运行阶段只带生产依赖；Agent 若需要编译器，用 `WITH_BUILD_TOOLS=1` 重新构建。
- 沙箱能力取决于宿主内核，与本镜像无关：OpenWrt 上通常只能 `danger-full-access`。
- 升级就是改 `DSH_REF` 到新 commit 重新构建；数据卷保持不变。
