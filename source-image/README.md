# 从源码构建 DSH 镜像（双架构，含开箱即用变体）

从上游源码树按 **commit** 构建 DeepSeek Harness 运行时镜像，不含 Chromium、Xvfb、noVNC。`linux/amd64` 用于本机验证 Web 端；`linux/arm64` 用于 RK3568 等无桌面设备。

每个架构有两个变体：

| 变体 | Dockerfile 目标 | 内容 |
| --- | --- | --- |
| runtime | `--target runtime` | 纯净运行时（默认 profile） |
| **bundle（默认）** | `--target bundle` 或不指定 | 运行时 + 仓库根 `plugins/dsh-plugin-bundle/` 的预设：11 个 npm 插件、2 个本地插件、1 个 Skill、2 个按环境变量启用的 MCP 定义，首次启动自动播种到 `DSH_HOME` |

当前基线：`dsh-v0.2.3-alpha.3`（`841f76d3c51966375ebed9b25512ebce4ac02079`），`pnpm@11.28.5`，Node `24.22.3`，方案包 `dsh-plugin-bundle 2026-12-01.1`。

**构建上下文是仓库根目录**（预设插件放在 `plugins/` 下，与上游的 `plugins/dsh-browser-desktop` 并列）。在仓库根执行：

```bash
docker build -f source-image/Dockerfile -t dsh-source:0.2.3-alpha.3 .            # bundle（默认）
docker build -f source-image/Dockerfile --target runtime -t dsh-source:runtime . # 纯净运行时
```

克隆即得：任何人拉取仓库后，不需要任何额外文件就能构建出带预设插件的镜像。

## 流水线

工作流：仓库根的 `.github/workflows/build-dsh-source-image.yml`（本目录 `ci/github-actions.yml` 是同一内容的可移植模板）。

| job | 内容 |
| --- | --- |
| `plan` | 解析输入：上游 commit、镜像 tag、是否强制要求 Landlock 启动器 |
| `build`（矩阵） | `amd64` 在 `ubuntu-24.04`、`arm64` 在 `ubuntu-24.04-arm` 原生构建 runtime 与 bundle 两个变体并推送，再在同一台 runner 上执行 `ci/smoke.sh` 与 `ci/smoke-bundle.sh` |
| `merge` | 把两个变体各自合并成多架构 tag |

触发：`push` 到 `main` 且改动 `source-image/**` 或工作流文件；或 `workflow_dispatch` 手动指定 commit 与 tag。

产物（GHCR，tag 可覆盖；设备侧按 digest 固定）：

```
ghcr.io/<owner>/<repo>/dsh-source:<version>[-bundle]-amd64
ghcr.io/<owner>/<repo>/dsh-source:<version>[-bundle]-arm64
ghcr.io/<owner>/<repo>/dsh-source:<version>            # runtime 多架构清单
ghcr.io/<owner>/<repo>/dsh-source:<version>-bundle     # bundle 多架构清单
```

## bundle 变体：首次启动播种

镜像把装好依赖的 profile 放在 `/opt/dsh-plugins/`（`profiles/web`、`packages`、`skills`、`BUILD_INFO.json`）。预设源在 `plugins/dsh-plugin-bundle/`（`install.sh`、`MANIFEST.json`、`seed/`、`scripts/scan-secrets.sh`）。入口脚本 `/usr/local/bin/dsh-seeding-entrypoint` 的规则：

- `$DSH_HOME/profiles/web/package.json` **不存在**（新数据卷）→ 复制 `profiles`、`packages`、`skills` 与 `BUILD_INFO.json` 到 `$DSH_HOME`，再启动 DSH。
- 已存在 → 什么都不动，用户的模型配置、会话、自己装的插件都保留。

要让已有数据卷重新播种：停容器，删除或改名 `$DSH_HOME/profiles`、`$DSH_HOME/packages`、`$DSH_HOME/skills`，再启动。`.credentials.yaml`、`sessions/`、`storages/` 不受影响。

方案包内容（`plugin-bundle/MANIFEST.json`）：`dsh-better-sidebar`、`@huanlin/dsh-plugin-better-sidebar-plugin-office`、`dsh-browser`、`dsh-context`、`dsh-mnemon`、`@liustack/modsearch`、`@nanmicoder/dsh-agent-teams`、`dsh-vision-proxy`（默认禁用）、`dsh-mcp-status`、`@hyzyn/dsh-codegraph`、`@civilization/dsh-drawio`、`dsh-todo-panel`（本地 tar）、`dsh-paper-reading`（本地 tar）、Skill `tech-doc-style-chinese`。模型 provider 不在镜像里，首次启动后在「设置 → 模型」配置。MCP 的**定义**已预置但默认禁用（`mcp-vivado`、`mcp-rea`）：后端是宿主机专有工具，运行时把工具目录按原路径挂进容器并设置 `DSH_MCP_VIVADO_COMMAND` / `DSH_MCP_REA_COMMAND` 等变量即启用，详见 `plugins/dsh-plugin-bundle/README.md`。

