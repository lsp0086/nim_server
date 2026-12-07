# nim_server

NVIDIA NIM 本地代理(Flutter 桌面应用,macOS / Windows / Linux)。

把一堆 NVIDIA API Key(`nvapi-...`)放进私有目录,应用在本地起一个
**OpenAI 兼容的固定地址服务**:任何软件只要填死地址和固定 Key 就能用,
后端除 200 外一律在 Key 池里轮换重试(重试次数 / 间隔 / 是否换 Key 可配,
默认最多 10 次、间隔 1 秒,流式请求重试期间心跳保活),
并自动拉取 NIM 免费模型(Free Endpoint)清单。

## 功能

- **本地代理服务**:对外固定地址 `http://127.0.0.1:8000/v1` + 固定 API Key,
  接口全部 OpenAI 兼容(`/v1/chat/completions`、`/v1/models`、`/v1/embeddings` …),
  支持 SSE 流式透传。
- **Key 池自动轮换**:私有目录加载全部 `nvapi-` Key;
  命中 429 冷却 60s 并立刻换 Key 重试,401/403 冷却 10 分钟,5xx/超时同样轮换;
  每个请求最多尝试 10 次(次数、间隔、是否换 Key 均可在「服务设置」配置)。
- **除 200 外全部重试**:任何非 200 响应与网络异常都会重试到尝试耗尽,
  不再直接返回给客户端;两次尝试之间的间隔可配,流式请求在重试等待期间
  持续发送 SSE 心跳,对话保活不断线。
- **免费模型清单**:每 60 秒自动(或界面手动 / CLI 脚本)拉取
  `build.nvidia.com` 目录中标注 **Free Endpoint**(`nimType` 标签)的模型,
  与上游 `/v1/models` 可调用列表交叉标注,`/v1/models` 返回 `nim_free` 字段。
- **界面**:深色开发者工具风(统一设计规范 `lib/ui/theme.dart` + 共享组件
  `lib/ui/widgets.dart`);服务 / 密钥 / 模型 / 日志四个页签;实时统计请求数、
  重试数、每个 Key 的状态与冷却倒计时、运行日志;输入框支持 Cmd+C/X/V/A
  复制/剪切/粘贴/全选(见下)。
- **快捷键(macOS)**:输入框聚焦时 Cmd+C/X/V/A 由
  `macos/Runner/MainFlutterWindow.swift` 的本地事件监视器兜底
  (Flutter 框架映射表缺失 paste:/copy:/cut:/selectAll:;撤销/重做由 Edit
  菜单承接);纯函数 `editCommand(keyCode:characters:modifiers:)` 有
  `macos/RunnerTests/RunnerTests.swift` 回归覆盖(含 Dvorak/JIS/CapsLock 场景)。

## 快速开始

### 1. 准备 Key 私有目录(仓库不包含任何 Key)

应用按以下顺序自动探测 Key 目录(可在「密钥」页显式修改):

1. `./nim_server_private`(项目内的子目录)
2. `../nim_server_private`(与项目同级,**默认布局,私有仓库放这里**)
3. 打包后的 `.app` 同级目录
4. `~/.nim_server/keys`

```bash
mkdir -p ~/.nim_server/keys
# 或把私有仓库克隆到与本项目同级:git clone <private-repo> nim_server_private
# 私有仓库结构:nim_server_private/nim_keys_300.txt(每行一个 nvapi-xxx)
```

### 2. 运行(界面模式)

```bash
flutter pub get
flutter run -d macos      # 或 windows / linux
```

在「密钥」页确认 Key 目录(默认 `~/.nim_server/keys`),点「启动服务」。

### 3. 无界面模式(服务器 / Docker / CI)

```bash
dart run bin/serve.dart --keys-dir ~/.nim_server/keys --port 8000
```

### 4. 客户端接入(固定地址 + 固定 Key)

| 项 | 值 |
| --- | --- |
| Base URL | `http://127.0.0.1:8000/v1` |
| API Key | `sk-nim300-7f3a9c2e1b4d6f80`(可在界面修改) |

