import SwiftUI
import UIKit
import Intents

enum SystemCommunicationDestination: Equatable {
    case call(String)
    case message(String)
    case liveActivity(AirSIMLiveActivityAction, callID: String)
}

enum SystemCommunicationURL {
    static func destination(for url: URL) -> SystemCommunicationDestination? {
        if let action = AirSIMLiveActivityActionURL.parse(url) {
            return .liveActivity(action.action, callID: action.callID)
        }
        guard let scheme = url.scheme?.lowercased(), ["tel", "im", "airsim-personal-im"].contains(scheme) else {
            return nil
        }
        let prefixLength = scheme.count + 1
        guard url.absoluteString.count > prefixLength else { return nil }
        var target = String(url.absoluteString.dropFirst(prefixLength))
        while target.hasPrefix("//") { target.removeFirst(2) }
        target = String(target.split(separator: "?", maxSplits: 1).first ?? "")
        target = target.removingPercentEncoding ?? target
        target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        return scheme == "tel" ? .call(target) : .message(target)
    }
}

/// Phone / Contacts and CallKit Recents hand off an Intents interaction, not
/// necessarily a tel: URL. Only use the selected handle; never guess a contact's
/// first number, a call-record identifier, or the previous dial-pad contents.
enum SystemCallingIntent {
    static let startCallActivity = "INStartCallIntent"
    static let startAudioCallActivity = "INStartAudioCallIntent"

    enum HandoffError: LocalizedError {
        case unsupportedCall, missingNumber

        var errorDescription: String? {
            switch self {
            case .unsupportedCall: return "AirSIM 仅支持普通语音通话，请选择电话号码后重试。"
            case .missingNumber: return "系统未提供可拨打的单个电话号码，请在 AirSIM 中选择号码后重试。"
            }
        }
    }

    static func number(from activity: NSUserActivity) throws -> String {
        guard [startCallActivity, startAudioCallActivity].contains(activity.activityType) else {
            throw HandoffError.unsupportedCall
        }
        return try number(from: activity.interaction?.intent)
    }

    static func number(from intent: INIntent?) throws -> String {
        let contacts: [INPerson]?
        let destination: INCallDestinationType
        if let intent = intent as? INStartCallIntent {
            guard intent.callCapability == .audioCall || intent.callCapability == .unknown else {
                throw HandoffError.unsupportedCall
            }
            destination = intent.destinationType
            if let selected = intent.contacts, !selected.isEmpty {
                contacts = selected
            } else {
                let record = intent.callRecordToCallBack
                guard record?.callCapability != .videoCall else { throw HandoffError.unsupportedCall }
                contacts = record?.participants
            }
        } else if let intent = intent as? INStartAudioCallIntent {
            // Still delivered by some system Phone / Recents versions.
            destination = intent.destinationType
            contacts = intent.contacts
        } else {
            throw HandoffError.unsupportedCall
        }
        switch destination {
        case .normal, .unknown, .callBack, .redial: break
        default: throw HandoffError.unsupportedCall
        }
        guard let contacts, contacts.count == 1,
              let handle = contacts.first?.personHandle,
              handle.type == .phoneNumber || handle.type == .unknown,
              let value = handle.value, let number = normalizedNumber(value) else {
            throw HandoffError.missingNumber
        }
        return number
    }

    static func normalizedNumber(_ raw: String) -> String? {
        // Remove visual phone formatting only. Do not strip URI domains,
        // extensions, pause/wait sequences, letters or control characters.
        guard !raw.isEmpty, raw.count <= 256 else { return nil }
        let formatting = CharacterSet(charactersIn: " ()-.\u{00a0}\u{202f}")
        let dialCharacters = CharacterSet(charactersIn: "+*#0123456789")
        guard raw.unicodeScalars.allSatisfy({ formatting.contains($0) || dialCharacters.contains($0) }) else { return nil }
        let number = String(raw.unicodeScalars.filter { !formatting.contains($0) })
        guard !number.isEmpty, number.count <= 82,
              !number.dropFirst().contains("+"), number != "+" else { return nil }
        return number
    }
}

