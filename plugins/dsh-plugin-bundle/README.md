# dsh-plugin-bundle

把当前这套 DSH 插件、Skill 与安装命令打成一个**位置无关**的方案包，供其他程序在构建 Docker 镜像时非交互安装。

- **不含** API Key、凭据文件、主机绝对路径、MCP 主机命令
- **不下载** DSH 本体，只依赖镜像里已有的 `node` + DSH CLI
- **可机读**：`MANIFEST.json` 描述内容，`install.sh` 最后一行输出 JSON

---

## 1. 包结构

```text
dsh-plugin-bundle/
├── MANIFEST.json                 # 机读清单：插件版本、tar 校验和、输出路径、退出码
├── install.sh                    # 非交互安装器（构建期调用）
├── scripts/scan-secrets.sh       # 出厂扫描：凭据/主机路径/明文 key
├── seed/
│   ├── profiles/web/             # 脱敏的 profile 模板
│   │   ├── package.json          #   依赖 + bundles 顺序（tar 路径用占位符）
│   │   ├── pnpm-workspace.yaml   #   allowBuilds / 发布时间白名单
│   │   └── cordis.patch.yml      #   仅 UI 偏好与插件参数，无 provider/MCP
│   ├── packages/                 # 本地 tar 包插件（2 个）
│   └── skills/                   # Skill（1 个）
└── examples/
    ├── Dockerfile.fragment       # 怎么并入你的镜像构建
    ├── seeding-entrypoint.sh     # 运行期首次启动铺底座
    └── build.sh                  # 外部程序调用示例
```

---

## 2. 契约（给调用方）

### 输入

| 项 | 要求 |
|---|---|
| 基础镜像 | 已含 DSH CLI（默认 `/opt/dsh/apps/cli/lib/bin.js`）与 `node` |
| 环境 | 构建期可访问 `registry.npmjs.org`（装插件依赖） |
| 变量（可选） | `DSH_NODE` 指定 node；`DSH_CLI` 指定 CLI；`DSH_PNPM_VERSION` 覆盖 pnpm 版本 |

### 调用

```sh
sh install.sh --prefix /opt/dsh-plugins
```

| 参数 | 说明 |
|---|---|
| `--prefix DIR` | 安装根目录，默认 `/opt/dsh-plugins`；也可用 `--dsh-home` 直装进运行用户的 DSH_HOME |
| `--dry-run` | 只打印动作，不改文件 |
| `--skip-scan` | 跳过扫描（不推荐，公开发布时不要用） |

### 输出

```text
<prefix>/profiles/web/      # 已装好 node_modules 的 profile
<prefix>/packages/          # 本地插件 tar
<prefix>/skills/            # Skill
<prefix>/BUILD_INFO.json    # 安装元数据
```

最后一行 JSON，便于调用方解析：

```json
{"ok":true,"prefix":"/opt/dsh-plugins","deps":13,"bundles":15,"secrets":"clean"}
```

### 退出码

| 码 | 含义 |
|---|---|
| 0 | 成功 |
| 2 | 参数错误 |
| 3 | 找不到 node 或 DSH CLI |
| 4 | pnpm 安装失败 |
| 5 | 安全扫描命中 |

> **调用方必须让非 0 退出码中断构建**（`RUN ... && ...` 或 `set -e`）。

---

## 3. 集成到 Docker 构建

```dockerfile
FROM ghcr.io/weslay-koo/deepseek-harness-docker/dsh-source:0.3.0-rc.1-amd64
USER root
COPY dsh-plugin-bundle/ /opt/dsh-plugin-bundle/
RUN sh /opt/dsh-plugin-bundle/install.sh --prefix /opt/dsh-plugins \
 && chown -R node:node /opt/dsh-plugins
COPY dsh-plugin-bundle/examples/seeding-entrypoint.sh /usr/local/bin/dsh-seeding-entrypoint
RUN chmod 0755 /usr/local/bin/dsh-seeding-entrypoint
USER node
ENTRYPOINT ["/usr/bin/tini","--","/usr/local/bin/dsh-seeding-entrypoint"]
CMD ["web","--patch","/opt/dsh-web.cordis.patch.yml","--no-open"]
```

