# 自用版云端语音 ASV1

> Duo 220 和 Android Personal 161 的云端协议、兼容性和测试见[个人版云端信封](personal-sealed-cloud.md)。下文的旧版云端路径、凭据、推送及切换步骤仅供历史对照。

## 升级和核对

1. 同时准备包含此改动的私有 Relay、Android Standalone 和 iPhone。先升级 Relay，再升级两端。在升级全部完成前暂停云端通话。自用版 APK 使用独立包名，可保留原版数据。使用时停用原版 Agent 以免占用 7580，为新版重新授予默认电话和 Shizuku 权限。旧客户端之间仍可能传输明文，更新 Relay 不能替旧客户端加密。
2. 在可信同网环境中开启安卓一次性配对，iPhone 配置同一私有 HTTPS 地址，关闭“本次仅本地配对”，按原流程输入六位码。已有短信配对也须重新云端配对。
3. 在 iPhone 配对结果或“设备 → 设备名 → 端到端加密”和安卓首页“云端通话 · 核对或移除指纹”，当面逐组检查 **全部 8 组** 十六进制。只有完全一致才分别在两台手机上确认。切勿根据对方发来的文本、截图、短码、设备名或服务器提示确认。指纹不同立即停用，排查配对环境，在两端清除原绑定后重新配对。
4. 单端确认、旧版、换端、忘记设备、重新云端配对、Relay 变更、密钥丢失都可能要求重新核对。自用版安卓仅本地配对会替换注册、清除云端语音信任，保留短信密钥。重启后先解锁两台手机，开启系统自动校时。认证失败检查版本、语音指纹、时间和网关。拨出时蜂窝电话可能先于媒体握手发起，失败后请在安卓确认是否仍在通话。

私有媒体连接只在同源 WSS 握手的 `Authorization: Bearer` 请求头发送本通话凭据。推送和命令保持 `call_secret` 独立字段，`media_url` 不含凭据，客户端只附加 `role`。旧版查询鉴权被拒绝，两端均无 URL 回退。上线前停用旧端，确认代理保留鉴权头，关闭包含头、路径、查询和正文的日志与采样。通用 Worker 的媒体协议不变。

## 保护范围

