import AppKit

@MainActor private func debugDiagnosticsPreferenceTest() {
    _ = NSApplication.shared
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lemonvox-settings-diagnostics-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }

    let log = DiagnosticLog(directory: directory)
    let config = DictationConfig(
        endpoint: "http://127.0.0.1:13305/v1",
        asrModel: "asr",
        cleanupModel: "cleanup",
        cleanupPrompt: "Synthetic prompt"
    )
    let pane = SettingsController(log: log, discover: { _ in
        DiscoveredModels(transcription: [], cleanup: [], reason: nil, version: nil)
    })
    pane.window.alphaValue = 0
    var persisted: [Bool] = []
    pane.saveDiagnosticPreferences = { persisted.append($0) }

    pane.show(config: config, save: { _ in }, close: {})
    precondition(pane.debugDiagnostics.state == .off && !log.debugEnabled)
    precondition(pane.debugDiagnostics.title == "Enable Debug diagnostic traces")
    precondition(pane.debugDiagnostics.accessibilityLabel() == "Enable Debug diagnostic traces")
    let boundary = pane.debugDiagnostics.toolTip ?? ""
    for expected in ["dictated text", "audio", "credentials", "private fields", "clipboard", "provider responses"] {
        precondition(boundary.contains(expected), "Debug diagnostics boundary must mention \(expected)")
    }

    pane.debugDiagnostics.state = .on
    pane.endpoint.stringValue = "ftp://example.invalid/v1"
    pane.saveSettings()
    precondition(pane.window.isVisible && log.debugEnabled && persisted == [true])

    pane.endpoint.stringValue = config.endpoint
    pane.window.close()
    precondition(log.debugEnabled && persisted == [true])

    pane.show(config: config, save: { _ in }, close: {})
    precondition(pane.debugDiagnostics.state == .on)
    pane.debugDiagnostics.state = .on
    pane.saveSettings()
    precondition(log.debugEnabled && persisted.last == true && pane.window.isVisible)

    pane.show(config: config, save: { _ in }, close: {})
    precondition(pane.debugDiagnostics.state == .on)
    pane.window.close()
    print("PASS: Debug diagnostics is quiet by default, documents exclusions, and autosaves independently of invalid endpoint drafts")
}

@MainActor private func generalPreferencesTest() {
    _ = NSApplication.shared
    precondition(AppearanceChoice.migrate(stored: nil, legacyAlwaysDark: false) == .automatic)
    precondition(AppearanceChoice.migrate(stored: nil, legacyAlwaysDark: true) == .dark)
    precondition(AppearanceChoice.migrate(stored: "light", legacyAlwaysDark: true) == .light)
    precondition(AppearanceChoice.migrate(stored: "invalid", legacyAlwaysDark: true) == .dark)
    precondition(AppearanceChoice.automatic.appKitAppearance == nil)
    precondition(AppearanceChoice.light.appKitAppearance?.name == .aqua)
    precondition(AppearanceChoice.dark.appKitAppearance?.name == .darkAqua)

    precondition(TriggerChoice.defaultMacCancellation.display == "⌘Escape",
                 "Generic shortcut labels must not claim a Command side")
    let dictation = TriggerControl(frame: .zero, allowsDoubleTap: true,
                                   initialChoice: .defaultMacCancellation)
    precondition(dictation.summary.stringValue == "⌘Escape",
                 "A dictation shortcut must retain its generic Command label")

    let cancellation = TriggerControl(frame: .zero, allowsDoubleTap: false,
                                      initialChoice: .defaultMacCancellation)
    precondition(cancellation.choice == .defaultMacCancellation)
    precondition(cancellation.summary.stringValue == "Right Command–Escape",
                 "Only the default cancellation control may describe the right-side gesture")
    precondition(cancellation.mode.isHidden && cancellation.modifier.isHidden && !cancellation.record.isHidden)
    precondition(cancellation.record.accessibilityLabel() == "Record cancellation shortcut")
    cancellation.beginRecording()
    precondition(cancellation.capture(key: 53, flags: [.command], repeating: false))
    precondition(!cancellation.recording && cancellation.choice == .defaultMacCancellation,
                 "Command-Escape must be recordable as the default cancellation shortcut")
    cancellation.beginRecording()
    precondition(cancellation.capture(key: 53, flags: [], repeating: false))
    precondition(!cancellation.recording && cancellation.choice == .defaultMacCancellation,
                 "Bare Escape must still cancel shortcut recording")
    print("PASS: General preference migration and cancellation shortcut recording")
}