**为什么要 seeding**：`DSH_HOME` 是运行期卷（可能不存在）。镜像把底座放在 `/opt/dsh-plugins`，由 `seeding-entrypoint.sh` 在**首次启动**时复制到 `$DSH_HOME`，之后不再覆盖——用户自己的模型配置与会话数据不会被冲掉。

---

## 4. 安全保证

`install.sh` 默认在装完后执行 `scripts/scan-secrets.sh`，命中即退出码 5，构建失败。扫描内容：

| 类别 | 规则 |
|---|---|
| 凭据文件 | `.credentials.yaml` / `.env` / `id_rsa` / `id_ed25519` 等 |
| 密钥形态 | `sk-…`、`apiKey = …`、`ghp_…` |
| 主机痕迹 | 通用规则 + 本机 `scan-secrets.local` 里登记的路径、网关域名、账号标识 |
| 明文配置 | `apiKey:`（只允许 `apiKeyEnv:` 引用名） |

**发布前建议**：把 `echo "$TOKEN" | docker login` 等步骤放在 CI secrets 里，模型 Key 用运行期环境变量注入，不要写进镜像层。

---

## 5. 已知边界

| 项 | 说明 |
|---|---|
| 模型 provider | 镜像内不含。首次启动后在 GUI「设置 → 模型」配置，或挂载自己的 `cordis.patch.yml` |
| MCP | 定义已预置（`mcp-vivado`、`mcp-rea`），按环境变量启用；后端为宿主机专有工具，运行时挂载。见第 8 节 |
| 本地 tar 插件 | 已确认允许再分发（2026-11-30 由使用方确认），可直接打进公开镜像 |
| 用户自建插件 | 已剔除（如 `@dsh-local/view-*`） |
| 升级插件 | 改 `seed/profiles/web/package.json` 后重新打包；`MANIFEST.json` 会自动带新校验和 |

---

## 6. 自检

```sh
# 位置无关性 + 参数校验（不改文件）
sh install.sh --prefix /tmp/seed-test --dry-run

# 出厂扫描（应输出 ✓ 无风险）
sh scripts/scan-secrets.sh seed
```

---

## 7. 仓库内修改记录