- 自用版 iPhone 与红米 Standalone 的 WSS 双向语音，含来电、拨号回铃、双工和重连。红米上的 Shizuku 桥仍通过设备回环传输 PCM。端点内存、系统音频、Android 本身、运营商线路和远端电话在保护范围外。
- 沿用原有 VoWLAN、直连 TLS、蓝牙和手表本地机制。ASV1 不保护这些路径。手表不保管本协议的密钥，已关闭手表旧云端媒体与云端代拨，保留本地接听、拨号和镜像。原有短信协议和推送能力独立。
- 服务器和 TLS 终止点（包括可能的 EdgeOne）仍能看到设备标识、路由凭据、号码、SIM 资料、时间、通话事件和流量特征。来电号码和名称、推送、普通状态、挂断、DTMF 等未获得本协议的认证。不要据此认定对方身份。恶意中继可以阻断、延迟、伪造展示、干扰接听或挂断。只有经过签名校验的拨号意图、握手和媒体在下述保证内。
- 使用 CryptoKit 与 Android JCA、Bouncy Castle 的 [X25519](https://www.rfc-editor.org/rfc/rfc7748)、[HKDF-SHA256](https://www.rfc-editor.org/rfc/rfc5869)、HMAC-SHA256 和 [AES-256-GCM](https://www.rfc-editor.org/rfc/rfc5116)。这是本应用的消息约定，未经过独立密码学审计。没有每通电话的前向保密。拿到配对根密钥和历史握手的攻击者可恢复该配对期的录制密文。

## 字节定义

下文的引号表示不含引号的 ASCII。连接运算为 `||`。所有整数无符号大端。L(s) 为 u32 字节数后接原始 UTF-8。UUID 用小写带连字符文本。JSON 中随机数和 MAC 用不带填充的规范 base64url。H 表示 SHA-256，MAC 表示用 root 做 HMAC-SHA256，HKDF(输入, 盐, info) 输出 32 字节。

配对沿用一次性 X25519 密钥对和密封注册。仅在非本地、支持版本的 Android 确认注册后保存待核对的根密钥。安卓回包增加 `voice_version=1`。iPhone 校验原有 `registration_proof`。六位码和该回执本身不足以阻止主动替换配对公钥。**信任起点是两台设备上核对绑定完整协商结果的指纹**。不得把语音密钥放在注册、URL、Relay、APNs、Watch 或诊断里。短信密钥、VoWLAN 密钥和服务器可见的任何凭据都不作语音密钥。

```text
root = HKDF(X25519_shared, UTF8(session_id),
            "AirSIMVoicePair/v1" || iOS_public32 || Android_public32 || L(device_id) || L(agent_id))
fingerprint = first16(H("AirSIMVoiceVerify/v1" || root))
```

iPhone 在应用私有、禁止同步、首次解锁后本机可用的钥匙串中保存绑定并检查安装标识、设备、安卓和 Relay。安卓用 Keystore 保护绑定。本机确认不得跨配对继承。锁屏可用性受系统和设备策略影响。

拨号在原 dial 命令增加 Unix 秒 `voice_time` 和 `voice_dial`。number 沿用 Relay 去除空格、括号和连字符后的格式。未选 SIM 的 sim_account 为空串。Android 核对时差不超过 120 秒，并防止重复拨号。call_id 必须等于 `outgoing-` 加小写 command_id，generation 为 1，direction 为 outgoing。Relay 分配的 call_uuid 参与随后握手。

```text
voice_dial = MAC("AirSIMVoiceDial/v1" || L(device_id) || L(agent_id) || L(command_id)
                 || L(number) || L(sim_account) || u64(voice_time))
C = "AirSIMVoice/v1" || L(device_id) || L(agent_id) || L(call_id) || L(call_uuid)
    || u64(generation) || L(direction) || I32 || A32
```

direction 是从安卓看这通电话的 `incoming` 或 `outgoing`。每条连接使用双方各自新生成的 32 字节安全随机数 I、A。所有握手消息携带 call_id、call_uuid、generation。若对端先断线，两端必须重新证明。重复同一握手只能重发证明，不得重装流量密钥或清零计数。

| 顺序 | 发送端 | JSON 字段 | 接收端动作 |
| --- | --- | --- | --- |
| 1 | iPhone | action=voice_hello, voice_i=I | Relay 取得 iPhone 路由所有权，可暂存等待 Agent。安卓产生 A |
| 2 | Android | status=voice_challenge, voice_i=I, voice_a=A, voice_mac=MAC("A" \|\| C) | 核对 I、会话和证明 |
| 3 | iPhone | action=answer, voice_i=I, voice_a=A, voice_mac=MAC("I" \|\| C) | 校验后才允许对应的接听和媒体操作。禁止 HTTP answer 旁路 |
| 4 | Android | status=answer_ok, voice_mac=MAC("K" \|\| C) | 确认后才允许 iPhone 媒体收发 |
| 5 | Android | status=active, voice_mac=MAC("T" \|\| C) | 校验后才将运营商接通状态提交给通话界面 |

拒绝无绑定、旧版明文、ASPM、缺证明、错方向、错上下文和无效密文。iPhone 在握手超时或认证错误时关闭媒体并提示，网络重建必须重新握手。呼出早期媒体仅允许下行播放。CallKit 接受用户操作和运营商接通是两个事件。原来的 `legacy_pcm` 只用于选中 WSS 路由，不能选择帧解码方式。

## 判败与连接替换

- iPhone 判定接听失败时立即撤销当前连接的证明和媒体发送权限，关闭 WSS、停止音频、取消重连并废弃旧回调。保留两秒仅用于显示失败。安卓明确返回 `answer_unavailable` 前即撤销该挑战，即使中继暂扣断开事件，音频桥恢复后重放旧证明也无法接听。暂时性 `action_error` 沿用原有的有限重试。
- Relay 为每条 WSS 连接生成小写 UUID `connection_id`。上线、断开事件中的 role 和 connection_id 指向发生变化的连接。Relay 覆盖从 iPhone 转发的 voice_hello、answer、end、reject 的该字段，旧套接字被替换后不再转发消息或广播迟到的关闭。先通知连接，再交付排队的 hello。Agent 晚加入时可从首个 hello 取得 iPhone 的连接标识。
- 安卓以 iPhone 断开或替换为撤销边界，忽略重复上线和旧连接断开。音频桥探测、主线程执行接听及启动媒体时重新校验本次授权。正常恢复需新挑战和新证明。连接标识仅用于区分事件，不能代替密码学认证。已经提交给系统或网络的操作无法撤回，中继仍可延迟或丢弃信令。

## 二进制帧

8 kHz 单声道 16 位小端 PCM，每 20 ms 一帧。D 取单字节 1（iPhone 发）或 2（安卓发）。每方向独立计数，从 0 开始，到 2^63−1 后停止。接收端只接受大于已认证最高值的序号，允许跳号，验签后才推进。切换音频图、早期媒体转双工或重复确认不重置序号。

```text
traffic = HKDF(root, H(C), "AirSIMVoiceKey/v1" || D)
header  = "ASV1" || D || u64(seq)
nonce   = 0x00000000 || u64(seq)
wire    = header || AES-256-GCM(traffic, nonce, AAD=header, plaintext=PCM320)
          13 bytes + 320 bytes ciphertext + 16 bytes tag = 349 bytes
```

开发 Worker 和独立部署共用 `src/index.mjs` 的 CallMediaSession。WSS 消息上限 64 KiB，二进制按角色和所有者透传。替换的套接字须等本次 answer 转发后才收发二进制，避免旧帧污染新握手。Relay 不校验媒体密钥或证明，端点必须自行认证。鉴权、心跳、命令去重和存储没有音频解码依赖。源码未发现依据原音频内容收费的路径。帧数不变，每方向每秒增加 1,450 字节，另有握手控制消息和网络层开销。供应商流量或请求费用按实际套餐核对。

## 本地回归

在仓库根目录执行。需要 macOS Swift/CryptoKit、Java 17+。含 Relay 的回归还需要 Docker Compose、Node 22+、OpenSSL 3 和已安装的 self-hosted 依赖。

```sh
tests/voice/test.sh
(cd push-relay-worker/self-hosted && npm ci --no-audit --no-fund)
AIRSIM_PLATFORM=linux/arm64 tests/voice/test.sh relay
```

[合成向量](../tests/voice/vector.json) 的 X25519 私钥输入依次为字节 0…31、32…63，I 和 A 为 64…95、96…127。严禁用于实际配对。隔离测试使用随机端口、独立容器和卷、临时 TLS 材料和模拟 APNs。Swift 与 Java 驱动直接编译生产类，Node 负责 TLS/WSS 传输、合成输入和逐字节断言。测试不触及真实通话、设备或公有网络链路。模拟器钥匙串测试使用本机临时签名。
