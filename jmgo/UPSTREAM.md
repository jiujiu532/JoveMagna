# 上游对照与维护记录

本轮对照日期：2026-12-15。版本号指固定快照，不表示上游当前最新版。

- **G**：[HayaseYuukaDaemon/jmapi-go v0.1.0](https://github.com/HayaseYuukaDaemon/jmapi-go/tree/57017b12b7e5a857fd20f16fbb4574c12222b498)，提交 `57017b12b7e5a857fd20f16fbb4574c12222b498`，初始技术参考。
- **P**：[hect0x7/JMComic-Crawler-Python 2.7.16](https://github.com/hect0x7/JMComic-Crawler-Python/tree/47daf94d99d72342b33267940b43395861767d24)，提交 `47daf94d99d72342b33267940b43395861767d24`，后续行为对照。重点阅读 `jm_client_interface.py`、`jm_client_impl.py`、`jm_toolkit.py`、`jm_entity.py`、`jm_config.py` 和签到样本。

两者均保留[许可原文](THIRD_PARTY_NOTICES.md)。本模块不引入它们的包、运行时或整仓代码。下表每一行均对应上述日期；“合成”指本模块自有样本，不是实时上游测试。

| 上游与行为 | 0.1.0 处理 | 主要离线断言 | 验证状态 |
| --- | --- | --- | --- |
| G 目录参数、P 搜索和作品页 | 自有类型；搜索与编号分开，兼容新旧卡片和同源精确命中；作者、角色、原作与标签分开 | `TestCatalogQuery`、`TestCatalogAlbum`、`TestCatalogPublicFlow` | 合成，实站未验 |
| G/P 列表、周选与章节 | 周选只取当前页；每页最多补查一部，缺项标记部分成功；按话序排序，不猜单话 | `TestCatalogPartialListing`、`TestCatalogWeeklyAndLegacy`、`TestCatalogIdentityAndChapters` | 合成，实站未验 |
| G/P 来源限制及缓存 | 不执行动态脚本；限制提示从主作品和卡片读取；调用者可选内存缓存，使用隔离的来源快照 | `TestCatalogRestricted`、`TestCatalogCardRestricted`、`TestCatalogCacheIsolation` | 合成，实站未验 |
| G 图片模型与默认时间参数、P 公开图床 | 独立清单，不引入缺省时间戳。仅原实例可读取经章节归属确认的页 | `TestMediaPagesVersion`、`TestMediaManifestValidation`、`TestMediaBinding` | 合成，实站未验 |
| G 静态图布局、P 图片处理 | 自行验证格式、尺寸和行序；不需排版则保留原字节，排版后输出 PNG | `TestMediaSingleAndRenderOrder`、`TestMediaLayoutThresholds`、`TestMediaContainers`、`TestMediaGIFBudget` | 合成，实站未验 |
| G 重试默认值、P 网页登录 | 不继承重试器；每次登录使用独立内存容器，禁止自动跳转；上下文取消与超时可判定 | `TestClientTransportErrors`、`TestSessionLoginNoReplay`、`TestSessionIndependentLogins` | 合成，真实登录未验 |
| P 活动日历及 `test_jm_checkin.py` | UTC+8；核对日期、活动、进度和结果。未知不试签 | `TestDailyCalendar`、`TestSessionDailyConfirmation`、`TestSessionDailyMidnight` | 合成，真实写入未验 |
| P 收藏及分组 | 仅分页读取与按目标增减；禁用或矛盾按钮不是未收藏，写后复查身份 | `TestSessionFavorites`、`TestSessionChangedDuringFavorite`、`TestSessionInterruptedWrite` | 合成，真实读写未验 |
| P 评论与回复 | 只读首屏，归属不明不可回复；成功需确认新增编号、作者、作品、正文和父评论 | `TestSessionCommentAndReply`、`TestSessionCommentNeedsReceiptAndOwner` | 合成，真实读写未验 |
| G 下载器、P 下载器和插件 | 不承接下载调度、持久化、自动批处理、收藏夹管理或私有移动接口 | 仅 `Pages`、`ReadImage` 交付给调用者 | 未实现上述扩展，不宣称对齐 |

本地兼容补充（同日，合成测试，未做实站验证）：`TestCatalogPartialCauses` 区分补查超时、损坏编号与非作品节点；`TestSessionConflictingHeaders` 检查互相冲突的身份；`TestClientCancelBeforeHeaders` 检查取消优先；`TestMediaShortBody` 与 `TestMediaContainers` 检查残片可识别且不在库内重取。

## 下次跟进

1. 固定新的 P 提交与日期，核对 G 是否有相关改动。先核实许可和使用范围，再按上表能力逐项记录新增、变化或不适用；不自动合入上游。
2. 为变更先添加不含真人信息、真实内容或会话的最小合成样本，验证旧版差异后修改对应实现。若不能确认开放状态，保持不可用或未知。
3. 独立执行 `go test -mod=readonly ./...`、`go vet -mod=readonly ./...`、`go mod tidy -diff`，检查 `go mod graph` 与 `go list -deps -test ./...`。再将模块复制至新目录，从独立消费模块运行示例并复验调用方契约。
4. 同步 `Version`、本表、变更记录和第三方声明。实站读、本人登录、公开写入须分开获准与记录，不用离线结果替代。
