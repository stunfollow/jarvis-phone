#!/usr/bin/env bash
set -euo pipefail

# 构建鸿蒙 HAP。用法：
#   ./build.sh            # debug HAP
#   ./build.sh install    # 构建并安装到模拟器（需先启动模拟器）
#
# 说明：hvigor 6.x 期望 SDK 布局为 sdk/<version>/...；命令行工具是
# sdk/default/openharmony/...，这里在工作区内做镜像，不改系统目录。

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLI_TOOLS="${CLI_TOOLS:-$HOME/command-line-tools}"
JAVA_HOME="${JAVA_HOME:-/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home}"
SHIM="$ROOT/tools/sdk/26.0.0"
SRC="$CLI_TOOLS/sdk/default/openharmony"

# 本机签名 / 手表 AGC 标识：存在本地配置时临时注入，构建结束还原
SIGN_APPLIED=0
if [[ -f "$ROOT/signing.local.json" ]]; then
  node "$ROOT/tools/signing.mjs" apply
  SIGN_APPLIED=1
fi
WEAR_APPLIED=0
if [[ -f "$ROOT/wear.local.json" ]]; then
  node "$ROOT/tools/wear.mjs" apply
  WEAR_APPLIED=1
fi
restore_local_configs() {
  if [[ "$WEAR_APPLIED" == 1 ]]; then
    node "$ROOT/tools/wear.mjs" restore
  fi
  if [[ "$SIGN_APPLIED" == 1 ]]; then
    node "$ROOT/tools/signing.mjs" restore
  fi
}
trap restore_local_configs EXIT

# 构建前端并同步成单文件（没有 node_modules 时跳过，用已有的 dist）
if [[ -d "$ROOT/web/node_modules" ]]; then
  (cd "$ROOT/web" && npm run build)
fi
if [[ -f "$ROOT/web/dist/index.html" ]]; then
  mkdir -p "$ROOT/src/entry/src/main/resources/rawfile/web"
  cp "$ROOT/web/dist/index.html" "$ROOT/src/entry/src/main/resources/rawfile/web/index.html"
fi

mkdir -p "$SHIM"
for dir in ets js native previewer toolchains; do
  ln -sfn "$SRC/$dir" "$SHIM/$dir"
done
if [[ ! -f "$SHIM/oh-uni-package.json" ]]; then
  cat > "$SHIM/oh-uni-package.json" <<'EOF'
{
  "apiVersion": "26",
  "displayName": "OpenHarmony SDK",
  "meta": { "metaVersion": "3.0.2" },
  "path": "",
  "platformVersion": "26.0.0",
  "releaseType": "Release",
  "version": "26.0.0.105"
}
EOF
fi

export OHOS_BASE_SDK_HOME="$ROOT/tools/sdk"
export DEVECO_SDK_HOME="$CLI_TOOLS/sdk"
export DEVECO_NODE_HOME="${DEVECO_NODE_HOME:-/usr/local}"
export JAVA_HOME

cd "$ROOT/src"
"$CLI_TOOLS/bin/hvigorw" --no-daemon assembleHap \
  --mode module -p product=default -p module=entry@default

SIGNED_HAP="entry/build/default/outputs/default/entry-default-signed.hap"
if [[ -f "$SIGNED_HAP" ]]; then
  HAP="$SIGNED_HAP"
else
  HAP="$(ls -t entry/build/default/outputs/default/*.hap 2>/dev/null | head -1)"
fi
if [[ -z "$HAP" ]]; then
  echo "HAP 未生成" >&2
  exit 1
fi
echo "HAP: $HAP"

if [[ "${1:-}" == "install" ]]; then
  if [[ -z "${HARMONY_SERIAL:-}" ]]; then
    echo "请设置 HARMONY_SERIAL=<模拟器序列号>" >&2
    echo "可用：hdc list targets" >&2
    exit 1
  fi
  echo "安装到模拟器 $HARMONY_SERIAL"
  hdc -t "$HARMONY_SERIAL" install -r "$HAP"
  hdc -t "$HARMONY_SERIAL" shell aa start -a EntryAbility -b com.ronnie.jarvisphone
fi