| 日期 | 文件 | 修改 | 原因 |
|---|---|---|---|
| 2026-12-03 | `source-image/upgrade-preset-step2.sh`（新）、两套启动脚本的 `upgrade-preset-plugins` | 改为**离线**升级：直接同步镜像预设装好的 `node_modules`，不再在设备上 `pnpm install`；末尾硬性断言版本一致 | 设备网络差，`pnpm install` 对 registry 的单个请求可达数分钟甚至失败；旧写法 `pnpm … \| tail` 吞掉了失败，留下“`package.json` 已声明 0.33.0、`node_modules` 仍是 0.32.1”的半成品，侧边栏依旧 400 |
| 2026-12-15 | `@dsh-local/paper-search` 0.4.2 → **0.4.4**；`@dsh-local/paper-reader` 0.1.2 → **0.1.4**（预设 `2026-12-15.2`） | 按 `dsh-env-assets.zip`（12-15 16:27，源码为 `dsh-skills` 的 `22ce5b1`）更新 | `paper-search`：论文可关联本机 PDF，研究集按工作区保存，`engines.dsh` 重新包含 0.2.3，客户端不再注入仅 dsh 0.3.0 才有的包。`paper-reader`：PDF 被其他插件替换后面板自动重新加载；三个子包与 bundle 层的版本号统一为 0.1.4。`dsh-context` 保持 0.95.0（0.95.1 起要求 DSH ≥ 0.3.0-rc.2，镜像为 0.3.0-rc.1） |
| 2026-12-14 | `@dsh-local/paper-search` 0.4.1 → **0.4.2**（预设 `2026-12-14.2`） | 按 `dsh-skills`（`e2e7233`）更新 | 研究集按会话所属的工作区归属；阅读页从插件自带的 KaTeX / Mermaid 副本加载，不再访问 CDN（新增运行时依赖 `katex` 0.16.9、`mermaid` 10.9.1，均为 MIT）。保留 0.4.1 对 dsh 0.3.0-rc.1 的适配 |
| 2026-12-11 | 新增 `@dsh-local/paper-search` **0.4.0**；`@dsh-local/paper-reader` 0.1.0 → **0.1.1**；移除 `dsh-paper-reading` 及其 profile 配置行；npm 插件升级 `@hyzyn/dsh-codegraph` 0.7.0、`@liustack/modsearch` 5.10.17、`@nanmicoder/dsh-agent-teams` 0.1.33、`dsh-mnemon` 0.5.65 | 按 `dsh-env-assets`（17:33）更新，用户确认 | 论文阅读已并入 `paper-search`，两者注册同名工具不能共存；`dsh-context` 保持 0.87.1（0.93.0 要求 DSH ≥ 0.2.3-alpha.4）；`dsh-better-sidebar` 保持 0.33.0。`paper-search` 的接口改用 DSH 登录鉴权，不再需要 `DSH_PAPER_READING_TRUSTED_HOSTS` |
| 2026-12-11 | 新增 `@dsh-local/paper-reader` 0.1.0（host / library / pdf 三个包 + 构建期生成的 bundle 层）、`html-ppt` Skill | 按 `dsh-env-assets`（2026-12-11）更新预设 | 论文阅读功能已并入 `@dsh-local/paper-search`；`paper-search` 本身待用户修复后加入，届时移除 `dsh-paper-reading`。`dsh-better-sidebar` 保持 0.33.0（资产包中的 0.32.1 在当前宿主上会让侧边栏接口全部 400）。资产包中的本机绝对路径与 MCP 配置不带入 |
| 2026-12-03 | `dsh-better-sidebar` 0.32.1 → **0.33.0** | 升级到与 DSH 0.2.2-rc.3+ 匹配的版本 | 右侧边栏「文件」面板打开 md 报 `HTTP 400`，文件树为空。根因：0.32.1 的围栏调用 `ctx.connection.requestRejection`，该方法自 0.2.2-rc.2 起已移除（见 DSH 升级指南 connection-page-peer），围栏抛 `TypeError` 被 webServer 兜底成空正文的 400，**所有** `/sidebar/api/*` 路由都受影响；0.33.0 的 `fence` 兼容 `admit` 新 API。实测升级后 `fs.trees`/`fs.read`/`git.status` 全部 200，中英文文件名的 md 均可打开 |
| 2026-12-03 | 镜像：字体（`fonts-noto-cjk`、`fonts-liberation`、`fonts-crosextra-carlito`、`fonts-dejavu-core` + `fontconfig` 别名规则）、`poppler-utils`、`bubblewrap`、`file`；Python Office 库锁定在 `source-image/requirements-office.txt` | 按《DSH Office 任务缺失组件与工具链清单》：OFFICE-01/02/03、TOOL-01、SAND-01（镜像侧）；构建期以 `node` 预检 + 真实 CJK 转换冒烟（`fixtures/office-smoke.sh`）；启动脚本新增 `DSH_SANDBOX=bwrap` 与沙箱自检 | 指南 5.1–5.4、6.1–6.3 |
| 2026-12-02 | `dsh-paper-reading 0.1.31-patched`（替换 0.1.30） | LLM 流的 `finish` 原因为 `error`/`aborted` 时抛出原始错误；空输出/空正文一律判失败，不再写成 `done`；PDF 提取错误按码分类（解释器缺失 / 依赖缺失 / 文件不存在 / 解析失败 / 无文本 / 超时）；工具说明与 agent 指引改为“本地 PDF/HTML”；行尾连字符合并 | 按《DSH 论文阅读插件环境问题与 Docker 镜像修复指南》：P0 空输出假成功、P1 错误提示混同、P1 说明与实现不一致、P2 提取质量 |
| 2026-12-02 | 镜像：`source-image/requirements-paper-reading.txt` 锁定 Python 依赖（含传递依赖）；构建期以运行用户做导入 + Node `spawn('python')` 硬性预检，并用插件自己的 `fetchPaperContent` 对夹具 PDF 做真实提取；入口脚本启动期轻量预检并提示预置插件版本；启动脚本新增 `upgrade-preset-plugins`；smoke 增加真实提取、错误分类、受信任/未受信任 Host（200/403）检查 | 指南 ENV-02/03/04/05/06 |
| 2026-12-02 | 移除 `mcp-rea` 行、`mcp/dsh-mcp-run`、入口脚本的 `render_mcp_env`、smoke 的 MCP 开关检查 | 预设不再含任何 MCP；启动脚本改为透传所有 `DSH_MCP_*` 前缀变量 | 用户决定：REA 不适合放在定制 harness 镜像里，有需求再自行安装 |
| 2026-12-01 | `source-image/Dockerfile` runtime 阶段：`python-is-python3`、`python3-pip` + pip 安装 `pdfplumber`/`pypdf` | 为论文阅读的 PDF 提取补齐运行时 | 报 `PDF 提取失败 spawn python ENOENT`：插件 `spawn('python')` 而镜像只有 `python3`；其 postinstall 的 `pip install … \|\| true` 在镜像里静默失败，trixie 仓库也没有 `python3-pdfplumber`；smoke-bundle 增加 `python -c 'import pdfplumber, pypdf'` 检查 |
| 2026-12-01 | `seed/profiles/web/cordis.patch.yml` 新增 `- id: mnemon` 配置行 | `remoteAccess: trusted-host` | 经 LAN/ZeroTier 地址访问时「记忆系统」提示“远程访问为只读”，插件默认 `read-only`；设为 `trusted-host` 后受信地址可管理记忆（与 DSH 的 `--trusted-host` 围栏一致） |
| 2026-12-01 | 移除 `mcp-vivado` 行，只保留 `mcp-rea` | 撤销为 Vivado 加的 `locales`/`locale-gen`，`render_mcp_env` 只处理 rea | 容器内无法直接驱动宿主机 Vivado（venv、locale、X11 库、host 网络都要补），且 2023.2 在容器网络命名空间里综合会 abort；用户决定移除 |
| 2026-12-01 | `seed/profiles/web/cordis.patch.yml` 的 MCP 两行 + 新增 `mcp/dsh-mcp-run` | MCP 行改为**静态配置**（`command: /opt/dsh-mcp/run`，默认 `disabled: true`），真实命令与后端环境由 `seed-entrypoint.sh` 按 `DSH_MCP_*` 变量写成 `/tmp/dsh-mcp/<name>.env`，包装脚本读取后 exec | 原先用 `!!js` 表达式做环境变量门控；`dsh-mcp-status` 客户端在服务器启用后会直接渲染 `command/env`，遇到表达式对象（`{__jsExpr}`）触发 React #31，整个 main 槽位崩溃——「点了开启后 MCP 面板打不开」 |
| 2026-12-01 | `seed/packages/dsh-paper-reading-0.1.30-patched.tgz`（替换 0.1.29） | `trustedHosts` 为空时读取环境变量 `DSH_PAPER_READING_TRUSTED_HOSTS`，预设里不再写 `!!js` | 同一类风险：插件配置视图若直接渲染表达式对象也会崩 |
| 2026-12-01 | `seed/packages/dsh-paper-reading-0.1.29-patched.tgz`（替换 0.1.28） | 新增 `trustedHosts` 配置与 `createRequestFence`；客户端点击 DSH 导航时收起接管面板；报错后不再显示「加载中…」 | 其 API 原本只接受回环请求，经局域网地址访问时报 `forbidden: loopback-only`；且面板打开后会盖住中栏，点「插件」等导航看似「打不开」 |
| 2026-11-30 | `seed/packages/dsh-todo-panel-0.2.1.tgz` | `lib/index.js`：`inject` 的 `webRuntime` 改为 `webStartup`；`ctx.webRuntime?.trustedHosts` 改为 `ctx.webStartup?.trustedHosts`；包版本改为 `0.2.1` | 上游升级指南（v0.2.1-alpha.1）说明 Web profile 不再提供 `webRuntime` 服务，注入它的插件会一直 pending；未打补丁时实测 `todo-panel (dsh-todo-panel): pending (waiting for service: webRuntime)`，补丁后 15 个 bundle 全部激活 |

