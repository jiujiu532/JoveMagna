# JoveMagna

多源漫画搜索、在线阅读与高速下载工具。现已统一为 **Go 单二进制服务端 + 内嵌 React 网页前端（2.3.0） + 独立 Android 客户端（`app/`）** 架构。

配置、收藏、阅读进度与个人图鉴数据持久化在 `~/.manga_downloader/`（兼容历史数据，无需迁移）。

## 项目组成

```text
.
├── cmd/jovecomic/     # Go 服务端主入口（内嵌 frontend 构建产物）
├── internal/          # HTTP API、漫画源适配、下载器、缓存、站主鉴权、图鉴/标签/进度、Android 共享内核 (mobilecore)
├── jmgo/              # 内置 JM 来源 Go 模块
├── frontend/          # React + TypeScript + Tailwind CSS (Vite) 前端
├── app/               # 独立 Android 客户端（Flutter + Go FFI 核心）
├── docs/              # 版本说明、站主安全部署与第三方声明
├── Dockerfile         # 三阶段多架构 Docker 构建（Node + Go -> Alpine 单二进制）
└── 启动.bat           # Windows 本地快捷启动脚本（启动 jovecomic.exe）
```

## 核心功能

- **多源发现与检索**：内置 ManhwaClub、MangaRead、MangaDNA、Manga18、Manhwa18CC、Manhwa18Net，并可选启用内置 JM 模块（`--jm --jm-media`）。
- **在线阅读与进度同步**：无刷新条漫/分页阅读器，支持跨端阅读进度同步与冲突保护。
- **个人书架与图鉴**：收藏分组、批量追更、本地标签管理、个人图鉴合并与检索。
- **高速下载**：HTTP/2 多路复用本地下载（SSE 实时速率遥测）与浏览器流式 ZIP 打包下载。
- **站主保护与独立手机端**：支持站主密码鉴权与 HTTPS 反代部署，并提供离线可用的独立 Android 客户端（`app/`）。

## 本地开发与构建

### 1. 构建前端并启动 Go 服务端

依赖：Go 1.25+、Node.js 22+。

```bash
# 构建 React 前端（产物输出至 cmd/jovecomic/dist，供 Go 内嵌）
cd frontend
npm ci
npm run build

# 返回根目录编译并运行 Go 单二进制
cd ..
go build -o jovecomic ./cmd/jovecomic
./jovecomic --host 127.0.0.1 --port 5000 --open
```

Windows 下编译出 `jovecomic.exe` 后可直接运行 `启动.bat`，或参考 [docs/jm-2.3.0.md](docs/jm-2.3.0.md) 启用站主初始化与可选 JM 参数。

### 2. 运行测试

```bash
# Go 主模块
go test ./cmd/... ./internal/...

# 内置 JM 子模块
go -C jmgo test -mod=readonly ./...

# React 前端单测与类型检查
cd frontend && npm test && npx tsc --noEmit
```

### 3. Docker 部署

仓库通过 GitHub Actions 自动构建并推送至 GHCR（`linux/amd64`、`linux/arm64`），默认监听 `0.0.0.0:5000`。因服务端强制对外监听必须使用 HTTPS，请先初始化站主密码再挂载证书启动（或使用宿主机回环反代，详见 [docs/owner-access.md](docs/owner-access.md)）：

```bash
# 1. 首次交互式初始化站主密码
docker run --rm -it \
  -v ./config:/root/.manga_downloader \
  ghcr.io/jiujiu532/jovemagna:latest --owner-init

# 2. 挂载证书与数据目录启动（直连 HTTPS）
docker run -d \
  --name jovemagna \
  -p 5000:5000 \
  -v ./manga:/root/MangaDownloads \
  -v ./config:/root/.manga_downloader \
  -v ./certs:/certs:ro \
  ghcr.io/jiujiu532/jovemagna:latest \
  --tls-cert /certs/fullchain.pem --tls-key /certs/privkey.pem
```

更多说明见：
- [docs/jm-2.3.0.md](docs/jm-2.3.0.md)（2.3.0 单进程与内置 JM 启动指南）
- [docs/owner-access.md](docs/owner-access.md)（站主认证与 HTTPS 云端部署）
- [docs/v2.2.0.md](docs/v2.2.0.md)（个人图鉴、标签与进度同步说明）
- [docs/THIRD_PARTY_NOTICES.md](docs/THIRD_PARTY_NOTICES.md)（第三方组件声明）