// Discovery completes asynchronously and can be delayed by a loaded CI runner.
// Wait for the observable state with a bound, rather than treating a sleep as proof.
@MainActor private func afterDiscovery(_ pane: SettingsController, perform: @escaping @MainActor () -> Void) {
    let deadline = Date().addingTimeInterval(10)
    Timer.scheduledTimer(withTimeInterval:0.01,repeats:true) { timer in
        MainActor.assumeIsolated {
            precondition(Date() < deadline, "Timed out waiting for Settings model discovery")
            guard !pane.loading else { return }
            timer.invalidate()
            perform()
        }
    }
}

@MainActor private func autosaveTest() async throws {
    _ = NSApplication.shared
    let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:directory) }
    let suite="lemonvox-autosave-test-\(UUID().uuidString)"
    let defaults=UserDefaults(suiteName:suite)!
    defer { defaults.removePersistentDomain(forName:suite) }
    defaults.set("working",forKey:"value")
    do { try SettingsPersistence.write(["value":"draft","new":true],defaults:defaults,flush:{false}); preconditionFailure("Expected write failure") }
    catch { precondition(defaults.string(forKey:"value") == "working" && defaults.object(forKey:"new") == nil) }
    try SettingsPersistence.write(["value":"saved"],defaults:defaults)
    precondition(defaults.string(forKey:"value") == "saved")
    let config=DictationConfig(endpoint:"http://127.0.0.1:13305/v1",asrModel:"asr",cleanupModel:"cleanup",cleanupPrompt:"Original")
    let pane=SettingsController(log:DiagnosticLog(directory:directory),discover:{ _ in
        DiscoveredModels(transcription:[],cleanup:[],reason:nil,version:nil)
    })
    pane.window.alphaValue=0
    var saves=0, fail=false, saved=config
    pane.show(config:config,save:{ candidate in
        if fail { throw CocoaError(.fileWriteNoPermission) }
        saved=candidate; saves += 1
    },close:{})
    try await Task.sleep(nanoseconds:400_000_000)
    precondition(saves == 0,"Initialization/discovery must not persist settings")
    pane.prompt.string="Debounced prompt"
    pane.textDidChange(Notification(name:NSText.didChangeNotification,object:pane.prompt))
    precondition(saves == 0)
    try await Task.sleep(nanoseconds:450_000_000)
    precondition(saved.cleanupPrompt == "Debounced prompt" && saves == 1 && pane.window.isVisible)
    pane.endpoint.stringValue="ftp://invalid.example/v1"
    pane.prompt.string="Valid unrelated edit"
    pane.saveSettings()
    precondition(saved.endpoint == config.endpoint && saved.cleanupPrompt == "Valid unrelated edit")
    precondition(!pane.status.stringValue.isEmpty)
    fail=true; pane.prompt.string="Failed write"; pane.saveSettings()
    precondition(saved.cleanupPrompt == "Valid unrelated edit" && pane.status.stringValue.contains("Previous saved"))
    fail=false; pane.endpoint.stringValue=config.endpoint
    pane.prompt.string="Close flush"
    pane.textDidChange(Notification(name:NSText.didChangeNotification,object:pane.prompt))
    pane.window.close()
    precondition(saved.cleanupPrompt == "Close flush")
    print("PASS: autosave debounce, initialization guard, independent valid edits, persistence failure and close flush")
}