`MANIFEST.json` 已同步新的 sha256（todo-panel `3844282c…`，paper-reading `d6c94739…`）。

论文阅读的放行地址由 `DSH_PAPER_READING_TRUSTED_HOSTS` 控制（逗号分隔的 `host[:port]`），未设置时仅回环可用；`dsh-docker.sh` 默认把它设为公布的地址。该 API 会执行网络抓取并可能启动 agent 会话，只为你信任的地址放行。

## 8. 在仓库中的位置与 MCP

本目录位于仓库根 `plugins/dsh-plugin-bundle/`，与上游的 `plugins/dsh-browser-desktop` 并列。`source-image/Dockerfile` 以仓库根为构建上下文，`bundle` 阶段执行本目录的 `install.sh`；在仓库根执行 `docker build -f source-image/Dockerfile .` 即可得到预装本方案包的镜像。

### MCP：不内置任何定义

预设里**没有任何 MCP 行**（Vivado、REA 均已移除，2026-12-01/02 决定）：容器内的 harness 很难直接驱动宿主机上的重型后端（Vivado 在容器网络命名空间下综合会崩溃；REA 需要 Ghidra + JDK，4 GB 的板子吃不消），需要时再按下面的原则自行添加。

自行添加 MCP 时遵守三条：

1. **只写静态配置，不用 `!!js` 表达式**。`dsh-mcp-status` 等客户端会直接渲染 `command`/`env`，表达式在配置投影里是 `{__jsExpr}` 对象，服务器一旦启用就会触发 React #31，整个面板崩溃（2026-12-01 实测）。
2. **后端目录用挂载进容器**（`dsh-docker.sh`/OpenWrt 脚本的 `DSH_EXTRA_MOUNTS`），**变量用 `DSH_MCP_*` 前缀**命名——两个启动脚本会把这类变量原样传入容器。容器以 uid 1000 运行，宿主机 `/root` 通常不可遍历，后端要挂到别的路径，命令与参数都写挂载后的路径。
3. **依赖环境变量的后端用包装脚本**：行里 `command` 指向一个固定脚本，脚本在启动时读取环境变量再 `exec` 真实命令；后端未配置时以非零退出并说明原因，面板「测试连接」会把原因显示出来（列表里的“已连接”是追踪器初始态，不可信）。

