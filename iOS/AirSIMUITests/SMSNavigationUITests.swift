import XCTest

final class SMSNavigationUITests: XCTestCase {
    @MainActor private func openPreferences(in app: XCUIApplication) {
        let row = app.buttons["settings.link.preferences"]
        let form = app.collectionViews.firstMatch
        for _ in 0..<8 {
            if row.exists && row.isHittable {
                row.tap()
                return
            }
            let scroller = form.exists ? form : app
            scroller.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.72))
                .press(forDuration: 0.1, thenDragTo: scroller.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.35)))
        }
        XCTFail("Settings preferences must remain reachable")
    }

    @MainActor func testGroupedRecentsDetailsAndSettingsReturn() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_RECENTS"] = "1"
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["电话"].waitForExistence(timeout: 10))
        app.buttons["电话"].tap()
        let group = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "2 次通话")).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 5)); group.tap()
        XCTAssertTrue(app.navigationBars["通话详情"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["未接来电"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "173-recents-timeline"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["设备"].tap()
        app.buttons["settings.link.home"].tap()
        openPreferences(in: app)
        XCTAssertTrue(app.navigationBars["外观与偏好"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "主题")).firstMatch.waitForExistence(timeout: 5))
        let settingsShot = XCTAttachment(screenshot: app.screenshot()); settingsShot.name = "173-theme-settings"; settingsShot.lifetime = .keepAlways; add(settingsShot)
    }

    @MainActor func testVerificationCodeHighlightWithoutBackendCode() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_CODE_SMS"] = "1"
        app.launch()
        defer { app.terminate() }
        let conversation = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sms-navigation-fixture")).firstMatch
        XCTAssertTrue(conversation.waitForExistence(timeout: 10))
        conversation.tap()
        let codeBody = app.textViews.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "123456", "123456")).firstMatch
        XCTAssertTrue(codeBody.waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "177-verification-code-highlight"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor func testCodeLongPressMenuAndMissingRegion() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_CODE_SMS"] = "1"
        app.launch()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sms-navigation-fixture")).firstMatch.tap()
        let body = app.textViews.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "123456", "123456")).firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        body.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["复制验证码"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["选择文本"].exists)
        XCTAssertTrue(app.buttons["更多…"].exists)
        app.buttons["复制验证码"].firstMatch.tap()
        app.terminate()
        app.launchEnvironment["AIRSIM_UI_CALL"] = "incoming"
        app.launchEnvironment["AIRSIM_UI_REGION_NUMBER"] = "17800159951"
        app.launch()
        XCTAssertTrue(app.staticTexts["北京市"].waitForExistence(timeout: 10))
        app.terminate()
    }

    @MainActor func testAllAndMissedRecentFilter() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_RECENTS"] = "1"
        app.launchEnvironment["AIRSIM_UI_RECENTS_LONG_REGION"] = "1"
        app.launch()
        defer { app.terminate() }
        app.buttons["电话"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "2 次通话")).firstMatch.waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "179-recents-matching-sms-style"; screenshot.lifetime = .keepAlways; add(screenshot)
        app.segmentedControls.buttons["未接来电"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "1 次通话")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "2 次通话")).firstMatch.exists)
        app.segmentedControls.buttons["全部"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "2 次通话")).firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor func testCompactMenusAndUnclutteredThread() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-airsim.appearance", "light"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_CODE_SMS"] = "1"
        app.launchEnvironment["AIRSIM_UI_RECENTS"] = "1"
        app.launch()
        defer { app.terminate() }
        let more = app.buttons["sms-list-actions"]
        XCTAssertTrue(more.waitForExistence(timeout: 10)); more.tap()
        XCTAssertTrue(app.buttons["刷新短信"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["清空全部短信"].exists)
        let menuShot = XCTAttachment(screenshot: app.screenshot()); menuShot.name = "180-compact-sms-actions"; menuShot.lifetime = .keepAlways; add(menuShot)
        app.buttons["全部已读"].tap()
        more.tap()
        XCTAssertFalse(app.buttons["全部已读"].isEnabled)
        app.buttons["选择会话"].tap()
        more.tap()
        XCTAssertTrue(app.buttons["完成选择"].waitForExistence(timeout: 5))
        app.buttons["完成选择"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sms-navigation-fixture")).firstMatch.tap()
        let body = app.textViews.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "123456", "123456")).firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["验证码 (code)"].exists)
        XCTAssertFalse(app.buttons["复制短信"].exists)
        XCTAssertFalse(app.buttons["复制验证码"].exists)
        let threadShot = XCTAttachment(screenshot: app.screenshot()); threadShot.name = "180-clean-sms-thread"; threadShot.lifetime = .keepAlways; add(threadShot)
        body.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["复制验证码"].waitForExistence(timeout: 5))
        app.buttons["复制验证码"].tap()
        app.terminate(); app.launch()
        app.buttons["电话"].tap()
        let markRead = app.buttons["recents.markAllSeen"]
        XCTAssertTrue(markRead.waitForExistence(timeout: 5))
        XCTAssertEqual(markRead.label, "将全部未接来电标为已读")
        let recentShot = XCTAttachment(screenshot: app.screenshot()); recentShot.name = "180-explicit-mark-read"; recentShot.lifetime = .keepAlways; add(recentShot)
        markRead.tap()
        XCTAssertFalse(markRead.isEnabled)
        app.segmentedControls.buttons["未接来电"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "1 次通话")).firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor func testSMSAndRecentNumberSearch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_SEARCH"] = "1"
        app.launchEnvironment["AIRSIM_UI_RECENTS"] = "1"
        app.launch()
        defer { app.terminate() }
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap(); search.typeText("Navigation Alice")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Navigation Alice")).firstMatch.waitForExistence(timeout: 5))
        search.buttons.firstMatch.tap(); search.typeText("pickup-token")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "pickup-token")).firstMatch.waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "177-sms-content-search"; shot.lifetime = .keepAlways; add(shot)
        search.buttons.firstMatch.tap(); search.typeText("202555")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Navigation Alice")).firstMatch.waitForExistence(timeout: 5))
        search.typeText("\n")
        if app.buttons["取消"].exists { app.buttons["取消"].tap() }
        app.buttons["电话"].tap()
        let recentSearch = app.searchFields.firstMatch
        XCTAssertTrue(recentSearch.waitForExistence(timeout: 5))
        recentSearch.tap(); recentSearch.typeText("8000")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "2 次通话")).firstMatch.waitForExistence(timeout: 5))
        recentSearch.buttons.firstMatch.tap(); recentSearch.typeText("99999")
        XCTAssertTrue(app.staticTexts["未找到匹配号码"].waitForExistence(timeout: 5))
    }

    @MainActor func testOfflineRegionCStyleInCallAndHistory() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_CALL"] = "incoming"
        app.launchEnvironment["AIRSIM_UI_REGION"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["SIM 2 · 北京市"].waitForExistence(timeout: 10))
        let incoming = XCTAttachment(screenshot: app.screenshot()); incoming.name = "177-region-C-incoming"; incoming.lifetime = .keepAlways; add(incoming)
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "AIRSIM_UI_CALL")
        app.launchEnvironment["AIRSIM_UI_RECENTS"] = "1"
        app.launch()
        defer { app.terminate() }
        app.buttons["电话"].tap()
        let row = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "2 次通话")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5)); XCTAssertTrue(app.staticTexts["北京市"].exists); row.tap()
        XCTAssertTrue(app.staticTexts["北京市"].waitForExistence(timeout: 5))
        let details = XCTAttachment(screenshot: app.screenshot()); details.name = "177-region-C-history"; details.lifetime = .keepAlways; add(details)
    }

    @MainActor func testThemeSwitchAndGroupedDelete() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_RECENTS"] = "1"
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["设备"].waitForExistence(timeout: 10))
        app.buttons["设备"].tap()
        app.buttons["settings.link.home"].tap()
        openPreferences(in: app)
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "主题")).firstMatch.tap()
        app.buttons["墨绿"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "跟随系统")).firstMatch.tap()
        app.buttons["深色"].tap()
        XCTAssertFalse(app.staticTexts["蓝牙诊断（已脱敏）"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "173-forest-dark"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["电话"].tap()
        let group = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "2 次通话")).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        group.swipeLeft()
        app.buttons["删除全部记录"].tap()
        app.buttons["删除 2 条记录"].tap()
        XCTAssertFalse(group.waitForExistence(timeout: 2))
    }

    @MainActor
    func testSMSLineMenuSwitchesInThreadAndCompose() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_SMS_SIM"] = "1"
        app.launch()
        defer { app.terminate() }
        let compose = app.buttons["sms-compose"]
        XCTAssertTrue(compose.waitForExistence(timeout: 10))
        compose.tap()
        let selector = app.buttons["sms.simSelector"]
        XCTAssertTrue(selector.waitForExistence(timeout: 5))
        XCTAssertTrue(selector.label.contains("SIM 2"))
        selector.tap()
        let firstSIM = app.buttons["SIM 1"]
        XCTAssertTrue(firstSIM.waitForExistence(timeout: 5))
        XCTAssertTrue(firstSIM.isHittable)
        let compactShot = XCTAttachment(screenshot: app.screenshot())
        compactShot.name = "176-compact-sim-popover"; compactShot.lifetime = .keepAlways; add(compactShot)
        firstSIM.tap()
        XCTAssertTrue(selector.label.contains("SIM 1"))
        app.buttons["取消"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sms-navigation-fixture")).firstMatch.tap()
        app.buttons["sms.conversationInfo"].tap()
        let infoLine = app.buttons["sms.infoLine"]
        XCTAssertTrue(infoLine.waitForExistence(timeout: 5))
        infoLine.tap()
        app.buttons["SIM 1"].tap()
        XCTAssertTrue(infoLine.label.contains("SIM 1"))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "sms-line-selector-thread"
        shot.lifetime = .keepAlways
        add(shot)
    }

    // Duo exposes native tab items outside XCUIElementTypeTabBar. Query the
    // labelled buttons so the same assertions cover both system presentations.
    @MainActor
    private func dismissMicrophonePrompt() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        guard alert.waitForExistence(timeout: 2) else { return }
        let description = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
        guard description.contains("麦克风") || description.localizedCaseInsensitiveContains("microphone") else { return }
        for label in ["不允许", "Don’t Allow", "Don't Allow"] {
            let deny = alert.buttons[label]
            if deny.exists { deny.tap(); return }
        }
    }

    @MainActor
    func testContactsSearchAndRecentsTitleSurviveTabSwitches() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["sms-compose"].waitForExistence(timeout: 10))
        for _ in 0..<2 {
            app.buttons["电话"].tap()
            app.buttons["phone.contacts"].tap()
            XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5))
            XCTAssertTrue(app.searchFields.firstMatch.isHittable)
            app.buttons["phone.recents"].tap()
            XCTAssertTrue(app.navigationBars["电话"].waitForExistence(timeout: 5))
            app.buttons["设备"].tap()
            app.buttons["短信"].tap()
            XCTAssertTrue(app.buttons["sms-compose"].waitForExistence(timeout: 5))
        }
    }

    @MainActor
    func testThreadBackWithKeyboardAndEdgeOverlays() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-airsim.appearance", "dark"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_MESSAGES_DESIGN"] = "1"
        app.launchEnvironment["AIRSIM_UI_SMS_EDGES"] = "1"
        app.launchEnvironment["AIRSIM_UI_INBOX_EDGES"] = "1"
        app.launch()
        defer { app.terminate() }
        for attempt in 0..<3 {
            let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "10010")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            let rowY = row.frame.minY
            if attempt == 0 {
                XCTAssertEqual(app.searchFields.count, 1)
                XCTAssertTrue(app.descendants(matching: .any)["smsConversation.unread.10010"].firstMatch.exists)
            }
            row.tap()
            let back = app.navigationBars.buttons.element(boundBy: 0)
            XCTAssertTrue(back.waitForExistence(timeout: 5))
            XCTAssertTrue(back.isHittable, "Blur layers must not intercept navigation")
            let header = app.buttons["sms.conversationInfo"]
            XCTAssertTrue(header.isHittable, "The full-size number below the avatar must open conversation info")
            XCTAssertGreaterThanOrEqual(header.frame.height, 30)
            XCTAssertFalse(app.buttons["短信"].isHittable, "Conversation chrome must cover the tabs")
            if attempt == 0 {
                let timeline = app.collectionViews["sms.timeline"]
                timeline.swipeDown(velocity: .slow)
                XCTAssertLessThanOrEqual(timeline.frame.minY, app.frame.minY + 1,
                    "Content must extend under the navigation/status bars, not start at a hard seam")
                XCTAssertGreaterThanOrEqual(timeline.frame.maxY, app.frame.maxY - 1,
                    "Content must extend through the bottom container safe area")
                let image = XCTAttachment(screenshot: app.screenshot())
                image.name = "sms-top-bottom-blur"; image.lifetime = .keepAlways; add(image)
            } else if attempt == 1 {
                let reply = app.descendants(matching: .any).matching(identifier: "sms.reply").firstMatch
                reply.tap()
                reply.typeText("draft only")
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
            }
            if attempt == 0 {
                let timeline = app.collectionViews["sms.timeline"]
                let edge = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
                let reply = app.descendants(matching: .any).matching(identifier: "sms.reply").firstMatch
                let composerFrame = reply.frame
                // A slow short drag must cancel; a longer drag must complete.
                edge.press(forDuration: 0.05,
                    thenDragTo: timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.5)),
                    withVelocity: .slow, thenHoldForDuration: 1.5)
                XCTAssertTrue(app.buttons["sms.conversationInfo"].exists)
                XCTAssertTrue(reply.isHittable)
                XCTAssertEqual(reply.frame.minY, composerFrame.minY, accuracy: 2,
                    "Cancelling the return must restore the composer's position")
                XCTAssertFalse(app.buttons["短信"].isHittable, "Cancelling a return must hide the tabs again")
                edge.press(forDuration: 0.05,
                    thenDragTo: timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)),
                    withVelocity: .slow, thenHoldForDuration: 1.5)
            } else {
                back.tap()
            }
            XCTAssertTrue(app.buttons["sms-compose"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["sms.conversationInfo"].exists)
            XCTAssertTrue(app.buttons["短信"].isHittable, "The tabs must return with the list")
            XCTAssertTrue(app.buttons["sms-list-actions"].isHittable)
            if attempt == 0 {
                XCTAssertEqual(row.frame.minY, rowY, accuracy: 2, "Returning must preserve the selected row's vertical position")
                XCTAssertFalse(app.descendants(matching: .any)["smsConversation.unread.10010"].firstMatch.exists)
            }
        }
        // Scroll content beneath the actual native navigation buttons. This
        // attachment catches a hard toolbar seam that top-of-list shots miss.
        app.collectionViews.firstMatch.swipeUp(velocity: .slow)
        XCTAssertTrue(app.buttons["sms-list-actions"].isHittable)
        let inbox = XCTAttachment(screenshot: app.screenshot())
        inbox.name = "sms-inbox-soft-top-edge"; inbox.lifetime = .keepAlways; add(inbox)
    }

    @MainActor
    func testConversationReopensAfterSwitchingTabsAndReturning() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launch()
        defer { app.terminate() }
        let compose = app.buttons["sms-compose"]
        XCTAssertTrue(compose.waitForExistence(timeout: 10), "real toolbar must expose its compose action")
        for iteration in 0..<3 {
            app.buttons["设备"].tap()
            app.buttons["短信"].tap()
            XCTAssertTrue(compose.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["sms-list-actions"].exists)
            if iteration == 0 {
                compose.tap()
                let cancel = app.buttons["取消"]
                XCTAssertTrue(cancel.waitForExistence(timeout: 5))
                cancel.tap()
                XCTAssertTrue(compose.waitForExistence(timeout: 5))
            }
            let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sms-navigation-fixture")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.tap()
            let header = app.buttons["sms.conversationInfo"]
            XCTAssertTrue(header.waitForExistence(timeout: 5))
            if compose.exists && compose.isHittable {
                // Expanded Duo/iPad keeps the conversation beside the list and
                // preserves tabs. Verify distinct columns, not just visible chrome.
                XCTAssertTrue(row.isHittable)
                let reply = app.descendants(matching: .any).matching(identifier: "sms.reply").firstMatch
                XCTAssertTrue(reply.waitForExistence(timeout: 5))
                XCTAssertLessThanOrEqual(row.frame.maxX, reply.frame.minX,
                    "expanded conversation must occupy a separate detail column")
                XCTAssertTrue(app.buttons["短信"].isHittable)
            } else {
                XCTAssertFalse(app.buttons["短信"].isHittable, "compact conversation must cover the root tabs")
                app.navigationBars.buttons.element(boundBy: 0).tap()
            }
            XCTAssertTrue(compose.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["短信"].isHittable)
        }
    }
    @MainActor
    func testDialPadKeepsNumberAcrossRotation() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate() }
        XCTAssertTrue(app.buttons["sms-compose"].waitForExistence(timeout: 10))
        app.buttons["电话"].tap()
        if app.buttons["phone.keypad"].exists { app.buttons["phone.keypad"].tap() }
        for label in ["1", "2 ABC", "3 DEF"] { app.buttons[label].tap() }
        let number = app.staticTexts["dialpad.number"]
        XCTAssertEqual(number.label, "123")
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(app.buttons["dialpad.clear"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["dialpad.clear"].isHittable)
            XCTAssertTrue(app.buttons["9 WXYZ"].isHittable)
            XCTAssertEqual(number.label, "123")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "dialpad-\(orientation.rawValue)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        app.buttons["4 GHI"].tap()
        let appended = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "1234"), object: number)
        XCTAssertEqual(XCTWaiter.wait(for: [appended], timeout: 5), .completed)
        app.buttons["dialpad.clear"].tap()
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "输入号码"), object: number)
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 5), .completed)
    }

    @MainActor
    func testAccessibilityTextDialPadActionsRemainReachable() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["电话"].waitForExistence(timeout: 10))
        app.buttons["电话"].tap()
        if app.buttons["phone.keypad"].exists { app.buttons["phone.keypad"].tap() }
        app.buttons["1"].tap()
        let clear = app.buttons["dialpad.clear"]
        for _ in 0..<3 where !clear.isHittable { app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(clear.isHittable)
        XCTAssertTrue(app.buttons["#"].isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "dialpad-accessibility-text-actions"
        shot.lifetime = .keepAlways
        add(shot)
        clear.tap()
        let number = app.staticTexts["dialpad.number"]
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "输入号码"), object: number)
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 5), .completed)
    }

    @MainActor
    func testMessageDraftSurvivesRotationWithKeyboard() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate() }
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sms-navigation-fixture")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let reply = app.descendants(matching: .any).matching(identifier: "sms.reply").firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        reply.tap()
        reply.typeText("draft 123")
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(reply.waitForExistence(timeout: 5))
            XCTAssertEqual(reply.value as? String, "draft 123")
            XCTAssertTrue(reply.isHittable)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "sms-draft-\(orientation.rawValue)"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    @MainActor
    func testCallControlsAndKeypadRemainReachableInLandscape() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate() }
        for phase in ["incoming", "active"] {
            app.launchEnvironment["AIRSIM_UI_CALL"] = phase
            app.launch()
            dismissMicrophonePrompt()
            XCUIDevice.shared.orientation = .landscapeLeft
            let action = app.buttons[phase == "incoming" ? "接听" : "挂断"]
            XCTAssertTrue(action.waitForExistence(timeout: 5))
            if !action.isHittable { app.swipeUp() }
            let callShot = XCTAttachment(screenshot: app.screenshot())
            callShot.name = "call-\(phase)-before-hit-test"
            callShot.lifetime = .keepAlways
            add(callShot)
            if !action.isHittable {
                let hierarchy = XCTAttachment(string: app.debugDescription)
                hierarchy.name = "call-hit-test-hierarchy"
                hierarchy.lifetime = .keepAlways
                add(hierarchy)
            }
            XCTAssertTrue(action.isHittable)
            XCTAssertFalse(app.buttons["短信"].isHittable, "call surface must cover the root tabs")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "call-\(phase)-landscape"
            shot.lifetime = .keepAlways
            add(shot)
            if phase == "active" {
                app.buttons["键盘"].tap()
                XCTAssertTrue(app.navigationBars["通话键盘"].waitForExistence(timeout: 5))
                app.swipeUp()
                XCTAssertTrue(app.buttons["发送 DTMF #"].isHittable)
                app.buttons["取消"].tap()
                XCTAssertTrue(action.waitForExistence(timeout: 5))
            }
            app.terminate()
        }
    }

}

