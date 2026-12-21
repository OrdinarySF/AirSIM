# AirSIM Personal 云端信封 v1

适用 Duo 220、Android Personal 161 和声明 `sealed_cloud=1` 的私有 Relay。只供个人使用。本版同时要求受保护的本地链路、设备密封存储和私有部署组件。禁止单独上线或混用旧客户端。

## 升级与恢复

- 暂停云端写入，检查未决短信和通话，保留原设备标识、同签名客户端、配置与卷。私有部署分支负责离线迁移、储存密钥和 mTLS。沿用原登记哈希。全新卷须走受信离线初始化。校验值具有鉴权能力，不能打印、传给网络请求或放入安装包。
- 先验证私有 Relay，再覆盖升级两端，首次解锁，确认自动校时。Duo 登记 Apple 令牌后，等待 Android 心跳。健康响应须含 `sealed_cloud=1`、`e2e_sms=1`、`e2e_sms_out=1`、`plaintext_sms_out=0`、`agent_command_routing=1`。保留 `ALLOW_PLAINTEXT_SMS_OUT=false`。
- 同一安装、配对和入口的已核验 ASV1 根可复用。没有指纹时在可信环境执行新版云端配对。当面逐组核对完整指纹后分别确认。指纹不符或旧密钥可能已泄露时停用并撤销，核实后换钥。仅收信钥匙无法授权拨号、发短信或接听。原有收信钥匙仍供通知扩展使用。
- 旧的未投递记录缺少可验证归属，只通过原本的受保护本地历史同步。不要手工改目标或把未决请求转交另一部手机。Relay 接受、APNs 接受、Android SENT 回执、对方收到和用户已读各自独立。结果未知时先核实安卓，不要重发。系统已受理的操作不能靠撤销取消。
- 故障时暂停云端，保留现场，核对身份、指纹、时间和待决请求。回退仅恢复匹配的受保护协议及存储版本。恢复旧快照可能回滚防重状态。旧协议只能离线排查，不能作为网络降级路径。

## 端点协议

保留原配对、入站 SMS v1、出站 SMS v1 和 ASV1 密码格式。设备登记凭据只证明路由权限。以下端点信封使用经核对的配对根，只有入站短信元数据单独使用原独立收信密钥。基础库为 CryptoKit、JCA 和 Bouncy Castle。

令 L 为四字节大端长度后接 UTF-8。C 为 UTF-8 的 AirSIM/Cloud/v1 后接 L(Duo device ID)、L(Android Agent ID)。每个信封的 info 和 AAD 均为 C 后接 L(用途)、L(标识)。HKDF-SHA256 以 32 字节随机盐为每封派生独立的 AES-256-GCM 密钥。线格式为无填充 Base64URL 编码的盐、12 字节随机 nonce、密文和 16 字节标签。明文为 JSON 对象，t 为签发 Unix 秒，v 为内容。用 JSON 空白填充到 512 字节档，入站短信元数据为 32 字节档。别名为 HMAC-SHA256，输入为 AirSIM/Alias/v1、C、L(用途)、L(标识)，同样用 Base64URL。所有方向均拒绝超过 30 秒的未来时间。

| 用途 | 方向与绑定 | 接收约束 |
| --- | --- | --- |
| command | Duo → Android，绑定小写命令 UUID | 解封后校验目标、ID、操作白名单。短信上限 120 秒，其他操作 30 秒。HTTP 与 WSS 同一入口。拨号保留签名和持久防重，显式选卡复查账户、槽和订阅。DTMF 另校验逐通话序号。挂断、拒接必须匹配当前实例，禁止通用挂断补偿 |
| receipt | Android → Duo，同一 UUID | 660 秒内验证请求密文摘要和内层 ID。只查原发信回执时另由 SMS v1 绑定原发信密文摘要。外层状态无法确认操作 |
| snapshot | Android → Duo，绑定配对路由别名 | 心跳与卡表 150 秒。旧版公开卡表不参与选卡 |
| ring、notice | Android → Duo，绑定事件别名 | 来电 90 秒，状态与归属 180 秒。来电和终态共享防迟到标记。未验证的 PushKit 同步报告临时通用来电再结束，不能接管现有通话 |
| control、signal | Duo → Android、Android → Duo，绑定通话 UUID | 20 和 30 秒。只有 hello 与应答证明走媒体连接。挑战和音频仍由 ASV1 双向认证。状态绑定本次客户端随机数和序号。静音在本地音频采集端执行 |
| inbox | Android → Duo，绑定投递别名 | 24 小时。密文内有旧投递 ID 与原短信密文摘要。原 v1 短信正文按 512 字节档填充，最后一档 2400 字节。身份和时间从解密结果取得，LAN 沿用原投递 ID。缺钥、撤销或换配对不补发到新目标 |

