#!/bin/bash
set -euo pipefail

# build-release.sh — 在目标 Linux 服务器上构建 3x-ui 并打包成 release tar.gz
# 用法: sudo bash build-release.sh [amd64|arm64]
#
# 前置依赖: Go 1.26+, Node.js 22+, npm 10+, gcc, git, curl, tar
# 在 Debian/Ubuntu 上:  apt install -y golang-go nodejs npm gcc git curl

red='\033[0;31m'; green='\033[0;32m'; yellow='\033[0;33m'; blue='\033[0;34m'; plain='\033[0m'

ARCH="${1:-amd64}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUTPUT="${SCRIPT_DIR}/x-ui-linux-${ARCH}.tar.gz"

echo -e "${blue}========================================${plain}"
echo -e "${blue}  3x-ui 本地构建打包脚本 (linux/${ARCH})${plain}"
echo -e "${blue}========================================${plain}"
echo ""

# ---- 检查依赖 ----
echo -e "${yellow}[1/4] 检查依赖...${plain}"
MISSING=""
for cmd in go node npm gcc git curl tar; do
    if ! command -v "$cmd" &>/dev/null; then
        echo -e "${red}  ✗ $cmd 未安装${plain}"
        MISSING="$MISSING $cmd"
    else
        echo -e "${green}  ✓ $cmd 已安装${plain}"
    fi
done

if [ -n "$MISSING" ]; then
    echo -e "${red}请先安装缺失的依赖:${plain}"
    echo "  Debian/Ubuntu: apt install -y golang-go nodejs npm gcc git curl"
    echo "  CentOS/RHEL:   yum install -y golang nodejs npm gcc git curl"
    exit 1
fi

GO_VER=$(go version | sed 's/.*go\([0-9]*\.[0-9]*\).*/\1/')
NODE_VER=$(node --version)
echo -e "  Go ${GO_VER}, Node ${NODE_VER}"

# ---- 检查 Go 版本 ----
if [ "$(echo "$GO_VER" | awk -F. '{print $1*100+$2}')" -lt 126 ]; then
    echo -e "${red}需要 Go 1.26+，当前为 ${GO_VER}${plain}"
    exit 1
fi

# ---- 第 1 步: 构建前端 ----
echo ""
echo -e "${yellow}[2/4] 构建前端...${plain}"
cd "${SCRIPT_DIR}/frontend"
npm install --no-audit --no-fund 2>&1 | tail -3
npm run build 2>&1 | tail -5
echo -e "${green}  ✓ 前端构建完成${plain}"

# ---- 第 2 步: 编译 Go 二进制 ----
echo ""
echo -e "${yellow}[3/4] 编译 Go 二进制 (linux/${ARCH})...${plain}"
cd "${SCRIPT_DIR}"

# 如果当前已经是 Linux 目标架构则直接编译，否则交叉编译
CURRENT_GOOS=$(go env GOOS 2>/dev/null || echo "linux")
CURRENT_GOARCH=$(go env GOARCH 2>/dev/null || echo "$ARCH")

if [ "$CURRENT_GOOS" = "linux" ] && [ "$CURRENT_GOARCH" = "$ARCH" ]; then
    echo "  原生编译 (linux/${ARCH})"
    CGO_ENABLED=1 go build -o x-ui-temp .
else
    echo "  交叉编译 → linux/${ARCH}"
    CGO_ENABLED=1 GOOS=linux GOARCH="$ARCH" go build -o x-ui-temp .
fi

mkdir -p x-ui-release
mv x-ui-temp x-ui-release/x-ui
echo -e "${green}  ✓ 二进制编译完成: x-ui-release/x-ui${plain}"

# ---- 第 3 步: 下载 xray 和 mtg 二进制 ----
echo ""
echo -e "${yellow}[3/4 续] 下载 xray 和 mtg 二进制...${plain}"
mkdir -p x-ui-release/bin