```bash
curl http://127.0.0.1:8000/v1/chat/completions \
  -H "Authorization: Bearer sk-nim300-7f3a9c2e1b4d6f80" \
  -H "Content-Type: application/json" \
  -d '{"model":"moonshotai/kimi-k3.1-pro","messages":[{"role":"user","content":"hi"}]}'
```

### 5. 手动拉取免费模型清单

```bash
dart run bin/fetch_free_models.dart --keys-dir ~/.nim_server/keys
# 结果同时写入 ~/.nim_server/nim_free_models.json
```

### 6. 本地打包(macOS)

```bash
./build_macos.command        # 或双击运行
```

流程:`flutter pub get → analyze → test → build macos --release` →
产物 `dist/nim_server-macos.zip`(含 `nim_server.app`)+ `dist/SHA256SUMS`
→ 清理 `build/` 与 `.dart_tool/` 缓存。`dist/` 已加入 `.gitignore`。
(运行前先退出 flutter run 会话;Flutter 路径会自动探测,也可用
`FLUTTER_BIN` 环境变量指定。)

### 7. 虚拟模型 / Switch(一个模型名切换不同模型)

在「模型」页顶部:**Switch 模型**——给一个别名(默认 `nim-switch`)配两个
目标模型 A/B,拨动开关即在两者间切换;另有别名表可添加任意
`别名 → 真实模型`。代理会把请求体里的 `model` 改写为真实模型再转发
(日志可见 `虚拟模型 nim-switch → xxx`),客户端软件固定填别名即可,
不用改客户端配置就能在程序里换模型。

```bash
# 客户端始终这样请求
curl http://127.0.0.1:8000/v1/chat/completions \
  -H "Authorization: Bearer sk-nim300-7f3a9c2e1b4d6f80" \
  -H "Content-Type: application/json" \
  -d '{"model":"nim-switch","messages":[{"role":"user","content":"hi"}]}'
```

`GET /local/virtual-models` 可查看当前生效的虚拟模型表。

### 8. CI(github.com/lsp0086/nim_server)

`.github/workflows/ci.yml`:push / PR / 每周定时触发 `analyze + 单测`;
`smoke` job 用 `secrets.PRIVATE_REPO_TOKEN` 检出私有 Key 仓库
(`lsp0086/nim_server_private`),无界面启动服务并跑 `.github/scripts/smoke.sh`
(鉴权 → `/v1/models` 免费标注 → 对话),日志脱敏后作为 artifact 上传;
另有 macOS / Linux / Windows debug 构建矩阵。

## 接口

| 端点 | 说明 |
| --- | --- |
| `POST /v1/chat/completions` 等 | 透传上游,OpenAI 兼容,`stream:true` 走 SSE 透传 |
| `GET /v1/models` | 上游模型列表,附带 `nim_free`(是否 Free Endpoint) |
| `GET /local/stats` | 请求统计 + Key 池状态 |
| `GET /local/free-models` | 免费模型 id 列表 |
| `GET /health` | 健康检查(免鉴权) |

所有 `/v1/*` 与 `/local/*` 需要 `Authorization: Bearer <固定Key>`。

## 免费模型是怎么判定的

- 上游 `https://integrate.api.nvidia.com/v1/models` 只返回"当前可调用"的模型,
  **没有**免费/价格参数(实测 `?free=true` 等参数无效)。
- 权威的免费标记在 `build.nvidia.com` 模型目录里:标签 `nimType = "Free Endpoint"`。
  本项目直接解析目录页 SSR 数据中的 `__next_f` payload(按名称归一化匹配,
  `nemotron-3_5-embed-8b` ≡ `nemotron-3.5-embed-8b`),与可调用列表取交集。
- 交叉验证示例(2026-12-05):可调用 31 个,其中 19 个标注免费。

## 应用图标(全平台)