## 路由与推送

签名输入按换行连接 AirSIM/Request/v1、HTTP 方法、含查询的路径、秒时间戳加点和随机 UUID、原始 UTF-8 正文。Authorization 请求头为 Bearer、时间戳、UUID 与 HMAC-SHA256，时间窗正负 90 秒，服务端持久登记 nonce。HTTP 响应签名按换行连接 AirSIM/Response/v1、原请求 MAC、状态码和原始正文。iPhone 与 Agent 使用不同角色钥匙，派生方式为原登记字符串 SHA-256 结果作为 HMAC-SHA256 密钥，输入 AirSIM/Role/v1、换行和角色 iphone 或 agent。Duo 只给 Android 同步带 ar1. 前缀的 Agent 角色钥匙。升级时旧 Android 注册也可在本机派生。旧凭据或登记哈希持有人仍可能伪造路由请求，不能产生合法端点密文。

私有入口仅接受健康查询与以下 v2 请求。devices/register 仅 Duo 的两个 Apple token、bundle 与环境。devices/status 仅返回快照密文。events/update 只处理快照、推送类型、一次投递的去重别名和密文。commands 下的 connect、enqueue、pull、complete、result 使用配对路由别名和随机命令 UUID。已完成命令去除原请求密文，保留去重摘要和密封结果。媒体 calls 路由使用单次通话随机秘密的 SHA-256，连接角色按请求分别认证。替换连接撤销旧连接。连接通知只影响活性，不能确认接听或挂断。

Apple 仍处理投递 token、主题、优先级、过期、折叠标识、VoIP/普通通知类型和密文。VoIP 失败时普通通知只显示通用提示。通知扩展仅持收信钥匙，无通话根。Watch 不接受旧云端直推，Live Activity 在本机更新。个人版不发送 Webhook 或反馈。IP、时序、方向、长度档位、连接、重复投递、配对期间的路由关联及通话持续特征仍可能可见。没有长期根泄露后的历史前向保密保证。终端、系统通知和通话记录、已配对的 Watch、运营商及对端手机各有独立边界。

## 本机合成测试

仓库根目录运行 `tests/cloud/test.sh`。需要 macOS Swift、JDK 17、Android SDK 35、已有的依赖、Node、OpenSSL 和 self-hosted 的 workerd 与 ws。测试只有回环端口、临时凭据、临时卷、模拟 HTTP/2 APNs 和虚拟电话接口。另运行 `tests/sms-out/test.sh simulator` 覆盖双卡、原请求回执恢复、语音向量和新建的专用 Duo 模拟器。指定 AIRSIM_TEST_IMAGE 后，simulator 模式通过 Docker 镜像的 mTLS 和模拟 APNs 桥，另校验从前一版的合成卷迁移和恢复。真实设备、锁屏投递和运营商行为不在这些测试内。

## 旧版本迁移夹具

本快照不包含历史自用提交。旧版迁移测试使用本地 Git 对象。将 AIRSIM_LEGACY_REVISION 指向同一仓库中可用的旧版基线（iOS 219 和相应的 Relay）。tests/cloud/full-upgrade.sh 还需要将 AIRSIM_UPGRADE_REVISION 指向配套的 iOS 220 基线。没有这些源版本时无法运行相应的跨版本迁移测试。普通构建不依赖这些变量。