enum PhoneTab: String, CaseIterable {
    case phone = "电话", messages = "短信", settings = "设备"

    static func restoring(_ value: String) -> Self {
        if value == "设置" { return .settings }
        return Self(rawValue: value) ?? .phone
    }
}

private enum PhonePage { case recents, keypad, contacts }

/// Browsing the app is a presentation choice, independent of call/media ownership.
/// Keep it scoped to one session so a later incoming call cannot inherit it.
struct CallBrowsingState: Equatable {
    private(set) var minimizedSessionID: String?

    static func sessionID(lifecycle: CallLifecycleSnapshot, fallbackCallID: String?) -> String? {
        if lifecycle.state.representsCall, lifecycle.state != .ending,
           let uuid = lifecycle.callUUID {
            return "call:\(uuid.uuidString)"
        }
        return fallbackCallID.map { "record:\($0)" }
    }

    func isMinimized(sessionID: String?) -> Bool {
        guard let sessionID else { return false }
        return minimizedSessionID == sessionID
    }

    mutating func minimize(sessionID: String?) { minimizedSessionID = sessionID }
    mutating func restore() { minimizedSessionID = nil }

    mutating func reconcile(sessionID: String?) {
        if minimizedSessionID != sessionID { restore() }
    }
}

private struct InAppCallOverlayVisibleKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var inAppCallOverlayVisible: Bool {
        get { self[InAppCallOverlayVisibleKey.self] }
        set { self[InAppCallOverlayVisibleKey.self] = newValue }
    }
}

