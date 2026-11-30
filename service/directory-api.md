# 账号与设备 API

以下路径相对于服务根目录。共用域名部署时加上 `/secretchat`。请求和响应使用 JSON。私有接口需要 `Authorization: Bearer <token>`。客户端在安全存储中保存设备令牌，邀请码与设备令牌均仅在签发时返回原值。

## 首个账号与邀请

控制台管理员可通过 `GET /admin-api/invites/settings` 查询 `{limit,bootstrapAvailable}`。在目录为空时，管理员用 `POST /admin-api/invites` 签发首个账号的邀请，返回 `{id,code}`。再次签发会撤销上一个首账号邀请码。首个账号注册后此入口返回 409。最后一个账号注销后，管理员可重新签发。管理员可用 `PUT /admin-api/invites/settings` 发送 `{"limit":5}`，设置每个账号可同时持有的未兑换邀请数，范围为 0 至 100，默认 5。调低上限后，已签发邀请仍可使用。管理员写请求携带当前会话的 CSRF 头。

| 设备接口 | 行为 |
|---|---|
| `POST /api/invites` | 生成单次凭据，返回 `{id,code}`。达到上限返回 409。 |
| `GET /api/invites` | 返回自己签发的邀请数组，每项含 `id` 及 `redeemedBy`。未兑换时后者为 null。 |
| `DELETE /api/invites/{id}` | 撤销自己尚未兑换的邀请，返回 204；可安全重试。 |
| `POST /api/invites/redeem` | 已登录设备发送 `{"code":"…"}`，成功返回 204，双方成为联系人。原兑换方重试返回 204，其他账号再使用返回 409。 |

## 注册与找回

当前按 IP 联调时，先在控制台的“邀请管理”中生成首个邀请码，再向 `POST /secretchat/api/accounts` 发送以下 JSON。测试标识可以自行填写。示例中的公钥字节只适合验证接口流程。

```json
{
  "email": "demo-alice",
  "nickname": "小满",
  "inviteCode": "<控制台刚生成的一次性邀请码>",
  "identityKey": "AQ==",
  "signedPrekey": "Ag=="
}
```

响应状态为 201，返回 `accountId`、`nickname`、`deviceId` 和只显示一次的设备 `token`。使用该令牌调用 `POST /secretchat/api/invites` 给第二个测试账号发邀请。

默认开启邮箱验证码。向 `POST /api/challenges` 发送 `{"email":"name@example.test","purpose":"register"}` 或 `purpose:"recover"`，通过邮件收到六位数验证码，接口返回 `{"challengeId":"…"}`。同一邮箱仅最新一次请求有效，10 分钟到期，最多校验五次。每小时每个邮箱最多发送 3 次，每个来源地址最多发送 20 次，超限返回 429。邮件不可用时返回 503。生产环境需提供 `SECRETCHAT_CHALLENGE_SECRET`，使用至少 32 字节的随机密钥，所有服务实例共享。多副本间使用相同密钥才能验证同一个验证码。轮换密钥将使未使用的验证码失效。

客户端在设备生成密钥。注册时向 `POST /api/accounts` 提交以下请求；找回时用 `POST /api/accounts/recover`，填写用途为 recover 的凭据，并省略 `inviteCode`。

```json
{
  "challengeId": "<邮箱验证请求 ID>",
  "nickname": "小满",
  "code": "123456",
  "inviteCode": "<邀请凭据>",
  "identityKey": "AQ==",
  "signedPrekey": "Ag==",
  "protocolPrekeys": "Aw=="
}
```

示例中的 Base64 值仅展示字段编码。各密钥字段由客户端按约定的 libsignal 版本序列化，`signedPrekey` 包含签名、ID 及公钥，`protocolPrekeys` 可包含协议所需的额外公开材料。每个字段解码后限 16 KiB。`protocolPrekeys` 可省略。设备校验签名并在本地保存经核验的联系人身份。