@MainActor private func modelSetupUITest() async throws {
    _ = NSApplication.shared
    var downloaded=false, installs=0, confirmations=0, fail=false, slow=false
    let asr=LocalModel(id:"setup-asr",downloaded:false,recipe:"whispercpp",labels:["transcription"],cloud_provider:nil)
    let cleanup=LocalModel(id:"existing-cleanup",downloaded:true,recipe:"llamacpp",labels:["chat"],cloud_provider:nil)
    func discovery() -> DiscoveredModels {
        let json=Data("{\"data\":[{\"id\":\"setup-asr\",\"downloaded\":\(downloaded),\"recipe\":\"whispercpp\",\"labels\":[\"transcription\"]},{\"id\":\"existing-cleanup\",\"downloaded\":true,\"recipe\":\"llamacpp\",\"labels\":[\"chat\"]}]}".utf8)
        return DiscoveredModels(transcription:[asr],cleanup:[cleanup],reason:nil,version:nil,
            setupCatalog:ModelSetupCatalog(json:json,managementSupported:true))
    }
    let logDirectory=FileManager.default.temporaryDirectory.appendingPathComponent("lemonvox-combined-setup-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:logDirectory) }
    let pane=SettingsController(log:DiagnosticLog(directory:logDirectory),discover:{ _ in discovery() },install:{ _,_,_,_,progress in
        installs += 1
        await progress(ModelInstallUpdate(percent:25,message:"Downloading test model"))
        if slow { try? await Task.sleep(nanoseconds:150_000_000) }
        if fail { throw ModelSetupFailure(message:"Disk space unavailable") }
        downloaded=true
    })
    pane.window.alphaValue=0
    let longID="ValidCatalogModelIdentifierWithMoreThanThirtyTwoCharacters"
    let confirmation=pane.downloadConfirmation(modelID:longID,sizeGB:1.25)
    precondition(confirmation.informativeText.contains(longID),"Download consent must name the exact validated model, including long IDs")
    precondition(confirmation.informativeText.contains("1.25 GB"))
    let config=DictationConfig(endpoint:"http://127.0.0.1:13305/v1",asrModel:"setup-asr",cleanupModel:"existing-cleanup",cleanupPrompt:"Keep draft",cleanupBackend:.lemonade,cleanupThinking:.serverDefault,cleanupContextTokens:32768)
    var saved:DictationConfig?
    pane.show(config:config,save:{ saved=$0 },close:{})
    pane.categoryList.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false)
    pane.saveDiagnosticPreferences = { _ in }
    func checkCleanupDraft() {
        precondition(pane.cleanupBackend.indexOfSelectedItem == 1 && pane.cleanupThinking.state == .on)
        precondition(pane.prompt.string == "Keep draft" && pane.cleanup.selectedID == "existing-cleanup")
    }
    checkCleanupDraft()
    for height in [690,480] {
        pane.window.setContentSize(NSSize(width:820,height:height))
        pane.window.contentView?.layoutSubtreeIfNeeded()
        precondition(!pane.cleanupBackend.frame.intersects(pane.setupTranscription.frame))
        precondition(!pane.cleanupThinking.frame.intersects(pane.setupStatus.frame))
        pane.categoryList.selectRowIndexes(IndexSet(integer:3),byExtendingSelection:false)
        pane.cleanupBackend.scrollToVisible(pane.cleanupBackend.bounds)
        precondition(pane.cleanupBackend.visibleRect.contains(pane.cleanupBackend.bounds))
        pane.categoryList.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false)
        pane.setupStatus.scrollToVisible(pane.setupStatus.bounds)
        precondition(pane.setupStatus.visibleRect.contains(pane.setupStatus.bounds))
    }
    pane.window.setContentSize(NSSize(width:820,height:690))
    func wait(_ condition: () -> Bool) async throws {
        let deadline=Date().addingTimeInterval(5)
        while !condition() {
            precondition(Date() < deadline,"Timed out waiting for model setup UI")
            try await Task.sleep(nanoseconds:5_000_000)
        }
    }
    try await wait { !pane.loading }
    precondition(installs == 0 && confirmations == 0,"Settings discovery must not start model downloads")
    precondition(pane.setupStatus.stringValue.contains("Not installed"))
    pane.confirmModelDownload={ _,_ in confirmations += 1; return false }
    pane.beginModelSetup(purpose:LV_MODEL_ASR)
    try await wait { !pane.installing }
    precondition(installs == 0 && confirmations == 1,"Declining consent must not contact an installation endpoint")
    checkCleanupDraft()
    pane.confirmModelDownload={ _,_ in confirmations += 1; return true }
    fail=true
    pane.beginModelSetup(purpose:LV_MODEL_ASR)
    try await wait { !pane.installing }
    precondition(pane.setupStatus.stringValue.contains("Disk space") && pane.transcription.selectedID == "setup-asr")
    precondition(pane.setupStatus.visibleRect.contains(pane.setupStatus.bounds),"Explicit setup must scroll its status fully into view")
    precondition(pane.cleanup.selectedID == "existing-cleanup" && pane.prompt.string == "Keep draft" && saved == nil)
    checkCleanupDraft()
    fail=false; slow=true
    pane.beginModelSetup(purpose:LV_MODEL_ASR)
    try await wait { installs == 2 }
    pane.transcription.commit(ModelChoice(id:"new-explicit-choice",title:"new-explicit-choice"))
    try await wait { !pane.installing }
    precondition(pane.transcription.selectedID == "new-explicit-choice","Install completion must preserve a newer explicit model choice")
    precondition(pane.cleanup.selectedID == "existing-cleanup")
    checkCleanupDraft()
    downloaded=false
    pane.transcription.commit(ModelChoice(id:"setup-asr",title:"setup-asr")); pane.refresh()
    try await wait { !pane.loading }
    pane.beginModelSetup(purpose:LV_MODEL_ASR)
    try await wait { installs == 3 }
    pane.endpoint.stringValue="http://127.0.0.1:13306/v1"
    pane.controlTextDidChange(Notification(name:NSControl.textDidChangeNotification,object:pane.endpoint))
    precondition(!pane.installing)
    try await Task.sleep(nanoseconds:200_000_000)
    precondition(pane.endpoint.stringValue.contains("13306") && pane.transcription.selectedID == "setup-asr")
    precondition(pane.cleanup.selectedID == "existing-cleanup")
    checkCleanupDraft()
    pane.saveSettings()
    precondition(saved?.cleanupBackend == .lemonade && saved?.cleanupThinking == .serverDefault)
    precondition(saved?.cleanupContextTokens == 32768 && saved?.cleanupPrompt == "Keep draft")
    precondition(saved?.asrModel == "setup-asr" && saved?.cleanupModel == "existing-cleanup")
    pane.window.close()
    pane.builtInAvailable = true
    let external = "https://example.invalid/office/v1"
    var externalConfig = config
    externalConfig.endpoint = external
    var rejectSave = false
    pane.show(config:externalConfig,save:{
        if rejectSave { throw CocoaError(.fileWriteNoPermission) }
        saved = $0
    },close:{})
    pane.categoryList.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false)
    pane.endpoint.stringValue = "http://"
    pane.controlTextDidChange(Notification(name:NSControl.textDidChangeNotification,object:pane.endpoint))
    pane.switchServer.performClick(nil)
    precondition(saved?.endpoint == DictationConfig.builtIn && !pane.endpoint.isEditable)
    precondition(pane.serverStatus.stringValue.contains(DictationConfig.builtIn))
    rejectSave = true
    pane.switchServer.performClick(nil)
    precondition(pane.endpoint.stringValue == DictationConfig.builtIn && !pane.endpoint.isEditable)
    rejectSave = false
    pane.switchServer.performClick(nil)
    precondition(saved?.endpoint == external && pane.endpoint.isEditable)
    precondition(pane.serverStatus.stringValue.contains("Existing server"))
    pane.window.close()
    print("PASS: native setup requires consent, reports failures, preserves settings and newer selections, and rejects stale endpoint completions")
}