struct RootView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var appUpdates: AppUpdateController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appUpdatePresentation: AppUpdatePresentation?
    @AppStorage("airsim.selected-tab") private var selectedTabRawValue = PhoneTab.phone.rawValue
    @State private var phonePage: PhonePage = .recents
    @State private var voiceLine: RecentCallDialTarget?
    @State private var needsLineChoice = false
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var dialRequestInFlight = false
    @State private var pendingSMSRecipient: String?
    @State private var messageListState = SMSConversationListState()
    @State private var conversationSender: String?
    @State private var replyDraft = SMSReplyDraft()
    @State private var showingConversation = false
    @State private var smsReturnMotion = SMSReturnMotion()
    @State private var callBrowsing = CallBrowsingState()
    @AppStorage("airsim.first-connection-complete") private var firstConnectionComplete = false

    private var presentedCall: CallRecord? {
#if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["AIRSIM_UI_FIXTURE"] == "sms-navigation",
           let preview = SMSNavigationFixture.previewCall { return preview }
#endif
        return model.inAppPresentedCall
    }

    private var callSessionID: String? {
        CallBrowsingState.sessionID(lifecycle: model.callLifecycleSnapshot,
                                    fallbackCallID: presentedCall?.id)
    }

    private var callOverlayVisible: Bool {
        presentedCall != nil && !callBrowsing.isMinimized(sessionID: callSessionID)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                if let call = presentedCall, callBrowsing.isMinimized(sessionID: callSessionID) {
                    MinimizedCallBar(call: call, onRestore: restoreCall)
                        .zIndex(1)
                }
                phoneTabs
            }
            .tint(settings.theme.accent)
            .environment(\.inAppCallOverlayVisible, callOverlayVisible)
            .opacity(callOverlayVisible ? 0 : 1)
            .allowsHitTesting(!callOverlayVisible)
            .accessibilityHidden(callOverlayVisible)

            if let call = presentedCall, callOverlayVisible {
                ActiveCallView(call: call, onMinimize: minimizeCall, onOpenMessages: openMessagesDuringCall)
                    .zIndex(1)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .background(PhoneBackdrop())
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.inAppPresentedCall?.id)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: callOverlayVisible)
        .onChange(of: callSessionID) { callBrowsing.reconcile(sessionID: $0) }
        .onChange(of: callOverlayVisible) { visible in
            if visible {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
        .preferredColorScheme(settings.appearance.colorScheme)
        .environment(\.locale, settings.language == .system ? .autoupdatingCurrent
                     : Locale(identifier: settings.language == .en ? "en_US" : "zh_CN"))
        .safeAreaInset(edge: .top, spacing: 0) {
            if let reminder = model.otherDeviceCallReminders.first {
                Button {
                    _ = model.openOtherDeviceCallNotification(reminder.userInfo)
                } label: {
                    Label("\(reminder.deviceName) 来电 · 其他设备 \(model.otherDeviceCallReminders.count)", systemImage: "phone.badge.waveform")
                        .font(.subheadline.weight(.semibold)).padding(12)
                        .frame(maxWidth: .infinity)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                .buttonStyle(.plain).padding(.horizontal)
            }
        }
        .sheet(item: $model.focusedOtherDeviceCall, onDismiss: presentAppUpdateIfIdle) { reminder in
            OtherDeviceCallSheet(reminder: reminder).environmentObject(model)
        }
        .fullScreenCover(isPresented: Binding(
            get: { !firstConnectionComplete && !appUpdates.needsNotes && appUpdatePresentation == nil && appUpdateCallIdle },
            // Completion is written only by explicit actions in the onboarding view.
            // A call can temporarily dismiss this cover without completing pairing.
            set: { _ in }
        )) {
            AirSIMFirstConnectionView()
                .environmentObject(model)
        }
        .onOpenURL(perform: handleSystemCommunicationURL)
        .onContinueUserActivity(SystemCallingIntent.startCallActivity, perform: handleSystemCallingActivity)
        .onContinueUserActivity(SystemCallingIntent.startAudioCallActivity, perform: handleSystemCallingActivity)
        .fullScreenCover(item: $appUpdatePresentation, onDismiss: presentAppUpdateIfIdle) { presentation in
            AppUpdateSheet(presentation: presentation, updates: appUpdates)
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            presentAppUpdateIfIdle()
        }
        .onChange(of: appUpdates.needsNotes) { _ in presentAppUpdateIfIdle() }
        .onChange(of: appUpdates.pendingUpdate) { _ in presentAppUpdateIfIdle() }
        .onChange(of: appUpdates.pendingAndroidRelease) { _ in presentAppUpdateIfIdle() }
        .onChange(of: selectedTabRawValue) { _ in presentAppUpdateIfIdle() }
        .onChange(of: model.inAppPresentedCall?.id) { _ in handleAppUpdateCallChange() }
        .onChange(of: model.activeCall?.id) { _ in handleAppUpdateCallChange() }
        .onChange(of: model.remoteCall?.id) { _ in handleAppUpdateCallChange() }
        .onChange(of: model.pendingOutgoingCall?.id) { _ in handleAppUpdateCallChange() }
        .onChange(of: model.errorMessage) { _ in presentAppUpdateIfIdle() }
        .onAppear {
            if let info = OtherAndroidCallPresentationRequest.consume() { _ = model.openOtherDeviceCallNotification(info) }
            if let sender = IncomingSMSPresentationRequest.consume() {
                openSMSConversation(sender)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .airsimRemoteSMSReceived)) { _ in
            model.reloadMessagesFromLocalStore()
        }
        .onReceive(NotificationCenter.default.publisher(for: .airsimOpenSMSConversation)) { notification in
            let sender = IncomingSMSPresentationRequest.consume()
                ?? notification.userInfo?["sender"] as? String
            guard let sender else {
                openMessagesDuringCall()
                return
            }
            openSMSConversation(sender)
        }
        .onReceive(NotificationCenter.default.publisher(for: .airsimOpenIncomingCall)) { _ in
            callBrowsing.restore()
            model.presentCurrentCallInApp()
        }
        .onReceive(NotificationCenter.default.publisher(for: .airsimOpenOtherAndroidCall)) { notification in
            let info = OtherAndroidCallPresentationRequest.consume() ?? notification.userInfo ?? [:]
            _ = model.openOtherDeviceCallNotification(info)
        }
        .alert(L10n.t(selectedTab == .messages ? "短信提示" : "错误"), isPresented: errorBinding) {
            Button(L10n.t("确定"), role: .cancel) {}
        } message: {
            Text(L10n.t(model.errorMessage ?? ""))
        }
    }

    private var usesSplitMessages: Bool {
        if #available(iOS 17.0, *) { return horizontalSizeClass == .regular }
        return false
    }

    private var phoneTabs: some View {
        TabView(selection: selectedTabBinding) {
            phone
                .tabItem { Label(L10n.t("电话"), systemImage: "phone.fill") }
                .tag(PhoneTab.phone)
                .badge(AirSIMWidgetSnapshot.badgeText(model.unseenMissedCallIDs.count))
            messagesTab
                .tabItem { Label(L10n.t("短信"), systemImage: "message.fill") }
                .tag(PhoneTab.messages)
                .badge(AirSIMWidgetSnapshot.badgeText(model.unreadMessageIDs.count))
            AirSIMSettingsView()
                .tabItem { Label(L10n.t("设备"), systemImage: "iphone") }
                .tag(PhoneTab.settings)
        }
        .phoneTabBarAlwaysExpanded()
        .phoneTabSelectionFeedback(selectedTabRawValue)
    }

    private var phone: some View {
        GeometryReader { geometry in
            let wide = PhoneWindowLayout.usesTwoColumns(geometry.size, accessibilitySize: dynamicType.isAccessibilitySize)
            HStack(spacing: 0) {
                if phonePage == .contacts {
                    ContactsView(onCall: dial, onMessage: composeMessage, onClose: { phonePage = .recents })
                } else if wide || phonePage == .recents {
                    RecentsView(onCall: dialRecentCall, onMessage: composeMessage,
                        onContacts: { phonePage = .contacts },
                        onKeypad: wide ? nil : { phonePage = .keypad })
                }
                if wide { Divider() }
                if wide || phonePage == .keypad {
                    DialPadView(line: $voiceLine, needsChoice: $needsLineChoice,
                                onClose: wide ? nil : { phonePage = .recents },
                                onContacts: { phonePage = .contacts })
                }
            }
        }
    }

    @ViewBuilder
    private var messagesTab: some View {
        if #available(iOS 17.0, *), usesSplitMessages {
            NavigationSplitView {
                messagesList.navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 400)
            } detail: {
                if let sender = conversationSender, showingConversation {
                    MessageThreadView(sender: sender, draft: replyDraft, usesSystemBack: false, onBack: { showingConversation = false })
                        .id(sender)
                } else {
                    ContentUnavailableView(L10n.t("选择一段对话"), systemImage: "message",
                        description: Text(L10n.t("从左侧选择短信，或新建一条短信。")))
                }
            }
            .navigationSplitViewStyle(.balanced)
        } else {
            NavigationStack {
                messagesList
                    .background(SMSListReturnTransition(motion: smsReturnMotion))
                    .navigationDestination(isPresented: $showingConversation) {
                        if let sender = conversationSender {
                            MessageThreadView(sender: sender, draft: replyDraft, returnMotion: smsReturnMotion,
                                              onBack: { showingConversation = false })
                                .id(sender)
                                .toolbar(.hidden, for: .tabBar)
                        }
                    }
            }
        }
    }

    private var messagesList: some View {
        MessagesView(pendingRecipient: $pendingSMSRecipient, state: $messageListState,
                     openConversation: showSMSConversation)
            .navigationTitle(L10n.t("短信"))
            .navigationBarTitleDisplayMode(.large)
            .toolbar { SMSConversationListToolbar(state: $messageListState) }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { !messageListState.showingComposer && model.errorMessage?.isEmpty == false },
            set: { presented in
                guard !presented, let dismissed = model.errorMessage else { return }
                // SwiftUI writes the presentation binding during its update.
                // Defer publication and preserve errors that arrive meanwhile.
                Task { @MainActor in
                    if model.errorMessage == dismissed { model.errorMessage = nil }
                }
            }
        )
    }

    private func presentAppUpdateIfIdle() {
        guard scenePhase == .active, appUpdatePresentation == nil,
              appUpdateCallIdle, model.focusedOtherDeviceCall == nil,
              model.errorMessage == nil else { return }
        if appUpdates.needsNotes {
            appUpdatePresentation = .notes
        } else if firstConnectionComplete && selectedTabRawValue == PhoneTab.phone.rawValue,
                  let candidate = appUpdates.pendingUpdate {
            appUpdatePresentation = .result(.init(message: "发现应用新版本", candidate: candidate))
        } else if firstConnectionComplete && selectedTabRawValue == PhoneTab.phone.rawValue,
                  let candidate = appUpdates.pendingAndroidRelease {
            appUpdatePresentation = .android(candidate)
        }
    }

    private var appUpdateCallIdle: Bool {
        model.inAppPresentedCall == nil && model.activeCall == nil
            && model.remoteCall == nil && model.pendingOutgoingCall == nil
    }

    private func handleAppUpdateCallChange() {
        if !appUpdateCallIdle { appUpdatePresentation = nil }
        else { presentAppUpdateIfIdle() }
    }

    private var selectedTabBinding: Binding<PhoneTab> {
        Binding(
            get: { PhoneTab.restoring(selectedTabRawValue) },
            set: { newTab in
                guard newTab.rawValue != selectedTabRawValue else { return }
                selectedTabRawValue = newTab.rawValue
            }
        )
    }

    private var selectedTab: PhoneTab {
        get { PhoneTab.restoring(selectedTabRawValue) }
        nonmutating set { selectedTabRawValue = newValue.rawValue }
    }

    private func dialRecentCall(_ call: CallRecord) {
        guard let number = RecentCallDialPolicy.numberToDial(call.number) else { return }
        guard !dialRequestInFlight, !model.callLifecycleSnapshot.state.representsCall else { return }
        voiceLine = model.recentCallDialTarget(for: call)
        needsLineChoice = voiceLine == nil
        guard let line = voiceLine else {
            model.numberInput = number
            selectedTab = .phone
            phonePage = .keypad
            model.errorMessage = L10n.t("原线路不可用，请手动选择设备和 SIM 卡")
            return
        }
        dialRequestInFlight = true
        showingConversation = false
        model.numberInput = number
        selectedTab = .phone
        phonePage = .keypad
        Task {
            defer { dialRequestInFlight = false }
            await model.dial(line: line)
        }
    }

    private func dial(_ number: String) {
        // Contact and system handoffs have no historical line. Show the
        // prefilled keypad so the user can confirm the phone and SIM.
        showingConversation = false
        model.numberInput = number
        selectedTab = .phone
        phonePage = .keypad
    }

    private func composeMessage(_ number: String) {
        minimizeCall()
        showingConversation = false
        pendingSMSRecipient = number
        selectedTab = .messages
    }

    private func openSMSConversation(_ sender: String) {
        minimizeCall()
        model.reloadMessagesFromLocalStore()
        showSMSConversation(sender)
    }

    private func minimizeCall() {
        callBrowsing.minimize(sessionID: callSessionID)
    }

    private func restoreCall() {
        callBrowsing.restore()
    }

    private func openMessagesDuringCall() {
        minimizeCall()
        selectedTab = .messages
    }

    private func showSMSConversation(_ sender: String) {
        if selectedTab != .messages { selectedTab = .messages }
        if conversationSender != sender { replyDraft = SMSReplyDraft() }
        conversationSender = sender
        showingConversation = true
    }

    private func handleSystemCommunicationURL(_ url: URL) {
        if let target = AirSIMWidgetDestination.parse(url) {
            // Widget links only navigate. Never treat a widget tap as a dial or
            // SMS-send command, and never retarget an established call.
            if let id = target.agentID,
               !model.callLifecycleSnapshot.state.representsCall,
               !IPhoneCloudCallSession.shared.hasActiveCall,
               model.pairedAndroidAgents.contains(where: { $0.id == id }) {
                model.bindAndroidAgent(id)
            }
            switch target.destination {
            case .status: selectedTab = .settings
            case .dial: selectedTab = .phone; phonePage = .keypad
            case .messages: openMessagesDuringCall()
            case .contacts: selectedTab = .phone; phonePage = .contacts
            case .recents: selectedTab = .phone; phonePage = .recents
            }
            return
        }
        switch SystemCommunicationURL.destination(for: url) {
        case let .call(number):
            handleSystemCallNumber(SystemCallingIntent.normalizedNumber(number))
        case let .message(recipient):
            composeMessage(recipient)
        case let .liveActivity(action, callID):
            // Legacy links still open the app; use the same unified path as intents
            // so a stale island is dismissed instead of showing a Bluetooth-call error.
            Task { _ = await model.performLiveActivityAction(action, callID: callID) }
        case nil:
            break
        }
    }

    private func handleSystemCallingActivity(_ activity: NSUserActivity) {
        do {
            handleSystemCallNumber(try SystemCallingIntent.number(from: activity))
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    private func handleSystemCallNumber(_ number: String?) {
        // Never let handoff replace an active call or pending request.
        guard !dialRequestInFlight,
              model.pendingOutgoingCall == nil,
              !model.callLifecycleSnapshot.state.representsCall,
              !CallKitController.shared.managesCurrentCall,
              !IPhoneCloudCallSession.shared.hasActiveCall else { return }
        guard let number else {
            model.errorMessage = SystemCallingIntent.HandoffError.missingNumber.localizedDescription
            return
        }
        dial(number)
    }
}

@MainActor
final class SMSReturnMotion {
    weak var composerView: UIView?
}

/// Hand the bottom controls off during the native pop, including its reversal
/// when an edge drag is cancelled.
private struct SMSListReturnTransition: UIViewControllerRepresentable {
    let motion: SMSReturnMotion

    func makeUIViewController(context: Context) -> Controller {
        Controller(motion: motion)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.motion = motion
        controller.reduceMotion = context.environment.accessibilityReduceMotion
    }

    final class Controller: UIViewController {
        var motion: SMSReturnMotion
        var reduceMotion = false

        init(motion: SMSReturnMotion) {
            self.motion = motion
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            guard let transition = transitionCoordinator,
                  let tabs = tabBarController else { return }
            let bar = tabs.tabBar
            let hiddenByController: Bool
            if #available(iOS 18.0, *) { hiddenByController = tabs.isTabBarHidden }
            else { hiddenByController = false }

            let composer = motion.composerView.flatMap { view -> UIView? in
                guard let outgoing = transition.viewController(forKey: .from)?.viewIfLoaded,
                      view.isDescendant(of: outgoing) else { return nil }
                return view
            }
            let animatesBars = animated && !reduceMotion && !UIAccessibility.isReduceMotionEnabled
            let composerAlpha = composer?.alpha ?? 1
            // Revealing the tab bar changes the outgoing host's safe area.
            // Keep its visible controls in the pre-transition screen position,
            // just as UINavigationBar keeps its outgoing item during a pop.
            // The real editor (and its draft/focus) stays in its original host.
            let composerSnapshot = composer.flatMap { view -> UIView? in
                guard animated, let snapshot = view.snapshotView(afterScreenUpdates: false) else { return nil }
                snapshot.frame = view.convert(view.bounds, to: tabs.view)
                snapshot.isUserInteractionEnabled = false
                snapshot.accessibilityElementsHidden = true
                tabs.view.addSubview(snapshot)
                return snapshot
            }
            if composerSnapshot != nil { composer?.alpha = 0 }

            UIView.performWithoutAnimation {
                if #available(iOS 18.0, *), hiddenByController {
                    tabs.setTabBarHidden(false, animated: false)
                }
                bar.isHidden = false
                bar.alpha = animatesBars ? 0 : 1
            }

            let queued = transition.animateAlongsideTransition(in: tabs.view, animation: { _ in
                bar.alpha = 1
                composerSnapshot?.alpha = 0
            }, completion: { context in
                UIView.performWithoutAnimation {
                    if context.isCancelled {
                        if #available(iOS 18.0, *), hiddenByController {
                            tabs.setTabBarHidden(true, animated: false)
                        } else {
                            bar.isHidden = true
                        }
                    }
                    bar.alpha = 1
                    // Apply restored insets before revealing the actual input
                    // after a cancelled edge gesture, avoiding a second jump.
                    tabs.view.layoutIfNeeded()
                    composer?.alpha = composerAlpha
                    composerSnapshot?.removeFromSuperview()
                }
            })
            if !queued {
                bar.alpha = 1
                composer?.alpha = composerAlpha
                composerSnapshot?.removeFromSuperview()
            }
        }
    }
}

