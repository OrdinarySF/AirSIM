# AirSIM Personal 本地自用

## 221 短信通知

可在原安装上直接覆盖升级，无需重配或改动推送服务。每部 iPhone 在「设备 → 高级设置 → 来电与短信 → 短信」单独设置「在通知中显示短信发件人和正文」。设置只影响之后收到的通知。开启后，正文和验证码可能出现在锁屏及镜像通知中，iOS 的「显示预览」仍独立生效。

220 仅保存开启值，关闭时删除记录。旧版曾关闭和从未设置无法区分，升级后无记录均默认开启。需要隐藏时请在升级后重新关闭，221 起会明确保存关闭值。重启后需首次解锁。无法读取设置、写入未完成或解密失败时隐藏正文。若提示保存失败，解锁后请重试并核对开关。

> Duo 220 和 Android Personal 161 的云端协议、兼容性和测试见[个人版云端信封](../docs/personal-sealed-cloud.md)。下文的旧版云端路径、凭据、推送及切换步骤仅供历史对照。

基线为 v0.9.11（iOS 与 Watch 218，Android Standalone 157）。保留原项目的 LICENSE、NOTICE、第三方声明和非商业限制。此分支仅供本地使用。未验证的电话转接不能代替系统紧急呼叫。

## 操作

* 电话默认显示最近通话。点九宫格进入拨号，点人像进入通讯录。宽屏同时显示拨号盘。点线路可选择手机和 SIM。回拨只能使用记录里能确认的原设备和卡槽。原线路缺失时保留号码，手动选择后再拨。Android 旧版无卡槽信息时仅可显式选择安卓默认卡。
* 短信显示来源设备与卡槽。点输入框上方的线路选择发件设备与卡。点带下划线的验证码即可复制。回复时原设备和卡槽不明确，需要主动选择。草稿仅在收到确认后清空。提交后遇到超时先核对收件方，避免重复发送。
* 设备页显示已配对手机。云端“上次在线”来自最近一次心跳快照。失联时可点“重新连接”。点设备名可检查密钥状态、管理已配对端点或忘记设备。高级设置保留连接方式、纯本地、蓝牙、后台、通知、转发、灵动岛、诊断和手动版本检查。
* 首次同网使用时，在安卓开启一次性配对，核对配对码。未配置 Relay 时默认本次仅本地配对。需要云端接收时先配置自己的 Relay 和推送环境，重新云端配对，确认设备详情显示短信密钥已就绪。

## 云端语音

升级私有 Relay、Android Standalone 和 iPhone 后，重新执行云端配对。在配对结果或“设备 → 设备名 → 端到端加密”对照安卓本机展示的全部 8 组语音指纹。只在完全一致时分别在两台手机确认。两端首次解锁后才能使用。旧端、未确认或认证失败均停止云端语音。Watch 仍可使用本地通话。保护范围限于 iPhone 与安卓间的云端音频，运营商电话和来电号码等元数据不受保护。详见[升级、协议和回归方法](../docs/personal-cloud-voice.md)。

## 本地签名与隔离

从 iOS 目录运行。复制 Personal.example.xcconfig 为已忽略的 Personal.local.xcconfig。使用自己的唯一 AIRSIM_BASE_BUNDLE 和 DEVELOPMENT_TEAM，勿复用商店版标识。保留专用的 DerivedData。开发签名需要本地可用的 Apple Development 身份及匹配配置描述文件。不要将证书、描述文件、注册内容或本地配置提交到 Git。

    xcodebuild -project AirSIM.xcodeproj -scheme AirSIM -configuration Debug \
      -destination 'generic/platform=iOS' -derivedDataPath "$PWD/build/DeviceDerivedData" \
      -xcconfig Personal.local.xcconfig build

本地只验编译时在命令末尾加 CODE_SIGNING_ALLOWED=NO。不要将这个未签名包当作可安装包。这里没有使用 -allowProvisioningUpdates，也未访问 Apple 门户。只有后续单独授权后才在 Xcode 选真机安装。手动管理 profile 时要逐 target 匹配。签名前后核验以下内容。

