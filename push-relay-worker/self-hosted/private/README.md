# 个人 AirSIM Relay

仅限本人非商业使用。基于 kai-wu-cortex/AirSIM 正式版 v0.9.11（777baa3，Android Standalone 157，iOS 218）的独立实现。保留原项目 LICENSE、NOTICE、THIRD_PARTY_NOTICES.md 和原始归属。本配置不代表上游官方服务。

这里的 Compose 是独立方案。不要运行旧 ECS 安装、迁移、证书或 Cloudflare 脚本。下文公网操作仅供主机和站点获得授权后使用。

## 本 Mac 联调

在源码的 `push-relay-worker/self-hosted/private/` 下执行。需要 Docker Compose v2+、Node 22+、OpenSSL 3+、curl。默认 Linux amd64 镜像可在支持 x86 转译的 Apple Silicon Docker 上运行。只做 ARM 本地测试时可指定 `AIRSIM_PLATFORM=linux/arm64`，不要把该镜像拿到 x64 主机。

```sh
./local.sh up
./local.sh ps
d="$HOME/.local/share/airsim-private-relay"
curl --noproxy '*' --cacert "$d/ca.pem" https://127.0.0.1:18443/healthz
```

- 本地项目 `airsim-local-18443` 仅发布 `127.0.0.1:18443`。Caddy 终止前端 TLS，使用独立 mTLS 回源。Relay 只连接内部专网。模拟 APNs 走容器回环 HTTP/2，验证临时 ES256 签名，成功响应只表示模拟接收。不要注入真实设备数据或凭据。仓库外的目录保存合成注册请求和临时 TLS 材料，测试 CA 签名私钥生成后即移除。服务不读取 fixture.json。
- iOS 测试使用同一 HTTPS 根地址，按需从 fixture.json 注入合成注册和身份，Bundle ID 为 `test.local.airsim`。给专用测试 URLSession 提供 ca.cer 锚，或仅在专用可丢弃模拟器执行 `xcrun simctl keychain <UDID> add-root-cert "$d/ca.cer"`。不改 Mac 全局信任、不关闭 TLS 校验。证书 30 天后过期，`./local.sh renew` 更换测试 CA 后重新信任。真机的回环指向手机自身。
- `./local.sh stop` 停止，`./local.sh start` 恢复，`./local.sh down` 仅拆本地容器和网络，卷保留。重新使用 `./local.sh up`。改端口请同时指定新 `AIRSIM_LOCAL_PORT` 和空的专属 `AIRSIM_LOCAL_DIR`，后续沿用同一组值。不要复用已有项目、测试身份或数据卷。

自动测试从源码 `push-relay-worker/` 运行。最后一项另建随机端口、临时目录、独立容器与卷，结束清理，仅使用合成身份和临时密钥。

```sh
npm run check && npm test
cd self-hosted
npm ci --no-audit --no-fund && npm test
node --test --test-reporter spec private/e2e.mjs
```

覆盖双域回源、mTLS 错误信任和缺证书、HTTPS 和 WSS 鉴权、拒绝管理和反馈入口、双卡心跳、定向拨号与命令结果、来电和状态、双向二进制透传、加密收信、拒绝明文发信、两种 APNs 环境的模拟路由和 topic、异常退出、只读迁移、卷与日志扫描、密钥轮换、冷备恢复、篡改和正式入口配置拒绝。不会拨号、发真实短信或验证 Apple 投递。旧版测试目录没有新密钥时另选独立目录、端口和项目。不能在原卷就地初始化。

可设 `AIRSIM_RELEASE_ROOT` 为独立的本机空目录，运行 `./release.sh` 后用已加载镜像做同版回归。从仓库根目录执行 `AIRSIM_TEST_IMAGE="$AIRSIM_IMAGE" ./tests/sms-out/test.sh relay`，其中镜像标识取自离线包 release.env。迁移用例需将 AIRSIM_LEGACY_REVISION 设为本地已有的旧版 Relay 提交。该项另需 Swift、JDK 17、Android 35 和按源码 android/phone-control-app/build.sh 校验并解出 classes.jar 的 Shizuku 依赖。仅运行桌面模拟器桩和隔离 Docker，不启动真实设备。