/// 浅色模式使用系统电话式纯白底；深色模式才绘制深蓝黑底部环境光。
struct PhoneBackdrop: View {
    var body: some View { Color(uiColor: .systemBackground).ignoresSafeArea() }
}

/// 内容卡片使用系统分组背景，保证深浅色和主题下的可读性。
struct PhoneCard: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

struct PhoneGlassSurface: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?
    let interactive: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            let glass = interactive
                ? Glass.regular.tint(tint).interactive()
                : Glass.regular.tint(tint)
            content.glassEffect(
                glass,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
        } else {
            content
                .background(
                    .regularMaterial,
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08))
                }
        }
    }
}

/// 自定义工具栏材质仅用于隐藏了系统共享背景的 ToolbarItem，确保始终只有一层玻璃。
private struct PhoneToolbarGlassMorph: ViewModifier {
    let id: String
    @Namespace private var glassNamespace

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 14) {
                content
                    .buttonStyle(.plain)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Capsule())
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .glassEffectID(id, in: glassNamespace)
                    .glassEffectTransition(.materialize)
            }
            .transition(.opacity.combined(with: .scale(scale: 0.82)))
        } else {
            content
        }
    }
}

/// iOS 26 隐藏导航栏自动生成的共享按钮背景，再使用上面的单层可变形玻璃；
/// 旧系统继续交给 ToolbarItem 使用平台默认样式。
@ToolbarContentBuilder
func phoneMorphingToolbarItem<Content: View>(
    placement: ToolbarItemPlacement,
    id: String,
    @ViewBuilder content: () -> Content
) -> some ToolbarContent {
    if #available(iOS 26.0, *) {
        ToolbarItem(placement: placement) {
            content().phoneToolbarGlassMorph(id: id)
        }
        .sharedBackgroundVisibility(.hidden)
    } else {
        ToolbarItem(placement: placement, content: content)
    }
}