注册成功返回 201 及 `{accountId,deviceId,token,nickname,avatarVersion}`。同一邮箱只能创建一个账号。找回成功返回 200 和一套新的设备 ID、登录令牌，账号 ID 和昵称保留。找回请求必须携带新的身份公钥；重复提交旧身份公钥返回 409。旧设备凭据随事务提交失效，旧设备预密钥、推送绑定以及关联的待投递数据一并清理。错误、到期或已用验证码返回 401。

开发联调设置 `SECRETCHAT_REGISTRATION_UNVERIFIED=true` 时，注册请求直接提交 `email`、`inviteCode` 以及设备公钥材料，省略 `challengeId` 和 `code`。此模式允许任意非空、无控制字符、最多 254 字符的标识，按去除首尾空白、小写化后的值保证唯一，注册全程无需邮件。重复注册返回 409，原设备继续有效。找回仍需向该邮箱实际发送并验证验证码，使用非邮箱标识的测试账号无法通过邮件找回。

## 昵称与好友申请

新版客户端在注册时提交昵称。旧客户端可省略该字段，接口对尚未设置昵称的账号返回 `nickname: null`。昵称首尾空白会被去除，按 NFC 归一化后长度为 1 至 32 个 Unicode 码点，控制字符无效。昵称可重复、可修改。客户端以 `accountId` 关联联系人、会话和身份绑定，可用该 ID 区分重名结果。搜索仅返回当前完整昵称匹配的账号，区分大小写。

以下接口均使用当前设备令牌。搜索和申请列表只提供 `accountId` 和 `nickname`。搜索结果排除自己以及任一方已拉黑的账号。接口日志使用请求编号、路由模板和结果码，昵称及搜索词不写入日志。

| 设备接口 | 行为 |
|---|---|
| `GET /api/accounts/me` | 返回自己的 `{accountId,nickname,avatarVersion}`。 |
| `PUT /api/accounts/me/nickname` | 发送 `{"nickname":"小满"}` 设置或更新自己的昵称。成功返回 204，无效输入返回 400。 |
| `GET /api/users?nickname=…` | 返回匹配账号数组。昵称按 URL 查询参数编码。无匹配时返回空数组。 |
| `POST /api/contact-requests/{accountId}` | 向该账号申请。重复发送或双方已是联系人均返回 204。 |
| `GET /api/contact-requests` | 列出等待自己处理的入站申请，返回申请人的 `{accountId,nickname}` 数组。 |
| `PUT /api/contact-requests/{accountId}` | 接受该账号发来的申请，返回 204。双方建立联系人关系，彼此间的待处理申请一并清除。已建立关系可重试。没有入站申请且尚非联系人时返回 404。 |
| `DELETE /api/contact-requests/{accountId}` | 拒绝该账号发来的申请，返回 204，可重试。 |

双方互发申请后仍需一方接受。申请待处理或已拒绝时，两端无法领取对方预密钥或向对方投递。原邀请码建联流程仍可使用。

## 账号头像

个人资料、注册和找回响应及联系人条目携带可空的 `avatarVersion`，取值为当前头像 JPEG 字节的 SHA-256 小写十六进制摘要。搜索与好友申请返回账号 ID 和昵称。

| 设备接口 | 请求与结果 |
|---|---|
| `PUT /api/accounts/me/avatar` | 通过 `Content-Type: image/jpeg` 上传 JPEG。客户端重编码缩略图并移除相机元数据。服务端允许最多 65,536 字节，宽高各不超过 256 像素。成功返回 204，非法图像返回 400，内容过大返回 413，类型不符返回 415。 |
| `GET /api/accounts/{accountId}/avatar?version=…` | 本人及双方均未拉黑的好友可读取当前版本的 JPEG。成功响应带 `Cache-Control: no-store`。版本过期、无图或账号之间没有可见好友关系时返回 404。 |
| `DELETE /api/accounts/me/avatar` | 删除本人的头像，可重复执行。成功返回 204。 |