维护时核对 [Caddy HTTPS 上游 Host 处理和 TLS 参数](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy#https)、[SQLite Durable Object 事务](https://developers.cloudflare.com/durable-objects/api/sqlite-storage-api/#transaction) 和 [Node 认证加密接口](https://nodejs.org/api/crypto.html#cryptocreatecipherivalgorithm-key-iv-options)。以固定版 workerd 的 workerd.capnp 和合成联调结果为准。

## 配置与隐私

生产配置只读挂载专用目录。里面仅放从 config.example.json 填好的 config.json 和本团队 PKCS#8 P-256 签名密钥 AuthKey.p8。容器以 1000:1000 运行，确保该 UID 可读且主机其他用户不可读，例如由 root 持有的 0700 父目录内为容器单独建立 0700 子目录及 0600 文件，子目录和文件属主 1000。不要把任何私钥、令牌或配置正文放入 Git、命令参数、环境变量、工单或日志。

| 设置 | 要求 |
| --- | --- |
| PRIVATE_ORIGIN | 主 HTTPS 根地址，无路径、查询或结尾斜杠。与站点、iOS AirSIMPushRelayURL 和配对回传的 relay_url 一致。 |
| PRIVATE_ORIGIN_ALIASES | 逗号分隔的额外 HTTPS 根地址。保留现有两个站点、主地址和客户端绑定。 |
| PRIVATE_DEVICE_VERIFIER | **仅全新空卷离线 init 需要**，来自可信端对设备秘密原字符串求 SHA-256 的 64 位小写十六进制值，与设备 UUID 派生一致。按认证秘密保护，通过受限文件安全交接。绝不从网络请求提取、粘贴到命令或写进模板，不用于端到端加密。旧卷省略此项。 |
| PRIVATE_DEVICE_ID | 本人 iPhone 的完整小写设备 UUID，来自 PushDeviceIdentity，非 UDID、八位提示或设备密钥。须在设备本机取得，原版设置页只显示后缀。首次注册也核对密钥派生的 UUID。 |
| ALLOWED_BUNDLE_ID | 自签主 App 的实际 Bundle ID，禁止占位值或作者标识。来电 topic 为主 ID 加 .voip，普通通知为主 ID。Watch 和 Live Activity 不注册云端直推。 |
| APNS_TEAM_ID / APNS_KEY_ID | 自有团队签名密钥对应的两个 10 位 ID，密钥需有对应应用和环境权限。缺材料时正式入口拒绝启动。 |
| APNS_ENVIRONMENT | 签名 entitlement 为 development 时用 sandbox，发行或 TestFlight 用 production。按实际签名核对 iOS AirSIMAPNSEnvironment。每套环境独立项目、卷、站点和配置，拒绝串用。 |
| ALLOW_PLAINTEXT_SMS_OUT | 固定 false。设置为 true 时服务拒绝启动。 |

- 只允许同一设备身份。Relay 注册不是 Android 与 iPhone 的配对。使用两端 v0.9.11 云端配对协商 E2E 密钥，检查 `/healthz` 中 `e2e_sms=1`，确认 iOS 通知扩展具备对应的 App Group、钥匙串访问与签名。换地址后重新配对并确认密钥。禁用第三方 webhook、反馈和其他外发。私有服务关闭 Dashboard、虚拟来电、反馈与通用互联网 fetch。正式推送只通过本机桥接连接 [Apple APNs](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns)。
- 本包只对接 Duo 220 和 Android Personal 161 的密封业务协议。设备登记和请求仅接受 v2 角色 HMAC，旧的 v1 或明文命令不再受理。健康响应须含 sealed_cloud=1、e2e_sms=1、e2e_sms_out=1、agent_command_routing=1 和 plaintext_sms_out=0。鉴权校验值等同敏感路由权限，严禁输出。网络请求不能自举或替换既有身份。
- 控制、卡表、状态、通知和回执由配对端持钥。代理和 Relay 可见 IP、长度、时间、路由别名、重试、推送目标与类型。WSS 角色签名在 Authorization 中，媒体路径只用随机秘密的摘要。禁止记录 URL 参数、请求头和正文，核实 CDN 回源证书与缓存、日志策略。端点核对指纹后才启用。受理或推送成功不能证明已读或实际拨通。
- 迁移前先隔离旧客户端和未决操作，保留受保护的冷备，确认新三端及钥匙串权限后整体恢复。切勿将 219/160 与新协议混用或在旧客户端启用未受保护的回退。

## 回源与进程边界

- 两个 HTTPS 站点导入同一 `relay.caddy`，保留前端 HTTP/2、WSS、流式二进制、原 Host（含端口）、`log_skip`、`no-store`、64 KiB 请求限制及通用错误页。仅专网内的 workerd 在 8787 提供 TLS 1.3，强制验证专用客户端 CA，关闭公共 CA 信任。Caddy 按内网 SAN 和专用服务端 CA 校验，内部用 HTTP/1.1 over TLS 支持 WebSocket Upgrade。无明文监听、重试到其他站点或跳过校验选项。Caddy 和 CDN 的 TLS 终止处仍可见外层数据，宿主 root、Docker 控制者和进程内存属于信任边界。
- 私有 APNs 桥只用容器内 0700 tmpfs 的 Unix 套接字 `/tmp/apns.sock`，仅传指定 Apple 域名、设备路径、必要推送头与 JSON。此段靠进程和文件权限隔离，未另加密。Node 和 workerd 可读 provider 签名、目标 token 和载荷。公网 APNs 使用校验证书的 HTTP/2 TLS。容器回环 8789 仅供健康和清理，8791 仅在离线读写或启动校验阶段临时存在，业务运行时无导出路由。禁止发布这些端口、共享 PID/网络命名空间或挂载 Docker socket。
- 单实例独占卷。容器以 1000:1000 运行，根只读，仅状态卷及受限 tmpfs 可写，禁新增权限、能力、交换余量和 core。workerd 标准流丢弃，临时配置加载后解除链接。启动失败只提示类别。健康检查验证实际 TLS 监听、名称、CA、叶证书、套接字权限、临时配置移除和容器回环业务探测。网关客户端凭据仅放 Caddy，须另从两站确认完整握手。

## 密钥与证书

仅在经授权的离线环境操作。不要在 Git、Docker 构建上下文、持久状态卷、可读共享目录或备份文件旁生成密钥。下面的路径变量均由部署者在受保护的空目录配置。签发机用受限 tmpfs，禁 shell 跟踪。脚本拒绝覆盖原目录，分别生成两套独立 P-256 根和唯一用途叶证书，校验后移除签发私钥。仅复制最终材料。

```sh
umask 077
./link.sh "$NEW_LINK"
openssl verify -CAfile "$NEW_LINK/relay/server-ca.pem" -purpose sslserver -verify_hostname airsim-private-relay "$NEW_LINK/relay/server.pem"
openssl verify -CAfile "$NEW_LINK/relay/client-ca.pem" -purpose sslclient -verify_hostname airsim-private-caddy "$NEW_LINK/edge/client.pem"
openssl x509 -in "$NEW_LINK/relay/server.pem" -noout -checkend 1209600
openssl x509 -in "$NEW_LINK/edge/client.pem" -noout -checkend 1209600
```

1. 仅将 `edge/` 的 client.key、client.pem、server-ca.pem 提供给共享 Caddy，目录只读映射至 `/run/airsim-edge`。可用 Caddy **已有受限非站点目录** 并只调整本片段路径。不要放进可下载根目录或会被通配 import 的位置。仅给网关实际 UID 读取权限。若须重建共享网关才能加挂载，先停止切换，另行安排。
2. `relay/` 包含 server.key、server.pem、server-ca.pem、client-ca.pem。另从外置秘密管理系统独立供应 `store.key` 和 `receipt.key` 至同一专属运行时目录 `AIRSIM_RELAY_KEYS`。不含网关私钥或备份密钥。另备 `AIRSIM_BACKUP_KEY` 指向独立的密钥文件，仅离线工具读取。三把对称密钥均为独立随机 32 字节原始二进制。首次可在不同安全目录分别用 `openssl rand -out "$UNUSED_FILE" 32` 生成，每次指定全新文件，之后不得直接重跑覆盖。单独托管、备援、审计和撤销，在线只读注入，勿用环境变量传内容。宿主限制目录 0700，文件 0600 或 0400，容器 UID 可读。配置和 APNs 签名文件同样保护。
3. 两种叶证书均有效 90 天，至少提前 14 天双向检查，由外部监控告警。轮换时先生成全新独立套件，保留原存储密钥。在停写、结束通话并仅暂停这两个站点期间替换两侧，重建本项目 Relay，按既有流程验证并平滑重载网关。撤销旧信任根、关闭旧长连接，复核错误 CA 和无证书被拒。任何一侧泄露都要更换相应材料，不再信任旧根。失败时仅回到未泄露且有效的上一套 mTLS 配对，或让两站保持不可用。

## 状态、保留和恢复

- 私有适配器将注册表、LocalKV 镜像、Agent 状态、命令、重试、回执、通话索引和 Live Activity token 等的逻辑键和值一起用 AES-256-GCM 密封后写入 SQLite。每个对象固定 64 个分组，按独立 HMAC 索引定位。HKDF 分离环境、设备、应用、用途和对象，每次写入另取随机 32 字节盐派生写入密钥及随机 12 字节 IV，认证版本、对象和分组。对象名不使用设备 UUID，媒体名用 HMAC。旧作用域含设备、主域、Bundle、APNs 环境和 Team，原样校验。数据库文件名、分组、长度、修改时间、WAL、闹钟时序等仍可能泄露活动模式。限小型单设备实例，全量列举和启动校验有成本，离线工具 tmpfs 限 128 MiB。容量不足应停写保留源，评估资源后另做迁移。
- 保留首次登记校验值与最小投递信息。新命令使用 sealed-command: 前缀，终态只留带密钥的原意图摘要、路由及密封回执。旧命令保留隔离且不能再次执行，迁移中禁止仍有效的待执行记录。通话随机秘密只存在于端点信封。二进制音频仅转发。
- 通知占用约 60 秒、成功标记 7 天，快照保留 180 秒，命令 120 秒，过期后另给 10 分钟查回执。按计划清理到期状态和旧心跳，KV 有每小时定时任务。新心跳内容对服务器不可见，不按旧 Dashboard 离线判断删除固定登记身份。旧令牌由新注册覆盖。监测清理失败和容量。逻辑清理不能抹除旧介质副本。

- 新卷的 `init` 在密封状态中写入一次性离线校验值，之后从外置配置去掉该字段。首次成功登记用原登记哈希取代它。未初始化、缺密钥、错误绑定、数据破损或部分迁移无法直接上线。仅配置 UUID 不会授权首个请求。不要将初始化变成容器自动重启步骤。旧卷迁移、恢复只用原登记或原待初始化绑定，冲突拒绝。
- 离线 `vault.sh` 限未运行的命名卷，禁网络和容器日志，仅挂配置及所需密钥。迁移从只读源含 WAL 的 tmpfs 副本读取，由同版本 workerd 解码。备份只含业务快照，使用独立密钥和绑定上下文认证加密，不包含证书、原始密钥文件或配置目录。恢复和导入均需新空卷，拒绝仍有效的待执行命令，过滤过期项并保留防重宽限。校验重读一致后才原子发布 `sealed-v1`。遇到 `.building` 或异常中断，保留旧卷，检查失败原因后在另一空卷重新执行。不要重命名半成品或清空源卷。

## 离线打包和切换

仅在整合提交、审查和单独授权发布后执行。源码目录 `./release.sh` 从已提交 HEAD 构建固定基础镜像的 Linux amd64 离线包，含版本、校验清单和脚本，不含模拟器、证书或配置正文。不要推送镜像。目标主机先从可信渠道校验版本和哈希，核实架构及网络、卷和项目名称。以下使用一个新项目名，不复用已存在实例。记录原项目和网关状态。先暂停两站、核实无通话、无待发短信或未决操作，停止旧 Relay 且确保不会自行重启。

```sh
sha256sum -c SHA256SUMS
docker load -i image.tar.gz
export AIRSIM_IMAGE="$(sed -n 's/^AIRSIM_IMAGE=//p' release.env)"
export AIRSIM_PLATFORM="$(sed -n 's/^AIRSIM_PLATFORM=//p' release.env)"
export AIRSIM_VOLUME=airsim-secure_state
export AIRSIM_SETTINGS AIRSIM_RELAY_KEYS AIRSIM_LEGACY_VOLUME AIRSIM_BACKUP_KEY
docker compose -p airsim-secure -f compose.yaml config --quiet
docker compose -p airsim-secure -f compose.yaml create
```

按场景只选一个离线入口。已有旧卷用 `./vault.sh migrate`，将 AIRSIM_LEGACY_VOLUME 指向停机旧卷。全新部署用 `./vault.sh init`，校验值由可信设备侧安全导出能力提供，未取得时不要用新卷替代旧卷。恢复用 `./vault.sh restore "$BACKUP_FILE"`。新卷验证须用已移除初始化字段的受限配置。

```sh
./vault.sh verify
docker compose -p airsim-secure -f compose.yaml up -d --wait --wait-timeout 90
docker compose -p airsim-secure -f compose.yaml ps
```

1. 只将既有 Caddy 容器接入新专网，记录新连接，需要时使用 `docker network connect airsim-secure_edge "$CADDY_CONTAINER"`。不要让同名上游同时连网。仅替换这两站的处理片段，保持旧域名和已有站点证书管理，避免重复定义或通配导入片段。按网关既有方式先验证完整合并配置，再平滑 reload。不得覆盖全局设置或操作其他站点。
2. 先在无公网合成环境复测。后续获准上线时分别验两域 HTTPS、HTTP/2、WSS、证书与健康探测、明文发信关闭、无权请求、管理 404、流式双向音频及原其他站点。Docker unhealthy 需外部监控，健康不证明真实推送、设备和音频就绪。
3. 冷备前同样停止写入与本项目，使用已核验的当前卷名和全新受限文件路径，执行 `./vault.sh backup "$BACKUP_FILE"`。记录可信时间、版本和密文摘要，在新空卷演练恢复后再恢复服务。单独保管配置、专用密钥与版本，禁明文 tar 管道、调试输出和自动上传。轮换 store.key 时用旧钥备份、新 store.key 及原 receipt.key 和匹配备份密钥恢复。轮换备份密钥时重做冷备并验证。receipt.key 跨恢复必须保持一致，单向标识不可反推。泄露时暂停并撤销相关访问，保留防重记录，待最长 7 天防重窗口及所有待处理任务核销后另行规划受控重建，不能直接热替换。
4. 备份认证不防整卷或同一位置旧密文重放。备份过时可能丢失去重记录、复活已撤销凭据。恢复前用外部受保护的时间、版本和摘要记录确认最新，核对设备及未决副作用，禁止盲重放。暂停期间保留唯一只读旧卷，按授权设定最短回退期，旧明文副本单独加密隔离，期满依批准销毁。不要对历史备份执行自动清理。
5. 回退前先停两站及本项目，核查新写入和未决副作用，保留当前加密冷备。仅可切回兼容 mTLS 和加密格式的已验证版本与对应新鲜状态。若只有旧 HTTP 版，只能保持两站关闭、隔离旧卷，在离线环境恢复，再重新迁移。不得退回明文回源、覆盖原卷或默认重发。撤销时仅撤本次新增的两站配置、网络连接和本项目容器，保留卷和密钥。禁止全局 prune 或 down -v。
