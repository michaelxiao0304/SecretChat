# SecretChat iOS 开发原型

本阶段采用开发者从对应提交自行构建并签名安装的方式。在邀请其他人使用构建产物时，向接收者一并提供本提交的完整客户端源码、依赖锁和构建说明。公开分发渠道及商店条款留待发布前评估。本目录客户端代码使用 AGPL-3.0-only，许可证见 LICENSE。libsignal 由 Signal Messenger, LLC 等贡献者提供，沿用上游 AGPL-3.0-only 及其第三方声明。

协议依赖固定为 [libsignal v0.108.6](https://github.com/signalapp/libsignal/tree/v0.108.6)。SignalBinary/Package.swift 固定同版 Rust XCFramework 的官方 SHA-256。Swift 源码与二进制一起链接到应用和通知扩展。

## 构建与测试

直接打开 `SecretChat.xcodeproj`，选择 `SecretChat` scheme 和 iPhone 模拟器。首次构建从 GitHub 和 Signal 官方产物服务器下载依赖。最低部署目标是 iOS 17，本次使用 Xcode 27.2（27B52）。项目文件已提交，修改 target 或源文件清单时可以在本目录运行 `xcodegen generate` 重新生成。

```sh
xcodebuild -project SecretChat.xcodeproj -scheme SecretChat -showdestinations
xcodebuild -project SecretChat.xcodeproj -scheme SecretChat \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro,OS=27.2' \
  -parallel-testing-enabled NO -resultBundlePath /tmp/SecretChatTests.xcresult test
xcrun xcresulttool get test-results summary --path /tmp/SecretChatTests.xcresult
xcrun xccov view --report /tmp/SecretChatTests.xcresult
```

重复运行时选择新的结果包路径。首次启动的界面测试需使用尚未注册账号的测试模拟器。测试使用两套独立生成的 libsignal 身份和真实的 Swift/FFI 绑定。通过可注入的 HTTP 交换与独立临时加密库复现离线、断点和错误响应。

## 方向 A · 一张邀请

在「凭邀请加入」首页粘贴完整邀请或输入单次邀请码，填写同页的邮箱，点「注册」后进入联系人。服务要求邮箱验证时，可在同一页获取并填写验证码。Debug 包预设联调地址 `https://101.132.60.65/secretchat` 并开启免邮箱验证码，仍需有效邀请。更换环境时，在首页右上角「开发联调」修改 HTTPS 服务根地址和验证码模式，点「完成」后会记住选择。可以直接填写主机和路径，客户端会补全 HTTPS；无效输入会在配置页提示并保留原配置。注册首页只展示注册所需字段。完整邀请包含目标服务和大小写敏感的邀请码；如与当前环境不同，首页会提示核对。Release 包默认留空服务地址并要求邮箱验证码。构建设置 `SECRETCHAT_SERVICE_URL` 指定服务地址，`SECRETCHAT_REGISTRATION_UNVERIFIED` 指定是否启用免验证码注册。

已注册设备可以在联系人页签发、查看、分享邀请；刚受邀注册的用户可刷新找邀请人。会话中的文字回执可点开查看依据。蓝色虚线气泡表示消息保存在本机待提交。服务端接受与设备收件分别显示；设备确认无法判断阅读情况。对方设备标识或身份公钥变化后，会话保留既有回执，并解释新发与待发重试暂停的原因。

[选定原型](../design-demos/dir-1.html) · [原生界面](../design-demos/native-a/overview.jpg)

## 两台设备联调

1. 提供实现目录和信箱接口的开发服务。客户端对齐 `codex/service-console-foundation` 的目录和信箱协议，已核对至 `08b6832`。输入证书受设备信任的 HTTPS 服务根地址，保留部署前缀，例如 `https://<开发域名>/secretchat`。同一地址的 `/ws` 需要支持 WSS。
2. 在 Xcode 给主应用和通知扩展选择开发团队，配置团队拥有的两个 bundle ID、同一个 App Group（项目设置 `SECRETCHAT_APP_GROUP`），并为主应用启用开发环境 Push Notifications。服务端的 APNs topic 应与主应用 bundle ID 一致。
3. 在服务控制台领取首账号邀请码，在第一台 iPhone 的「凭邀请加入」页填写邀请码和邮箱，点「注册」。Debug 包已匹配当前测试服务；换到要求验证码的服务时，在「开发联调」关闭免验证码开关。第一台设备生成并分享单次邀请，第二台在首页粘贴完整邀请后注册。双方回到前台或下拉刷新即可打开对话。
4. 两台各发送一条文字，观察发送状态。接收端离线时再发送，重新打开后核对消息和状态。设备首次解锁后，允许通知并测试锁屏、后台、强制退出以及拒绝通知权限。记录实际推送延迟和失败时的固定文案。

## 端侧状态与协议

- 每个账号有一个活跃设备。服务传输层使用小写 UUID 设备标识，协议地址使用小写账号 UUID 和设备槽 1。本地分别固定身份公钥和服务设备 ID，任一变化将暂停后续发送及重试。
- 目录字段 `identityKey` 是序列化的身份公钥。`signedPrekey` 是包含 `id/key/signature` 的 JSON 字节，`protocolPrekeys` 是包含 `registrationId/kyber` 的 JSON 字节。`kyber` 同样包含 `id/key/signature`。所有字节字段按服务约定使用 Base64。一次性预密钥的 `material` 是序列化的 EC 公钥。设备余量低于 4 时补 16 个，先落盘私钥与待上传批次。回包丢失后重用同一批次。
- 服务信封的 `ciphertext` 首字节为 libsignal 消息类型，其余为序列化密文。加密载荷包含消息 ID、发送及接收账号与文字。进入会话前会比对内外标识和目录身份。离线信封默认 TTL 为 6 天。
- Keychain 用 `AfterFirstUnlockThisDeviceOnly` 保护 256 位本机密钥。开发原型把设备令牌、协议记录、历史、待发密文和待 ACK 引用保存在排除备份、受文件保护的 AES-GCM 快照中，以原子替换提交。应用是唯一写入方。通知扩展从共享容器读取快照，在内存副本上解密，默认仅显示发件人短号。网络、解密或时限失败时显示固定文案。
- P0 使用单份快照，每次事务重写文件，适合小规模开发会话。后续持久化数据库与旧会话升级需要独立验收。已接收、已过期等投递状态取自服务端证据。状态记录不可查时显示“投递结果未确认”。

## 定位问题

应用与通知扩展使用统一日志子系统 `chat.secretchat.ios`。真机可在 macOS「控制台」中选中连接的 iPhone，启用信息级消息，再按子系统筛选。模拟器可在终端运行以下命令，其中设备 ID 可从 `xcrun simctl list devices booted` 取得。

```sh
xcrun simctl spawn <设备ID> log stream --level info --predicate 'subsystem == "chat.secretchat.ios"'
xcrun simctl spawn <设备ID> log show --last 10m --info --predicate 'subsystem == "chat.secretchat.ios"'
```

按复现时间和 `trace` 还原一次操作，先找 `failed`、`retry`、`skip` 或 `fallback`，再向前查看阶段。主应用与扩展分别生成随机追踪号。有 HTTP 响应时，客户端验证 `X-Request-ID` 并记录 `requestId`。HTTP 失败提示也显示此编号，可在服务端应用日志中精确查找 `requestId=<编号>`。网络中断或旧服务未提供该头时，可用本地 `trace` 与复现时间定位。`elapsed_ms` 来自单调时钟；`code` 在网络阶段表示 HTTP 状态或 URL 错误码，在 Keychain 阶段表示 OSStatus。信息级记录的保留时间由系统管理，联调时可提前开启实时采集。

| 症状 | 先查的分类和事件 |
|---|---|
| 打不开本机数据 | `lifecycle/app.open`、`storage/keychain.read`、`keychain.create`、`vault.commit` |
| 获取验证码或签发邀请失败 | `account/registration.challenge`、`account/invite.issue`，结合相同 trace 的 HTTP 状态与 requestId |
| 对话提示身份变化或联系受限 | `mailbox/conversation.paused`、`outbox.restricted`、`outbox.paused` 的 reason 区分 identityChanged、blocked、missingContact |
| 注册或首次建会话失败 | `network` 中的邮箱挑战、注册或预密钥请求，随后看 `protocolState/prekeys.replenished`、`lifecycle/device.operation` 的失败原因 |
| 发送停在待提交 | `mailbox/outbox.committed` 后的 `outbox.paused`、`outbox.conflict` 或提交请求的状态码 |
| 重连后缺消息或无法解密 | `network/socket.listen`、`socket.reconnect`、`mailbox/inbox.page`、`inbox.committed`、`inbox.discard`、`protocolState/inbox.decrypt` 和 ACK 请求 |
| 锁屏只出现固定文案 | `push/apns.permission`、`apns.registration`、令牌绑定请求，以及扩展的 `extension.receive`、`preview.policy`、`preview.render`、`extension.deadline` |

日志字段限制为固定阶段名、随机追踪号、已校验的服务端请求编号、枚举、数量、状态码和耗时。请求地址、动态路径、账号、邮箱、邀请码、验证码、消息 ID、推送引用、令牌、密钥、网络报文和私聊正文均不进入应用日志。系统日志仅保存在设备的统一日志设施中。

## 昵称、好友与撤回

1. 在「凭邀请加入」填写邮箱、邀请码和昵称。已有账号可以在「联系人 → 我的昵称」设置或修改昵称，该页也显示自己的账号短号。
2. 双方都已注册时，在「联系人 → 添加好友与查看申请」输入对方的完整昵称。同名时核对短号，点击「添加」。对方进入同一页同意后，双方刷新联系人即可发起单聊。联系人目录、聊天记录和加密设备绑定均使用账号 UUID。
3. 长按自己发出的气泡，选择「撤回消息」。对方设备处理并发回加密回执后，本机才显示「对方设备已处理撤回」。对方离线或仍使用旧版客户端时，状态可能一直停留在等待确认。
4. iOS 1.0.2（8）的 61 个单元测试通过。覆盖撤回与原文乱序、跨页持久化、并发同步期间发起操作、昵称改名后身份绑定、同名账号区分和聊天滚动位置。已验证主应用及通知扩展签名，以及两台联调 iPhone 的描述文件授权。
5. 上线联调时先对目录库应用服务分支的 `service/src/main/resources/friends.sql`，然后更新目录服务，最后更新聊天双方的客户端。原有账号和聊天记录可继续使用。

## 1.0.3 工作台与群聊

- 首次注册填写邀请码、邮箱和必填昵称。注册后从底部切换「消息」「通讯录」「我」。在「消息」或「通讯录」进入会话，用左上角返回键回到原列表。
- 「通讯录」按拼音分组，支持按完整昵称搜索已注册用户和发送申请。无昵称的旧账号按用户 ID 排列。可在「我」修改昵称、设置或移除头像，并切换服务端地址；各服务分别保存本机账号和加密聊天记录。
- 在「消息」右上角选择「发起群聊」，输入群名并选择 2–31 位好友。群成员固定。发送端使用每位成员设备的 Signal 会话单独加密，服务端负责成员权限与密文投递。预密钥首次取得需要联网，已有会话可离线排队。群消息回执按成员设备分别计算。
- 本版共享头像与群聊依赖服务分支 `codex/service-console-foundation` 的对应目录、信箱 API 和数据库迁移。两端均使用支持群消息的客户端时才能收发群聊。

## 1.0.5 头像裁剪与阅后即焚

- 在「我」点头像，选「编辑头像」和一张照片。拖动照片、捏合或用滑杆缩放，以圆形预览为准，确认后才上传。
- 在单聊或群聊输入框旁点时钟，可为下一条消息选择关闭、30 秒、5 分钟、1 小时或 1 天。选「会话默认设置」可保存自己在此会话的发送偏好。单条选择在消息成功加入本机待发队列后恢复默认；编辑已有设置只影响后续发送。
- 本机确认服务端接收后开始倒计时。群聊以首份加密信封被接收为准。收件人从自己第一次点开该条消息开始计时。通知和会话列表隐藏定时消息正文，到期后清理本机记录。应用挂起期间到期的记录在恢复时清理。
- 聊天双方（群聊中每位收件人）都应更新到支持阅后即焚的版本再发送定时消息。时长随正文加密传输，沿用现有信箱服务。

## 1.0.6 图片与文件

- 单聊和群聊的发送按钮右侧有「＋」。选择图片时可按顺序勾选最多 9 张，选择文件时从系统文件选择器导入单个文件。核对内容后点「发送」。单份最大 16 MiB，每批合计最大 32 MiB。相册照片转换为最长边 2048 像素的 JPEG，保留原文件请从「选择文件」发送。
- 每个附件使用独立密钥加密，文件名和解密密钥随 Signal 消息发给聊天对象。服务只接收加密块，最多保留 14 天。客户端会在前台缓存收到的附件，下载后可离线查看。双方使用 iOS 1.0.6 或更新的兼容客户端。
- 附件沿用当前会话或本次发送选择的阅后即焚时长。收件人点开并完成密文校验后开始计时。限时文件可在应用内查看图片、PDF 和纯文本。
- 「我 → 头像」选好照片后进入圆形裁剪。选图、相册关闭、读取和显示裁剪页共用一次操作的追踪号。附件入队、分块上传、下载和校验也记录阶段日志。

## 1.0.7 图片消息与双向删除

在单聊或群聊中，从「＋ → 选择图片」发送的照片会直接显示在聊天记录里。点图片可放大压缩预览。普通照片的确认页提供「同时发送原图」开关，开启时原始文件会保留拍摄元数据。收件人点「查看原图」才下载原始文件，下载后可保存到相册或文件。旧版只发送过压缩图的消息仍可预览。阅后即焚图片只传压缩图。

在「消息」页长按单聊并确认「删除会话」，会清空该单聊的文字、图片、文件和待发送内容。删除指令随 Signal 加密传输，双方使用 1.0.7 或以上兼容版本时生效。本机保存后立即移除历史，对方设备处理并回执前，消息页显示「等待对方设备确认」。对方升级后可以点「重试」重新投递同一次删除。删除完成后继续发消息即可重新开始聊天。已经另存到系统相册或文件中的副本由各自管理。

## 本轮验收范围

已实现注册与邀请新设备、昵称搜索与好友申请、一对一加密文字、加密撤回及处理回执、设备变化暂停、前台唤醒和补拉、按设备确认、定时消息、通知预览及固定文案回退。安全码重新核验、换机找回、举报和注销按根 README 后续阶段推进。后台推送的真实到达率、锁屏共享 Keychain 权限和两台真机的联调结果须在已签名的设备与配置好的 APNs 服务上记录。

## 开发记录 · 2026-11-24

1. 核对远端默认分支，以 `main@08e22e3` 创建 `codex/ios-client` worktree。服务端协议以同仓服务分支文档和控制器的状态码为准。
2. 固定 Swift 源码提交及二进制校验和，记录原型分发与源码交付方式。先写建会话、乱序、重投与重启测试，观察红灯，再接入 iOS 应用和通知扩展。
3. 以模拟器验证两套设备身份的双向收发，再接入加密快照、持久待发和 ACK 队列、分页边界与身份检查。加入网络回包丢失、磁盘提交失败和一次性预密钥消费的回归。
4. 加入跨阶段追踪日志，用系统日志实际还原一次注入的断网故障。提交、同步、设备操作三个失败事件带有同一个追踪号，网络层记录 `URLError -1005`。用例同时检查成功、失败和回退路径的脱敏。
5. 使用 XCTest 和 Xcode 行覆盖报告进行验证。`ub-mode` 三个工具的早期验收版本未覆盖 Swift。变异检查使用临时源码副本，在相同模拟器上运行对应的 XCTest。[Crapper 支持范围](https://github.com/unclebob/crapper) · [Dryer 支持范围](https://github.com/unclebob/dryer) · [Mutator 支持范围](https://github.com/unclebob/mutator)
6. 对齐服务端 `X-Request-ID` 并验证响应头白名单。最终在 iPhone 18 Pro 模拟器（iOS 27.2）运行 37 个 XCTest，全部通过，跳过 0 个。主应用行覆盖率为 69.9%，会话适配文件为 100%，设备状态文件为 97.2%。三个定向变异分别被消息 ID 校验、到期边界和通知隐私用例捕获。
7. 使用 iPhoneOS SDK 构建 Release，检查主程序与内嵌扩展均为 arm64，最终产物设备族为 iPhone。该检查使用未签名构建，真实 APNs 投递仍需按联调步骤验收。

### 首次对话改版验收

1. 按方向 A 复用原型的信封原画，接入真实邮箱挑战、注册和签发邀请接口。新邀请同时携带服务地址与单次凭据，保留原有纯码入口。
2. 先在模拟器复现目录已移除联系人时仍有一次预密钥请求，再把权限检查移到发起请求之前。首次发送与重试复用同一份身份绑定，日志记录暂停原因。
3. 在 iPhone 18 Pro、iOS 27.2 上运行 47 个单元测试与 1 个原生界面测试，48 个全部通过，跳过 0 个。独立源码副本中移除跨服务约束、混淆服务端与设备回执后，两条对应 XCTest 均失败。邀请首页和注册页留存正式 App 的测试截图。
4. 用 iPhoneOS SDK 完成 Release 归档，确认主应用和通知扩展均为 arm64。此次归档关闭代码签名；真机安装、真实邮箱及两台设备投递需配置开发签名与联调服务。
