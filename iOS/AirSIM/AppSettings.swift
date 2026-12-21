import SwiftUI
import UIKit

enum AppInformation {
    static let repositoryURL = URL(string: "https://github.com/kai-wu-cortex/AirSIM")!
    static let releasesURL = repositoryURL.appendingPathComponent("releases")
    static var version: String { version(info: Bundle.main.infoDictionary ?? [:]) }

    static func version(info: [String: Any]) -> String {
        let name = (info["CFBundleShortVersionString"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let build = (info["CFBundleVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard let build else { return name ?? "未知版本" }
        return "\(name ?? "未知版本") (\(build))"
    }
}

/// 集中提供移动设备名称，避免 iPhone 上继续出现硬编码的 iPad 文案。
enum DeviceContext {
    static var displayName: String {
        UIDevice.current.userInterfaceIdiom == .phone ? "iPhone" : "iPad"
    }

    static var symbolName: String {
        UIDevice.current.userInterfaceIdiom == .phone ? "iphone" : "ipad"
    }
}

/// iPhone/iPad 端保留 Mac 版的外观选项。
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return L10n.t("跟随系统")
        case .light: return L10n.t("浅色")
        case .dark: return L10n.t("深色")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case system, zh, en
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return L10n.t("跟随系统")
        case .zh: return "简体中文"
        case .en: return "English"
        }
    }
}

enum AppTheme: String, CaseIterable, Identifiable {
    case forest, sky
    var id: String { rawValue }
    var title: String { L10n.t(self == .forest ? "墨绿" : "天蓝") }
    var accent: Color { self == .forest ? Color(red: 0.12, green: 0.47, blue: 0.38) : Color(red: 0.12, green: 0.56, blue: 0.88) }
}

/// Snapshot this preference when a call begins; never reconfigure live audio
/// because a settings view or another scene changes defaults mid-call.
enum CarrierRingbackPreference {
    static let key = "airsim.carrier-ringback-enabled"
    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }
    static func allowsReceiveOnly(enabled: Bool, outgoing: Bool, state: CallLifecycleState) -> Bool {
        enabled && outgoing && state == .connecting
    }
}

@MainActor
final class AppSettings: ObservableObject {
    @Published var theme: AppTheme {
        didSet { UserDefaults.standard.set(theme.rawValue, forKey: "airsim.ui-theme") }
    }
    @Published var appearance: AppAppearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: L10n.appearanceKey) }
    }
    @Published var language: AppLanguage {
        didSet { UserDefaults.standard.set(language.rawValue, forKey: L10n.languageKey) }
    }

    init() {
        let defaults = UserDefaults.standard
        theme = AppTheme(rawValue: defaults.string(forKey: "airsim.ui-theme") ?? "sky") ?? .sky
        appearance = AppAppearance(rawValue: defaults.string(forKey: L10n.appearanceKey) ?? "") ?? .system
        language = AppLanguage(rawValue: defaults.string(forKey: L10n.languageKey) ?? "") ?? .system
    }
}

/// 与 Mac 版一致的轻量本地化方案，避免首版引入重复字符串资源。
enum L10n {
    static let appearanceKey = "airsim.appearance"
    static let languageKey = "airsim.language"

    static var effectiveLanguage: AppLanguage {
        let saved = AppLanguage(rawValue: UserDefaults.standard.string(forKey: languageKey) ?? "") ?? .system
        if saved != .system { return saved }
        return (Locale.preferredLanguages.first ?? "").lowercased().hasPrefix("zh") ? .zh : .en
    }

    static func t(_ key: String) -> String {
        guard effectiveLanguage == .en else { return key }
        return english[key] ?? key
    }

