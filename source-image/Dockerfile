# syntax=docker/dockerfile:1.7
#
# 从官方源码构建 DSH 运行时镜像,不含 Chromium/Xvfb/noVNC,适用于无桌面的服务器与 ARM64 设备。
#
# 构建上下文是仓库根目录(预设插件在 plugins/dsh-plugin-bundle/),在仓库根执行:
#   docker build -f source-image/Dockerfile -t dsh-source:0.3.0-rc.1 .
#   docker buildx build -f source-image/Dockerfile --platform linux/arm64 -t dsh-source:0.3.0-rc.1-arm64 --load .
#   默认目标是 bundle(预装预设插件);纯净运行时用 --target runtime。
#
# 源码固定在 commit(标签可移动,commit 不可变);两个基础镜像按 digest 固定。

ARG NODE_IMAGE=docker.io/library/node:24.22.3-trixie@sha256:770709aad57b8fdddbad76e76ce88139b9f8411eff7339bb0d923558498550b4
ARG RUNTIME_IMAGE=docker.io/library/node:24.22.3-trixie-slim@sha256:4d00acb4bcc42c454c4eb801526f7ad7f772ea3bd4fd168c5cc2e384abcbb9d4

FROM ${NODE_IMAGE} AS builder

ARG DSH_REPOSITORY=https://github.com/deepseek-ai/deepseek-harness.git
# dsh-v0.3.0-rc.1
ARG DSH_REF=bb6cdc38265d7e445b9ae6e18ff025cc918a9b87
ARG DSH_VERSION=0.3.0-rc.1
ARG PNPM_VERSION=11.28.5
# 1 = 额外产出 Landlock 启动器 landlock-run(需要 musl-gcc)。该步骤失败只告警,不中断镜像。
ARG WITH_LANDLOCK=1

# musl-tools 提供 musl-gcc:上游的 Landlock 启动器是静态链接的 musl 可执行文件。
RUN apt-get update \
    && apt-get install --yes --no-install-recommends \
      ca-certificates \
      git \
      musl-tools \
      python3 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src

# 按 commit 浅取,避免上游 tag 被移动带来的供应链漂移。
RUN set -eux; \
    git init -q; \
    git remote add origin "${DSH_REPOSITORY}"; \
    git fetch --depth 1 origin "${DSH_REF}"; \
    git checkout -q FETCH_HEAD; \
    test -f apps/cli/package.json

RUN corepack enable && corepack prepare "pnpm@${PNPM_VERSION}" --activate

# 根 postinstall 只安装 git hooks,镜像里不需要。
ENV LEFTHOOK=0
RUN --mount=type=cache,target=/pnpm-store \
    pnpm install --frozen-lockfile --store-dir /pnpm-store

RUN pnpm run build

