# JM 本机提供方协议 v1（旧回环兼容）

**2.3.0 首选内置 Go**：运行 `jovecomic --jm --jm-media` 即可，无需本协议的监听、Java 或通信密钥。见[单进程说明](../../docs/jm-2.3.0.md)。下文的未配置、网络路径与通信密钥仅适用于未选择 `--jm` 的兼容模式。两种模式共用 `/api/jm/*`、作品及章节标识。原生模式下 `/api/jm/album` 的 `comments_unavailable:true` 表示评论读取失败，区别于无评论。

这是 jovecomic 与**获准、由站主部署的本机服务**之间的协议，不是 JM 官方接口。2.2.1 起提供配套的 [Java SDK 进程](../../docs/jm-2.2.1.md)，不包含真实账号或内容许可。公开目录、原图的阅读与下载、关联本人身份、读取收藏、各类写入都需分别获准，不能从一项权限推定另一项。回环验证不等同于实站验证。

## 接入与边界

- 不配置 `--jm-provider` 时不注册第七源，本站 `GET /api/jm/status` 返回 `enabled:false,state:"disabled"`，其余有效请求返回 503。配置示例：`--jm-provider http://127.0.0.1:8765`。只接受 HTTP(S) 回环 IP，可带干净路径前缀；`localhost` 固定为 `127.0.0.1`，HTTPS 须有该 IP 的可信证书。不接受用户信息、查询、片段、转义或相对路径。配置中不要写 `/v1`，程序自行追加。
- 配套 JVM 服务必须使用 `--jm-provider-key-file PATH`，启动前用 `jm-provider --init-key PATH` 在站主私有目录独占生成一次。Go 在 JSON 与严格限定的本机媒体请求上携带 `Authorization: Bearer <64 位小写十六进制>`。这是两个本机进程间的专用授权，和 JM 账号、本站登录均无关。旧版不要求本机密钥的第三方提供方可继续仅用地址配置，显式指定无效密钥文件时拒绝启动。不要向客户端、业务配置或日志写入密钥。
- 下文均为 **Go → 提供方**，路径相对于配置地址。提供方只监听回环，限制为本站专用；应自行保障本机访问权限，不能将回环或 `epoch` 当作授权。本站前端和 APK 只用受站主身份保护的 `/api/...`，不直连提供方。没有交换口令、Cookie、签名或登录材料的接口。不要在任何返回值或日志中放这些材料。
- JSON 请求独立直连，无代理、Cookie 容器或跳转；每次超时 8 秒。使用 UTF-8 `application/json`，成功为 **HTTP 200**，单个响应最多 2 MiB。GET 只读，禁止用读请求触发远端动作。空列表用 `[]`，未知布尔值用 `null`。下列示例均为合成数据。
- `id`、`chapter_id` 为 1–32 位 ASCII 十进制正整数字符串，归一时去掉前导零。作品标识 `https://jmcomic.invalid/album/12`，章节标识 `https://jmcomic.invalid/album/12/chapter/91`，只用于本站定位，绝不作为外部链接。系列号、同名条目、相关推荐不代表同一作品或章节。`epoch`、`operation_id`、收藏夹 ID 和评论 ID 为 `[A-Za-z0-9._:-]{1,128}`，均为非秘密标识。

## 能力、身份与回执

`GET /v1/status` 是能力声明与身份的权威快照。例如：

```json
{"state":"linked","account":"模拟账号","epoch":"binding-2","checked_in":false,"capabilities":["search","popular","latest","detail","chapters","images","album","category","tag","ranking","weekly","id","link","unlink","checkin","comment","reply","favorite","unfavorite","favorites"]}
```

- `state` 为 `unlinked`、`linked`、`expired` 或 `unavailable`。正常状态必须有 `epoch` 和 `capabilities`（可以为空数组）。`linked` 仅表示此前已明确批准的关联，`account` 必须是可辨识的非空显示名。未关联时可给出候选账号显示名，不得自动关联。`checked_in` 是提供方当地业务日的已确认状态，仅已关联时有效。不可达、无效快照或 `unavailable` 对客户端统一为 `enabled:true,state:"unavailable"`，无身份、能力或已知签到状态。
- 提供方每次关联、断开、换人、过期或恢复时换用**从未使用过**的新 `epoch`。本人身份和当前关联由提供方维护；本站依据代次、状态和显示名分配另一枚内存代次给客户端。设备共用本站代次，本站重启、关联变化、单代操作记录达 4096 条后旧代次和预览全部失效。退出本站某台设备不是断开 JM。
- 仅列出获准能力；公开目录各项直接请求对应接口，不依赖每次读取账号。提供方必须独立校验目标和权限，未支持的能力返回 501，不能假造空成功。读取收藏、导入和所有写操作都会先核对快照。提供方须在操作时**原子校验**当前代次、能力和目标，不能仅依赖此前的状态查询。

唯一写请求 `POST /v1/action`，请求体为确认过的动作，用提供方的 `epoch`，不传本站身份。例如：

```json
{"action":"reply","epoch":"binding-2","operation_id":"device-op-7","id":"12","text":"合成回复","reply_to":"comment-1"}
```

| `action` | 另需字段及前提 |
| --- | --- |
| `link` | 仅未关联或过期；只关联提供方已获得本人批准的身份 |
| `unlink` | 仅已关联或过期；不删除本站书架或进度 |
| `checkin` | 仅已关联且 `checked_in:false` |
| `favorite` / `unfavorite` | 已关联；`id`，明确加入 / 取消，不是翻转 |
| `comment` | 已关联；`id,text` |
| `reply` | 已关联；`id,text,reply_to`，提供方须核实评论属于目标作品 |

