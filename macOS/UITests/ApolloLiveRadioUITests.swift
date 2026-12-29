import XCTest
import AppKit

@MainActor
final class ApolloLiveRadioUITests: XCTestCase {
    func testFloatingPreview() { checkPreview(compact: false) }
    func testCompactPreview() { checkPreview(compact: true) }

    private func checkPreview(compact: Bool) {
        let app = launch(["-two-stations", "-preview-fixture"] + (compact ? ["-design-small", "-ui-dark"] : []))
        defer { app.terminate() }
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["copyStreamingURL"].waitForExistence(timeout: 3))
        app.radioButtons["Radio"].hover()
        let more = app.menuButtons["radioMore"]
        let copy = app.buttons["copyStreamingURL"].frame
        XCTAssertEqual(more.frame.height, copy.height, accuracy: 2)
        XCTAssertGreaterThanOrEqual(more.frame.minX - copy.maxX, 8)
        capture(window, compact ? "hover-small" : "hover-radio")
        app.menuButtons["radioMore"].click()
        app.menuItems["Preview"].click()
        let close = app.buttons["closePreview"]
        XCTAssertTrue(close.waitForExistence(timeout: 3))
        capture(window, compact ? "preview-small" : "preview")
        let toggle = app.descendants(matching: .any)["previewRestoration"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 3))
        let frame = toggle.frame
        let volume = app.sliders["volumeSlider"].frame
        XCTAssertEqual(frame.midY, volume.midY, accuracy: 2)
        XCTAssertGreaterThanOrEqual(volume.minX - frame.maxX, compact ? 34 : 40)
        let restored = String(describing: toggle.value)
        toggle.click()
        XCTAssertNotEqual(String(describing: toggle.value), restored)
        XCTAssertEqual(toggle.frame, frame)
        // Move off the switch while AppKit completes its thumb animation.
        app.radioButtons["Radio"].hover()
        capture(window, compact ? "original-small" : "original")
        toggle.click()
        XCTAssertEqual(String(describing: toggle.value), restored)
        XCTAssertEqual(toggle.frame, frame)
        XCTAssertTrue(app.buttons["copyStreamingURL"].exists)
        let gear = app.buttons["openSettings"]
        let radioGear = gear.frame
        let subtitle = app.staticTexts["previewSubtitle"]
        let bounds = subtitle.frame.union(close.frame)
        XCTAssertGreaterThanOrEqual(bounds.width, compact ? 400 : 600)
        XCTAssertTrue(window.frame.contains(bounds))
        app.radioButtons["Files"].click()
        XCTAssertTrue(app.buttons["openAudioFileButton"].waitForExistence(timeout: 3))
        XCTAssertTrue(close.exists)
        capture(window, compact ? "preview-files-small" : "preview-files")
        XCTAssertEqual(gear.frame, radioGear)
        XCTAssertEqual(subtitle.frame.union(close.frame), bounds)
        app.radioButtons["Radio"].click()
        XCTAssertTrue(more.waitForExistence(timeout: 3))
        XCTAssertEqual(gear.frame, radioGear)
        close.click()
        XCTAssertTrue(close.waitForNonExistence(timeout: 3))
    }

    private func testedProcess() -> NSRunningApplication? {
        let url = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("ApolloLiveRadio.app")
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.path == url.path }
    }

    func testPreviewFallbackAndBusySettings() {
        let app = launch(["-two-stations", "-preview-fixture", "-fallback-fixture"])
        defer { app.terminate() }
        app.menuButtons["radioMore"].click()
        app.menuItems["Preview"].click()
        let subtitle = app.staticTexts["previewSubtitle"]
        XCTAssertTrue(subtitle.waitForExistence(timeout: 3))
        XCTAssertEqual(subtitle.value as? String, "Preview · Using original")
        capture(app.windows.firstMatch, "preview-fallback")
        app.descendants(matching: .any)["previewRestoration"].firstMatch.click()
        XCTAssertEqual(subtitle.value as? String, "Preview")
        app.buttons["openSettings"].click()
        let licenses = app.buttons["licenses"]
        XCTAssertTrue(licenses.waitForExistence(timeout: 3))
        let window = app.windows.firstMatch
        XCTAssertTrue(licenses.isHittable)
        XCTAssertTrue(window.frame.contains(licenses.frame))
        XCTAssertEqual(window.scrollBars.count, 0)
        capture(window, "busy-settings")
        app.descendants(matching: .any)["settingsNetwork"].firstMatch.click()
        capture(window, "network")
        app.popUpButtons["linkAddress"].click()
        app.menuItems["Private IP address"].click()
        XCTAssertTrue(window.frame.contains(app.popUpButtons["linkAddress"].frame))
        XCTAssertEqual(window.scrollBars.count, 0)
        capture(window, "private-settings")
    }

    func testSupportLog() {
        let app = launch(["-two-stations"])
        defer { app.terminate() }
        app.buttons["openSettings"].click()
        XCTAssertTrue(app.buttons["licenses"].waitForExistence(timeout: 4))
        let window = app.windows.firstMatch
        capture(window, "settings")
        app.descendants(matching: .any)["settingsSupport"].firstMatch.click()
        let logging = app.descendants(matching: .any)["diagnosticLogging"].firstMatch
        XCTAssertTrue(logging.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["reviewLog"].isEnabled)
        capture(window, "support-off")
        app.buttons["privacy"].click()
        XCTAssertTrue(app.buttons["closePrivacy"].waitForExistence(timeout: 3))
        capture(app.sheets.firstMatch, "privacy")
        app.buttons["closePrivacy"].click()
        logging.click()
        app.buttons["markIssue"].click()
        capture(window, "support")
        XCTAssertEqual(window.scrollBars.count, 0)
        logging.click()
        XCTAssertFalse(app.buttons["markIssue"].exists)
        app.buttons["reviewLog"].click()
        XCTAssertTrue(app.buttons["exportLog"].waitForExistence(timeout: 3))
        capture(window, "report")
        app.buttons["exportLog"].click()
        let panel = app.sheets["save-panel"]
        XCTAssertTrue(panel.waitForExistence(timeout: 4))
        XCTAssertTrue(panel.buttons["OKButton"].isEnabled)
        XCTAssertTrue((panel.textFields["saveAsNameTextField"].value as? String)?.contains("Wellenfink-Diagnostics") == true)
        panel.buttons["CancelButton"].click()
        app.buttons["Done"].click()
        app.buttons["clearLog"].click()
        app.buttons["Clear Log"].click()
        XCTAssertFalse(app.buttons["reviewLog"].isEnabled)
    }

    func testDisconnectStation() {
        let app = launch(["-two-stations", "-listener-fixture"])
        defer { app.terminate() }
        let window = app.windows.firstMatch
        let status = app.descendants(matching: .any)["stationStatus"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 4))
        capture(window, "listening")
        XCTAssertTrue(status.debugDescription.contains("Roon"))
        let more = app.menuButtons["radioMore"]
        more.click()
        app.menuItems["Disconnect Listener…"].click()
        XCTAssertTrue(app.buttons["Disconnect"].waitForExistence(timeout: 3))
        capture(window, "disconnect")
        app.buttons["Disconnect"].click()
        more.click()
        app.menuItems["Allow Connections Now"].click()
        more.click()
        XCTAssertFalse(app.menuItems["Disconnect Listener…"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    func testStopAndApply() {
        let app = launch(["-two-stations", "-listener-fixture", "-installed-fixture"])
        defer { app.terminate() }
        app.buttons["openSettings"].click()
        let model = app.popUpButtons["restorationModel"]
        XCTAssertTrue(model.waitForExistence(timeout: 4))
        model.click()
        app.menuItems["MPASCNet"].click()
        let confirm = app.buttons["confirmPlaybackChange"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        capture(app.windows.firstMatch, "model-change")
        app.buttons["Cancel"].click()
        XCTAssertTrue(String(describing: model.value).contains("Apollo"))
        let other = app.popUpButtons["Radio Meridian"]
        let active = app.popUpButtons["Studio North"]
        XCTAssertTrue(other.isHittable)
        XCTAssertTrue(active.isHittable)
        other.click()
        app.menuItems["MPASCNet"].click()
        XCTAssertFalse(confirm.exists)
        XCTAssertTrue(String(describing: other.value).contains("MPASCNet"))
        XCTAssertTrue(String(describing: active.value).contains("Use default"))
        let settings = app.windows.firstMatch
        XCTAssertEqual(settings.scrollBars.count, 0)
        capture(settings, "station-models")
        active.click()
        app.menuItems["MPASCNet"].click()
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        confirm.click()
        XCTAssertTrue(String(describing: active.value).contains("MPASCNet"))
        other.click()
        app.menuItems["Use default"].click()
        XCTAssertTrue(String(describing: other.value).contains("Use default"))
        XCTAssertTrue(String(describing: active.value).contains("MPASCNet"))
    }

    func testPortConfirmation() {
        let app = launch(["-two-stations", "-listener-fixture"])
        defer { app.terminate() }
        app.buttons["openSettings"].click()
        app.descendants(matching: .any)["settingsNetwork"].firstMatch.click()
        let field = app.textFields["stationPort"]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        field.click()
        app.typeKey("a", modifierFlags: .command)
        field.typeText("18094")
        app.buttons["applyPort"].click()
        XCTAssertTrue(app.buttons["confirmPlaybackChange"].waitForExistence(timeout: 3))
        capture(app.windows.firstMatch, "port-change")
        app.buttons["Cancel"].click()
        XCTAssertTrue(app.buttons["applyPort"].isEnabled)
    }

    func testLoginPreferences() {
        let app = launch(["-two-stations"])
        defer { app.terminate() }
        app.buttons["openSettings"].click()
        let login = app.descendants(matching: .any)["launchAtLogin"].firstMatch
        let hidden = app.descendants(matching: .any)["startHidden"].firstMatch
        XCTAssertTrue(login.waitForExistence(timeout: 4))
        XCTAssertFalse(hidden.isEnabled)
        capture(app.windows.firstMatch, "login-off")
        login.click()
        XCTAssertTrue(hidden.isEnabled)
        hidden.click()
        login.hover()
        capture(app.windows.firstMatch, "login-on")
        XCTAssertEqual(app.windows.firstMatch.scrollBars.count, 0)
        hidden.click()
        login.click()
        XCTAssertFalse(hidden.isEnabled)
    }

    func testLoginApproval() {
        let app = launch(["-two-stations", "-approval-fixture", "-ui-dark"])
        defer { app.terminate() }
        app.buttons["openSettings"].click()
        XCTAssertTrue(app.buttons["loginApproval"].waitForExistence(timeout: 3))
        capture(app.windows.firstMatch, "login-approval")
        XCTAssertTrue(app.buttons["licenses"].isHittable)
        XCTAssertEqual(app.windows.firstMatch.scrollBars.count, 0)
    }

    func testHiddenLoginAndManualLaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        let options = ["-uitesting", "-two-stations", "-showInDock", "NO", "-startHiddenAtLogin", "YES"]
        app.launchArguments = options + ["-simulate-login"]
        app.launch()
        let item = app.statusItems["radioStatus"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        XCTAssertTrue(app.windows.firstMatch.waitForNonExistence(timeout: 2))
        XCTAssertEqual(testedProcess()?.activationPolicy, .accessory)
        item.click()
        XCTAssertTrue(app.buttons["openApollo"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["copyStreamingURL"].exists)
        app.buttons["openApollo"].click()
        XCTAssertTrue(app.buttons["copyStreamingURL"].waitForExistence(timeout: 4))
        app.terminate()
        app.launchArguments = options
        app.launch()
        XCTAssertTrue(app.buttons["copyStreamingURL"].waitForExistence(timeout: 4))
        app.terminate()
        app.launchArguments = ["-uitesting", "-two-stations", "-simulate-login", "-startHiddenAtLogin", "NO"]
        app.launch()
        XCTAssertTrue(app.buttons["copyStreamingURL"].waitForExistence(timeout: 4))
    }

    func testGermanMenuAtLaunch() {
        let app = launch(["-showInDock", "YES"], language: "de")
        defer { app.terminate() }
        XCTAssertTrue(app.menuBarItems["Ablage"].waitForExistence(timeout: 3))
        app.menuBarItems["Wellenfink"].click()
        let menu = app.menuBarItems["Wellenfink"].menus.firstMatch
        XCTAssertEqual(menu.menuItems["terminate:"].label, "„Wellenfink“ beenden")
        XCTAssertTrue(menu.menuItems["Einstellungen …"].exists)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.popUpButtons["interfaceLanguage"].waitForExistence(timeout: 3))
    }

    func testGermanMenuAndStreams() {
        let app = launch(["-two-stations", "-listener-fixture", "-showInDock", "YES"])
        defer { app.terminate() }
        app.buttons["openSettings"].click()
        let picker = app.popUpButtons["interfaceLanguage"]
        XCTAssertTrue(picker.waitForExistence(timeout: 3))
        picker.click()
        app.menuItems["Deutsch"].click()
        XCTAssertTrue(app.menuBarItems["Ablage"].waitForExistence(timeout: 3))
        app.typeKey("w", modifierFlags: .command)
        for label in ["Ablage", "Bearbeiten", "Darstellung", "Fenster", "Hilfe"] {
            XCTAssertTrue(app.menuBarItems[label].exists, label)
        }
        let status = app.descendants(matching: .any)["stationStatus"].firstMatch
        XCTAssertTrue(status.debugDescription.contains("1 Stream · Roon"), status.debugDescription)
        capture(app.windows.firstMatch, "streams-de")
        app.menuButtons["radioMore"].click()
        app.menuItems["Stream trennen …"].click()
        XCTAssertTrue(app.buttons["Trennen"].waitForExistence(timeout: 3))
        capture(app.windows.firstMatch, "disconnect-de")
        app.buttons["Abbrechen"].click()
        app.menuBarItems["Ablage"].click()
        let file = app.menuBarItems["Ablage"].menus.firstMatch
        capture(file, "file-de")
        XCTAssertEqual(file.menuItems["performClose:"].label, "Schließen")
        XCTAssertTrue(file.menuItems["Sender hinzufügen"].exists, file.debugDescription)
        app.typeKey(.escape, modifierFlags: [])
        app.menuBarItems["Wellenfink"].click()
        let main = app.menuBarItems["Wellenfink"].menus.firstMatch
        capture(main, "menu-de")
        for title in ["Über „Wellenfink“", "Einstellungen …", "Dienste", "„Wellenfink“ ausblenden",
                      "Andere ausblenden", "Alle einblenden", "„Wellenfink“ beenden"] {
            XCTAssertTrue(main.menuItems[title].exists, title)
        }
        main.menuItems["Einstellungen …"].click()
        XCTAssertTrue(picker.waitForExistence(timeout: 3))
        picker.click()
        app.menuItems["English"].click()
        XCTAssertTrue(app.menuBarItems["File"].waitForExistence(timeout: 3))
        app.menuBarItems["Wellenfink"].click()
        XCTAssertTrue(main.menuItems["Settings…"].exists)
        XCTAssertFalse(main.menuItems["Einstellungen …"].exists)
        app.typeKey(.escape, modifierFlags: [])
        picker.click()
        app.menuItems["System Language"].click()
    }

    func testLanguagePicker() {
        let app = launch(["-two-stations", "-files-fixture", "-design-small", "-preview-fixture"])
        defer { app.terminate() }
        app.menuButtons["radioMore"].click()
        app.menuItems["Preview"].click()
        app.radioButtons["Files"].click()
        app.buttons["openSettings"].click()
        let picker = app.popUpButtons["interfaceLanguage"]
        XCTAssertTrue(picker.waitForExistence(timeout: 3))
        XCTAssertTrue(String(describing: picker.value).contains("System Language"))
        capture(app.windows.firstMatch, "language-en")
        picker.click()
        app.menuItems["Deutsch"].click()
        XCTAssertTrue(app.staticTexts["Audiorestaurierung"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.popUpButtons["Studio North"].isHittable)
        XCTAssertEqual(app.windows.firstMatch.scrollBars.count, 0)
        capture(app.windows.firstMatch, "language-de")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.radioButtons["Dateien"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Warteschlange"].exists)
        XCTAssertTrue(app.buttons["convertFileButton"].isHittable)
        XCTAssertTrue(app.buttons["closePreview"].exists)
        capture(app.windows.firstMatch, "files-de")
        app.radioButtons["Radio"].click()
        XCTAssertTrue(app.buttons["copyStreamingURL"].exists)
        capture(app.windows.firstMatch, "radio-de")
        app.buttons["openSettings"].click()
        XCTAssertTrue(picker.waitForExistence(timeout: 3))
        picker.click()
        app.menuItems["English"].click()
        XCTAssertTrue(app.staticTexts["Restoration"].waitForExistence(timeout: 3))
        picker.click()
        app.menuItems["System Language"].click()
        XCTAssertTrue(String(describing: picker.value).contains("System Language"))
    }

    func testDarkSettings() {
        let app = launch(["-two-stations", "-ui-dark"])
        defer { app.terminate() }
        app.buttons["openSettings"].click()
        let credits = app.buttons["licenses"]
        XCTAssertTrue(credits.waitForExistence(timeout: 3))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.frame.contains(credits.frame))
        XCTAssertEqual(window.scrollBars.count, 0)
        capture(window, "settings-dark")
    }

    func testDockAndSettings() {
        let app = launch(["-two-stations"])
        defer { app.terminate() }
        app.buttons["openSettings"].click()
        let toggle = app.descendants(matching: .any)["showInDock"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 4))
        capture(app.windows.firstMatch, "preferences")
        let process = testedProcess()
        if process?.activationPolicy == .accessory { toggle.click() }
        XCTAssertEqual(process?.activationPolicy, .regular)
        toggle.click()
        XCTAssertTrue(app.statusItems["radioStatus"].waitForExistence(timeout: 3))
        XCTAssertEqual(process?.activationPolicy, .accessory)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.statusItems["radioStatus"].waitForExistence(timeout: 4))
        XCTAssertEqual(testedProcess()?.activationPolicy, .accessory)
        app.buttons["openSettings"].click()
        XCTAssertTrue(toggle.waitForExistence(timeout: 4))
        toggle.click()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 3))
        XCTAssertEqual(testedProcess()?.activationPolicy, .regular)
    }

    func testRadioAndPanel() {
        let app = launch(["-design-fixture"])
        defer { app.terminate() }
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["copyStreamingURL"].waitForExistence(timeout: 4))
        capture(window, "radio-ready")
        let item = app.statusItems["radioStatus"]
        XCTAssertTrue(item.waitForExistence(timeout: 4))
        item.click()
        guard app.buttons["openApollo"].waitForExistence(timeout: 3) else {
            XCTFail("Menu panel unavailable")
            return
        }
        let panel = app.descendants(matching: .any)["panelContent"].firstMatch
        XCTAssertTrue(panel.exists)
        capture(panel, "panel-ready")
        let frame = panel.frame
        for identifier in ["panelStation", "openApollo", "panelMore"] {
            let target = app.descendants(matching: .any)[identifier].firstMatch
            XCTAssertTrue(target.waitForExistence(timeout: 2))
            target.hover()
            XCTAssertEqual(panel.frame, frame)
            capture(panel, "hover-" + identifier)
        }
        XCTAssertFalse(app.buttons["panelDetails"].exists)
        XCTAssertFalse(app.staticTexts["panelFormat"].exists)
        XCTAssertLessThan(panel.frame.height, 145)
        app.menuButtons["panelMore"].click()
        XCTAssertTrue(app.menuItems["Quit Wellenfink"].waitForExistence(timeout: 2))
        app.typeKey(.escape, modifierFlags: [])
        app.buttons["openApollo"].click()
        checkDetails(app, window: window, name: "details-ready")
        app.typeKey("2", modifierFlags: [.command, .option])
        capture(window, "radio-preparing")
        app.typeKey("3", modifierFlags: [.command, .option])
        capture(window, "radio-streaming")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 3))
        XCTAssertNotEqual(app.state, .notRunning)
        item.click()
        XCTAssertTrue(app.buttons["openApollo"].waitForExistence(timeout: 3))
        app.buttons["openApollo"].click()
        XCTAssertTrue(app.buttons["copyStreamingURL"].waitForExistence(timeout: 3))
    }

    func testDarkAndDetails() {
        let app = launch(["-design-fixture", "-design-live", "-ui-dark"])
        defer { app.terminate() }
        let window = app.windows.firstMatch
        capture(window, "radio-dark")
        checkDetails(app, window: window, name: "details-dark")
        app.statusItems["radioStatus"].click()
        XCTAssertTrue(app.buttons["openApollo"].waitForExistence(timeout: 3))
        let panel = app.descendants(matching: .any)["panelContent"].firstMatch
        if panel.exists { capture(panel, "panel-dark") }
        XCTAssertFalse(app.buttons["panelDetails"].exists)
        XCTAssertFalse(app.staticTexts["panelFormat"].exists)
        XCTAssertLessThan(panel.frame.height, 145)
        app.typeKey(.escape, modifierFlags: [])
    }

    func testDropThreeURLs() {
        let app = launch(["-files-drag-fixture"])
        defer { app.terminate() }
        let window = app.windows.firstMatch
        app.radioButtons["Files"].click()
        XCTAssertTrue(app.staticTexts["Drop audio files"].waitForExistence(timeout: 3))
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.045, dy: 0.16))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        start.click(forDuration: 0.3, thenDragTo: end)
        XCTAssertTrue(app.staticTexts["First.mp3"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["Second.m4a"].exists)
        XCTAssertTrue(app.staticTexts["Third.wav"].exists)
        XCTAssertTrue(app.buttons["convertFileButton"].isHittable)
    }

    func testRemoveDownloadedModel() {
        let app = launch(["-two-stations", "-installed-fixture"])
        defer { app.terminate() }
        app.buttons["openSettings"].click()
        let models = app.descendants(matching: .any)["settingsModels"].firstMatch
        XCTAssertTrue(models.waitForExistence(timeout: 4))
        models.click()
        app.buttons["remove-apollo"].click()
        XCTAssertTrue(app.buttons["confirmRemoval"].waitForExistence(timeout: 3))
        app.buttons["confirmRemoval"].click()
        XCTAssertTrue(app.buttons["download-apollo"].waitForExistence(timeout: 3))
        app.descendants(matching: .any)["settingsGeneral"].firstMatch.click()
        let picker = app.popUpButtons["restorationModel"]
        XCTAssertTrue(picker.waitForExistence(timeout: 3))
        XCTAssertTrue(String(describing: picker.value).contains("MPASCNet"))
    }

    func testManageModels() {
        let app = launch(["-two-stations"])
        defer { app.terminate() }
        app.radioButtons["Files"].click()
        let model = app.popUpButtons["fileModel"]
        XCTAssertTrue(model.waitForExistence(timeout: 3))
        XCTAssertTrue(String(describing: model.value).contains("MPASCNet"))
        model.click()
        XCTAssertFalse(app.menuItems["Apollo"].exists)
        app.menuItems["Manage Models…"].click()
        XCTAssertTrue(app.buttons["download-apollo"].waitForExistence(timeout: 3))
        capture(app.sheets.firstMatch, "models-files")
        app.buttons["Done"].click()
        app.buttons["openSettings"].click()
        XCTAssertTrue(app.popUpButtons["restorationModel"].waitForExistence(timeout: 4))
        app.popUpButtons["restorationModel"].click()
        app.menuItems["Manage Models…"].click()
        XCTAssertTrue(app.buttons["download-apollo"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Included"].exists)
        capture(app.windows.firstMatch, "models-settings")
    }

    func testFileQueueAndModel() {
        let app = launch(["-files-fixture", "-installed-fixture"])
        defer { app.terminate() }
        let window = app.windows.firstMatch
        app.radioButtons["Files"].click()
        let model = app.popUpButtons["fileModel"]
        XCTAssertTrue(model.waitForExistence(timeout: 3))
        model.click()
        app.menuItems["MPASCNet"].click()
        XCTAssertTrue(String(describing: model.value).contains("MPASCNet"))
        XCTAssertTrue(app.staticTexts["Studio Session.mp3"].exists)
        XCTAssertTrue(app.staticTexts["Field Recording.flac"].exists)
        XCTAssertTrue(app.buttons["convertFileButton"].isHittable)
        capture(window, "files-queue")
        for name in ["Evening Show.m4a", "Soundcheck.wav", "Field Recording.flac"] {
            app.buttons["Remove " + name].click()
        }
        XCTAssertTrue(app.staticTexts["Save as Studio Session-mpascnet.flac"].exists)
        model.click()
        app.menuItems["Apollo"].click()
        XCTAssertTrue(app.staticTexts["Save as Studio Session-apollo.flac"].exists)
        XCTAssertEqual(window.scrollBars.count, 0)
        capture(window, "files-single")
        app.buttons["Remove Studio Session.mp3"].click()
        XCTAssertFalse(app.buttons["convertFileButton"].exists)
        XCTAssertTrue(app.buttons["openAudioFileButton"].isHittable)
    }

    func testFilesClosePreview() {
        let app = launch(["-two-stations", "-preview-fixture", "-files-fixture", "-design-small", "-ui-dark"])
        defer { app.terminate() }
        let window = app.windows.firstMatch
        app.menuButtons["radioMore"].click()
        app.menuItems["Preview"].click()
        let close = app.buttons["closePreview"]
        XCTAssertTrue(close.waitForExistence(timeout: 3))
        app.radioButtons["Files"].click()
        let convert = app.buttons["convertFileButton"]
        XCTAssertTrue(convert.isHittable)
        XCTAssertLessThan(convert.frame.maxY, close.frame.minY)
        capture(window, "files-queue-small")
        app.buttons["clearQueue"].click()
        XCTAssertEqual(window.scrollBars.count, 0)
        close.click()
        XCTAssertTrue(close.waitForNonExistence(timeout: 3))
        XCTAssertEqual(window.scrollBars.count, 0)
        XCTAssertTrue(app.popUpButtons["fileModel"].isHittable)
    }

    func testCompactAndFiles() {
        let app = launch(["-design-fixture", "-design-long", "-design-small"])
        defer { app.terminate() }
        let window = app.windows.firstMatch
        capture(window, "radio-compact")
        checkDetails(app, window: window, name: "details-compact")
        app.radioButtons["Files"].click()
        XCTAssertTrue(app.buttons["openAudioFileButton"].waitForExistence(timeout: 3))
        capture(window, "files-compact")
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.popUpButtons["restorationModel"].waitForExistence(timeout: 3))
        capture(app.windows.firstMatch, "settings")
    }

    func testManualArtwork() {
        let app = launch(["-artwork-fixture"])
        defer { app.terminate() }
        let more = app.menuButtons["radioMore"]
        XCTAssertTrue(more.waitForExistence(timeout: 4))
        app.radioButtons["Files"].click()
        XCTAssertTrue(app.buttons["openAudioFileButton"].waitForExistence(timeout: 3))
        app.radioButtons["Radio"].click()
        XCTAssertTrue(app.staticTexts["Studio North"].waitForExistence(timeout: 3))
        capture(app.windows.firstMatch, "cover-return")
        more.click()
        XCTAssertTrue(app.menuItems["Station Details"].exists)
        app.menuItems["Station Details"].hover()
        XCTAssertTrue(app.menuItems["Copy Artwork URL"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.menuItems["Copy Description"].exists)
        XCTAssertTrue(app.menuItems["Save Artwork…"].exists)
        app.typeKey(.escape, modifierFlags: [])
        if app.menuItems["Edit Station…"].exists { app.typeKey(.escape, modifierFlags: []) }
        more.click()
        app.menuItems["Edit Station…"].click()
        let remove = app.buttons["removeArtwork"]
        XCTAssertTrue(remove.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Use Automatic"].exists)
        XCTAssertFalse(app.buttons["Reset URL…"].exists)
        XCTAssertFalse(app.staticTexts["Use a public source URL. Anyone on your local network with the station link can listen."].exists)
        capture(app.windows.firstMatch, "manual-image")
        remove.click()
        XCTAssertFalse(remove.exists)
        app.buttons["Save"].click()
        more.click()
        app.menuItems["Edit Station…"].click()
        XCTAssertTrue(app.buttons["Choose Image…"].waitForExistence(timeout: 3))
        XCTAssertFalse(remove.exists)
    }

    func testAddStation() {
        let app = launch([])
        defer { app.terminate() }
        capture(app.windows.firstMatch, "welcome")
        app.typeKey("n", modifierFlags: .command)
        let name = app.textFields["stationName"]
        XCTAssertTrue(name.waitForExistence(timeout: 3))
        XCTAssertTrue(app.textFields["stationDescription"].exists)
        capture(app.windows.firstMatch, "empty-station")
        name.click()
        name.typeText("Studio North")
        let source = app.textFields["stationSource"]
        source.click()
        source.typeText("https://fixture.invalid/audio.mp3")
        capture(app.windows.firstMatch, "new-station")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.buttons["copyStreamingURL"].waitForExistence(timeout: 5))
        capture(app.windows.firstMatch, "radio-local")
        app.menuButtons["radioMore"].click()
        XCTAssertFalse(app.menuItems["Set Up Roon…"].exists)
        XCTAssertFalse(app.menuItems["Add to Favorites"].exists)
        app.menuItems["Edit Station…"].click()
        XCTAssertTrue(app.textFields["stationSource"].waitForExistence(timeout: 3))
        capture(app.windows.firstMatch, "edit-station")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.buttons["addStationToolbar"].waitForExistence(timeout: 3))
    }

    func testSwitchStations() {
        let app = launch(["-two-stations"])
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["copyStreamingURL"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Studio North"].exists)
        app.menuButtons["stationSelector"].click()
        app.menuItems["Radio Meridian"].click()
        XCTAssertTrue(app.staticTexts["Radio Meridian"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["copyStreamingURL"].exists)
        XCTAssertFalse(app.buttons["Start Station"].exists)
        capture(app.windows.firstMatch, "radio-two")
    }

    func testWarmPanel() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLLO_PROFILE"] == "1" ||
                            FileManager.default.fileExists(atPath: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".derived/profile-running").path),
                          "Run with Tools/profile_panel.py")
        let app = launch(["-panel-profile"])
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["copyStreamingURL"].waitForExistence(timeout: 6))
        let item = app.statusItems["radioStatus"]
        XCTAssertTrue(item.waitForExistence(timeout: 3))
        for _ in 0...30 {
            item.click()
            XCTAssertTrue(app.buttons["openApollo"].exists)
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertFalse(app.buttons["openApollo"].exists)
        }
    }

    private func checkDetails(_ app: XCUIApplication, window: XCUIElement, name: String) {
        let frame = window.frame
        app.typeKey("i", modifierFlags: .command)
        let header = app.descendants(matching: .any)["detailsHeading"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 3))
        XCTAssertEqual(window.frame, frame)
        let content = app.descendants(matching: .any)["detailsContent"].firstMatch
        if content.exists { capture(content, name) }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(header.waitForNonExistence(timeout: 3))
        XCTAssertEqual(window.frame, frame)
    }

    func testNetworkUnavailable() {
        let app = launch(["-design-fixture", "-design-unavailable"])
        defer { app.terminate() }
        XCTAssertFalse(app.buttons["copyStreamingURL"].exists)
        XCTAssertFalse(app.buttons["Connect to Server…"].exists)
        XCTAssertTrue(app.buttons["retrySharing"].exists)
        capture(app.windows.firstMatch, "network-unavailable")
    }

    func testPreviewMotion() {
        let app = launch(["-two-stations", "-preview-fixture", "-capture-preview"])
        defer { app.terminate() }
        let window = app.windows.firstMatch
        let start = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < 6 {
            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            capture(window, "motion-\(ms)")
        }
        XCTAssertFalse(app.buttons["closePreview"].exists)
    }

    func testStatusCapture() {
        let app = launch(["-design-fixture"])
        defer { app.terminate() }
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["copyStreamingURL"].waitForExistence(timeout: 3))
        let start = ProcessInfo.processInfo.systemUptime
        var phase = 0
        while ProcessInfo.processInfo.systemUptime - start < 6.0 {
            let offset = ProcessInfo.processInfo.systemUptime - start
            if offset >= 1.6 && phase == 0 {
                app.typeKey("2", modifierFlags: [.command, .option])
                phase = 1
            } else if offset >= 3.6 && phase == 1 {
                app.typeKey("3", modifierFlags: [.command, .option])
                phase = 2
            }
            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            capture(window, "frame-\(ms)")
        }
        XCTAssertTrue(app.staticTexts["Amber Mark — Lose My Cool"].exists)
    }

    private func launch(_ options: [String], language: String = "system") -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitesting", "-interfaceLanguage", language, "-AppleLanguages", "(en)"] + options + (options.contains("-ui-dark") ? [] : ["-ui-light"])
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 5))
        return app
    }

    private func capture(_ element: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(data: element.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
