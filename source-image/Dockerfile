# syntax=docker/dockerfile:1.7
#
# 从官方源码构建 DSH 运行时镜像,不含 Chromium/Xvfb/noVNC,适合无桌面的 ARM64 设备。
#
# 构建示例:
#   docker build -t dsh-source:0.2.3-alpha.2 .
#   docker buildx build --platform linux/arm64 -t dsh-source:0.2.3-alpha.2 --load .
#
# 说明:
#   - 构建阶段需要 Node 24.22.3+ 与 8 GB 以上内存(tsc 用了 --max-old-space-size=8192)。
#   - 交叉构建 arm64 需要 qemu(binfmt),否则请在 arm64 主机上构建。
#   - 依赖从 pnpm 锁文件安装;源码固定在 DSH_REF 对应的 tag。

ARG NODE_IMAGE=docker.io/library/node:24.22.3-trixie
ARG RUNTIME_IMAGE=docker.io/library/node:24.22.3-trixie-slim

FROM ${NODE_IMAGE} AS builder

ARG DSH_REF=dsh-v0.2.3-alpha.2
ARG PNPM_VERSION=11.28.5
ARG DSH_REPOSITORY=https://github.com/deepseek-ai/deepseek-harness.git

RUN apt-get update \
    && apt-get install --yes --no-install-recommends \
      ca-certificates \
      git \
      python3 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src

RUN git clone --depth 1 --branch "${DSH_REF}" "${DSH_REPOSITORY}" . \
    && test "$(node -p 'require("./apps/cli/package.json").version')" != ""

RUN corepack enable && corepack prepare "pnpm@${PNPM_VERSION}" --activate

# 依赖安装与构建分开,便于缓存;store 用 BuildKit 缓存加速重复构建。
RUN --mount=type=cache,target=/pnpm-store \
    pnpm install --frozen-lockfile --store-dir /pnpm-store

RUN pnpm run build

# 就地裁掉 devDependencies,得到可复制的运行树。
# 生产闭包不含 desktop 等开发依赖,它们对应的 patchedDependencies 会变成“未使用补丁”,
# pnpm 默认按错误处理;上游的生产部署同样显式放行(allow-unused-patches)。
# 不用 pnpm deploy:它在 Docker 分层文件系统上会对下层文件做硬链接(/src -> /out),
# 触发 EXDEV;回退到 legacy deploy 后又因 allowBuilds 不随合成工程生效而报
# ERR_PNPM_IGNORED_BUILDS。这里用标准 install 语义,两个问题都不存在。
# 每一步单独成 RUN:构建失败时 buildx 会直接引用出错的那一条命令,
# 不需要日志也能判断卡在安装、产物还是启动。
# --prod 会重建 node_modules;容器内没有 TTY,pnpm 默认拒绝清理并退出。
# CI=true 与 confirm-modules-purge=false 让它在无人值守下直接重建。
# --ignore-scripts 跳过根项目的 postinstall(它依赖开发工具 lefthook,生产闭包中不存在);
# 真正需要的原生模块在下一步单独重建。
RUN set -eux; \
    CI=true pnpm install --prod --frozen-lockfile --store-dir /pnpm-store \
      --config.allow-unused-patches=true \
      --config.confirm-modules-purge=false \
      --ignore-scripts

RUN set -eux; \
    pnpm rebuild node-pty koffi @deepseek-ai/dsh-subprocess-local

RUN set -eux; \
    rm -rf /src/.git /src/benchmarks /src/website /src/snapshots

RUN set -eux; \
    ls -l /src/apps/cli/lib

RUN set -eux; \
    test -f /src/apps/cli/lib/bin.js

RUN set -eux; \
    node /src/apps/cli/lib/bin.js --version

FROM ${RUNTIME_IMAGE}

ARG WITH_BUILD_TOOLS=0

# 编码类 Agent 常用的最小工具集;需要编译时用 --build-arg WITH_BUILD_TOOLS=1。
RUN apt-get update \
    && apt-get install --yes --no-install-recommends \
      bash \
      ca-certificates \
      curl \
      git \
      jq \
      less \
      procps \
      python3 \
      ripgrep \
      rsync \
      tini \
      unzip \
      xz-utils \
      zip \
    && if [ "${WITH_BUILD_TOOLS}" = "1" ]; then \
         apt-get install --yes --no-install-recommends build-essential; \
       fi \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder /src /opt/dsh
COPY dsh-web-relay.cjs /opt/dsh-web-relay.cjs
COPY web.cordis.patch.yml /opt/dsh-web.cordis.patch.yml
COPY entrypoint.sh /usr/local/bin/dsh-entrypoint

RUN chmod 0755 /usr/local/bin/dsh-entrypoint \
    && chmod 0644 /opt/dsh-web-relay.cjs /opt/dsh-web.cordis.patch.yml \
    && test "$(node /opt/dsh/lib/bin.js --version)" != ""

ENV DSH_HOME=/home/node/.dsh \
    HOME=/workspace \
    DSH_TELEMETRY_DISABLED=1 \
    NARB_DISABLE_NATIVE_CACHE=1

RUN mkdir -p "${DSH_HOME}" /workspace \
    && chown -R node:node "${DSH_HOME}" /workspace

USER node
WORKDIR /workspace
EXPOSE 3080

HEALTHCHECK --interval=30s --timeout=3s --start-period=20s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:3080/').then(r=>process.exit(r.status===401?0:1)).catch(()=>process.exit(1))"

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/dsh-entrypoint"]
CMD ["web", "--patch", "/opt/dsh-web.cordis.patch.yml", "--no-open"]