评论去首尾空白后非空、至多 8192 UTF-8 字节。每次用户确认生成唯一 `operation_id`。提供方应按代次和操作号去重、拒绝同号不同内容，**仅在实际生效后**返回以下回执；`operation_id` 必须一致，`epoch` 是操作后的代次（`link/unlink` 必须换代，其余保持不变）：

```json
{"ok":true,"operation_id":"device-op-7","epoch":"binding-2"}
```

本站对同代同号的重复请求保留原结果，包括不确定结果；另对 30 秒内换号的相同评论或回复拦截重复点击。不在后台排队，不自动重发。提供方拒绝时用 400/422（拒绝）、401/403/409（身份或代次冲突）、404/405/501（不支持）；其余非 200、超时、中断或不匹配的回执都按**结果待核实**处理，不得让客户端误以为已经成功。本站只返回本地错误 `{ "error": "..." }`，提供方的 401 不会让站主退出。

## 公开发现、目录和正文

- `GET /v1/browse?kind=ranking&q=&period=week&page=1` → `{"items":[{"id":"12","title":"合成作品","cover":"cover-12.webp","tags":["来源标签"]}]}`。`kind` 为统一来源 `search|popular|latest` 或专区 `category|tag|ranking|weekly|id`。`page` 从 1 起。`q` 为 URL 编码关键词、分类、标签或编号，至多 1024 UTF-8 字节。纯数字的普通搜索仍走 `search`，仅 `id` 必须精确命中指定编号。专区 `period` 为 `day|week|month|all`，默认 `week`；通用列表不发送此字段。列表作品需 `id,title`，可缺 `cover,tags`。来源标签不能冒充官方标签。
- `GET /v1/detail?id=12` → `{"id":"12","title":"合成作品","description":"简介","cover":"cover-12.webp","tags":["来源标签"]}`。字段与列表同义，可补充详情。配套服务仅开放目录或作品不符合公开媒体条件时加 `media_disabled:true`；Go 将它传给双端的 `info`。未提供该字段时兼容旧版；具体章节仍可能因媒体权限或格式不支持返回 422 或 501。
- `GET /v1/chapters?id=12` → `{"id":"12","chapters":[{"id":"91","title":"第 1 章","date":"2026-12-15T00:00:00Z"}]}`。按阅读正序给出完整非空目录，`date` 可省略。单话也提供明确章节，不推断章节号。不得混入相关推荐。
- `GET /v1/images?id=12&chapter_id=91` → `{"id":"12","chapter_id":"91","images":["91-p1.png","91-p2.png"]}`。仅提供获准阅读和下载的正常原图，按页序返回完整非空、不重复的资源键。错误编号、无效键或重复页使整份清单失败，不交付部分章节。
- `GET /v1/media/<key>` 返回完整图片原始字节，HTTP 200、真实图片类型，不得跳转、要求额外登录、返回占位图或混入广告。封面和正文键均为 `[A-Za-z0-9][A-Za-z0-9._-]{0,255}`，不接受任意资源 URL。内容变化须换键；资源必须与账号无关、允许本站缓存，不得含私有授权参数。本站阅读、封面、落盘和 ZIP 共用受限的回环图片通道，直连当前提供方，不跟随跳转，不走外部代理。
- `GET /v1/album?id=12` → `{"id":"12","authors":["作者"],"characters":["角色"],"originals":["原作"],"tags":["标签"],"categories":["分类"],"comments":[{"id":"comment-1","author":"读者","text":"合成评论"}],"favorited":false,"epoch":"binding-2"}`。各维度独立。只有当前关联账号且代次相符时 `favorited` 才能是布尔值，否则本站返回 `null`。此字段与本站书架无关。

## 收藏列表与本站单向导入

`GET /v1/favorites?folder=f&page=1&epoch=binding-2`（`folder=` 表示全部）返回所选页、完整可选收藏夹列表和与请求一致的当前提供方代次：

```json
{"epoch":"binding-2","folders":[{"id":"f","name":"样本夹"}],"items":[{"id":"12","title":"合成作品"},{"state":"review","id":"13"},{"state":"unavailable"}]}
```

普通作品格式同 `browse`，`state` 可省略或为 `available`。`unavailable` 计不可用；`review`、缺编号、缺标题或无法确认的条目计待核对；其余按规范编号去重；导入预览和确认还会复核本站书架中本人已确认的同作关联。收藏列表只展示可确定的作品。没有向提供方写入书架、进度或导入的接口。

本站 `POST /api/jm/import` 请求 `{"action":"preview","epoch":"本站代次","folder":"f","group":"待看","page":1}`，`group` 必须是已有分组。返回 `{preview_id,added,duplicate,review,unavailable,items}`，`items` 为待新增快照。确认时仅将 `action` 改为 `confirm` 并加上同一 `preview_id`；再次核对身份和分组，消费原快照，不重新获取不同的一页。`items` 保持预览快照，计数按追加时实际去重结果调整。最多保存 8 份内存预览，5 分钟内一次有效；不确认则不写入。通用来源同步入口不可代替预览。若本站写盘失败，返回 HTTP 500，书架回滚并保留尚未过期的预览；不把本机错误记为远端作品不可用。

本地验证：`go test -mod=readonly ./internal/jm`、`go test -mod=readonly ./internal/api -run '^TestJM'`。均只使用合成回环服务和临时目录，不证明第三方渠道已经获准或接通。