# `pnpm run build` 的原生步骤带 --host-addon-only,只编译宿主 libc 的 flock 插件;
# Landlock 启动器 landlock-run(static-musl)需要不带该参数的 build:native 与 musl-gcc。
# 没有 landlock-run 时,有 Landlock 的内核上沙箱会落到 SANDBOX_UNAVAILABLE。
RUN set -eux; \
    if [ "${WITH_LANDLOCK}" = "1" ]; then \
      pnpm -C native/system run build:native \
        || echo "WARNING: build:native failed; the image will lack landlock-run"; \
    fi; \
    ls -l native/system/packages/linux-*/bin/ native/system/packages/linux-*/bin/*/ 2>/dev/null || true

# 全量依赖:不做 --prod 裁剪(pnpm 的 --prod 会删掉仍属生产依赖的工作区符号链接,deploy 会漏掉未发布的工作区 peer)。
RUN set -eux; \
    printf '%s\n' "$(timeout 120 node /src/apps/cli/lib/bin.js --version)" | grep -qx "${DSH_VERSION}"; \
    rm -rf /src/.git /src/benchmarks /src/website /src/snapshots /src/native/system/.release

FROM ${RUNTIME_IMAGE} AS runtime

ARG DSH_REF
ARG DSH_VERSION
ARG WITH_BUILD_TOOLS=0

# 编码类 Agent 常用的最小工具集;需要编译时用 --build-arg WITH_BUILD_TOOLS=1。
# libatomic1:Node 26 等官方二进制会链接 libatomic.so.1,slim 基础镜像没有;便于日后挂载自带 node 的 MCP 后端。
# 论文阅读插件的 PDF 提取:它 spawn 的是 `python`(不是 python3),并 import pdfplumber。其 postinstall 的
# `python -m pip install … || true` 在镜像里会静默失败(此前既无 python 也无 pip),trixie 仓库也没有 pdfplumber,
# 所以这里显式安装 python-is-python3 + python3-pip,并用 pip 把 pdfplumber/pypdf 装到系统 site(PEP 668 需要 --break-system-packages)。
COPY source-image/requirements-paper-reading.txt /opt/dsh-paper-reading/requirements.txt
COPY source-image/requirements-office.txt /opt/dsh-office/requirements.txt
# 文档常请求专有字体族(微软雅黑/Calibri/Consolas/Arial),镜像只带开源替代字体;
# 这组 fontconfig 规则让 fontconfig 与 LibreOffice Kit 的字体回退优先选到度量兼容或含中文字形的替代字体。
COPY source-image/fontconfig/99-dsh-office-aliases.conf /etc/fonts/conf.d/99-dsh-office-aliases.conf
RUN apt-get update \
    && apt-get install --yes --no-install-recommends \
      bash \
      ca-certificates \
      curl \
      git \
      jq \
      less \
      libatomic1 \
      # Office 任务依赖(见 dsh-office-missing-components-docker-guide):字体、Poppler、bubblewrap、基础工具
      bubblewrap \
      file \
      fontconfig \
      fonts-crosextra-carlito \
      fonts-dejavu-core \
      fonts-liberation \
      fonts-noto-cjk \
      poppler-utils \
      procps \
      python3 \
      python-is-python3 \
      python3-pip \
      ripgrep \
      rsync \
      tini \
      unzip \
      xz-utils \
      zip \
    && if [ "${WITH_BUILD_TOOLS}" = "1" ]; then \
         apt-get install --yes --no-install-recommends build-essential; \
       fi \
    && pip install --break-system-packages --no-cache-dir -r /opt/dsh-paper-reading/requirements.txt \
    && pip install --break-system-packages --no-cache-dir -r /opt/dsh-office/requirements.txt \
    && pip check \
    && rm -rf /var/lib/apt/lists/*

# Creator 模式与 `dsh plugin add` 通过 pnpm 管理插件;核心镜像自带,
# 否则插件安装会报 "pnpm was not found"。
# COREPACK_HOME 放在共享目录:构建期以 root 准备好的 pnpm 才能被运行用户(node)离线使用,
# 否则 corepack 会去下载,在无网络的容器里直接失败。
ENV COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    COREPACK_HOME=/opt/corepack
RUN corepack enable \
    && corepack prepare pnpm@11.28.5 --activate \
    && pnpm --version \
    && chmod -R a+rwX /opt/corepack

COPY --from=builder /src /opt/dsh
COPY source-image/dsh-web-relay.cjs /opt/dsh-web-relay.cjs
COPY source-image/web.cordis.patch.yml /opt/dsh-web.cordis.patch.yml
COPY source-image/entrypoint.sh /usr/local/bin/dsh-entrypoint

RUN chmod 0755 /usr/local/bin/dsh-entrypoint \
    && chmod 0644 /opt/dsh-web-relay.cjs /opt/dsh-web.cordis.patch.yml \
    && test "$(timeout 120 node /opt/dsh/apps/cli/lib/bin.js --version)" = "${DSH_VERSION}"

ENV DSH_HOME=/home/node/.dsh \
    HOME=/workspace \
    DSH_TELEMETRY_DISABLED=1 \
    NARB_DISABLE_NATIVE_CACHE=1

LABEL org.opencontainers.image.title="DSH source image (community)" \
      org.opencontainers.image.description="DeepSeek Harness built from the upstream source tree at a pinned commit; no browser desktop" \
      org.opencontainers.image.source="https://github.com/deepseek-ai/deepseek-harness" \
      org.opencontainers.image.revision="${DSH_REF}" \
      org.opencontainers.image.version="${DSH_VERSION}" \
      io.dsh.upstream.npm="@deepseek-ai/dsh@${DSH_VERSION}"

RUN mkdir -p "${DSH_HOME}" /workspace \
    && chown -R node:node "${DSH_HOME}" /workspace

USER node
# 构建期硬性预检(以最终运行用户):shell 里的 python 可用、解析库可导入,且 Node.js 通过 spawn('python') 能启动解释器并导入——
# 这正是插件的调用方式;检查失败则镜像构建失败,不发布。
RUN python --version && python3 --version \
 && python -c 'import pdfplumber, pypdf; print("pdfplumber", pdfplumber.__version__, "pypdf", pypdf.__version__)' \
 && node -e 'const { spawnSync } = require("node:child_process"); const r = spawnSync("python", ["-c", "import pdfplumber, pypdf"], { encoding: "utf8" }); if (r.error || r.status !== 0) { console.error(r.error || r.stderr); process.exit(1); }' \
 && python -c 'import docx, pptx, openpyxl, lxml; print("office libs ok")' \
 && node -e 'const { spawnSync } = require("node:child_process"); for (const t of ["pdfinfo", "pdftoppm"]) { const r = spawnSync(t, ["-v"], { encoding: "utf8", input: "" }); if (r.error || r.status !== 0 || !new RegExp(`^${t} version`).test((r.stdout || "") + (r.stderr || ""))) { console.error(t, r.error || r.stdout || r.stderr); process.exit(1); } }' \
 && mkdir -p /tmp/fontconfig-cache && fc-cache -f >/dev/null 2>&1 && fc-list :lang=zh | grep -q . \
 && fc-match "Microsoft YaHei" | grep -q Noto && bwrap --version && file /usr/bin/bwrap
WORKDIR /workspace
EXPOSE 3080

HEALTHCHECK --interval=30s --timeout=3s --start-period=20s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:3080/').then(r=>process.exit(r.status===401?0:1)).catch(()=>process.exit(1))"

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/dsh-entrypoint"]
CMD ["web", "--patch", "/opt/dsh-web.cordis.patch.yml", "--no-open"]

# ---------------------------------------------------------------------------
# bundle 变体(默认目标):在运行时镜像之上预装仓库 plugins/dsh-plugin-bundle/ 里的预设
# (11 个 npm 插件、2 个本地 tar 插件、1 个 Skill;不内置任何 MCP 定义)。首次启动时由
# /usr/local/bin/dsh-seeding-entrypoint 把 /opt/dsh-plugins 播种到 DSH_HOME;
# 已有 profile 则不动,用户自己的模型配置与会话不会被覆盖。
# 只需要纯净运行时时用 --target runtime。
FROM runtime AS bundle

USER root
ARG PLUGIN_BUNDLE_VERSION=2026-12-14.1

COPY plugins/dsh-plugin-bundle/ /opt/dsh-plugin-bundle/

# 构建期安装需要访问 registry.npmjs.org。install.sh 设置 PNPM_HOME=/opt/pnpm,pnpm 会把 store 写到那里;
# 运行期 store 由 seed-entrypoint.sh 对齐到 \$DSH_HOME/pnpm-store(否则 pnpm add 报 ERR_PNPM_UNEXPECTED_STORE);
# 装完连同方案包源码、root 的缓存一起删掉,不进入镜像层。
# install.sh 的非 0 退出码(含安全扫描命中)会让构建失败。
RUN set -eux; \
    HOME=/root sh /opt/dsh-plugin-bundle/install.sh --prefix /opt/dsh-plugins; \
    rm -rf /opt/dsh-plugin-bundle /opt/pnpm /root/.cache /root/.local/share/pnpm /root/.npm; \
    find /tmp -mindepth 1 -delete; \
    chown -R node:node /opt/dsh-plugins; \
    test -f /opt/dsh-plugins/profiles/web/node_modules/dsh-todo-panel/package.json; \
    test -f /opt/dsh-plugins/skills/tech-doc-style-chinese/SKILL.md

COPY source-image/seed-entrypoint.sh /usr/local/bin/dsh-seeding-entrypoint
RUN chmod 0755 /usr/local/bin/dsh-seeding-entrypoint

COPY source-image/fixtures/smoke-paper.pdf /opt/dsh-paper-reading/smoke-paper.pdf
COPY source-image/fixtures/pdf-smoke.mjs /opt/dsh-paper-reading/pdf-smoke.mjs
COPY source-image/fixtures/office-smoke.sh /opt/dsh-paper-reading/office-smoke.sh
COPY source-image/fixtures/office-smoke.py /opt/dsh-paper-reading/office-smoke.py

LABEL io.dsh.plugin-bundle="dsh-plugin-bundle ${PLUGIN_BUNDLE_VERSION}" \
      org.opencontainers.image.description="DeepSeek Harness (source build) with the dsh-plugin-bundle plugins and skill seeded into DSH_HOME on first start; no browser desktop"

USER node
# 构建期真实 PDF 提取冒烟(以运行用户,用 paper-search 自己的 extractPdfWithPython + 夹具 PDF):失败则不发布。
# /tmp 在镜像里不可写,这里把插件的临时目录指到一个可写的 tmp 目录。
RUN PDF_SMOKE_DIR=/tmp PLUGIN_DIR=/opt/dsh-plugins/profiles/web/node_modules/@dsh-local/paper-search \
      PDF_FILE=file:///opt/dsh-paper-reading/smoke-paper.pdf node /opt/dsh-paper-reading/pdf-smoke.mjs
# Office 冒烟:含中文的 DOCX/PPTX 用镜像内置引擎转 PDF 后能提取出中文(字体缺失时为 0)。
RUN PDF_SMOKE_DIR=/tmp OFFICE_SMOKE_DIR=/tmp/office-smoke sh /opt/dsh-paper-reading/office-smoke.sh
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/dsh-seeding-entrypoint"]
CMD ["web", "--patch", "/opt/dsh-web.cordis.patch.yml", "--no-open"]
