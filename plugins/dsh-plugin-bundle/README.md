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
FROM ghcr.io/weslay-koo/deepseek-harness-docker/dsh-source:0.2.3-alpha.3-amd64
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
| 主机痕迹 | `REDACTED-PATH`、`/root/.dsh`、特定网关域名、账号标识 |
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
| 2026-12-01 | `seed/packages/dsh-paper-reading-0.1.29-patched.tgz`（替换 0.1.28） | 新增 `trustedHosts` 配置与 `createRequestFence`；客户端点击 DSH 导航时收起接管面板；报错后不再显示「加载中…」 | 其 API 原本只接受回环请求，经局域网地址访问时报 `forbidden: loopback-only`；且面板打开后会盖住中栏，点「插件」等导航看似「打不开」 |
| 2026-11-30 | `seed/packages/dsh-todo-panel-0.2.1.tgz` | `lib/index.js`：`inject` 的 `webRuntime` 改为 `webStartup`；`ctx.webRuntime?.trustedHosts` 改为 `ctx.webStartup?.trustedHosts`；包版本改为 `0.2.1` | 上游升级指南（v0.2.1-alpha.1）说明 Web profile 不再提供 `webRuntime` 服务，注入它的插件会一直 pending；未打补丁时实测 `todo-panel (dsh-todo-panel): pending (waiting for service: webRuntime)`，补丁后 15 个 bundle 全部激活 |

`MANIFEST.json` 已同步新的 sha256（todo-panel `3844282c…`，paper-reading `d6c94739…`）。

论文阅读的放行地址由 `DSH_PAPER_READING_TRUSTED_HOSTS` 控制（逗号分隔的 `host[:port]`），未设置时仅回环可用；`dsh-docker.sh` 默认把它设为公布的地址。该 API 会执行网络抓取并可能启动 agent 会话，只为你信任的地址放行。

## 8. 在仓库中的位置与 MCP

本目录位于仓库根 `plugins/dsh-plugin-bundle/`，与上游的 `plugins/dsh-browser-desktop` 并列。`source-image/Dockerfile` 以仓库根为构建上下文，`bundle` 阶段执行本目录的 `install.sh`；在仓库根执行 `docker build -f source-image/Dockerfile .` 即可得到预装本方案包的镜像。

### MCP（`seed/profiles/web/cordis.patch.yml` 末尾）

两行 `@deepseek-ai/dsh-mcp-client` 定义随 profile 播种，**未设置变量时禁用**，`failOnStartupError: false`：

| 行 | 启用条件 | 相关变量 |
|---|---|---|
| `mcp-vivado` | 设置 `DSH_MCP_VIVADO_COMMAND` | `DSH_MCP_VIVADO_ARGS`（默认 `-m vivado_mcp`）、`VIVADO_PATH`、`DSH_MCP_VIVADO_LOG_DIR` |
| `mcp-rea` | 设置 `DSH_MCP_REA_COMMAND` | `DSH_MCP_REA_ARGS`（脚本是路径 + `mcp`）、`GHIDRA_INSTALL_DIR`、`JAVA_HOME` |

后端（Vivado、Python venv、`rea-agents`、Ghidra、JDK）是宿主机上的专有工具，不进镜像。要在 x86 本机启用，把工具目录**按原路径**挂进容器并传入变量，例如：

```bash
docker run ... \
  -v /root/.dsh/mcp/vivado-mcp:/root/.dsh/mcp/vivado-mcp \
  -v /home/eda_tools/Xilinx:/home/eda_tools/Xilinx:ro \
  -e DSH_MCP_VIVADO_COMMAND=/root/.dsh/mcp/vivado-mcp/venv/bin/python \
  -e VIVADO_PATH=/home/eda_tools/Xilinx/2025.2/Vivado/bin/vivado \
  -e DSH_MCP_REA_COMMAND=/root/.dsh/mcp/rea/node/bin/node \
  -e 'DSH_MCP_REA_ARGS=/root/.dsh/mcp/rea/node_modules/rea-agents/scripts/rea.mjs mcp' \
  -v /root/.dsh/mcp/rea:/root/.dsh/mcp/rea -v /opt/ghidra_12.2_PUBLIC:/opt/ghidra_12.2_PUBLIC:ro \
  -e GHIDRA_INSTALL_DIR=/opt/ghidra_12.2_PUBLIC -e JAVA_HOME=/usr/lib/jvm/java-25-openjdk \
  dsh-source:bundle
```

arm64 设备（RK3568）通常没有这些工具，不设置变量即可，两行保持禁用。新增 MCP 时在本文件追加同样的环境变量门控行，并把变量名登记到 `MANIFEST.json` 的 `mcp.servers`；不要把宿主机绝对路径写进 `seed/`（`scripts/scan-secrets.sh` 会拦截 `/root/.dsh`、`REDACTED-PATH`）。