### 两处随镜像一起修正的问题

| 问题 | 处理 |
| --- | --- |
| `dsh-todo-panel` 注入已不存在的 `webRuntime` 服务，永远 pending | 按上游升级指南（v0.2.1-alpha.1）改为 `webStartup`；重打包后 `MANIFEST.json` 的 sha256 已更新，详见 `plugin-bundle/README.md` 第 7 节 |
| 构建期以 root 用 corepack 准备的 pnpm 对运行用户不可用（`dsh plugin add` 会去下载并失败） | `COREPACK_HOME=/opt/corepack` 共享给所有用户，运行时离线可用 |

## 构建参数（runtime 阶段）

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `DSH_REF` | `841f76d3…` | 上游 commit；按 commit 浅取，不跟随可移动的 tag |
| `DSH_VERSION` | `0.2.3-alpha.3` | 构建期校验 `dsh --version` 必须等于它 |
| `WITH_LANDLOCK` | `1` | 额外执行 `build:native` 产出 `landlock-run`（需 `musl-tools`）；失败只告警 |
| `WITH_BUILD_TOOLS` | `0` | 运行时是否带 `build-essential`；设备侧保持 `0` |

bundle 阶段的 `PLUGIN_BUNDLE_VERSION`（`2026-11-30.1`）只用于镜像标签。bundle 阶段的 `pnpm install` 需要构建环境能访问 `registry.npmjs.org`。

## Landlock 启动器

上游 `pnpm run build` 的原生步骤带 `--host-addon-only`，只编译 flock 插件，不产出 `landlock-run`。本 Dockerfile 追加 `pnpm -C native/system run build:native` 来编译它（静态 musl，需 `musl-gcc`）。没有 `landlock-run` 时，有 Landlock 的内核上沙箱会落到 `SANDBOX_UNAVAILABLE`；没有 Landlock 的内核（如官方 OpenWrt 固件）无论有没有它都只能 `danger-full-access`。

## smoke

- `ci/smoke.sh <image> [version] [require_landlock:0|1]`：`--version`、回环监听、`landlock-run`、`node-pty`、Web 认证链（`401` → token → `303` + Cookie → `200`）、headless 无密钥返回 `MISSING_CREDENTIAL`。
- `ci/smoke-bundle.sh <image> [version]`：pnpm 对运行用户可用、首次启动播种 15 个 bundle + Skill、无 pending/未激活插件、10 个客户端包出现在前端清单、`/todo/api` 已挂载且跨站 Origin 被拒、第二次启动不覆盖已有 profile。

## 本机运行（amd64，bundle）

```bash
docker pull ghcr.io/<owner>/<repo>/dsh-source:0.2.3-alpha.3-bundle-amd64

mkdir -p /srv/dsh/workspace && chown 1000:1000 /srv/dsh/workspace
docker volume create dsh-source-home
docker run -d --name dsh-source \
  -p 127.0.0.1:3080:3080 \
  -v dsh-source-home:/home/node/.dsh \
  -v /srv/dsh/workspace:/workspace \
  --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=512m \
  --cap-drop ALL --security-opt no-new-privileges:true \
  ghcr.io/<owner>/<repo>/dsh-source:0.2.3-alpha.3-bundle-amd64
docker logs dsh-source 2>&1 | grep -E 'dsh-seed|dsh web:'   # 播种日志 + 带 token 的登录地址
```

镜像内 DSH 只监听 `127.0.0.1:3080`，由入口脚本的 TCP 中继在容器网卡上转发。从非回环地址访问时要传 `--public-url http://<ip>:<port> --trusted-host <ip>:<port>`，否则 Host 围栏返回 `403`。`compose.yaml` 是只绑 ZeroTier 地址的示例（runtime 变体）。

## 用 `dsh-docker.sh` 启动（推荐）

`source-image/dsh-docker.sh` 是与镜像配套的启动脚本，放在任意目录运行即可；数据（`dsh-home/`、`workspace/`、`run/`）都落在脚本所在目录，不含任何主机专属默认值：

