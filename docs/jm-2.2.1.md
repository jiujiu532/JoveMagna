# jovecomic 2.2.1 · JM 接入与使用

本次提供 Go 服务端（已内嵌 React）、Flutter 调试 APK 和同机可选的 `jm-provider`。提供方使用 `JMComic-Api-Java v1.1.13` 的 JVM 版公开接口。Web 和手机共用本站关联，不在手机安装 Java。未启用时 Go 仍独立提供六源。**不要使用旧的 2.2.0 EXE 启动本次配套组件。**

## Windows 首次启动

只在已获准的服务及内容范围使用。以下命令在 PowerShell 中运行，两个终端均从本次交付目录开始，使用相同的普通系统用户。启动前先停旧服务并备份私人数据，勿让两个版本同时写入。云端只开放本站可信 HTTPS，提供方始终监听同机 `127.0.0.1`，不要把 8765 或明文 5000 暴露到外部。

1. 安装包内已有 `jm-provider` 目录。若只单独取了 `jm-provider-2.2.1.zip`，先在全新空目录展开，使 `jm-provider` 与 `jovecomic.exe` 同级。需要 Java 17 或更高版本（本机验证 JDK 21），不需要运行参考 App 或安装 Gradle。以下自检不接触 JM：

```powershell
.\jovecomic.exe --version
.\jm-provider\bin\jm-provider.bat --check
# 以下只做一次。已有站主的跳过第一行，已有通信密钥的跳过第二行。
.\jovecomic.exe --owner-init
.\jm-provider\bin\jm-provider.bat --init-key "$HOME\.jove-jm.key"
```

密钥为随机生成的本机通信材料，不是站主密码或 JM 登录材料。请保存在仅运行本站的账号可读的位置，不得上传、放进项目、URL 或手机，初始化不会覆盖已存在的文件。

2. **终端一**启动提供方。仅启动带 `--serve` 的命令才会初始化网络客户端。以下选一种运行，不要同时启动：

```powershell
# 仅公开目录、资料与讨论，不登录、不提供正文
.\jm-provider\bin\jm-provider.bat --serve --key-file "$HOME\.jove-jm.key"

# 获准时启用公开图片及本人关联，账号操作默认为只读
.\jm-provider\bin\jm-provider.bat --serve --key-file "$HOME\.jove-jm.key" --media --login

# 只有分别获准时才指定对应的写能力；示例只允许手动签到
.\jm-provider\bin\jm-provider.bat --serve --key-file "$HOME\.jove-jm.key" --media --login --allow-write checkin
```

`--login` 在提供方所在主机的交互终端提示输入本人 JM 账号和口令。口令不回显，不作为命令行参数，也不保存到磁盘。非交互终端不会接受明文替代方案。未关联前仅准备账号，站内不能以该账号操作。需要发评、回复、加收藏、取消收藏时在 `--allow-write` 后按需填写 `checkin,comment,reply,favorite,unfavorite` 中的子集，逗号分隔、不含空格。不指定就不会开放任何远端写操作。`--media` 与登录独立，不启用时仍可浏览目录和管理书架。

3. 看到提供方监听提示后，**终端二**启动本站：

```powershell
.\jovecomic.exe --jm-provider http://127.0.0.1:8765 --jm-provider-key-file "$HOME\.jove-jm.key"
```

本机访问 `http://127.0.0.1:5000/`；手机填本站 HTTPS 根地址，不能填提供方地址。手机上的回环地址指手机自己。若提供方用 `--port` 改端口，Go 的地址要对应修改，不追加 `/v1`。远程使用需保留原有 `--tls-cert` 与 `--tls-key` 或同机 `--behind-tls-proxy` 配置。没有 JM 使用许可时不要启动提供方，Go 直接不带这两个 JM 参数启动即可。

## 站内操作

- JM 专区可按编号、分类、标签、周期排行或每周推荐查找，通用搜索也会查第七源。周选每页对应一期。分类名或代码须为 SDK 支持的分类；标签按关键词查找。书库使用同一作品编号。分类、标签、原作、作者与角色分开，来源标签不作为官网校对结果。
- 在服务器用 `--login` 登录后，到 Web 或 App 的 JM 专区刷新，核对显示的账号，点「关联 JM」并确认。另一台设备刷新后看到相同的身份。断开时所有设备失去该关联，服务器重启、失效或断开后如要再关联，先在服务器重新启动提供方并登录，再在任一设备确认。退出本站一台设备不等于断开 JM。
- 「我的书架」与「JM 收藏」独立。手动导入须先预览，选好本站分组后确认；只会追加本站，绝不双向删除。签到、收藏、评论和回复须分别点击确认，离线不排队。SDK 只有收藏切换接口，提交前后必须能查证状态，最多核对前四页；未能排除已收藏时不执行。不要同时在其他客户端改变同一收藏。评论和回复核对作品第一页的新记录，回执不确定时先自行核实，不要重复提交。
- 只支持已获准、无付费标记、可公开缓存且不需要额外转换的正常原图。仅公开目录模式、受限资源或不支持的图片返回不可用，不以缺页包交付；有目录不代表正文可用。已下载到手机且校验完成的章节仍可离线阅读。

## 验证与限制

`--check` 通过真实 SDK 解析合成搜索数据；单元测试和 Go ↔ JVM 双进程回环测试覆盖应用层，外站 I/O 为合成输入。未访问真实 JM、未代登录或提交账号动作、未在云机或 Android 真机实测。开源许可证不代表已获得第三方服务许可。APK 为 Debug 自用版。若站点要求未支持的验证或拒绝请求，不应尝试绕过。

重新构建提供方需要 Gradle 9.5.0 和 JDK 21。工程只从 Maven Central 解析锁定依赖；预先备好缓存后可用下面的离线命令。在 Windows 上使用新的英文短路径输出，避免 Gradle 在含中文路径下的测试类加载问题。以下均从源码根目录执行，Go 全量构建前按前版步骤构建 Web；不要对生产数据运行测试。

```powershell
$out = Join-Path ([IO.Path]::GetTempPath()) ('jm-' + [guid]::NewGuid().ToString('N'))
gradle -p providers/jm "-PoutputDir=$out" --offline test installDist distZip
& "$out/install/jm-provider/bin/jm-provider.bat" --check
$cp = "$out/classes/java/test;$out/install/jm-provider/lib/*"
go test -mod=readonly -count=1 -tags=jmsdk ./internal/api -run '^TestJMSDKBridge$' -args -jm-test-classpath $cp
```

启动问题先检查 Java 版本、提供方终端、双方密钥文件是否同一份、地址与端口是否一致。向他人反馈时不要附运行数据、密钥或账号。回退时先停两个进程，再只运行不带 JM 参数的 Go 程序；个人书架、进度和手机离线副本不受此开关影响。
