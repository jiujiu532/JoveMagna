# JMGo 0.1.0

独立 Go 模块，提供 JM 公开网页目录、获准的图片读取与本人账号操作。只依赖 Go 1.25+、goquery、x/image 及相应传递依赖，不需要旧 Go SDK、Java、Python、外部服务进程或本地数据库。仅在获得授权的范围使用。遇到验证、权限限制、来源不可用或无法确认的响应时停止，不尝试绕过。

`jmgo.invalid/jmgo` 是建仓前的临时模块路径，不是发布地址。0.1.0 是源码版本，并非已经发布的远程标签。当前结果来自离线合成测试，未验证真实来源的连通性、页面结构、个人登录或写入。

## 先跑通离线示例

进入包含本文件的目录。初次编译需要已有 Go 依赖缓存或按 `go.sum` 获取公开依赖；测试和示例本身不访问外站。

```powershell
go test -mod=readonly -count=1 ./...
go vet -mod=readonly ./...
go run -mod=readonly ./examples/offline
```

预期输出：`JM12 合成作品 · 第1话 出发 (91)`。[示例源码](examples/offline/main.go) 只使用公共 API，通过 `Options.Transport` 注入固定响应。更多样本在各 `*_test.go` 中。查看签名：`go doc -all .`。

已有项目临时接入时，将本目录完整复制到消费方根目录的 `jmgo/`，在**消费方**的 `go.mod` 中加入：

```go
require jmgo.invalid/jmgo v0.0.0
replace jmgo.invalid/jmgo => ./jmgo
```

在消费方导入 `"jmgo.invalid/jmgo"` 后运行 `go mod tidy`。`v0.0.0` 只是本地引用占位，不要直接用这个临时路径执行 `go get`。独立模块没有 `replace`，也不要求 `go.work`。父模块的 `go test ./...` 不会进入本目录，须单独测试。

## 使用方式

仅构造客户端不会发请求。`Options{}` 可读公开目录和评论，不打开图片或远端业务写入。以下函数体片段假定已有 `ctx context.Context`；生产调用自行设定总截止时间。

```go
c, err := jmgo.NewClient(jmgo.Options{Media: true})
if err != nil { return err }
defer c.CloseIdleConnections()

album, err := c.Album(ctx, "12")
if err != nil { return err }
if album.Restricted || len(album.Episodes) == 0 { return jmgo.ErrUnsupported }
pages, err := c.Pages(ctx, album, album.Episodes[0].PhotoID)
if err != nil { return err }
for _, page := range pages {
    data, err := c.ReadImage(ctx, page)
    if err != nil { return err }
    // 由消费方按原页码展示或保存。不要按来源文件名猜交付格式。
    fmt.Println(page.Index(), page.Extension(), page.Version(), len(data))
}
return nil
```

- `Search(ctx, keyword, page)` 始终按关键词搜索，数字亦然。`Browse(ctx, Query{Kind: "id", Text: "12"})` 按编号直查。其他 `Kind`：`search`、`popular`、`latest`、`category`、`tag`、`ranking`、`weekly`。`Text` 最多 1024 字节；例如分类 `同人`、`韩漫`、`短篇`，空分类或标签表示全部。`Period` 可选 `day/week/month/all`，榜单默认周榜。页码从 1 起，目录页码 0 等价于 1；周选和编号直查的后续页为空。
- `Album(ctx, id)` 要求正整数编号字符串。`Episodes` 按来源话序排序，`PhotoID` 是章节标识。无可信目录时保留作品信息，不猜单话。可通过 `Options.CacheAlbum` 注入调用方的内存缓存：按客户端隔离，传入的 `fetch` 只缓存成功结果，保留原快照，不能序列化再还原；缓存须支持并发和取消。默认无缓存。
- `Pages` 仅接受原客户端的作品快照；`ReadImage` 仅接受同一客户端签发的页。修改公开字段不会改变请求归属。`Version()` 是整章清单的 32 位十六进制摘要，不是像素校验和；更新后需重取该章清单。`Cover(ctx, id)` 按编号取公开 JPEG 封面。不接收任意 URL。
- HTML 与账号响应最多 2 MiB，图片输入、输出各最多 32 MiB。每章最多 4096 页；单张解码上限 16,777,216 像素，GIF 还限制合计帧像素及 4096 帧。普通 JPEG、PNG、静态 WebP 和 GIF 经校验保留原字节，需重新排列的静态图交付 PNG；不支持动画 WebP。最多两次并发解码。网页单请求超时 8 秒，图片 25 秒。

## 本人会话

`c.Login(ctx, username, passwordBytes)` 仅在明确调用时提交一次本人登录，成功返回独立 `*Session`。口令由调用者安全提供并及时清理，不写入参数、文件、日志或源代码。请 `defer session.Close()`；关闭只丢弃内存会话，包括浅拷贝，不发送登出请求。`Username()` 返回上次核实的名称；`Verify(ctx)` 重新核实。匿名读取不携带账号信息。

| 方法 | 约束 |
| --- | --- |
| `c.Comments(ctx, id)` | 公开评论首屏。`ReplyDisabled` 表示未能确认作品归属，只展示。 |
| `session.Favorites(ctx, folder, page)` | `folder` 为 `""` 表示全部，页码从 1 起；`review` 条目须人工复核，不能当作完整记录。 |
| `session.Favorited(ctx, id)`、`session.CheckedIn(ctx)` | 返回 `*bool`，`nil` 代表未知而非 `false`。签到按 UTC+8 活动日。 |
| `session.SetFavorite(ctx, id, want)` | 分别要求 `favorite` 或 `unfavorite`；已是目标状态不再提交，返回 `ErrRejected`。 |
| `session.Checkin(ctx)` | 要求 `checkin`；今日已签或不能确认时不提交。 |
| `session.PostComment(ctx, id, text, replyTo)` | 空 `replyTo` 要求 `comment`，否则要求 `reply` 且需核实父评论。 |

写动作由 `Options.AllowWrite` 逐项启用，例如 `[]string{"favorite"}` 不开放取消收藏。`Allows` 只说明配置，不证明身份有效。应用须自行征得逐次确认、处理操作号去重和持久化；SDK 不自动重试、排队补发或替用户选择身份。自定义 `Transport` 是受信代码，不得自行重放请求、携带其他身份或记录私人材料。

## 错误处理

使用 `errors.Is`。**先判断 `ErrUnknown`**：发送后中断可能还匹配 `context.Canceled` 或 `context.DeadlineExceeded`，请先人工核实结果，不要自动重发。`ErrPartialListing` 会同时返回可展示的卡片，不要把该页当作完整结果缓存。`ErrInvalid` 为参数无效，`ErrUnsupported` 为未开放，`ErrIdentity` 为身份已失效，`ErrCheckin` 为已签或状态不能核实，`ErrRejected` 为动作或目标不被接受，`ErrUnavailable` 为无法读取可信结果。其中特定的 `ErrBrokenImage` 表示图片读取截断或检测到损坏，消费方可在预算内重取该页；不要对所有不可用响应一概重试。临时失联不等同于身份失效；身份标识互相冲突时停止操作，等待重新核实。

## 迁仓与维护

只迁出本目录，保留 `go.mod`、`go.sum`、示例、测试与[第三方声明](THIRD_PARTY_NOTICES.md)。建仓并确定正式路径后，替换模块声明、示例和消费方导入路径；发布经确认的版本后再移除消费方的本地 `replace`，在两个模块分别执行 `go mod tidy`、测试与 `go vet`。对外发布许可须由维护者另行决定。

参阅[变更记录](CHANGELOG.md)和[上游对照表](UPSTREAM.md)。