## 联系人、拉黑与密钥补给

| 设备接口 | 请求与结果 |
|---|---|
| `GET /api/contacts` | 返回双方已建立关系的联系人，每项含 `accountId,deviceId,identityKey,blocked,nickname,avatarVersion`。客户端对照本地绑定，发现已核验身份变更时暂停发送并提示重新核验。 |
| `PUT /api/contacts/{accountId}/block`、`DELETE /api/contacts/{accountId}/block` | 拉黑、解除拉黑，返回 204。 |
| `POST /api/keys/one-time` | 提交 `{"keys":[{"id":7,"material":"BA=="}]}`，返回 `{"remaining":1}`。每次 1–100 项，ID 为 0–4294967295，设备为每个新密钥分配新的 ID。同一设备重试相同的上传可安全完成。 |
| `GET /api/keys/one-time` | 返回当前设备可领取的一次性预密钥余量。 |
| `PUT /api/keys/signed` | 提交 `{"signedPrekey":"…","protocolPrekeys":"…"}` 更新签名预密钥及可选的额外公开材料，成功返回 204。 |
| `POST /api/contacts/{accountId}/prekeys` | 返回 `{accountId,deviceId,identityKey,signedPrekey,protocolPrekeys,oneTimePrekey}`。若领取到一次性预密钥，字段值为 `{id,material}`；发完后为 null，客户端仍可取得签名预密钥。服务端原子领取并移除密钥材料，记录已用 ID，以防旧上传重试使密钥再次可领取。 |
| `DELETE /api/accounts/me` | 客户端确认注销后调用，成功返回 204。同一事务删除账号及设备、昵称、双方待处理申请、邀请关系、联系人、拉黑、绑定及待投递数据，向独立撤销日志写入注销。 |

目录数据位于 `sc_directory`，撤销日志位于 `sc_ledger.revocations`。换机写入 `DEVICE_RETIRED`，注销写入 `ACCOUNT_CLOSED`。恢复前停服，使用完整、可信的撤销日志逐项清除被撤销设备、已注销账号并使未领取的一次性密钥失效；作废恢复出的好友申请、邮箱挑战，再开放服务。恢复后客户端上传全新的一次性密钥及 ID。备份时排除队列和撤销日志，独立保管后者并覆盖最长备份周期。

## 固定成员群聊

所有群接口使用当前设备的 Bearer 令牌。群名和成员名单保存在账号目录，用于发现会话及校验投递资格。

| 路由 | 客户端行为 |
|---|---|
| `POST /api/groups` | 提交 `{id,title,members}`。客户端生成群 UUID，members 包含创建者自身及其未双向拉黑的好友，去重后须为 3–32 人，重复 ID 返回 400。群名去首尾 Unicode 分隔符并转为 NFC，长度为 1–64 个 Unicode 码点且不能含控制字符。成功返回 200，响应为 `{id,title,ownerId,members}`。 |
| `GET /api/groups` | 返回当前账号加入的群，结构同创建响应。断线重连或收到 WebSocket 的 `{"type":"groups"}` 时刷新。 |
| `GET /api/groups/{id}/contacts` | 返回其他成员当前的 Contact 信息。任一方向已拉黑时 blocked 为 true。头像版本仅对有头像访问权的联系人可见。 |
| `POST /api/groups/{id}/contacts/{peer}/prekeys` | 领取同群成员的公钥包；同群和双向拉黑校验通过后，按既有规则原子消费一次性密钥。 |

同一创建者以相同 ID、群名和成员集合重试会得到相同群；同 ID 不同内容返回 409。每个账号最多加入 128 个群，到达上限后创建请求返回 429。名单在创建后固定，任何成员注销都会解散该群、清除这组未取回的信封和回执，并通知其余在线成员。目录保留不含账号关联的已用群 UUID，防止其他群复用设备上的旧会话。换机不会更改群成员资格。
