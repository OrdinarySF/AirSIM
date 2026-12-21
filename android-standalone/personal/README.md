# AirSIM Personal 主机

> Duo 220 和 Android Personal 161 的云端协议、兼容性和测试见[个人版云端信封](../../docs/personal-sealed-cloud.md)。下文的旧版云端路径、凭据、推送及切换步骤仅供历史对照。

个人版是独立安装的 Standalone 变体。它沿用 `com.airsim.phonecontrol.standalone.personal`、原有 Provider 名、系统角色、配置文件、密钥别名和记录格式。覆盖升级必须使用原签名，切勿卸载或清数据。代码、许可和第三方声明以仓库根目录为准。

## 结构与约束

- `build-personal.sh` 调用 `personal/manifest.py` 派生清单。Personal 以自己的源码目录优先，编译清单组件、Root / Shizuku / 音频进程入口及依赖。普通 Standalone 和 Bridge 使用原目录。两个 `HostProfile` 分别处理可选输出，个人版不启动 VoBLE、AVF 或额外的消息转发。
- `MainActivity` 管理页面栈和前台刷新，`HostReader` 在后台读取系统能力，`HostState` 独立判断可用性。视图不接触号码、短信、授权材料和原始日志。新配对窗口及指纹核对单独保护。个人版读取旧注册时只在内存中补齐缺项，避免异步刷新覆盖新配对或撤销操作。
- 云端状态使用当前连接配置生效期间的心跳，最长 150 秒。命令可用性使用同一代的 WebSocket 或 30 秒内成功的 HTTP 轮询。两者都不能证明 Duo 在前台。直连状态需要网关、近 45 秒内通过 HMAC 和防重放的请求及仍有效的配对。多台曾配对的设备不按猜测归属。
- 按卡收发和通话控制继续走原命令管道。私有云地址随配对传入，保留自定义局域网网段和端口。个人版不会上传缺少密钥的明文短信，也拒绝云端明文发信命令。授权后的本地发送保留。音频桥就绪仅说明本机通道状态。
- 默认电话要求系统拨号入口和通话界面。默认短信要求系统 SENDTO、回复和短信、彩信处理组件。保留这些入口及小米可选兜底，主屏不展示本机通话记录、收件箱或通讯录。

## 云端加密发信（160）

与 Duo 219 和私有 Relay 配合，沿用双端已确认的语音指纹。云端只接收指定设备和订阅的加密命令，跨进程重启防重，系统结果回传密文。旧端和无法确认的 SIM 禁止云端代发。详见[协议、升级和回退](../../docs/personal-encrypted-sms.md)。

## 短信能力与推送回执（159）

API 33 起优先识别 `FEATURE_TELEPHONY_MESSAGING`。缺少该声明或版本更低时，同时要求设备声明电话硬件且系统报告支持短信。仅有数据卡、已插卡或已授权都不足以证明支持短信。能力检查用于主屏、短信详情和共享发信执行器。广播、收件箱补收和小米通知监听独立入队，不要求将 AirSIM 改为默认短信应用。

个人版仅在内存中显示当前连接的短信回执，重启、切换配对或关闭云端后不沿用。Local ACK 只确认本地同步。心跳和密钥只反映连接和配置。队列、去重编号和退避沿用原实现。

| 短信接口结果 | 含义 |
| --- | --- |
| 502，`error` 为 `APNs delivery failed` | 云端推送失败，等待重试。同批其他短信成功不会清除该提示。 |
| 202，`pushed=true` | APNs 已接受本次推送。原失败项重试获此回执后可显示恢复。 |
| 202，`duplicate=true` | Relay 确认此前已处理，无新增推送。 |
| 明确拒绝加密信封的 400 | 沿用原规则结束该条云端尝试，不显示等待重试。 |
| 无法确认的响应、网络异常或其他错误 | 沿用上传器退避重试。无明确回执的 2xx 也不确认出队。 |

159 在云端确认并写入队列后记录 `standalone_sms_upload_confirmed receipt=pushed` 或 `receipt=duplicate`。158 仅记录失败。验证时只核对状态和时间，勿导出短信、交付编号或注册材料。收到回执不能证明 Duo 收到、解密或显示通知。

## 构建与验证

在仓库根目录，使用 JDK 17、Android SDK 35 和 Build Tools 35.0.0。设置 `JAVA_HOME`、`ANDROID_SDK_ROOT`、`APKANALYZER`。签名沿用共享脚本的环境变量，通过本机凭据提供，不写入源码。普通回归使用默认调试构建，个人版覆盖测试使用原签名。

```sh
./android-standalone/test.sh
sh android/phone-control-app/test-sim-signals.sh
./tests/voice/test.sh relay
AIRSIM_ANDROID_BUILD_VARIANT=release ./android-standalone/build-personal.sh
apk=android-standalone/build/personal/AirSIM-Personal-ASV1-release.apk
./android-standalone/test-personal.sh "$apk"
apksigner verify --verbose --print-certs "$apk"
```

### 可选的隔离模拟器回归

只用全新无账号的 API 36 AVD。以下示例将串号固定到专用 `DuoHost`，使用同签名的 160 和 161 APK。测试 APK 独立构建，签名与被测包相同。它会在空白测试实例中写入合成配对和一条合成队列记录，再撤销这些测试授权并用新的合成设备重新配对。不要将测试 APK 分发或装到私人设备。测试服务只在本机回环监听，临时证书只在测试进程生效。关闭 AVD 外网访问，保留 adb reverse。使用支持 `-addext` 的 OpenSSL。

```sh
set -eu
serial=emulator-5674
device() { adb -P "${ANDROID_ADB_SERVER_PORT:?}" -s "$serial" "$@"; }
device emu avd name | grep -qx DuoHost
pkg=com.airsim.phonecontrol.standalone.personal
if device shell pm path "$pkg" | grep -q package; then exit 1; fi
fixture() {
  result=$(device shell am instrument -w -e step "$1" com.airsim.personal.fixture/com.airsim.phonecontrol.UpgradeTest)
  printf '%s\n' "$result"
  printf '%s\n' "$result" | grep -q "$1 passed"
}
tmp=$(mktemp -d)
mkdir "$tmp/assets"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 -keyout "$tmp/loopback.key" -out "$tmp/assets/loopback.crt"
android-standalone/personal/test/build-fixture.sh "$tmp"
device install --no-incremental "$OLD_APK"
device shell cmd role add-role-holder android.app.role.DIALER "$pkg"
device install --no-incremental "$tmp/fixture.apk"
fixture seed
device install --no-incremental -r "$apk"
fixture from160
fixture restart
python3 android-standalone/personal/test/loopback.py "$tmp" > "$tmp/events" &
server=$!
device reverse --no-rebind tcp:45763 tcp:45763
fixture cloud
fixture missing
fixture sample
fixture revoke
fixture pair
kill "$server"
device reverse --remove tcp:45763
grep -q encrypted-sms "$tmp/events"
grep -q 'authenticated-wss 2' "$tmp/events"
if grep -q FAIL "$tmp/events"; then exit 1; fi
device uninstall com.airsim.personal.fixture
rm -rf "$tmp"
```

`sample` 只让测试 APK 在独立测试窗口渲染双卡样例约八秒，生产包无测试开关。在测试结束后丢弃一次性 AVD。测试失败时也要关闭本次回环服务、移除反向转发并清理本次临时目录。