# 从 go.mod 获取 xray 版本
XRAY_PSEUDO_VER=$(grep 'xtls/xray-core' go.mod | awk '{print $2}')
echo "  go.mod 中 xray-core 版本: ${XRAY_PSEUDO_VER}"

# 尝试从 xtls/xray-core releases 下载最新 xray
echo "  正在获取 xray 最新 release..."
XRAY_LATEST=$(curl -sL --retry 3 --connect-timeout 10 --max-time 30 \
    "https://api.github.com/repos/XTLS/Xray-core/releases/latest" 2>/dev/null | \
    grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/' 2>/dev/null || echo "")

if [ -n "$XRAY_LATEST" ]; then
    echo -e "  xray 最新 tag: ${XRAY_LATEST}"
    # 映射架构名
    case "$ARCH" in
        amd64) XRAY_ARCH="64" ;;
        arm64) XRAY_ARCH="arm64-v8a" ;;
        *)     echo -e "${red}不支持的架构: ${ARCH}${plain}"; exit 1 ;;
    esac
    XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/${XRAY_LATEST}/Xray-linux-${XRAY_ARCH}.zip"
    echo "  正在下载 xray: ${XRAY_URL}"
    curl -fLR --retry 3 --connect-timeout 15 --max-time 120 -o /tmp/xray.zip "${XRAY_URL}" 2>/dev/null && {
        unzip -qo /tmp/xray.zip -d /tmp/xray-extract/ 2>/dev/null
        if [ -f /tmp/xray-extract/xray ]; then
            mv /tmp/xray-extract/xray x-ui-release/bin/xray-linux-${ARCH}
            chmod +x x-ui-release/bin/xray-linux-${ARCH}
            echo -e "${green}  ✓ xray 下载完成${plain}"
        else
            echo -e "${yellow}  ⚠ xray 解压后未找到 binary，跳过${plain}"
        fi
        rm -rf /tmp/xray.zip /tmp/xray-extract/
    } || {
        echo -e "${yellow}  ⚠ xray 下载失败，请手动放入 x-ui-release/bin/xray-linux-${ARCH}${plain}"
    }
else
    echo -e "${yellow}  ⚠ 无法获取 xray 版本，请手动放入 x-ui-release/bin/xray-linux-${ARCH}${plain}"
fi

# mtg 二进制（可选）- 可以从 https://github.com/9seconds/mtg/releases 下载
# 但多数场景不需要 MTProto，跳过

# ---- 第 4 步: 复制辅助文件并打包 ----
echo ""
echo -e "${yellow}[4/4] 打包 release...${plain}"

# 复制 x-ui.sh 管理脚本
cp -f "${SCRIPT_DIR}/x-ui.sh" x-ui-release/x-ui.sh 2>/dev/null || true
chmod +x x-ui-release/x-ui.sh 2>/dev/null || true

# 复制 service 文件
cp -f "${SCRIPT_DIR}/x-ui.service" x-ui-release/ 2>/dev/null || true
cp -f "${SCRIPT_DIR}/x-ui.service.debian" x-ui-release/ 2>/dev/null || true
cp -f "${SCRIPT_DIR}/x-ui.service.arch" x-ui-release/ 2>/dev/null || true
cp -f "${SCRIPT_DIR}/x-ui.service.rhel" x-ui-release/ 2>/dev/null || true

echo "  打包: ${OUTPUT}"
cd "${SCRIPT_DIR}"
tar -czf "${OUTPUT}" -C x-ui-release .
rm -rf x-ui-release

echo -e "${green}========================================${plain}"
echo -e "${green}  构建完成!${plain}"
echo -e "${green}  包文件: ${OUTPUT}${plain}"
echo -e "${green}  大小: $(ls -lh "${OUTPUT}" | awk '{print $5}')${plain}"
echo -e "${green}========================================${plain}"
echo ""
echo -e "下一步: 将包文件和 install.sh 传到服务器，然后运行:"
echo -e "  sudo bash install.sh --local"
