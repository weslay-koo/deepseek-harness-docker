# syntax=docker/dockerfile:1.7
#
# 从官方源码构建 DSH 运行时镜像,不含 Chromium/Xvfb/noVNC,适合无桌面的 ARM64 设备。
#
# 构建示例:
#   docker build -t dsh-source:0.2.3-alpha.2-arm64 .
#   docker buildx build --platform linux/arm64 -t dsh-source:0.2.3-alpha.2-arm64 --load .
#
# 源码固定在 commit(标签可移动,commit 不可变);两个基础镜像按 digest 固定。

ARG NODE_IMAGE=docker.io/library/node:24.22.3-trixie@sha256:770709aad57b8fdddbad76e76ce88139b9f8411eff7339bb0d923558498550b4
ARG RUNTIME_IMAGE=docker.io/library/node:24.22.3-trixie-slim@sha256:4d00acb4bcc42c454c4eb801526f7ad7f772ea3bd4fd168c5cc2e384abcbb9d4

FROM ${NODE_IMAGE} AS builder

ARG DSH_REPOSITORY=https://github.com/deepseek-ai/deepseek-harness.git
ARG DSH_REF=4b399c39a6d1479cd84ca591b4d7c88e24d38a96
ARG PNPM_VERSION=11.28.5

RUN apt-get update \
    && apt-get install --yes --no-install-recommends \
      ca-certificates \
      git \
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

RUN --mount=type=cache,target=/pnpm-store \
    pnpm install --frozen-lockfile --store-dir /pnpm-store

RUN pnpm run build

# 生产部署:只带 dsh 的生产依赖,得到自包含目录。
#  - pnpmfile 把工作区构建审批从相对 @file: 翻译成 file:// 绝对地址,
#    否则合成工程看不到 allowBuilds,会以 ERR_PNPM_IGNORED_BUILDS 退出;
#  - package-import-method=copy 避免分层文件系统上的跨设备硬链接(EXDEV);
#  - confirm-modules-purge 允许无 TTY 时重建目录。
RUN set -eux; \
    CI=true pnpm --filter @deepseek-ai/dsh --prod deploy /out \
      --config.allow-unused-patches=true \
      --config.pnpmfile=scripts/python-runtime-deploy.pnpmfile.mjs \
      --config.package-import-method=copy \
      --config.confirm-modules-purge=false

RUN set -eux; ls -l /out; test -f /out/lib/bin.js
RUN set -eux; node /out/lib/bin.js --version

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

COPY --from=builder /out /opt/dsh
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
