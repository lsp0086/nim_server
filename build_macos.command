#!/bin/bash
# nim_server macOS 本地打包脚本(可双击运行,也可 ./build_macos.command)
# 产物:dist/nim_server-macos.zip(内含 nim_server.app)+ dist/SHA256SUMS
# 打包完成后清理构建缓存(build/ 与 .dart_tool/)。
set -euo pipefail
cd "$(dirname "$0")"
rm -rf build
rm -rf ./.dart_tool/flutter_build
echo "===> 清理旧的build"  

# ---------- 定位 flutter ----------
FLUTTER_BIN="${FLUTTER_BIN:-}"
if [ -z "$FLUTTER_BIN" ]; then
  if command -v flutter >/dev/null 2>&1; then
    FLUTTER_BIN="$(command -v flutter)"
  elif [ -x "/Users/mir002/liuyang/flutter_3.38.6/bin/flutter" ]; then
    FLUTTER_BIN="/Users/mir002/liuyang/flutter_3.38.6/bin/flutter"
  elif [ -x "$HOME/flutter/bin/flutter" ]; then
    FLUTTER_BIN="$HOME/flutter/bin/flutter"
  elif [ -x "$HOME/development/flutter/bin/flutter" ]; then
    FLUTTER_BIN="$HOME/development/flutter/bin/flutter"
  elif [ -x "/opt/homebrew/bin/flutter" ]; then
    FLUTTER_BIN="/opt/homebrew/bin/flutter"
  else
    echo "找不到 flutter,请先安装 Flutter 或设置 FLUTTER_BIN 环境变量。"
    exit 1
  fi
fi
echo "==> flutter: $FLUTTER_BIN"
"$FLUTTER_BIN" --version | head -n 1

echo "==> flutter pub get"
"$FLUTTER_BIN" pub get

echo "==> flutter analyze"
"$FLUTTER_BIN" analyze

echo "==> flutter test"
"$FLUTTER_BIN" test

echo "==> flutter build macos --release"
# 构建前先清掉旧 build/(避免残留/权限异常的中间产物导致 actool 等步骤
# Permission denied;并发构建撞同一目录也会引发该问题)
rm -rf build
"$FLUTTER_BIN" build macos --release

APP="build/macos/Build/Products/Release/nim_server.app"
if [ ! -d "$APP" ]; then
  echo "构建产物不存在: $APP"
  exit 1
fi

echo "==> 复制产物到 dist/"
rm -rf dist
mkdir -p dist
cp -R "$APP" dist/
# 生成分发包(去掉 quarantine,便于其他人直接解开运行)
xattr -dr com.apple.quarantine "dist/nim_server.app" 2>/dev/null || true
(cd dist && zip -qry nim_server-macos.zip nim_server.app && rm -rf nim_server.app)
shasum -a 256 dist/nim_server-macos.zip | tee dist/SHA256SUMS

echo "==> 清理构建缓存"
rm -rf build
rm -rf .dart_tool
# 恢复依赖,之后 flutter run / dart run 可直接使用
"$FLUTTER_BIN" pub get >/dev/null 2>&1 || true

echo ""
ls -lh dist
echo "==> 完成: dist/nim_server-macos.zip"