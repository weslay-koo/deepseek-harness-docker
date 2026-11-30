#!/bin/sh
# 示例：外部程序如何调用本方案包构建镜像
set -eu
BUNDLE_DIR="${1:-./dsh-plugin-bundle}"
IMAGE_TAG="${2:-dsh-plugins:local}"
BASE_IMAGE="${BASE_IMAGE:-ghcr.io/weslay-koo/deepseek-harness-docker/dsh-source:0.2.3-alpha.3-amd64}"

# 构建上下文：方案包 + 片段里的 Dockerfile
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cp -a "$BUNDLE_DIR" "$WORK/dsh-plugin-bundle"
cp "$BUNDLE_DIR/examples/Dockerfile.fragment" "$WORK/Dockerfile"

docker build --build-arg BASE_IMAGE="$BASE_IMAGE" -t "$IMAGE_TAG" "$WORK"
echo "已构建 $IMAGE_TAG"