```yaml
# 示例:profile 的 cordis.patch.yml 末尾
- insert:
    - id: mcp-example
      name: "@deepseek-ai/dsh-mcp-client"
      disabled: true            # 默认停用,在「MCP 服务器」面板用开关启用
      config:
        serverName: example
        transport: stdio
        command: /mnt/example/bin/example-mcp   # 挂载后的路径
        args: []
        startupTimeoutMs: 60000
        toolCallTimeoutMs: 600000
        failOnStartupError: false
```

镜像保留了 `libatomic1`，便于挂载自带 Node 26 的后端。arm64 设备上 REA 的 MCP 层本身可运行（aarch64 实测 263 个工具），但 Ghidra 分析对 4 GB 内存和 A55 算力压力很大，所以仍不内置。

### 发布与已有 profile 的升级说明（每次发布都要回答）

已有 `DSH_HOME/profiles/web/package.json` 时，入口脚本跳过播种以保留用户配置与会话——因此**仅重建容器不会升级插件代码**。每版发布说明按下面两种情况写清楚：

| 本版改了什么 | 已有 profile 要做什么 |
| --- | --- |
| 只改系统依赖（apt/pip 层） | 不需要任何操作：换镜像重启即可，插件代码不变 |
| 同时改了插件代码（本地补丁插件 tar 包、Skill） | `dsh-docker.sh stop && dsh-docker.sh upgrade-preset-plugins && dsh-docker.sh start`：只替换 `dsh-paper-reading`、`dsh-todo-panel` 两个本地补丁插件目录、`packages/` 与 `skills/`，旧目录备份到 `dsh-home/.backup-before-upgrade-<时间>`；`package.json`、`cordis.patch.yml`、凭据、会话、论文库都不动。`reset-profile` 是另一条路（完全重新播种，会重置 UI 侧的插件开关与模型设置） |

入口脚本在镜像内置 `BUILD_INFO.json` 的 `version` 与 profile 里的不一致时会打印提示。升级前先备份 `DSH_HOME`（至少 `paper-reading/`、`profiles/web/`、`sessions/`）；升级失败用备份恢复，**不要用删除整个 `DSH_HOME` 的方式升级**。