@main struct SettingsUITests {
    @MainActor static func main() {
        setbuf(stdout,nil)
        for (info,expected) in [
            (["CFBundleShortVersionString":"1.2.3", "CFBundleVersion":"42"], "LemonVox 1.2.3 (build 42)"),
            (["CFBundleVersion":"1"], "LemonVox unavailable (build 1)"),
            (["CFBundleShortVersionString":"1.2.3"], "LemonVox 1.2.3 (build unavailable)"),
            ([:], "LemonVox unavailable (build unavailable)"),
            (["CFBundleShortVersionString":" ", "CFBundleVersion":42], "LemonVox unavailable (build unavailable)")
        ] as [([String:Any],String)] {
            precondition(RunningAppVersion.display(info:info) == expected)
        }
        if CommandLine.arguments.contains("--metadata-only") {
            print("PASS: running app version formats complete, missing, partial and malformed bundle metadata")
            return
        }
        if CommandLine.arguments.contains("--diagnostics-only") {
            debugDiagnosticsPreferenceTest()
            return
        }
        if CommandLine.arguments.contains("--setup-only") {
            _ = NSApplication.shared
            Task { @MainActor in
                do { try await autosaveTest(); try await modelSetupUITest() }
                catch { fatalError("Model setup UI test failed: \(error)") }
                NSApp.terminate(nil)
            }
            NSApp.run(); return
        }
        generalPreferencesTest()
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let log=DiagnosticLog(directory:directory)
        let asr=LocalModel(id:"Whisper-Base",downloaded:true,recipe:"whispercpp",labels:["transcription"],cloud_provider:nil)
        let gemma=LocalModel(id:"Gemma-4-E4B-it-GGUF",downloaded:true,recipe:"llamacpp",labels:["chat"],cloud_provider:nil)
        let remote=LocalModel(id:"remote.chat",downloaded:nil,recipe:"cloud",labels:["chat"],cloud_provider:"remote")
        var discoveries = 0
        let pane=SettingsController(log:log,discover:{ endpoint in
            discoveries += 1
            let delay = UInt64(ProcessInfo.processInfo.environment["LEMONVOX_TEST_DISCOVERY_DELAY_MS"] ?? "300") ?? 300
            try await Task.sleep(nanoseconds:delay * 1_000_000)
            if endpoint.contains("13307") { throw DictationError.serverUnavailable }
            if endpoint.contains("13306") { throw DictationError.upstream(401,"api_key=private-secret denied") }
            return DiscoveredModels(transcription:[asr],cleanup:[gemma,remote],reason:nil,version:nil)
        })
        if CommandLine.arguments.contains("--render") {
            pane.saveDiagnosticPreferences = { _ in }
        }
        precondition(pane.appVersion.superview === pane.scrolls[0].documentView,
                     "Settings must show the running LemonVox version in General")
        precondition(pane.appVersion.isSelectable)
        precondition(!pane.window.contentView!.subviews.contains { ($0 as? NSButton)?.title == "Save" })
        precondition(pane.cleanupBackend.superview === pane.scrolls[3].documentView)
        precondition(!pane.version.stringValue.contains("Tested with"))
        precondition(pane.appVersion.accessibilityLabel() == "Running \(AppIdentity.running.name) version and build")
        precondition(!pane.appVersion.frame.intersects(pane.shortcutStatus.frame))
        precondition(pane.appearance.frame.maxY < pane.cancellationTrigger.frame.minY)
        precondition(pane.shortcutStatus.frame.maxY < pane.appearance.frame.minY)
        precondition(pane.categoryList.enclosingScrollView?.contentInsets.top == 8,
                     "The Settings category list needs a native top inset")
        let categoryCell = pane.tableView(pane.categoryList, viewFor: nil, row: 0) as? NSTableCellView
        precondition(categoryCell?.textField?.stringValue == "General")
        categoryCell?.frame = NSRect(x:0,y:0,width:164,height:30)
        categoryCell?.layoutSubtreeIfNeeded()
        if let label = categoryCell?.textField {
            precondition(abs(label.frame.midY - categoryCell!.bounds.midY) < 0.5,
                         "Settings category labels must be vertically centered")
        }
        let detailRequired = pane.debugDiagnosticsDetail.cell!.cellSize(forBounds:
            NSRect(x:0,y:0,width:pane.debugDiagnosticsDetail.frame.width,height:1000)).height
        precondition(detailRequired <= pane.debugDiagnosticsDetail.frame.height,
                     "Debug diagnostics exclusions must fit without truncation")
        let expectedVersion=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "unavailable"
        let expectedBuild=Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "unavailable"
        precondition(pane.appVersion.stringValue == "\(AppIdentity.running.name) \(expectedVersion) (build \(expectedBuild))")
        let guidance = AppIdentity(info:["CFBundleDisplayName":"LemonVox Debug"], path:"/Users/example/Applications/LemonVox Debug.app").accessibilityGuidance(trusted:false, canPost:false)
        pane.setAccessibilityStatus(guidance)
        precondition(pane.accessibilityStatus.toolTip == guidance && pane.accessibilityStatus.isSelectable)
        precondition(pane.accessibilityStatus.frame.maxY <= pane.logPath.frame.minY)
        let required = pane.accessibilityStatus.cell!.cellSize(forBounds: NSRect(x:0,y:0,width:pane.accessibilityStatus.frame.width,height:1000)).height
        precondition(required <= pane.accessibilityStatus.frame.height, "Accessibility guidance must fit")
        pane.window.setFrame(NSRect(x:0,y:0,width:820,height:480), display:true)
        pane.categoryList.selectRowIndexes(IndexSet(integer:2), byExtendingSelection:false)
        pane.accessibilityStatus.scrollToVisible(pane.accessibilityStatus.bounds)
        precondition(pane.accessibilityStatus.visibleRect.contains(pane.accessibilityStatus.bounds), "Accessibility guidance must be visible at minimum height")
        pane.categoryList.selectRowIndexes(IndexSet(integer:0), byExtendingSelection:false)
        let config=DictationConfig(endpoint:"http://127.0.0.1:13305/v1",asrModel:asr.id,cleanupModel:gemma.id,cleanupPrompt:"Preserved prompt")
        var savedPreferences: (TriggerChoice,TriggerChoice,AppearanceChoice)?
        pane.showPreferences(trigger:.defaultMac,cancellation:.defaultMacCancellation,appearance:.dark) { trigger,cancellation,appearance in
            savedPreferences=(trigger,cancellation,appearance)
        }
        precondition(pane.trigger.choice == .defaultMac && pane.cancellationTrigger.choice == .defaultMacCancellation)
        precondition(pane.appearance.indexOfSelectedItem == 2)
        pane.trigger.mode.selectItem(at:1); pane.trigger.modeChanged(); pane.trigger.beginRecording()
        precondition(pane.trigger.capture(key:9,flags:[.command,.option],repeating:false))
        precondition(pane.trigger.choice == .combo(key:9,modifiers:2304) && !pane.trigger.recording)
        pane.trigger.beginRecording(); _=pane.trigger.capture(key:53,flags:[],repeating:false)
        precondition(!pane.trigger.recording && pane.trigger.choice == .combo(key:9,modifiers:2304))
        pane.trigger.beginRecording(); _=pane.trigger.capture(key:0,flags:[],repeating:false)
        precondition(pane.trigger.recording); pane.trigger.cancelRecording()
        var saved:DictationConfig?
        var closed=false
        var updateSaved:(Bool,Bool)?
        pane.updatePreferences={ (false,true) }
        pane.saveUpdatePreferences={ updateSaved=($0,$1) }
        pane.show(config:config,save:{ saved=$0 },close:{ closed=true })
        precondition(pane.window.isVisible && pane.loading && pane.endpoint.isEditable && !pane.window.contentView!.subviews.contains { ($0 as? NSButton)?.title == "Save" })
        precondition(pane.cleanupBackend.indexOfSelectedItem == 0 && pane.cleanupThinking.state == .off)
        precondition(pane.categoryList.numberOfRows == 4)
        pane.cancellationTrigger.update(pane.trigger.choice)
        pane.saveSettings()
        precondition(pane.window.isVisible && pane.categoryList.selectedRow == 0)
        precondition(pane.shortcutStatus.stringValue.contains("must be different"))
        pane.cancellationTrigger.update(.defaultMacCancellation)
        precondition(pane.shortcutStatus.stringValue.isEmpty)
        pane.showPreferences(trigger:pane.trigger.choice,cancellation:.defaultMacCancellation,appearance:.dark) { _,_,_ in
            throw TriggerError.unavailable
        }
        pane.saveSettings()
        precondition(pane.window.isVisible && pane.categoryList.selectedRow == 0)
        precondition(pane.shortcutStatus.stringValue.contains("Shortcut unavailable"))
        pane.showPreferences(trigger:pane.trigger.choice,cancellation:.defaultMacCancellation,appearance:.dark) { trigger,cancellation,appearance in
            savedPreferences=(trigger,cancellation,appearance)
        }
        pane.prompt.string = "Unsaved synthetic draft"
        pane.appearance.selectItem(at:2)
        pane.trigger.beginRecording()
        let triggerBeforeSwitch = pane.trigger.choice
        pane.categoryList.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        precondition(!pane.trigger.capture(key:0, flags:[], repeating:false), "Hidden recorder must not consume typing")
        precondition(pane.trigger.choice == triggerBeforeSwitch && !pane.trigger.recording)
        precondition(pane.scrolls[1].isHidden == false && pane.scrolls[0].isHidden)
        pane.categoryList.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        pane.debugDiagnostics.state = .on
        pane.categoryList.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        precondition(pane.appearance.indexOfSelectedItem == 2 && pane.prompt.string == "Unsaved synthetic draft")
        precondition(pane.debugDiagnostics.state == .on && pane.loading)
        precondition(discoveries <= 1, "Switching categories must not restart discovery")
        for size in [NSSize(width:820,height:690), NSSize(width:820,height:480)] {
            pane.window.setContentSize(size)
            for health in [LV_SERVER_HEALTH_CONNECTED, LV_SERVER_HEALTH_DISCONNECTED, LV_SERVER_HEALTH_CHECKING] {
                pane.setServerHealth(health)
                for row in 0..<4 {
                    pane.categoryList.selectRowIndexes(IndexSet(integer:row), byExtendingSelection:false)
                    precondition(pane.serverRequirement.window === pane.window && !pane.serverRequirement.isHidden)
                    precondition(pane.serverStatus.stringValue.contains("Existing server"))
                    precondition(pane.serverStatus.stringValue.contains("unavailable") == (health == LV_SERVER_HEALTH_DISCONNECTED))
                    precondition(pane.serverStatus.stringValue.contains("connected") == (health == LV_SERVER_HEALTH_CONNECTED))
                    precondition(pane.serverIndicator.contentTintColor == (health == LV_SERVER_HEALTH_CONNECTED ? NSColor.systemGreen : health == LV_SERVER_HEALTH_DISCONNECTED ? NSColor.systemRed : NSColor.secondaryLabelColor))
                    precondition(pane.serverRequirement.visibleRect.contains(pane.serverRequirement.bounds))
                    let notice = pane.serverRequirement.frame
                    precondition(notice.minX >= pane.scrolls[row].frame.minX + 20,
                                 "Server notice must align with Settings content, not the sidebar")
                    precondition(notice.minY >= 12,
                                 "Server notice must fit at the bottom without a Save footer")
                    precondition(notice.maxY <= pane.scrolls[row].frame.minY - 8,
                                 "Settings scroll content must reserve space for the notice")
                    let textHeight = pane.serverRequirement.cell!.cellSize(forBounds:
                        NSRect(x:0,y:0,width:notice.width,height:1000)).height
                    precondition(textHeight <= notice.height, "Server notice text must fit without clipping")
                }
            }
        }
        pane.window.setFrame(NSRect(x:0,y:0,width:820,height:480), display:true)
        pane.categoryList.selectRowIndexes(IndexSet(integer:1), byExtendingSelection:false)
        let modelClip = pane.scrolls[1].contentView
        modelClip.scroll(to:NSPoint(x:0,y:0))
        pane.endpoint.stringValue = "ftp://example.invalid/v1"
        pane.saveSettings()
        precondition(pane.window.isVisible && pane.categoryList.selectedRow == 1)
        precondition(!pane.status.stringValue.isEmpty, "Invalid endpoint needs inline feedback")
        modelClip.scroll(to:NSPoint(x:0,y:0))
        pane.categoryList.selectRowIndexes(IndexSet(integer:0), byExtendingSelection:false)
        pane.saveSettings()
        precondition(pane.categoryList.selectedRow == 0 && !pane.status.stringValue.isEmpty)
        pane.endpoint.stringValue = config.endpoint
        pane.prompt.string = config.cleanupPrompt
        pane.debugDiagnostics.state = .off
        precondition(pane.prompt.string == config.cleanupPrompt)
        afterDiscovery(pane) {
            MainActor.assumeIsolated {
                precondition(!pane.loading && pane.cleanup.choices.count == 2 && pane.transcription.choices.count == 1)
                precondition(discoveries == 1, "Category changes must not refetch models")
                precondition(pane.cleanup.selectedID == gemma.id)
                if CommandLine.arguments.contains("--render"), let view=pane.window.contentView {
                    let renderHeight = CommandLine.arguments.contains("--render-minimum") ? 480 : 690
                    pane.window.setContentSize(NSSize(width:820,height:renderHeight))
                    let output=NSImage(size:NSSize(width:1640,height:renderHeight*4))
                    output.lockFocus()
                    for row in 0..<4 {
                    pane.categoryList.selectRowIndexes(IndexSet(integer:row),byExtendingSelection:false)
                    pane.setServerHealth([LV_SERVER_HEALTH_CONNECTED, LV_SERVER_HEALTH_DISCONNECTED, LV_SERVER_HEALTH_CHECKING, LV_SERVER_HEALTH_CONNECTED][row])
                    let activeScroll = pane.scrolls[row]
                    if let document = activeScroll.documentView {
                        let bottom = row == 1 && CommandLine.arguments.contains("--render-model-bottom")
                        activeScroll.contentView.scroll(to:NSPoint(x:0,y:bottom ? 0 : max(0,document.frame.height-activeScroll.contentView.bounds.height)))
                    }
                    for (column,dark) in [false,true].enumerated() {
                        pane.appearance.selectItem(at:dark ? 2 : 1)
                        pane.window.appearance=NSAppearance(named:dark ? .darkAqua : .aqua)
                        pane.logPath.stringValue="/Users/example/Library/Logs/LemonVox/lemonvox.log"
                        view.layoutSubtreeIfNeeded()
                        pane.window.displayIfNeeded()
                        RunLoop.main.run(until:Date().addingTimeInterval(0.15))
                        view.effectiveAppearance.performAsCurrentDrawingAppearance {
                            NSColor.windowBackgroundColor.setFill()
                            NSRect(x:column*820,y:(3-row)*renderHeight,width:820,height:renderHeight).fill()
                        }
                        if let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds) {
                            view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in:view.bounds,to:bitmap) }
                            let image=NSImage(size:view.bounds.size); image.addRepresentation(bitmap)
                            image.draw(in:NSRect(x:column*820,y:(3-row)*renderHeight,width:820,height:renderHeight))
                        }
                    }
                    }
                    output.unlockFocus()
                    if let data=output.tiffRepresentation, let bitmap=NSBitmapImageRep(data:data) {
                        let prefix="--render-output="
                        let path=CommandLine.arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) } ?? ".build/settings-light-dark.png"
                        guard let png=bitmap.representation(using:.png,properties:[:]) else {
                            preconditionFailure("Could not encode Settings screenshot")
                        }
                        do { try png.write(to:URL(fileURLWithPath:path)) }
                        catch { preconditionFailure("Could not write Settings screenshot: \(error)") }
                    } else {
                        preconditionFailure("Could not render Settings screenshot")
                    }
                }
                pane.cleanup.commit(ModelChoice(id:remote.id,title:remote.id + " · remote"))
                pane.endpoint.stringValue="http://127.0.0.1:13306/v1"; pane.refresh()
                precondition(pane.loading && !pane.window.contentView!.subviews.contains { ($0 as? NSButton)?.title == "Save" })
                afterDiscovery(pane) {
                    MainActor.assumeIsolated {
                        precondition(!pane.loading && pane.status.stringValue.contains("401"))
                        precondition(!pane.status.stringValue.contains("private-secret"))
                        let error = pane.status.stringValue
                        pane.categoryList.selectRowIndexes(IndexSet(integer:2), byExtendingSelection:false)
                        pane.categoryList.selectRowIndexes(IndexSet(integer:1), byExtendingSelection:false)
                        precondition(pane.status.stringValue == error && !pane.loading)
                        precondition(pane.cleanup.selectedID == remote.id)
                        pane.endpoint.stringValue="http://127.0.0.1:13307/v1"; pane.refresh()
                        afterDiscovery(pane) {
                            MainActor.assumeIsolated {
                                precondition(pane.status.stringValue.contains("unavailable") && !pane.loading)
                                precondition(pane.cleanup.selectedID == remote.id)
                                pane.endpoint.stringValue=config.endpoint; pane.refresh()
                                pane.window.close()
                        precondition(closed && !pane.window.isVisible)
                        pane.show(config:config,save:{ saved=$0 },close:{ closed=true })
                        pane.showPreferences(trigger:.combo(key:9,modifiers:2304),cancellation:.defaultMacCancellation,appearance:.dark) { trigger,cancellation,appearance in
                            savedPreferences=(trigger,cancellation,appearance)
                        }
                        afterDiscovery(pane) {
                            MainActor.assumeIsolated {
                                pane.prompt.string = "Saved across categories"
                                pane.cleanupBackend.selectItem(at:1)
                                pane.cleanupThinking.state = .on
                                pane.categoryList.selectRowIndexes(IndexSet(integer:2), byExtendingSelection:false)
                                pane.saveSettings()
                                precondition(updateSaved?.0 == false && updateSaved?.1 == true)
                                precondition(saved?.asrModel == config.asrModel && saved?.cleanupModel == config.cleanupModel)
                                precondition(saved?.cleanupPrompt == "Saved across categories" && pane.window.isVisible)
                                precondition(saved?.cleanupBackend == .lemonade && saved?.cleanupThinking == .serverDefault)
                                precondition(savedPreferences?.0 == .combo(key:9,modifiers:2304))
                                precondition(savedPreferences?.1 == .defaultMacCancellation && savedPreferences?.2 == .dark)
                                try? FileManager.default.removeItem(at:directory)
                                print("PASS: Settings opens during delayed discovery; selectors independent; offline/retry preserves choices; close/reopen and save preserve config; errors redacted")
                                NSApp.terminate(nil)
                            }
                        }
                            }
                        }
                    }
                }
            }
        }
        withExtendedLifetime(pane) { NSApp.run() }
    }
}
