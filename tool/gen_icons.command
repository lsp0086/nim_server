#!/bin/bash
# 一键图标流水线:改完 assets/icon/app_icon.svg 后跑本脚本即可全平台换图标。
#   1. cairosvg 从 SVG 直接渲染 9 个尺寸到 build/icons/(矢量源出小图更锐利;
#      需要 python + cairosvg,本机为 python3.10);
#   2. tool/gen_icons.dart 组装 macOS appiconset + Windows 多尺寸 ICO,并回写主图
#      (纯 Dart 零依赖,替代已停更的 flutter_launcher_icons);
#   3. tool/embed_linux_icon.dart 把主图内嵌进 Linux 可执行文件并幂等接线。
# 零第三方 Dart 依赖,任何装了 Flutter 的机器都能复跑。
set -euo pipefail
cd "$(dirname "$0")/.."

SVG=assets/icon/app_icon.svg
OUT=build/icons

[ -f "$SVG" ] || { echo "✗ 未找到 $SVG" >&2; exit 1; }

PY="$(command -v python3.10 || command -v python3)"
[ -n "$PY" ] || { echo "✗ 未找到 python(需要 cairosvg)" >&2; exit 1; }

mkdir -p "$OUT"
"$PY" - <<'PYEOF'
import cairosvg

sizes = [16, 24, 32, 48, 64, 128, 256, 512, 1024]
for s in sizes:
    cairosvg.svg2png(url='assets/icon/app_icon.svg',
                     write_to=f'build/icons/app_icon_{s}.png',
                     output_width=s, output_height=s)
print(f'✓ cairosvg 渲染 {len(sizes)} 个尺寸 -> build/icons/')
PYEOF

dart run tool/gen_icons.dart --src "$OUT"
dart run tool/embed_linux_icon.dart