### 论文阅读的运行时依赖（Docker 层验收项）

- 解释器：插件 `spawn('python')`，镜像需 `python-is-python3`；依赖由 `source-image/requirements-paper-reading.txt` 锁定（含传递依赖），构建期 `pip install --break-system-packages` 装到系统 site，不依赖插件静默的 `postinstall`。
- 构建期硬性预检（以运行用户 `node`）：`python -c 'import pdfplumber, pypdf'` + Node `spawnSync('python', …)` 同样导入；bundle 阶段再用 `source-image/fixtures/pdf-smoke.mjs` 对夹具 PDF 做真实提取与错误分类。任一失败则镜像不发布。
- 启动期轻量预检在入口脚本里，只告警不阻止启动，不覆盖镜像的 `HEALTHCHECK`。
- 远程访问：`DSH_PAPER_READING_TRUSTED_HOSTS=<host>:<port>` 为运行期参数（两个启动脚本默认设为公布地址），不写进镜像；验收为受信任 Host 200、未受信任 403。
- 模型凭据只能在运行期注入；**模型空输出/流错误导致的“完成但空白”属于插件缺陷，0.1.31 起修复**——旧版插件未升级的 profile 不得宣称完整精读已验收。

### Office 任务依赖与沙箱（2026-12-03，按 Office 指南）

| 项 | 处理 | 验收 |
| --- | --- | --- |
| 字体（P0） | `fontconfig` + Noto CJK（替代微软雅黑）、Liberation（Arial）、Carlito（Calibri）、DejaVu（Consolas）；`99-dsh-office-aliases.conf` 让 `fc-match` 与引擎回退优先命中替代字体。专有字体不进镜像 | `fc-list :lang=zh` 有输出；含中文的 DOCX/PPTX 转 PDF 后能提取出中文（`fixtures/office-smoke.sh`，构建期与 CI 都跑） |
| Poppler（P1） | `poppler-utils` | `pdfinfo -v`、`pdftoppm -v`；渲染 PNG 非空 |
| Python Office 库（P1） | Debian 没有 `python3-pptx`，统一用 pip 装到系统 site（与论文阅读依赖一致，不混用 apt 的 `python3-*`）；`requirements-office.txt` 锁定含传递依赖的版本，aarch64 上 `lxml` 为预编译 wheel | 以 `node` 导入 `docx/pptx/openpyxl/lxml`；`pdfplumber/pypdf` 仍可导入；`pip check` 无冲突 |
| bubblewrap（P0，镜像侧） | 已安装。但**容器默认安全基线下 bwrap 无法创建命名空间/挂载 proc** | 启动脚本 `sandbox_report` 打印探测结果 |
| Landlock（P1，宿主侧） | 取决于宿主内核；容器与宿主共享内核，镜像无法修复 | `landlock-run --probe` |

引擎在 Linux 上的默认字体根是 `$XDG_DATA_DIRS` 各目录下的 `fonts`（默认 `/usr/local/share:/usr/share`），已实测 Debian 字体包直接生效，**不需要**在 profile 里配置 `fontDirectories`。

**沙箱说明**：DSH 按 `bubblewrap → Landlock` 探测后端，两者都不可用时 `bash` 工具拒绝 `workspace-write` 模式（`SANDBOX_UNAVAILABLE`），只能用 `danger-full-access`。两个启动脚本默认保持安全基线（`--cap-drop ALL`、`no-new-privileges`、默认 seccomp）；需要 bwrap 沙箱时用 `DSH_SANDBOX=bwrap` 启动——它会加回 `SYS_ADMIN/SYS_CHROOT/SETUID/SETGID/NET_ADMIN` 并放开 seccomp，这是明显的权限放宽，只在对模型可信、工作区已隔离的部署上使用。是否真能工作还取决于宿主机：在 RHEL 9 + SELinux 的宿主上实测，即使放开这些能力，`cap-drop ALL` 之外的组合仍无法挂载 proc；在 OpenWrt 上取决于内核的 `CONFIG_USER_NS`。启动脚本会打印实际探测结果。