| Target | ID 与要求 |
| --- | --- |
| AirSIM | 主 ID。Debug 配置的 aps-environment 为 development，注册字段为 sandbox。保留 VoIP、音频、远程通知后台模式及 Live Activities 声明。 |
| AirSIMWatchApp | 主 ID 加 .watchkitapp，WKCompanionAppBundleIdentifier 指向主 ID。Watch 需独立推送能力及开发描述文件。 |
| AirSIMLiveActivityExtension | 主 ID 加 .liveactivity，与主应用共用 group.<主 ID>.widgets。 |
| AirSIMNotificationService | 主 ID 加 .notificationservice。与主应用共同启用 Keychain Sharing，组为 $(AppIdentifierPrefix)<主 ID>.e2e-sms。检查两边实际签名里的前缀一致。 |

默认使用 AirSIM/Personal.entitlements，保留 App Group、APNs 和 Keychain 共享。Apple 默认通话与默认信息处理器的 calling-app 和 messaging-app 能力单独放在 AirSIM/AirSIM.entitlements。只有两项均获签名配置允许、且明确希望启用时才按示例覆盖 AIRSIM_PUSH_ENTITLEMENTS 与 AIRSIM_MESSAGING_SCHEME。普通应用内 CallKit 与 PushKit 调用仍保留。小组件和 Live Activity 入口使用 airsim-personal URL scheme，默认不抢占原版的 im 或 airsim 入口。两套安装不共享配对或短信密钥。

签名完成后用 codesign -d --entitlements :- 分别核对主包、两个扩展及 Watch，检查实际证书、描述文件和应用组。Release 工程默认 production，不适用于此开发验收。服务端准入、APNs topic、设备注册使用对应的完整主 ID，Watch 使用其派生 ID。不能混用 sandbox 与 production。仓库不提供可复用推送密钥。

## 私有 Relay

默认地址为空。可在“设备 → 高级设置 → 云端 Relay”输入 HTTPS 地址，或在本地 xcconfig 使用示例的斜杠写法。手动保存的地址优先。地址变更会影响原来的端到端密钥，切换后需重新配对和核对。不要填入未确认的域名。无合法地址或连接失败时不会改用作者服务器。独立媒体端点必须与配置地址同主机、同端口并使用 WSS。手动反馈也只访问配置的私有服务。

“测试连接”只请求匿名 /healthz 并校验 AirSIM 服务身份。“复制本机设备标识”仅在点击时复制本机完整 ID，限制本机粘贴并在 60 秒后失效。该标识供私有 Relay 准入使用，不应分享密钥和令牌。连通性、注册和真实 APNs 投递需分别验收。

Duo 219 的新建与回复仅通过支持加密发信的私有 Relay 与 Android Personal 160 使用云端线路。已在两端核对语音指纹的原配对可复用。选择有效的设备和 SIM，等安卓确认系统发送结果。中继受理不代表发出。超时、失败或未知时保留草稿，先核实，勿重复发送。详见[升级和回退](../docs/personal-encrypted-sms.md)。

## 隔离模拟器

选用新建的专用模拟器，将其 UDID 放在 shell 变量 SIM 中。合成数据仅编入 Debug 模拟器构建。测试不要复用有真实数据的设备。

    xcodebuild -project AirSIM.xcodeproj -scheme AirSIM \
      -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$PWD/build/DerivedData" \
      -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO build-for-testing
    xcrun simctl install "$SIM" build/DerivedData/Build/Products/Debug-iphonesimulator/AirSIM.app
    SIMCTL_CHILD_AIRSIM_UI_FIXTURE=sms-navigation SIMCTL_CHILD_AIRSIM_PERSONAL_SCENARIO=multi \
      xcrun simctl launch --terminate-running-process "$SIM" org.example.airsim.personal -airsim.language zh

场景可选 multi、offline、empty。仅本机 Relay 联调使用 127.0.0.1，真机的回环地址指向手机自己。测试 CA 仅信任在专用模拟器上。PersonalClientTests.testLoopbackRelayRegistration 只读取专用模拟器 App 沙箱 Library/Caches/local-relay-fixture.json 的临时合成注册，并在执行后删除。模拟器无实际 APNs、蜂窝通话、音频、真实蓝牙链路或锁屏投递的验收结论。