- **设计源**:`assets/icon/app_icon.svg` —— 深色圆角底 + NVIDIA 绿"N",
  绿色斜笔象征代理流量通道,配色取自 `lib/ui/theme.dart`。
- **主图**:`assets/icon/app_icon.png`(1024×1024,自 SVG 栅格化,
  macOS/Windows/Linux 全部由它生成)。

换图标的完整流程:

```bash
# 1. 编辑 assets/icon/app_icon.svg,栅格化为主图(任选其一):
python3 -c "import cairosvg; cairosvg.svg2png(url='assets/icon/app_icon.svg', write_to='assets/icon/app_icon.png', output_width=1024, output_height=1024)"
#    —— 或直接用设计工具(Figma/Illustrator)导出 1024 PNG 覆盖主图

# 2. macOS + Windows
dart run flutter_launcher_icons

# 3. Linux(自动内嵌,至此全部平台完成)
dart run tool/embed_linux_icon.dart
```

说明:

- `flutter_launcher_icons`(0.13/0.14 实测)**不支持 Linux**;它留给 Linux 的
  手工活(往 `my_application.cc` 贴 PNG C 数组、或手写 GResource/CMake 规则)
  由 `tool/embed_linux_icon.dart` 自动完成:生成
  `linux/runner/resources/app_icon.h`,并**幂等**接线
  `my_application.cc`(include + `gtk_window_set_icon`,`[app-icon:*]` 标记,
  重复执行 / 更换图标都不会重复插入)。
- 图标以 C 数组内嵌进可执行文件:不依赖运行时路径推导,不依赖构建机上的
  glib 工具链,构建树 / 安装后行为一致(代价:可执行文件约 +100KB)。
- Windows 侧由库生成 256×256 单尺寸 `.ico`(Windows 会自行缩放,显示无差异)。
- **复用到新项目**:复制 `assets/icon/`、`tool/embed_linux_icon.dart` 与
  pubspec.yaml 中的 `flutter_launcher_icons:` 配置段,重跑上面第 2、3 步即可,
  Linux 端不再需要任何手工声明。

## 项目结构

```
lib/
  core/            # 纯 Dart 内核(CLI 可复用,不依赖 Flutter)
    app_paths.dart      # ~/.nim_server 数据目录
    config_store.dart   # 配置持久化(默认端口/地址/固定Key/Key目录)
    key_pool.dart       # Key 池:加载、轮换、冷却、统计
    nim_catalog.dart    # 官网目录解析(nimType)+ 免费模型合并
    nim_upstream.dart   # 上游客户端:重试/换Key/流式
    proxy_server.dart   # dart:io HttpServer:鉴权、路由、SSE 透传
  services/app_controller.dart  # 应用中枢 + 60s 定时刷新
  ui/              # Flutter 界面:服务/密钥/模型/日志
bin/serve.dart             # 无界面模式
bin/fetch_free_models.dart # 手动拉取免费模型脚本
tool/embed_linux_icon.dart # Linux 图标自动内嵌接线(见「应用图标」)
assets/icon/               # 应用图标设计源(SVG)+ 主图 PNG
test/                     # 核心逻辑单元测试
```

## 开源与安全

- 本仓库**不包含任何 NVIDIA API Key**;Key 私有目录已在 `.gitignore` 排除。
- 用户数据(`~/.nim_server/`)包含配置与日志,同样不属于仓库内容。
- 仅供学习/自有账户使用,请遵守 NVIDIA API Trial Terms of Service。

触发条件	处理	代码位置
429 限流	标记 Key 冷却，始终强制换 Key 重试	nim_upstream.dart#L146-L149
401/403 鉴权失败	标记 Key 冷却，按设置换 Key 重试(默认换)	nim_upstream.dart#L150-L153
5xx / 超时 / 网络错误	按设置换 Key 重试(默认换)	nim_upstream.dart#L154-L189
其他 4xx(含 422)	同样重试到耗尽，不再直接返回	nim_upstream.dart#L158-L163