final class SettingsJourneyUITests: XCTestCase {
#if targetEnvironment(simulator)
    @MainActor func testSMSPreviewChoiceSurvivesRelaunch() {
        let app = launchSettings()
        open("calls", in: app)
        let toggle = app.switches["settings.smsPreviews"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let initial = toggle.value as? String
        XCTAssertTrue(initial == "1" || initial == "0")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, initial == "1" ? "0" : "1")
        app.terminate()

        let reopened = launchSettings()
        defer { reopened.terminate() }
        open("calls", in: reopened)
        let saved = reopened.switches["settings.smsPreviews"].firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertEqual(saved.value as? String, initial == "1" ? "0" : "1")
        saved.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(saved.value as? String, initial)
    }
#endif

    @MainActor private func launchSettings() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        // A previous unit-test host can still be showing its release notes.
        // Start the UI fixture in a new process with its own launch environment.
        if app.state != .notRunning { app.terminate() }
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launch()
        XCTAssertTrue(app.buttons["设备"].waitForExistence(timeout: 15))
        app.buttons["设备"].tap()
        open("home", in: app)
        XCTAssertTrue(app.navigationBars["高级设置"].waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "settings-home"; shot.lifetime = .keepAlways; add(shot)
        return app
    }

    @MainActor private func open(_ id: String, in app: XCUIApplication) {
        let row = app.buttons["settings.link.\(id)"]
        let form = app.collectionViews.firstMatch
        for _ in 0..<18 {
            if row.exists && row.isHittable {
                // A very large row can be partially behind native glass bars.
                // Scroll its center into the viewport before resolving the hit point.
                let frame = form.exists ? form.frame : app.frame
                var viewport = frame.intersection(app.frame).insetBy(dx: 8, dy: 8)
                // Duo places system bars on a vertical edge. Only subtract the
                // edge a bar actually occupies; never treat a sidebar as a header.
                for bar in [app.navigationBars.firstMatch, app.tabBars.firstMatch] where bar.exists {
                    let bounds = bar.frame
                    if bounds.width > bounds.height, bounds.height < frame.height * 0.4 {
                        if bounds.midY < frame.midY {
                            let top = max(viewport.minY, bounds.maxY + 8)
                            viewport = CGRect(x: viewport.minX, y: top, width: viewport.width, height: max(0, viewport.maxY - top))
                        } else {
                            viewport.size.height = max(0, min(viewport.maxY, bounds.minY - 8) - viewport.minY)
                        }
                    } else if bounds.width < frame.width * 0.3 {
                        if bounds.midX < frame.midX {
                            let left = max(viewport.minX, bounds.maxX + 8)
                            viewport = CGRect(x: left, y: viewport.minY, width: max(0, viewport.maxX - left), height: viewport.height)
                        } else {
                            viewport.size.width = max(0, min(viewport.maxX, bounds.minX - 8) - viewport.minX)
                        }
                    }
                }
                let visible = row.frame.intersection(viewport)
                if !visible.isNull, viewport.contains(CGPoint(x: row.frame.midX, y: row.frame.midY)) {
                    // Let XCTest resolve the element's hit point after layout.
                    // Absolute app coordinates can become stale when Duo swaps
                    // displays or changes orientation as the keyboard appears.
                    row.tap()
                    return
                }
            }
            let scroller = form.exists ? form : app
            scroller.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.72))
                .press(forDuration: 0.1, thenDragTo: scroller.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.35)))
        }
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "unreachable-\(id)"; shot.lifetime = .keepAlways; add(shot)
        XCTFail("Navigation entry is not reachable: \(id)")
    }

    @MainActor private func back(_ app: XCUIApplication) {
        let back = app.buttons["BackButton"]
        if back.exists { back.tap() }
        else { app.navigationBars.firstMatch.buttons.firstMatch.tap() }
    }

    @MainActor func testCategoriesAndManualPairingPreserveNavigation() {
        let app = launchSettings(); defer { app.terminate() }
        open("connections", in: app)
        XCTAssertTrue(app.navigationBars["连接与设备"].waitForExistence(timeout: 3))
        open("add", in: app)
        open("pairManual", in: app)
        XCTAssertTrue(app.textFields["manualPairingHost"].waitForExistence(timeout: 3))
        let connect = app.buttons["连接并加密配对"]
        // A short Duo window lazily creates the bottom Form rows after scrolling.
        for _ in 0..<6 where !connect.exists {
            let form = app.collectionViews.firstMatch
            form.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.75))
                .press(forDuration: 0.1, thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.35)))
        }
        XCTAssertTrue(connect.exists)
        XCTAssertFalse(connect.isEnabled)
        back(app)
        XCTAssertTrue(app.navigationBars["添加设备"].waitForExistence(timeout: 3))
        back(app); back(app)
        open("widgets", in: app)
        open("widgetGuide", in: app)
        XCTAssertTrue(app.staticTexts["添加小组件"].waitForExistence(timeout: 3))
        back(app); back(app)
        open("preferences", in: app)
        XCTAssertTrue(app.navigationBars["外观与偏好"].waitForExistence(timeout: 3))
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "settings-preferences"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testFeedbackDraftSurvivesRangePreviewAndReturn() {
        let app = launchSettings(); defer { app.terminate() }
        open("help", in: app); open("feedback", in: app)
        let text = app.textFields["settings.feedbackDescription"]
        XCTAssertTrue(text.waitForExistence(timeout: 3))
        text.tap()
        if let previous = text.value as? String, previous != text.placeholderValue {
            text.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previous.count))
        }
        text.typeText("settings draft retained")
        XCTAssertEqual(text.value as? String, "settings draft retained")
        let done = app.toolbars.buttons["完成"]
        if done.exists { done.tap() }
        open("feedbackPreview", in: app)
        XCTAssertTrue(app.navigationBars["上传内容范围"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["settings draft retained"].waitForExistence(timeout: 3))
        back(app)
        XCTAssertEqual(app.textFields["settings.feedbackDescription"].value as? String, "settings draft retained")
        // This journey deliberately never taps Upload.
    }

    @MainActor func testBluetoothModeAllowsManualCloudSelfTestWithoutRunningIt() {
        let app = launchSettings(); defer { app.terminate() }
        open("help", in: app); open("diagnostics", in: app); open("cloudCheck", in: app)
        let run = app.buttons["运行云端模式自检"]
        XCTAssertTrue(run.waitForExistence(timeout: 3))
        XCTAssertTrue(run.isEnabled)
        // No live Relay request, call, SMS or feedback upload in this test.
    }
}