    private static let english: [String: String] = [
        "收到的短信会显示在这里。": "Incoming texts will appear here.",
        "完成通话后，记录会显示在这里。": "Calls will appear here when they end.",
        "联系人会从系统通讯录同步。": "Contacts are synced from your address book.",
        "完成连接或授权后即可使用。": "Connect a phone or grant access to get started.",
        "请检查收件人和短信内容": "Check the recipient and message.",
        "电话": "Phone", "设备": "Devices", "高级设置": "Advanced Settings", "确定": "OK", "完成": "Done",
        "号码": "Number", "本机号码": "My number", "昨天": "Yesterday", "回拨": "Call Back",
        "通话详情": "Call Details", "通话时间轴": "Call History", "呼叫失败": "Call Failed",
        "通话时长 %d 分 %d 秒": "%d min %d sec", "未找到匹配号码": "No matching numbers",
        "暂无未接来电": "No missed calls", "拨号键盘": "Keypad", "复制号码": "Copy Number",
        "粘贴号码": "Paste Number", "粘贴": "Paste", "通话记录筛选": "Filter calls",
        "将全部未接来电标为已读": "Mark all missed calls as read", "删除全部记录": "Delete All Calls",
        "SIM 未知": "Unknown SIM", "SIM 未记录": "Unknown SIM", "来源设备未记录": "Unknown phone",
        "安卓默认卡": "Android default", "请选择设备和 SIM 卡": "Choose phone and SIM",
        "请先在设备页添加手机": "Add a phone in Devices", "线路已变化，请重选": "Reselect line",
        "原线路不可用，请手动选择设备和 SIM 卡": "Original line unavailable. Choose a phone and SIM to call back.",
        "设备或 SIM 卡已变化，请重新选择后拨号": "The phone or SIM changed. Choose a line before calling.",
        "无法连接所选设备，请检查网络或在设备页重新连接": "Phone unreachable. Check your network or reconnect in Devices.",
        "发送线路已变化，请重新选择": "The selected line has changed. Choose a line again.",
        "轻点删除一位，长按连续删除": "Tap to delete one digit. Hold to keep deleting.",
        "选择一段对话": "Select a conversation", "从左侧选择短信，或新建一条短信。": "Select a message or start a new one.",
        "选择联系人": "Choose Contact", "从通讯录选择": "Choose from Contacts", "输入号码或姓名": "Number or name",
        "收件人：": "To", "联系人与发送线路": "Contact and Line", "发送线路与联系人": "Line and Contact",
        "发送线路": "Send from", "正在发送": "Sending", "全部已读": "Mark All as Read", "刷新短信": "Refresh Messages",
        "短信提示": "Messages", "返回短信": "Back to Messages", "打开短信输入键盘": "Show Keyboard",
        "复制验证码": "Copy Code", "删除会话": "Delete Conversation",
        "通讯录权限已关闭": "Contacts access is off", "前往系统设置": "Open Settings",
        "添加设备": "Add Device", "暂无配对设备": "No paired phones", "重新连接": "Reconnect",
        "电量": "Battery", "信号 %d / 4": "Signal %d / 4", "信号未知": "Unknown signal",
        "上次在线": "Last seen online", "局域网": "Local network", "蓝牙": "Bluetooth", "云端": "Cloud",
        "已连接": "Connected", "仍有设备离线，请检查网络或蓝牙": "Some phones are still offline. Check Wi-Fi and Bluetooth.",
        "尚未获取 SIM 信息": "SIM information unavailable", "通知已关闭，可能错过来电与短信": "Notifications are off. You may miss calls or messages.",
        "短信密钥保存失败，请重新云端配对": "SMS key not saved. Pair again with cloud notifications.",
        "设备详情": "Device Details", "连接与设备": "Connections", "来电与短信": "Calls and Messages",
        "灵动岛与小组件": "Live Activities and Widgets", "外观与偏好": "Appearance",
        "帮助与诊断": "Help and Diagnostics", "关于 AirSIM": "About AirSIM", "主题": "Theme",
        "语言与辅助功能": "Language and Accessibility", "系统权限": "Permissions", "安卓下载与更新": "Android Updates",
        "详细日志与技术信息": "Logs and Diagnostics", "蓝牙配对": "Pair via Bluetooth",
        "自动发现配对": "Discover Nearby", "手动地址配对": "Enter Address", "公网域名配对": "Pair Using a Domain",
        "先在安卓 AirSIM 打开一次性配对窗口，再选择连接方式。": "Start one-time pairing in AirSIM on Android, then choose a connection.",
        "同一 Wi-Fi 或安卓热点": "Same Wi-Fi or Android hotspot", "在两端核对安全码": "Compare codes on both devices",
        "手动 IP、Tailscale 或其他 VPN": "IP address, Tailscale or VPN", "试验性 · 需要可信 TLS 证书": "Experimental. Requires a trusted TLS certificate.",
        "云端 Relay": "Private Relay", "测试连接": "Test Connection", "服务器可达": "Server reachable",
        "连接失败，请核对地址和证书": "Connection failed. Check the address and certificate.",
        "复制本机设备标识": "Copy Device ID", "请解锁设备后重试": "Unlock and try again",
        "已复制，有效期一分钟": "Copied for one minute",
        "用于私有服务器准入。仅复制标识，不包含密钥或令牌。": "For Relay access. Only the identifier is copied. Keys and tokens stay on this device.",
        "允许此服务器读取发出的短信": "Allow this server to read outgoing texts",
        "云端发信不是端到端加密。服务器也必须允许明文发信。此开关不影响本地发送或加密接收。": "Cloud sending is not end-to-end encrypted. The server must allow plaintext SMS. Local sending and encrypted reception are unaffected.",
        "私有服务器已禁用明文短信。请连接局域网或蓝牙后重试。": "This server blocks plaintext SMS. Connect over Wi-Fi or Bluetooth and retry.",
        "无法确认服务器的发信策略。正文未提交，请检查连接或使用本地线路。": "Could not verify the SMS policy. No message was submitted. Check your connection or use a local link.",
        "云端发送会让服务器读取正文。请使用本地线路，或在高级设置中明确允许。": "The server can read cloud messages. Use a local connection or allow this in Advanced Settings.",
        "纯本地模式已开启": "Local only", "滑动开启纯本地模式": "Slide for local only", "了解纯本地模式": "About local mode",
        "仅本地连接 · 云端已停用": "Cloud disabled", "按连接偏好运行": "Using connection preferences",
        "自动": "Automatic", "来电通知、短信与转发": "Notifications, messages and forwarding", "桌面与锁屏展示": "Home and Lock Screens",
        "Standalone · GitHub 正式版本": "Standalone releases on GitHub", "天蓝": "Blue", "墨绿": "Green",
        "云端通话": "Cloud Calls", "当前模式启用": "Enabled", "当前未使用": "Inactive", "纯本地已阻止": "Blocked in local mode",
        "保存 Relay 地址": "Save Relay URL", "正在保存…": "Saving…", "连接安卓手机": "Connect an Android phone",
        "开始配对": "Start Pairing", "连接模式": "Connection Mode", "稍后在设备页配对": "Pair later in Devices",
        "添加蓝牙设备": "Add Bluetooth Device", "下载安卓端 · Standalone": "Download AirSIM for Android",
        "开启安卓端 AirSIM 和音频桥": "Open AirSIM and the audio bridge on Android",
        "打开两台设备的蓝牙": "Enable Bluetooth on both devices", "按所选模式准备网络或蓝牙": "Connect to Wi-Fi or enable Bluetooth",
        "核对配对安全码并完成认证": "Check the pairing code on both devices",
        "选择连接方式后，在安卓端开启一次性配对。": "Choose a connection, then start one-time pairing on Android.",
        "通话连接方式": "Call Connection", "纯本地模式": "Local Only", "蓝牙连接": "Bluetooth", "局域网与 VPN": "Local Network and VPN",
        "本地连接检查": "Local Connection", "云端连接自检": "Cloud Diagnostics", "检查连接": "Check Connection",
        "使用指南": "User Guide", "提交反馈": "Send Feedback", "通知转发": "Notification Forwarding",
        "蓝牙链路状态": "Bluetooth Status", "后台运行": "Background Activity", "当前连接详情": "Connection Details",
        "本地、蓝牙与云端状态": "Local, Bluetooth and cloud status", "服务器地址与音频缓冲": "Server and audio buffer",
        "返回通话": "Return to Call", "查看短信": "View Messages", "收起通话": "Minimize Call",
        "正在呼叫 · 尚未接通": "Calling…", "AirSIM 来电": "Incoming Call", "AirSIM 通话": "AirSIM Call",
        "全部": "All", "未接来电": "Missed", "搜索号码": "Search numbers",
        "%d 次通话": "%d calls", "信息 · 短信": "Text Message",
        "拨号": "Dial", "最近": "Recents", "最近通话": "Recents", "短信": "Messages", "联系人": "Contacts", "通讯录": "Contacts", "设置": "Settings",
        "输入号码": "Enter number", "接听": "Accept", "拒接": "Decline", "挂断": "End", "静音": "Mute",
        "取消静音": "Unmute", "扬声器": "Speaker", "录音": "Record", "停止录音": "Stop Recording", "通话中": "On Call",
        "等待接听": "Waiting", "正在重连": "Reconnecting", "暂无通话记录": "No Recents", "新信息": "New Message", "收件人": "To",
        "短信内容": "Message", "发送": "Send", "已发送": "Sent", "取消": "Cancel", "刷新": "Refresh", "暂无短信": "No Messages",
        "读取后自动清理模块短信": "Auto-clean module SMS after reading", "清空全部短信": "Clear all SMS",
        "搜索姓名或号码": "Search name or number", "授权访问通讯录": "Allow Contacts Access", "通讯录为空": "No contacts",
        "搜索姓名、号码或短信内容": "Search name, number or message", "未找到匹配的短信": "No matching messages",
        "状态": "Status", "通用": "General", "网络": "Network", "定位": "Location", "eSIM / 卡片": "eSIM / Card",
        "AT 调试": "AT Debug", "网络诊断": "Network Diagnostics", "运营商": "Operator", "SIM 卡": "SIM Card",
        "网络模式": "Network Mode", "信号强度": "Signal", "下载速度": "Download", "上传速度": "Upload",
        "本次流量": "Session Data", "允许 4G 上网": "Allow 4G Data", "检查 4G 出口": "Check 4G Route",
        "检查代理出口": "Check Proxy Route", "重启模块": "Reboot Module", "GPS 定位": "GPS Positioning",
        "等待定位": "Waiting for fix", "坐标": "Coordinates", "卫星": "Satellites", "卡片类型": "Card Type",
        "下载新 Profile": "Download New Profile", "通讯录检测": "Phonebook Check", "AT 指令": "AT Command",
        "发送 AT": "Send AT", "外观": "Appearance", "显示模式": "Display Mode", "语言": "Language", "跟随系统": "Follow System",
        "浅色": "Light", "深色": "Dark", "模块代理": "Module Agent", "在线": "Online", "离线": "Offline",
        "未查看": "Unseen", "标为已读": "Mark as Read", "全部标为已读": "Mark All as Read",
        "%d 条未读短信": "%d unread messages",
        "未接": "Missed", "呼入": "Incoming", "呼出": "Outgoing", "处理中": "Working", "保存": "Save",
        "删除": "Delete", "切换": "Switch", "重命名": "Rename", "错误": "Error",
        "清空": "Clear", "清空号码": "Clear number",
        "复制": "Copy", "选择文本": "Select", "更多…": "More…",
        "选择短信": "Select Message", "取消选择": "Cancel Selection",
        "删除所选短信": "Delete Selected Messages", "共享所选短信": "Share Selected Messages",
        "已选 %d 条": "%d Selected", "删除所选 %d 条短信？": "Delete %d Messages?",
        "复制最新短信": "Copy Latest Message", "复制整段会话": "Copy Conversation",
        "复制短信": "Copy Messages",
        "短信操作": "Message Actions", "选择会话": "Select Conversations",
        "完成选择": "Done", "删除所选会话": "Delete Selected Conversations",
        "1 条短信": "1 Message", "%d 条短信": "%d Messages",
        "仅删除此 iPhone 上 AirSIM 内的记录，不删除安卓系统短信。": "Only deletes records in AirSIM on this iPhone, not SMS on Android."
    ]
}