extension View {
    func phoneCard() -> some View { modifier(PhoneCard()) }

    func phoneGlassSurface(
        cornerRadius: CGFloat = 18,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(PhoneGlassSurface(
            cornerRadius: cornerRadius,
            tint: tint,
            interactive: interactive
        ))
    }

    @ViewBuilder
    func phoneTabBarAlwaysExpanded() -> some View {
        if #available(iOS 26.0, *) {
            self.tabBarMinimizeBehavior(.never)
        } else {
            self
        }
    }

    func phoneToolbarGlassMorph(id: String) -> some View {
        modifier(PhoneToolbarGlassMorph(id: id))
    }

    @ViewBuilder
    func phoneTabSelectionFeedback(_ trigger: String) -> some View {
        if #available(iOS 17.0, *) {
            sensoryFeedback(.selection, trigger: trigger)
        } else {
            self
        }
    }
}

/// UI-only callback intent. The existing model/router remains the dial owner.
struct CallbackSIMDialRequest: Identifiable {
    let id = UUID()
    let agentID: String
    let number: String
    let slots: [AndroidSIMSlot]
    var usesOriginalDevice = false
    func permits(agentID current: String?, liveSlots: [AndroidSIMSlot], slotID: String, callInProgress: Bool) -> Bool {
        !callInProgress && current == agentID && slots.contains { $0.id == slotID }
            && liveSlots.contains { $0.id == slotID }
    }
}