extension SettingsJourneyUITests {
    @MainActor func testLargeTypeCategoryNavigationAndScreenshots() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launch(); defer { app.terminate() }
        XCTAssertTrue(app.buttons["sms-compose"].waitForExistence(timeout: 15))
        app.buttons["设备"].tap()
        open("home", in: app)
        XCTAssertTrue(app.navigationBars["高级设置"].waitForExistence(timeout: 5))
        for (id, title) in [("connections", "连接与设备"), ("calls", "来电与短信"),
                            ("widgets", "灵动岛与小组件"), ("preferences", "外观与偏好"),
                            ("help", "帮助与诊断"), ("about", "关于 AirSIM")] {
            open(id, in: app)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 3))
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "settings-large-\(id)"; shot.lifetime = .keepAlways; add(shot)
            back(app)
        }
    }
}


extension SettingsJourneyUITests {
    @MainActor func testLandscapeSettingsCategories() {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        testLargeTypeCategoryNavigationAndScreenshots()
    }
}


final class CallSMSMultitaskingUITests: XCTestCase {
    @MainActor private func launchCall(openNotification: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_UI_CALL"] = "active"
        if openNotification { app.launchEnvironment["AIRSIM_UI_SMS_NOTIFICATION"] = "1" }
        app.launch()
        // A previous unit-test host may have requested notification permission.
        // Handle that simulator-only system prompt before asserting hit targets.
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 1),
           alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "AirSIM")).firstMatch.exists,
           alert.buttons["允许"].exists {
            alert.buttons["允许"].tap()
        }
        return app
    }

    @MainActor func testMinimizeAllowsSwitchingTabsAndRestoringCall() {
        let app = launchCall()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["call.minimize"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["短信"].isHittable)
        app.buttons["call.minimize"].tap()
        XCTAssertTrue(app.buttons["call.return"].waitForExistence(timeout: 5))
        app.buttons["电话"].tap()
        app.buttons["phone.contacts"].tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5))
        app.buttons["短信"].tap()
        XCTAssertTrue(app.buttons["sms-compose"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["call.return"].isHittable)
        app.buttons["call.return"].tap()
        XCTAssertTrue(app.buttons["call.messages"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["挂断"].isHittable)
    }

    @MainActor func testReplyDraftAndKeyboardSurviveReturningToCall() {
        let app = launchCall()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["call.messages"].waitForExistence(timeout: 10))
        app.buttons["call.messages"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sms-navigation-fixture")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let reply = app.descendants(matching: .any).matching(identifier: "sms.reply").firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        reply.tap(); reply.typeText("draft during call")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["call.return"].isHittable)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "call-sms-reply-with-keyboard"; screenshot.lifetime = .keepAlways; add(screenshot)
        app.buttons["call.return"].tap()
        XCTAssertTrue(app.buttons["call.messages"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["挂断"].isHittable)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        app.buttons["call.messages"].tap()
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        XCTAssertEqual(reply.value as? String, "draft during call")
        XCTAssertTrue(app.buttons["call.return"].isHittable)
        // Draft only: do not send an SMS or initiate a call from this fixture.
    }

    @MainActor func testSMSNotificationOpensConversationUnderOngoingCall() {
        let app = launchCall(openNotification: true)
        defer { app.terminate() }
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sms.reply").firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["call.return"].isHittable)
        XCTAssertFalse(app.buttons["call.minimize"].exists)
        app.buttons["call.return"].tap()
        XCTAssertTrue(app.buttons["call.minimize"].waitForExistence(timeout: 5))
    }
}


#if targetEnvironment(simulator)
@MainActor
final class PersonalJourneyUITests: XCTestCase {
    private func launch(_ scenario: String = "multi", style: String = "light", language: String = "zh",
                        endpoint: String = "", large: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["AIRSIM_UI_FIXTURE"] = "sms-navigation"
        app.launchEnvironment["AIRSIM_PERSONAL_SCENARIO"] = scenario
        app.launchArguments = ["-AppleLanguages", language == "en" ? "(en)" : "(zh-Hans)",
            "-AppleLocale", language == "en" ? "en_US" : "zh_CN", "-airsim.language", language,
            "-airsim.appearance", style, "-airsim.push-relay-url", endpoint]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"] }
        app.launch()
        XCTAssertTrue(app.buttons[language == "en" ? "Devices" : "设备"].waitForExistence(timeout: 10))
        return app
    }

    private func tap(_ app: XCUIApplication, _ id: String) {
        let button = app.buttons[id].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5), id)
        for _ in 0..<4 where !button.isHittable { app.swipeUp() }
        button.tap()
    }

    private func shot(_ name: String) {
        let screen = name.hasPrefix("wide-") ? XCUIScreen.screens.last ?? .main : .main
        let attachment = XCTAttachment(screenshot: screen.screenshot())
        attachment.name = "personal-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func row(_ app: XCUIApplication, _ substring: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", substring)).firstMatch
    }

    func testFoldedPhoneAndDevices() {
        let app = launch()
        defer { app.terminate() }
        XCTAssertTrue(row(app, "Alex").waitForExistence(timeout: 5))
        shot("narrow-light-phone")
        tap(app, "phone.contacts")
        XCTAssertTrue(app.navigationBars["通讯录"].waitForExistence(timeout: 5))
        tap(app, "phone.recents")
        tap(app, "phone.keypad")
        for digit in ["2","0","2","5","5","5","0","1","0","1"] { tap(app, "dialpad.key." + digit) }
        XCTAssertEqual(app.staticTexts["dialpad.number"].label, "2025550101")
        tap(app, "dial-pad-device-selector")
        row(app, "Example Tel").tap()
        XCTAssertTrue(app.buttons["dial-pad-device-selector"].label.contains("SIM 2"))
        shot("narrow-light-keypad")
        tap(app, "dialpad.clear")
        tap(app, "设备")
        XCTAssertTrue(app.buttons["devices.reconnect"].waitForExistence(timeout: 5))
        shot("narrow-light-devices")
        tap(app, "devices.reconnect")
        XCTAssertTrue(app.staticTexts["仍有设备离线，请检查网络或蓝牙"].waitForExistence(timeout: 5))
        tap(app, "settings.link.add")
        XCTAssertTrue(app.buttons["settings.link.pairAuto"].waitForExistence(timeout: 5))
    }

    func testCallbackAndMissingLine() {
        let app = launch()
        defer { app.terminate() }
        row(app, "2025550104").tap()
        tap(app, "phone.callback")
        XCTAssertTrue(app.staticTexts["原线路不可用，请手动选择设备和 SIM 卡"].waitForExistence(timeout: 6))
        tap(app, "确定")
        XCTAssertEqual(app.staticTexts["dialpad.number"].label, "2025550104")
        tap(app, "phone.recents")
        row(app, "Alex").tap()
        shot("detail")
        tap(app, "phone.callback")
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["dial-pad-device-selector"].label.contains("SIM 2"))
        shot("callback-failure")
    }

    func testMessagesAndDraft() {
        let useLocal = ProcessInfo.processInfo.environment["AIRSIM_TEST_LOCAL_RELAY"] == "1"
        let app = launch(style: "dark", endpoint: useLocal ? "https://127.0.0.1:18443" : "")
        defer { app.terminate() }
        tap(app, "短信")
        let thread = row(app, "Alex")
        XCTAssertTrue(thread.waitForExistence(timeout: 5))
        shot("narrow-dark-messages")
        thread.tap()
        let line = app.buttons["sms.simSelector"].firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        XCTAssertTrue(line.label.contains("SIM 2"))
        shot("narrow-dark-thread")
        line.tap()
        row(app, "Example Mobile").tap()
        XCTAssertTrue(line.label.contains("SIM 1"))
        let reply = app.descendants(matching: .any)["sms.reply"].firstMatch
        reply.tap()
        reply.typeText("fixture")
        tap(app, "sms.reply.send")
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        if ProcessInfo.processInfo.environment["AIRSIM_TEST_LOCAL_RELAY"] == "1" {
            XCTAssertTrue(app.alerts.firstMatch.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "私有服务器已禁用明文短信")).firstMatch.exists)
        }
        shot("sms-policy")
        tap(app, "确定")
        XCTAssertTrue(String(describing: reply.value).contains("fixture"))
        XCTAssertTrue(line.label.contains("Galaxy S") && line.label.contains("SIM 1"))
        XCTAssertFalse(app.textViews.matching(NSPredicate(format: "value == %@", "fixture")).firstMatch.exists)
        let back = app.buttons["BackButton"].firstMatch
        if back.exists { back.tap() } else { app.navigationBars.buttons.element(boundBy: 0).tap() }
        tap(app, "sms-compose")
        let recipient = app.textFields["sms.recipient"]
        recipient.tap()
        recipient.typeText("2025550103")
        let body = app.descendants(matching: .any)["sms.body"].firstMatch
        body.tap()
        body.typeText("fixture")
        XCTAssertTrue(app.buttons["sms.compose.send"].isEnabled)
        shot("compose")
        tap(app, "sms.compose.send")
        let rejection = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@",
            "私有服务器已禁用明文短信", "无法确认服务器的发信策略")).firstMatch
        XCTAssertTrue(rejection.waitForExistence(timeout: 10))
        shot("compose-rejected")
        XCTAssertTrue(body.waitForExistence(timeout: 4))
        XCTAssertTrue(String(describing: body.value).contains("fixture"))
        XCTAssertTrue(app.buttons["sms.simSelector"].firstMatch.label.contains("Galaxy S"))
        tap(app, "取消")
    }

    func testOfflineAndEmpty() {
        let app = launch("empty")
        tap(app, "设备")
        XCTAssertTrue(app.staticTexts["暂无配对设备"].waitForExistence(timeout: 5))
        tap(app, "短信")
        XCTAssertTrue(app.staticTexts["暂无短信"].waitForExistence(timeout: 5))
        tap(app, "电话")
        XCTAssertTrue(app.staticTexts["暂无通话记录"].waitForExistence(timeout: 5))
        app.terminate()
        let offline = launch("offline", style: "dark")
        defer { offline.terminate() }
        tap(offline, "设备")
        XCTAssertTrue(row(offline, "离线").waitForExistence(timeout: 5))
        shot("offline")
    }

    func testWideLayout() throws {
        let app = launch(style: "dark")
        defer { app.terminate() }
        try XCTSkipUnless(app.buttons["dialpad.key.1"].exists, "Run on the open Duo or a regular-width simulator")
        tap(app, "dialpad.key.1")
        XCTAssertEqual(app.staticTexts["dialpad.number"].label, "1")
        XCTAssertTrue(row(app, "Alex").exists)
        shot("wide-dark-phone")
        tap(app, "短信")
        row(app, "Alex").tap()
        let reply = app.descendants(matching: .any)["sms.reply"].firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        shot("wide-dark-messages")
        tap(app, "设备")
        XCTAssertTrue(app.buttons["devices.reconnect"].waitForExistence(timeout: 5))
        shot("wide-dark-devices")
    }

    func testLiveFold() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AIRSIM_TEST_DUO_FOLD"] == "1",
                          "Use Device Hub to close the running Duo after typing")
        let app = launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["dialpad.key.1"].waitForExistence(timeout: 5))
        tap(app, "dialpad.key.1")
        tap(app, "短信")
        row(app, "Alex").tap()
        let reply = app.descendants(matching: .any)["sms.reply"].firstMatch
        tap(app, "sms.simSelector")
        row(app, "Example Mobile").tap()
        reply.tap()
        reply.typeText("fold")
        shot("wide-light-draft")
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.buttons["sms-compose"])
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 90), .completed)
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        XCTAssertTrue(String(describing: reply.value).contains("fold"))
        XCTAssertTrue(app.buttons["sms.simSelector"].label.contains("SIM 1"))
        shot("narrow-light-draft")
        if app.buttons["BackButton"].firstMatch.exists { app.buttons["BackButton"].firstMatch.tap() }
        else { app.navigationBars.buttons.element(boundBy: 0).tap() }
        tap(app, "电话")
        if app.buttons["phone.keypad"].exists { tap(app, "phone.keypad") }
        XCTAssertEqual(app.staticTexts["dialpad.number"].label, "1")
    }

    func testEnglishAccessibility() {
        let app = launch(style: "light", language: "en", large: true)
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["Phone"].exists)
        tap(app, "Devices")
        XCTAssertTrue(app.navigationBars["Devices"].waitForExistence(timeout: 5))
        shot("english-large-devices")
        tap(app, "Messages")
        XCTAssertTrue(app.buttons["sms-compose"].waitForExistence(timeout: 5))
        shot("english-large-messages")
        tap(app, "Phone")
        tap(app, "phone.keypad")
        tap(app, "dialpad.key.1")
        tap(app, "dialpad.clear")
        XCTAssertEqual(app.staticTexts["dialpad.number"].label, "Enter number")
    }

    func testRelayHealthUI() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AIRSIM_TEST_LOCAL_RELAY"] == "1",
                          "Requires isolated simulator with local CA")
        for (port, expected) in [("18443", "服务器可达"), ("1", "连接失败")] {
            let app = launch("empty", endpoint: "https://127.0.0.1:" + port)
            defer { app.terminate() }
            tap(app, "设备")
            tap(app, "settings.link.home")
            tap(app, "settings.link.relay")
            tap(app, "relay.probe")
            let label = app.staticTexts["relay.result"]
            XCTAssertTrue(label.waitForExistence(timeout: 10))
            XCTAssertTrue(label.label.contains(expected))
            XCTAssertTrue(app.buttons["relay.copyID"].exists)
            shot("relay-\(port)")
        }
    }
}
#endif
