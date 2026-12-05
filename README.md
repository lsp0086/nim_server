# nim_server

NVIDIA NIM 本地代理(Flutter 桌面应用,macOS / Windows / Linux)。

把一堆 NVIDIA API Key(`nvapi-...`)放进私有目录,应用在本地起一个
**OpenAI 兼容的固定地址服务**:任何软件只要填死地址和固定 Key 就能用,
后端自动在 Key 池里轮换重试(429 限流 / 401 失效 / 5xx / 超时即换 Key,
默认最多重试 10 次),并自动拉取 NIM 免费模型(Free Endpoint)清单。

## 功能

- **本地代理服务**:对外固定地址 `http://127.0.0.1:8000/v1` + 固定 API Key,
  接口全部 OpenAI 兼容(`/v1/chat/completions`、`/v1/models`、`/v1/embeddings` …),
  支持 SSE 流式透传。
- **Key 池自动轮换**:私有目录加载全部 `nvapi-` Key;
  命中 429 冷却 60s 并立刻换 Key 重试,401/403 冷却 10 分钟,5xx/超时同样轮换;
  每个请求最多尝试 10 次(可配置)。
- **免费模型清单**:每 60 秒自动(或界面手动 / CLI 脚本)拉取
  `build.nvidia.com` 目录中标注 **Free Endpoint**(`nimType` 标签)的模型,
  与上游 `/v1/models` 可调用列表交叉标注,`/v1/models` 返回 `nim_free` 字段。
- **界面**:服务 / 密钥 / 模型 / 日志四个页签;实时统计请求数、重试数、
  每个 Key 的状态与冷却倒计时、运行日志。

## 快速开始

### 1. 准备 Key 私有目录(仓库不包含任何 Key)

```bash
mkdir -p ~/.nim_server/keys
# 把你的私有 key 文件(每行一个 nvapi-xxx,*.txt)放进该目录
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
test/                     # 核心逻辑单元测试
```

## 开源与安全

- 本仓库**不包含任何 NVIDIA API Key**;Key 私有目录已在 `.gitignore` 排除。
- 用户数据(`~/.nim_server/`)包含配置与日志,同样不属于仓库内容。
- 仅供学习/自有账户使用,请遵守 NVIDIA API Trial Terms of Service。