- **只绑一个地址**：`DSH_WEB_IP`，未设置时取默认路由的源地址；`--tunnel` 时只绑 `127.0.0.1`，局域网不可达。
- **配置文件**：脚本同目录的 `dsh-docker.env`（模板见 `dsh-docker.env.example`）在所有默认值之前加载；只放路径与参数，不要放密钥。
- **安全基线**：根文件系统只读、`/tmp` noexec tmpfs、`--cap-drop ALL`、`no-new-privileges`、pids/内存上限；有 firewalld 时自动放行/收回端口。
- **MCP**：镜像不内置任何 MCP；需要时按方案包 README 自行添加静态配置行，后端用 `DSH_EXTRA_MOUNTS` 挂进容器、变量用 `DSH_MCP_*` 透传。
- **论文阅读**：API 默认只接受回环请求，脚本默认放行公布地址（`DSH_PAPER_READING_TRUSTED_HOSTS`，留空 = 仅回环）。
- **已有 profile 的升级**：入口脚本不会覆盖已有 profile；镜像改了插件版本/代码时执行 `upgrade-preset-plugins`——把镜像预设里**装好的** `node_modules`、`pnpm-workspace.yaml` 同步到 profile，`package.json` 以预设版本为准并合并回用户自装的依赖，全程离线（只有存在用户自装插件时才为它们跑一次 `pnpm install`）；最后硬性断言每个预置插件的实际版本与镜像一致，失败则非零退出并回滚 `package.json`。需要 `upgrade-preset-step2.sh` 与脚本同目录。或 `reset-profile` 完全重新播种。
- **构建期的 apt/pip 访问**：`apt-get`/`pip` 在构建期访问 Debian 与 PyPI 源；runner 偶发镜像拉取失败会让单个 job 失败（其余 job 不受影响），重新触发即可，镜像内容不受影响。
- **论文阅读的 Python 依赖**：由 `source-image/requirements-paper-reading.txt` 锁定并在构建期以运行用户预检（导入 + Node `spawn('python')` + 真实 PDF 提取冒烟），不依赖插件的静默 `postinstall`。

```bash
cp source-image/dsh-docker.sh source-image/dsh-docker.env.example /srv/dsh-docker/ && cd /srv/dsh-docker
cp dsh-docker.env.example dsh-docker.env && chmod 600 dsh-docker.env   # 按需填写 DSH_WEB_IP 等
./dsh-docker.sh start            # 后台启动并打印带 token 的登录链接；首次会自动 docker pull
./dsh-docker.sh status | url | log | stop
./dsh-docker.sh reset-profile    # 备份并移走 profiles/packages/skills，下次 start 重新播种（bundle 镜像）
./dsh-docker.sh upgrade-preset-plugins   # 已有 profile 的预置插件对齐到镜像版本(离线:直接同步镜像装好的 node_modules;仅当有用户自装插件时才联网)
```

命令行参数 `-p PORT`、`--tunnel` 优先于配置文件。`docker save` 对 containerd 存储里已解包的拉取镜像会写出残缺归档，离线导入请用 CI 的 Artifact 或 `docker build --output type=docker,dest=…` 导出。

## Office 任务依赖与沙箱

- **Office 依赖已内置**：中文字体（Noto CJK 等，专有字体用别名规则映射到开源替代）、`poppler-utils`、`bubblewrap`、`file`，以及 `python-docx`/`python-pptx`/`openpyxl`/`lxml`（`requirements-office.txt` 锁定，pip 装到系统 site，与论文阅读依赖同一安装方式）。构建期以 `node` 用户预检，并用镜像内置的 LibreOffice 引擎做真实的「含中文 DOCX/PPTX → PDF → 提取中文」冒烟（`fixtures/office-smoke.sh`）。
- **沙箱是运行时/宿主问题，不是镜像问题**：`bash` 工具的 `workspace-write` 模式需要 bubblewrap 或 Landlock 之一可用。默认启动保持安全基线，此时 bwrap 不能创建命名空间；Landlock 取决于宿主内核。`dsh-docker.sh start` 结束时会打印探测结果。需要 bwrap 沙箱时：`DSH_SANDBOX=bwrap ./dsh-docker.sh start`（加回 `SYS_ADMIN` 等能力并放开 seccomp，可用 `DSH_SANDBOX_SECCOMP=<profile.json>` 指定自定义 seccomp 配置）。这是明显的权限放宽，只在对模型可信、工作区已隔离的部署上使用；是否真能工作还取决于宿主机（例如 RHEL 9 + SELinux 的宿主上实测即使放开也无法挂载 proc）。
- **非镜像项**：`document_render` 的视觉验收需要声明图片输入的模型路由（`model … does not accept images` 时由人工查看渲染结果）。

