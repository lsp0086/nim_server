// 全平台启动器图标组装工具:纯 Dart 零第三方依赖,替代已停更的
// flutter_launcher_icons(2025-06 后无更新,且连带 7 个 pub 传递依赖)。
//
// 输入:tool/gen_icons.command 用 cairosvg 从 assets/icon/app_icon.svg
//      按各目标尺寸直接渲染的 PNG(build/icons/app_icon_<size>.png;
//      矢量源直接出各尺寸,比单一大图降采样更锐利)。
// 输出:
//   1. macOS  AppIcon.appiconset(7 张 PNG + Contents.json,Xcode 构建时编译 .icns);
//   2. Windows 多尺寸 app_icon.ico(16/24/32/48/64/128/256,PNG 条目,
//      Windows Vista+ 原生支持;比旧库的单尺寸 256 更完整);
//   3. 主图回写 assets/icon/app_icon.png(1024,Linux 内嵌工具的输入)。
//
// 用法(项目根目录):
//   dart run tool/gen_icons.dart [--src build/icons]
// 通常直接跑一键流水线:./tool/gen_icons.command
//
// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// macOS appiconset 需要的 7 个像素尺寸(Xcode 按 Contents.json 编译)。
const _macSet = <int>[16, 32, 64, 128, 256, 512, 1024];

/// Windows .ico 内嵌的尺寸(升序写入;256 在条目里按 0 编码)。
const _icoSizes = <int>[16, 24, 32, 48, 64, 128, 256];

/// 全部输入尺寸(mac ∪ ico)。
const _allSizes = <int>[16, 24, 32, 48, 64, 128, 256, 512, 1024];

/// Contents.json 的 (逻辑尺寸, 倍率, 像素文件) 映射,顺序与字段
/// 与 flutter_launcher_icons 历史产物保持一致,减少无关 diff。
const _macImages = <(int, String, int)>[
  (16, '1x', 16),
  (16, '2x', 32),
  (32, '1x', 32),
  (32, '2x', 64),
  (128, '1x', 128),
  (128, '2x', 256),
  (256, '1x', 256),
  (256, '2x', 512),
  (512, '1x', 512),
  (512, '2x', 1024),
];

void _fail(String msg) {
  stderr.writeln('✗ $msg');
  exit(1);
}

/// 校验 PNG 签名与 IHDR 实际尺寸,防止渲染端尺寸错位混进来。
void _validatePng(List<int> b, int size, String path) {
  const sig = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  if (b.length < 24) _fail('$path 不是有效的 PNG(过短)');
  for (var i = 0; i < 8; i++) {
    if (b[i] != sig[i]) _fail('$path 不是有效的 PNG(签名不符)');
  }
  final w = (b[16] << 24) | (b[17] << 16) | (b[18] << 8) | b[19];
  final h = (b[20] << 24) | (b[21] << 16) | (b[22] << 8) | b[23];
  if (w != size || h != size) {
    _fail('$path 实际尺寸 ${w}x$h ≠ 预期 ${size}x$size(渲染端尺寸错位)');
  }
}

/// Contents.json:与既有产物的缩进/字段顺序保持一致(Xcode 不挑格式)。
String _contentsJson() {
  final images = <Map<String, String>>[
    for (final (logical, scale, px) in _macImages)
      {
        'size': '${logical}x$logical',
        'idiom': 'mac',
        'filename': 'app_icon_$px.png',
        'scale': scale,
      },
  ];
  return const JsonEncoder.withIndent('    ').convert({
    'info': {'version': 1, 'author': 'xcode'},
    'images': images,
  });
}

/// 组装 ICO:目录 + ICONDIRENTRY×N(小端)+ PNG 条目原样内嵌。
List<int> _buildIco(Map<int, List<int>> blobs) {
  final sizes = blobs.keys.toList()..sort();
  final out = BytesBuilder();

  void u16(int v) => out.add([v & 0xFF, (v >> 8) & 0xFF]);
  void u32(int v) => out.add([
        v & 0xFF,
        (v >> 8) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 24) & 0xFF,
      ]);

  // ICONDIR:保留字 0、类型 1(图标)、条目数。
  u16(0);
  u16(1);
  u16(sizes.length);
  var offset = 6 + 16 * sizes.length;
  for (final s in sizes) {
    // 256 在 ICONDIRENTRY 里按 0 编码;色板数 0、保留字 0。
    final side = s >= 256 ? 0 : s;
    out.add([side, side, 0, 0]);
    u16(1); // planes
    u16(32); // bitCount
    u32(blobs[s]!.length);
    u32(offset);
    offset += blobs[s]!.length;
  }
  for (final s in sizes) {
    out.add(blobs[s]!);
  }
  return out.takeBytes();
}

void main(List<String> args) {
  final root = Directory(Platform.script.toFilePath()).parent.parent.path;
  var srcRel = 'build/icons';
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--src' && i + 1 < args.length) srcRel = args[i + 1];
  }
  final src = Directory('$root/$srcRel');
  if (!src.existsSync()) {
    _fail('未找到 $srcRel(先跑 tool/gen_icons.command 渲染各尺寸 PNG)');
  }

  // 读取 + 校验全部输入尺寸。
  final pngs = <int, List<int>>{};
  for (final s in _allSizes) {
    final f = File('${src.path}/app_icon_$s.png');
    if (!f.existsSync()) {
      _fail('缺少 ${src.path}/app_icon_$s.png(先跑 tool/gen_icons.command)');
    }
    final b = f.readAsBytesSync();
    _validatePng(b, s, f.path);
    pngs[s] = b;
  }

  // 1) macOS appiconset:7 张 PNG + Contents.json。
  final macDir = '$root/macos/Runner/Assets.xcassets/AppIcon.appiconset';
  Directory(macDir).createSync(recursive: true);
  for (final s in _macSet) {
    File('$macDir/app_icon_$s.png').writeAsBytesSync(pngs[s]!);
  }
  final contentsPath = '$macDir/Contents.json';
  File(contentsPath).writeAsStringSync(_contentsJson());

  // 2) Windows 多尺寸 ICO(全部 PNG 条目,Vista+ 原生支持)。
  //    只取 ICO 目标尺寸;512/1024 是 macOS 专用,塞进去只会白白增大体积。
  final icoBlobs = <int, List<int>>{
    for (final s in _icoSizes) s: pngs[s]!,
  };
  final icoPath = '$root/windows/runner/resources/app_icon.ico';
  File(icoPath)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(_buildIco(icoBlobs));

  // 3) 主图回写(Linux 内嵌工具 tool/embed_linux_icon.dart 读它)。
  final masterPath = '$root/assets/icon/app_icon.png';
  File(masterPath).writeAsBytesSync(pngs[1024]!);

  final icoBytes = File(icoPath).lengthSync();
  print('✓ macOS  ${macDir.substring(root.length + 1)}(7 张 PNG + Contents.json)');
  print('✓ Windows ${icoPath.substring(root.length + 1)}'
      '(${_icoSizes.join('/')} 尺寸,$icoBytes 字节)');
  print('✓ 主图    ${masterPath.substring(root.length + 1)} 已回写(1024)');
}
