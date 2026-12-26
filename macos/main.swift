import AppKit
import Carbon
import ApplicationServices
import AVFoundation

@MainActor func focusedElement() -> AXUIElement? {
    guard AXIsProcessTrusted(),let pid=NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
    for root in [AXUIElementCreateApplication(pid),AXUIElementCreateSystemWide()] {
        AXUIElementSetMessagingTimeout(root,0.2)
        var value:CFTypeRef?
        if AXUIElementCopyAttributeValue(root,kAXFocusedUIElementAttribute as CFString,&value) == .success,
           let value,CFGetTypeID(value) == AXUIElementGetTypeID() {
            let element=value as! AXUIElement
            var owner:pid_t=0
            if AXUIElementGetPid(element,&owner) == .success && owner == pid { return element }
        }
    }
    return nil
}
@MainActor func editableFocusedElement() -> AXUIElement? {
    guard let element=focusedElement(),insertionMetadata(element).editable else { return nil }
    return element
}
@MainActor enum FocusAccessibility {
    private static var prepared=Set<pid_t>()
    static func prepareIfNeeded() {
        guard AXIsProcessTrusted(),editableFocusedElement() == nil,let app=NSWorkspace.shared.frontmostApplication,
              !prepared.contains(app.processIdentifier),let bundle=app.bundleURL else { return }
        let frameworks=(try? FileManager.default.contentsOfDirectory(atPath:bundle.appendingPathComponent("Contents/Frameworks").path)) ?? []
        guard frameworks.contains(where: { $0.contains("Electron Framework") || $0.contains("Google Chrome Framework") || $0.contains("Chromium") }) else { return }
        let target=AXUIElementCreateApplication(app.processIdentifier)
        // Chromium/Electron expose web focus on demand. These are runtime AX modes,
        // not TCC grants; only the focused Chromium-based app is prepared once.
        let manual=AXUIElementSetAttributeValue(target,"AXManualAccessibility" as CFString,kCFBooleanTrue)
        let result=manual == .success ? manual : AXUIElementSetAttributeValue(target,"AXEnhancedUserInterface" as CFString,kCFBooleanTrue)
        if result == .success { prepared.insert(app.processIdentifier) }
    }
}

let hotKeyHandler: EventHandlerUPP = { _, event, context in
    guard let event, let context else { return OSStatus(eventNotHandledErr) }
    var identifier = EventHotKeyID()
    let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
    guard result == noErr, identifier.signature == HotKeyEventID.signature else { return OSStatus(eventNotHandledErr) }
    let controller = Unmanaged<Controller>.fromOpaque(context).takeUnretainedValue()
    let handled = MainActor.assumeIsolated { () -> Bool in
        if controller.binding.matches(identifier) {
            if GetEventKind(event) == UInt32(kEventHotKeyReleased) { controller.binding.release() }
            else if controller.binding.press() { controller.toggle() }
            return true
        }
        if controller.cancellationBinding.matches(identifier) {
            if GetEventKind(event) == UInt32(kEventHotKeyReleased) { controller.cancellationBinding.release() }
            else if controller.cancellationBinding.press() { controller.cancel() }
            return true
        }
        return false
    }
    return handled ? noErr : OSStatus(eventNotHandledErr)
}

@MainActor final class Controller: NSObject, NSApplicationDelegate, NSMenuDelegate {
    // LVSession remains only for the explicitly synthetic sample/smoke paths.
    // Production dictation is owned by WorkflowBridge and WorkflowNativeAdapter.
    var sampleSession = LVSession()
    let panel = IndicatorPanel()
    var statusItem: NSStatusItem!
    let binding = HotKeyBinding()
    private var cancellationMonitor: ModifierTrigger?
    let cancellationBinding = HotKeyBinding(eventID: HotKeyEventID.cancellation)
    var handler: EventHandlerRef?
    var debugTimer: Timer?
    var lastDebugState: String?
    var sampleTimer: Timer?
    var sampleOperation: Task<Void, Never>?
    var pendingText: String?
    var triggerChoice = UserDefaults.standard.data(forKey:"triggerChoice").flatMap { try? JSONDecoder().decode(TriggerChoice.self,from:$0) }
        ?? TriggerChoice.migrate(UserDefaults.standard.object(forKey:"shortcut") as? Int)
    var cancellationChoice = UserDefaults.standard.data(forKey:"cancellationChoice").flatMap { try? JSONDecoder().decode(TriggerChoice.self,from:$0) }
        ?? .defaultMacCancellation
    var appearanceChoice = AppearanceChoice.migrate(stored: UserDefaults.standard.string(forKey:"appearanceChoice"),
        legacyAlwaysDark: UserDefaults.standard.bool(forKey:"overlayAlwaysDark"))
    var pendingPermissionTrigger:TriggerChoice?
    var accessibilityFacts:() -> (trusted:Bool,canPost:Bool) = { (AXIsProcessTrusted(),CGPreflightPostEventAccess()) }
    var requestAccessibility:() -> Void = {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary)
    }
    var requestEventPosting:() -> Void = { _ = CGRequestPostEventAccess() }
    var showAccessibilityPane:() -> Bool = {
        guard let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return false }
        return NSWorkspace.shared.open(url)
    }
    var didRequestAccessibilityDialog=false
    var lastInsertionFallback:UInt32?

    var modifierTrigger:ModifierTrigger?
    let syntheticRun = CommandLine.arguments.contains("--sample") || CommandLine.arguments.contains(where: { $0.hasPrefix("--smoke-") })
    var sampleMode = CommandLine.arguments.contains("--smoke-cancel") || CommandLine.arguments.contains("--sample")
    let capture = Recorder()
    let transport = LocalHTTP(route: EmbeddedLemonade.route)
    var meter: Timer?
    var inserting = false
    lazy var paste = PasteTransaction(clipboard:SystemClipboard(), modifiersReleased: { pasteModifiersReleased() })
    lazy var workflowAdapter = WorkflowNativeAdapter(capture: capture, transport: transport,
        paste: paste, posting: SystemWorkflowEventPosting())
    lazy var workflow: WorkflowBridge = {
        var callbacks = WorkflowBridgeCallbacks()
        callbacks.phaseChanged = { [weak self] operation, phase in self?.workflowPhaseChanged(operation, phase) }
        callbacks.textReady = { [weak self] operation, text in self?.workflowTextReady(operation, text) }
        callbacks.failed = { [weak self] operation, failure in self?.workflowFailed(operation, failure) }
        callbacks.completed = { [weak self] operation, outcome in self?.workflowCompleted(operation, outcome) }
        callbacks.diagnostic = { [weak self] event, error, status in self?.workflowDiagnostic(event, error, status) }
        let bridge = WorkflowBridge(native: workflowAdapter, callbacks: callbacks)
        workflowAdapter.attach(bridge)
        return bridge
    }()
    var workflowCreated = false
    var launchTracker = WorkflowLaunchTracker()
    var targetPreflight = TargetPreflightState()
    var pendingLaunchEpoch: UInt64?
    var preflightTask: Task<Void, Never>?
    // Explicit smoke runs may inspect the configuration crossing the native
    // preflight boundary without starting capture, transport or inference.
    var syntheticWorkflowStart: ((WorkflowBridgeConfig) -> UInt64)?
    var configuring = false
    var settingsLoaded = false
    var deferredPreferences: (trigger: TriggerChoice, cancellation: TriggerChoice, appearance: AppearanceChoice)?
    lazy var updater=UpdateCoordinator(safety:{ [weak self] in
        guard let self else { return UpdateSafety(sessionBusy:true) }
        return UpdateSafety(sessionBusy:self.workflowBusy || self.sampleSession.state != LV_IDLE,
            pasteBusy:self.inserting || self.paste.active,pendingText:self.pendingText != nil,settingsOpen:self.configuring)
    },changed:{ [weak self] in self?.updateMenuIndicator() })
    let serverHealth = ServerHealthMonitor(transport: LocalHTTP(route: EmbeddedLemonade.route))
    let diagnostics = DiagnosticLog.shared
    lazy var settings: SettingsController = {
        let synthetic = syntheticRun
        return SettingsController(log: diagnostics,
            discover: { [transport] endpoint in
                if synthetic {
                    return DiscoveredModels(
                        transcription: [LocalModel(id: "synthetic-asr", downloaded: true, recipe: "whispercpp", labels: ["transcription"], cloud_provider: nil)],
                        cleanup: [LocalModel(id: "synthetic-cleanup", downloaded: true, recipe: "llamacpp", labels: ["chat"], cloud_provider: nil)],
                        reason: nil, version: "synthetic")
                }
                return try await ModelDiscovery(transport: transport).load(endpoint: endpoint)
            },
            readVersion: { [transport] endpoint in
                synthetic ? "synthetic" : await ModelDiscovery(transport: transport).version(endpoint: endpoint)
            }, install: { [transport] endpoint, modelID, purpose, catalog, progress in
                try await ModelDiscovery(transport: transport).install(endpoint:endpoint,modelID:modelID,purpose:purpose,catalog:catalog,progress:progress)
            })
    }()
    var config = UserDefaults.standard.data(forKey: "dictationConfig").flatMap { try? JSONDecoder().decode(DictationConfig.self, from: $0) } ?? .empty
    let sample = "LemonVox prototype: send Alex the 14 invoices on Friday."

    override init() {
        super.init(); lv_init(&sampleSession)
        panel.onCancel = { [weak self] in
            guard let self else { return }
            if !self.workflowBusy && self.sampleSession.state == LV_IDLE && !self.inserting { self.pendingPermissionTrigger=nil; self.panel.orderOut(nil) }
            else { self.cancel() }
        }
        panel.onStop = { [weak self] in
            guard let self, self.isRecordingSession else { return }
            self.toggle()
        }
        applyAppearance()
    }
    func reportDebugState() {
        // Explicit local debugging only: fixed state/permission facts, never content.
        let state:[String:Any] = [
            "pid":ProcessInfo.processInfo.processIdentifier,
            "sample":sampleMode, "settingsOpen":configuring,
            "settingsVisible":settings.window.isVisible, "panelVisible":panel.isVisible,
            "samplePhase":sampleSession.state.rawValue, "workflowBusy":workflowBusy,
            "microphoneRecording":capture.isRecording, "pendingText":pendingText != nil,
            "inserting":inserting, "pasteActive":workflowCreated && workflowAdapter.pasteActive,
            "updaterHoldsDictation":updater.blocksNewDictation, "handlerInstalled":handler != nil,
            "combinationRegistered":binding.reference != nil,
            "cancellationCombinationRegistered":cancellationBinding.reference != nil,
            "modifierMonitoring":modifierTrigger?.isMonitoring == true,
            "configuredTrigger":String(describing:triggerChoice),
            "configuredCancellation":String(describing:cancellationChoice),
            "appearance":appearanceChoice.rawValue,
            "pendingTriggerRecovery":pendingPermissionTrigger != nil,
            "lastInsertionFallback":lastInsertionFallback as Any? ?? NSNull(),
            "pasteAtCurrentFocus":true,
            "targetPreflightStatus":targetPreflight.status.rawValue,
            "targetWarmupAttempts":targetPreflight.warmupAttempts,
            "originalTargetCaptured":targetPreflight.originalCaptured,
            "accessibilityTrusted":AXIsProcessTrusted(),
            "eventPostAllowed":CGPreflightPostEventAccess(),
            "microphoneAuthorization":AVCaptureDevice.authorizationStatus(for:.audio).rawValue
        ]
        guard let data=try? JSONSerialization.data(withJSONObject:state,options:[.sortedKeys]),
              let text=String(data:data,encoding:.utf8),text != lastDebugState else { return }
        lastDebugState=text
        print("DEBUG_STATE " + text); fflush(stdout)
    }
    func applyAppearance() {
        let appearance = appearanceChoice.appKitAppearance
        NSApp.appearance = appearance
        panel.appearance = appearance
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.removeObject(forKey: "currentField")
        NSApp.setActivationPolicy(.prohibited)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = LemonIcon.image(size:20,template:true)
        statusItem.button?.setAccessibilityLabel(AppIdentity.running.name)
        statusItem.button?.toolTip=AppIdentity.running.name
        if !AppIdentity.running.isDebug && !CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--") }) { updater.start() }
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let status = InstallEventHandler(GetApplicationEventTarget(), hotKeyHandler, specs.count, &specs,
            Unmanaged.passUnretained(self).toOpaque(), &handler)
        if status == noErr { _ = installTrigger(triggerChoice) }
        else { panel.show("Shortcut handler unavailable (\(status)); use LV menu") }
        refreshMenu()
        serverHealth.onChange = { [weak self] status in
            guard let self, self.settingsLoaded else { return }
            self.settings.setServerHealth(status)
        }
        if !syntheticRun {
            EmbeddedLemonade.configure()
            if lv_lemonade_available() != 0 && UserDefaults.standard.data(forKey: "dictationConfig") == nil {
                config.endpoint = String(cString: lv_lemonade_first_endpoint())
                if let saved = try? JSONEncoder().encode(config) {
                    try? SettingsPersistence.write(["dictationConfig": saved])
                }
            }
            serverHealth.start(endpoint: config.endpoint)
        }
        diagnostics.record(.appStarted)
        if CommandLine.arguments.contains("--debug-status") {
            reportDebugState()
            debugTimer=Timer.scheduledTimer(withTimeInterval:0.5,repeats:true) { [weak self] _ in
                MainActor.assumeIsolated { self?.reportDebugState() }
            }
        }
        if CommandLine.arguments.contains("--smoke-menu") {
            let menu=NSMenu(); menu.autoenablesItems=false
            menuNeedsUpdate(menu)
            let expectedMenu = ["Start Dictation", "Copy Last Transcription", "", "Settings…"] + (AppIdentity.running.isDebug ? [] : ["Check for Updates…"]) + ["", "Quit \(AppIdentity.running.name)"]
            precondition(menu.items.map(\.title) == expectedMenu)
            precondition(menu.item(withTitle:"Copy Last Transcription")?.isEnabled == false)
            precondition(statusItem.button?.image?.isTemplate == true)
            _=lv_toggle(&sampleSession); menuNeedsUpdate(menu)
            precondition(menu.items.first?.title == "Stop Dictation" && menu.item(withTitle:"Cancel") != nil)
            _=lv_toggle(&sampleSession); menuNeedsUpdate(menu); precondition(menu.items.first?.isEnabled == false)
            cancel(); pendingText="synthetic pending text"; menuNeedsUpdate(menu)
            precondition(menu.item(withTitle:"Copy Text") != nil && menu.item(withTitle:"Cancel") == nil)
            pendingText=nil
            print("PASS: everyday menu, contextual Cancel/Copy, processing disabled, template accessible icon")
            Timer.scheduledTimer(withTimeInterval:0.1,repeats:false) { _ in NSApp.terminate(nil) }
        } else if CommandLine.arguments.contains("--smoke-focus-change") || CommandLine.arguments.contains("--smoke-focus-cancel") {
            var starts = 0
            syntheticWorkflowStart = { snapshot in
                precondition(snapshot.pasteAtCurrentFocus)
                starts += 1
                return 0
            }
            beginWorkflow()
            let canceled = CommandLine.arguments.contains("--smoke-focus-cancel")
            if canceled { cancel() }
            Timer.scheduledTimer(withTimeInterval:0.1,repeats:false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    precondition(starts == (canceled ? 0 : 1))
                    precondition(!self.workflowBusy && !self.capture.isRecording)
                    precondition(self.targetPreflight.warmupAttempts == 0)
                    print("PASS: focus-free workflow launch and cancellation before capture")
                    self.cancel(); NSApp.terminate(nil)
                }
            }
        } else if CommandLine.arguments.contains("--smoke-canceled-completion") {
            let epoch = launchTracker.begin()
            precondition(launchTracker.armStart(epoch: epoch))
            precondition(launchTracker.acceptPhase(operation: 77, phase: LV_WORKFLOW_PHASE_PREPARING))
            precondition(launchTracker.finishStart(operation: 77, epoch: epoch))
            cancel()
            workflowTextReady(77, sample)
            workflowCompleted(77, WorkflowBridgeOutcome(kind: LV_WORKFLOW_OUTCOME_COPY_FALLBACK,
                fallbackReason: LV_WORKFLOW_FALLBACK_TARGET_UNAVAILABLE))
            Timer.scheduledTimer(withTimeInterval:0.2,repeats:false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    precondition(self.pendingText == nil && !self.inserting && !self.panel.isVisible)
                    print("PASS: queued canceled completion does not resurrect text, UI or paste")
                    NSApp.terminate(nil)
                }
            }
        } else if CommandLine.arguments.contains("--settings") {
            configure()
        } else if CommandLine.arguments.contains("--smoke-settings") {
            guard let entry=statusItem.menu?.item(withTitle:"Settings…"), let action=entry.action else { fatalError("Settings menu missing") }
            precondition(NSApp.sendAction(action,to:entry.target,from:entry))
            precondition(settings.window.isVisible && configuring && !capture.isRecording)
            Timer.scheduledTimer(withTimeInterval:2,repeats:false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    precondition(self.settings.window.isVisible && self.configuring && !self.capture.isRecording)
                    print("PASS: Settings menu opens native pane immediately, async discovery active/completed; no recording")
                    self.settings.window.close()
                    precondition(!self.configuring)
                    NSApp.terminate(nil)
                }
            }
        } else if CommandLine.arguments.contains("--smoke-show") {
            runShowCheck()
        } else if CommandLine.arguments.contains("--smoke-settings-snapshot") {
            config = DictationConfig(endpoint:"http://127.0.0.1:13305/v1",asrModel:"first-asr",cleanupModel:"first-cleanup",cleanupPrompt:"first synthetic prompt")
            syntheticWorkflowStart = { [weak self] snapshot in
                precondition(snapshot.asrModel == "first-asr" && snapshot.cleanupModel == "first-cleanup")
                precondition(snapshot.cleanupPrompt == "first synthetic prompt" && snapshot.pasteAtCurrentFocus)
                precondition(snapshot.preferenceEndpoint == "http://127.0.0.1:13305/v1")
                precondition(self?.config.asrModel == "next-asr")
                print("PASS: preflight keeps the starting models, endpoint and prompt while Settings changes")
                Timer.scheduledTimer(withTimeInterval:0.1,repeats:false) { _ in NSApp.terminate(nil) }
                return 0
            }
            beginWorkflow()
            // Opening the AppKit window can run the queued start task reentrantly.
            config = DictationConfig(endpoint:"http://127.0.0.1:13306/v1",asrModel:"next-asr",cleanupModel:"next-cleanup",cleanupPrompt:"next synthetic prompt")
            configure()
            settings.window.close()
        } else if CommandLine.arguments.contains("--smoke-settings-recording-appearance") {
            precondition(Bundle.main.bundleIdentifier?.hasPrefix("com.itomek.lemonvox.test.") == true,
                "Appearance persistence smoke requires an isolated test bundle identifier")
            let originalTrigger=triggerChoice, originalCancellation=cancellationChoice
            let originalBinding=binding.reference
            let next:AppearanceChoice=appearanceChoice == .light ? .dark : .light
            sampleMode=true
            toggle()
            precondition(sampleSession.state == LV_RECORDING && !capture.isRecording)
            configure()
            precondition(settings.appearance.isEnabled && !settings.trigger.record.isEnabled)
            settings.appearance.selectItem(at:next == .light ? 1 : 2)
            precondition(NSApp.sendAction(settings.appearance.action!,to:settings,from:settings.appearance))
            precondition(UserDefaults.standard.string(forKey:"appearanceChoice") == next.rawValue,
                "Appearance selected during recording was not persisted immediately")
            precondition(appearanceChoice == next && sampleSession.state == LV_RECORDING,
                "Appearance autosave disrupted the recording session")
            precondition(triggerChoice == originalTrigger && cancellationChoice == originalCancellation && binding.reference == originalBinding,
                "Appearance autosave replaced an active shortcut binding")
            settings.window.close()
            precondition(sampleSession.state == LV_RECORDING && UserDefaults.standard.string(forKey:"appearanceChoice") == next.rawValue)
            print("PASS: appearance action persists during synthetic recording before idle, retains active bindings and survives Settings close")
            NSApp.terminate(nil)
        } else if CommandLine.arguments.contains("--smoke-settings-recording") {
            sampleMode = true
            toggle()
            precondition(sampleSession.state == LV_RECORDING)
            configure()
            precondition(configuring && sampleSession.state == LV_RECORDING, "Settings stopped recording")
            precondition(!settings.trigger.record.isEnabled && !settings.cancellationTrigger.record.isEnabled,
                "Shortcut recorders must not consume an active session's cancellation shortcut")
            precondition(!settings.trigger.recording && !settings.cancellationTrigger.recording,
                "An armed shortcut recorder must be canceled while dictation is active")
            let menu = NSMenu(); menuNeedsUpdate(menu)
            precondition(menu.items.first?.isEnabled == true, "Finish must remain available")
            toggle()
            precondition(sampleSession.state == LV_PROCESSING, "Settings blocked finishing capture")
            cancel()
            toggle()
            precondition(sampleSession.state == LV_IDLE, "Settings allowed a new recording")
            settings.window.close()
            toggle()
            precondition(sampleSession.state == LV_RECORDING, "Trigger did not recover")
            cancel()
            print("PASS: Settings preserves recording, permits finishing capture, blocks start, and restores trigger")
            NSApp.terminate(nil)
        } else if CommandLine.arguments.contains("--smoke-config-guard") {
            sampleMode = true; configuring = true; toggle()
            let blocked = sampleSession.state == LV_IDLE && !workflowBusy
            cancel()
            print("\(blocked ? "PASS" : "FAIL"): configuration blocks recording hotkey")
            exit(blocked ? 0 : 1)
        } else if CommandLine.arguments.contains("--smoke-trigger-recovery") {
            modifierTrigger?.stop(); modifierTrigger=nil; binding.clear()
            triggerChoice = .defaultMac; pendingPermissionTrigger = .defaultMac
            accessibilityFacts={ (false,false) }
            refreshAccessibilityStatus()
            configure()
            precondition(configuring && !panel.isVisible)
            settings.window.close()
            precondition(!configuring)
            let installed = modifierTrigger != nil || binding.reference != nil
            precondition(installed || (pendingPermissionTrigger == .defaultMac && !panel.isVisible && !settings.accessibilityStatus.stringValue.isEmpty),
                "Closing Settings must restore startup trigger recovery")
            var requests=0, panes=0
            requestEventPosting={ requests += 1 }
            requestAccessibility={ preconditionFailure("Event-post native flow should be selected first") }
            showAccessibilityPane={ panes += 1; return true }
            openAccessibilitySettings(); openAccessibilitySettings(); retryPermissionTrigger()
            precondition(requests == 1 && panes == 1 && !panel.isVisible && !capture.isRecording)
            print("PASS: Settings close preserves trigger recovery in native Settings without a duplicate speech bar or preference save")
            Timer.scheduledTimer(withTimeInterval:0.1,repeats:false) { _ in NSApp.terminate(nil) }
        } else if CommandLine.arguments.contains("--smoke-cancellation-shortcut") {
            let originalTrigger = triggerChoice
            let originalCancellation = cancellationChoice
            let originalBinding = binding.reference
            let conflicting = TriggerChoice.combo(key: UInt16(kVK_Space), modifiers: UInt32(cmdKey | shiftKey))
            var competitor: EventHotKeyRef?
            precondition(RegisterEventHotKey(UInt32(kVK_Space), UInt32(cmdKey | shiftKey),
                EventHotKeyID(signature: 0x54455354, id: 52), GetApplicationEventTarget(), 0, &competitor) == noErr,
                "Cancellation collision fixture unavailable")
            var rejected = false
            do {
                try commitGeneralPreferences(trigger: originalTrigger, cancellation: conflicting,
                                             appearance: appearanceChoice)
            } catch {
                rejected = true
            }
            if let competitor { UnregisterEventHotKey(competitor) }
            precondition(rejected && triggerChoice == originalTrigger && cancellationChoice == originalCancellation &&
                binding.reference == originalBinding, "A rejected cancellation shortcut changed an existing preference or binding")
            sampleMode = true
            cancellationChoice = .combo(key: UInt16(kVK_ANSI_B), modifiers: UInt32(cmdKey | optionKey | controlKey))
            toggle()
            precondition(sampleSession.state == LV_RECORDING && cancellationBinding.reference != nil,
                "The cancellation binding must exist only for an active session")
            precondition(cancellationMonitor == nil,
                "A custom cancellation shortcut must not arm the Right Command-Escape observer")
            precondition(dispatchHotKeyForSmoke(HotKeyEventID.cancellation) == noErr)
            precondition(sampleSession.state == LV_IDLE && cancellationBinding.reference == nil,
                "Cancellation event ID must discard rather than finish or start dictation")
            precondition(dispatchHotKeyForSmoke(HotKeyEventID.cancellation) == OSStatus(eventNotHandledErr) &&
                sampleSession.state == LV_IDLE, "Idle cancellation shortcut must not be consumed")
            print("PASS: custom cancellation event routes only while active; default observer stays inactive; idle keys and rejected bindings remain safe")
            Timer.scheduledTimer(withTimeInterval:0.1,repeats:false) { _ in NSApp.terminate(nil) }
        } else if CommandLine.arguments.contains("--smoke-cancel") {
            toggle()
            panel.overlay.cancelButton.performClick(nil)
            precondition(sampleSession.state == LV_IDLE)
            toggle()
            // Repeating the dictation trigger commits capture. X remains the
            // one in-bar action and discards an active operation.
            toggle()
            precondition(sampleSession.state == LV_PROCESSING)
            panel.overlay.cancelButton.performClick(nil)
            Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { fatalError("Controller released early") }
                    precondition(self.sampleSession.state == LV_IDLE && self.pendingText == nil && !self.workflowBusy)
                    print("PASS: X cancels recording and processing; repeated dictation trigger finishes capture; no late completion")
                    NSApp.terminate(nil)
                }
            }
        } else if CommandLine.arguments.contains("--show") {
            showSamplePreview()
        } else if CommandLine.arguments.contains("--smoke-controller") {
            print("Controller launched: handler=\(handler != nil) hotkey=\(binding.reference != nil) menu=\(statusItem.button != nil)")
            Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { _ in NSApp.terminate(nil) }
        }
    }
    func runShowCheck() {
        let generation=sampleSession.generation
        pendingText="pending test result"
        showSamplePreview()
        precondition(!panel.isVisible, "Sample menu must not show listening overlay")
        precondition(sampleSession.state == LV_IDLE && sampleSession.generation == generation)
        precondition(!capture.isRecording && pendingText == "pending test result")
        Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { _ in
            MainActor.assumeIsolated {
                let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.itomek.lemonvox.keyboardtest")
                precondition(!running.isEmpty, "Menu did not launch existing test app")
                print("PASS: menu launches Field A / Field B test app; overlay hidden; dictation idle")
                NSApp.terminate(nil)
            }
        }
    }
    private func dispatchHotKeyForSmoke(_ id: UInt32) -> OSStatus {
        var event: EventRef?
        guard CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0,
                          EventAttributes(kEventAttributeNone), &event) == noErr, let event else { return OSStatus(paramErr) }
        defer { ReleaseEvent(event) }
        var identifier = EventHotKeyID(signature: HotKeyEventID.signature, id: id)
        guard SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                MemoryLayout<EventHotKeyID>.size, &identifier) == noErr else { return OSStatus(paramErr) }
        return hotKeyHandler(nil, event, Unmanaged.passUnretained(self).toOpaque())
    }
    func installTrigger(_ choice:TriggerChoice) -> Bool {
        switch choice {
        case .combo(let key,let modifiers):
            let result=binding.replace(key:key,modifiers:modifiers)
            guard result == noErr else { panel.show("Shortcut unavailable (\(result)); previous retained"); return false }
            modifierTrigger?.stop(); modifierTrigger=nil
        case .doubleTap(let key), .singleTap(let key):
            guard accessibilityFacts().trusted else {
                pendingPermissionTrigger=choice
                refreshAccessibilityStatus()
                return false
            }
            let isSingleTap:Bool
            if case .singleTap = choice { isSingleTap=true } else { isSingleTap=false }
            let candidate=ModifierTrigger(key:key,singleTap:isSingleTap,allowed:{ [weak self] in
                guard let self else { return false }; return (!self.configuring || self.isRecordingSession) && !self.inserting
            },fire:{ [weak self] in self?.toggle() },
              canCancel:{ [weak self] in
                  guard let self else { return false }
                  return ModifierTrigger.canObserveDefaultCancellation(self.cancellationChoice,
                                                                         sessionActive:self.sessionActive)
              },
              cancel:{ [weak self] in self?.cancel() })
            guard candidate.start() else { candidate.stop(); panel.show("Modifier trigger unavailable; previous trigger retained. Try again in Settings."); return false }
            modifierTrigger?.stop(); modifierTrigger=candidate; binding.clear()
        }
        pendingPermissionTrigger=nil; triggerChoice=choice; return true
    }
    func refreshAccessibilityStatus() {
        let facts=accessibilityFacts()
        settings.setAccessibilityStatus(AppIdentity.running.accessibilityGuidance(trusted:facts.trusted, canPost:facts.canPost))
    }
    func openAccessibilitySettings() {
        // Explicit button action only. Ask through one native system flow once;
        // subsequent clicks open the pane rather than repeating system prompts.
        let facts=accessibilityFacts()
        if !didRequestAccessibilityDialog && (!facts.trusted || !facts.canPost) {
            didRequestAccessibilityDialog=true
            if !facts.canPost { requestEventPosting() } else { requestAccessibility() }
        } else if !showAccessibilityPane() {
            settings.setAccessibilityStatus("Open System Settings → Privacy & Security → Accessibility.")
            return
        }
        refreshAccessibilityStatus()
    }
    func retryPermissionTrigger() {
        refreshAccessibilityStatus()
        guard !workflowBusy && sampleSession.state == LV_IDLE && !inserting,
              accessibilityFacts().trusted else { return }
        // Check Again never saves a failed draft; autosave owns draft changes.
        if configuring { return }
        if binding.reference == nil && modifierTrigger == nil { _ = installTrigger(triggerChoice) }
    }
    func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }
    func refreshMenu() {
        let menu=NSMenu(); menu.autoenablesItems=false; menu.delegate=self; menuNeedsUpdate(menu); statusItem.menu=menu
    }
    func menuNeedsUpdate(_ menu:NSMenu) {
        menu.removeAllItems()
        let sampleActive = sampleSession.state != LV_IDLE
        let active = sampleActive || workflowBusy || inserting
        let recording = sampleSession.state == LV_RECORDING || launchTracker.phase == LV_WORKFLOW_PHASE_RECORDING
        let action=item(recording ? "Stop Dictation" : "Start Dictation",#selector(toggle))
        action.isEnabled = !configuring && !inserting && !workflowBusy && sampleSession.state != LV_PROCESSING
        if recording { action.isEnabled = !inserting }
        menu.addItem(action)
        if active { menu.addItem(item("Cancel",#selector(cancel))) }
        if pendingText != nil && !inserting { menu.addItem(item("Copy Text",#selector(copyPending))) }
        let copyLast = item("Copy Last Transcription", #selector(copyLastTranscription))
        copyLast.isEnabled = canCopyLastTranscription
        menu.addItem(copyLast)
        menu.addItem(.separator())
        let settingsItem=item("Settings…",#selector(configure)); settingsItem.keyEquivalent=","; menu.addItem(settingsItem)
        if !AppIdentity.running.isDebug { menu.addItem(item(updater.menuTitle,#selector(checkForUpdates))) }
        menu.addItem(.separator()); menu.addItem(item("Quit \(AppIdentity.running.name)",#selector(quit)))
    }
    func updateMenuIndicator() {
        statusItem?.button?.title=updater.updateAvailable ? " •" : ""
        statusItem?.button?.toolTip=updater.updateAvailable ? "\(AppIdentity.running.name) · Update available" : AppIdentity.running.name
    }
    @objc func checkForUpdates() { if !AppIdentity.running.isDebug { updater.check() } }
    @objc func showSamplePreview() {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/LemonVox Keyboard Test.app")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            if let error { NSLog("Sample test window could not open: %@", error.localizedDescription) }
        }
    }
    @objc func configure() {
        // Finish the explicit updater interaction before opening another editor.
        // Normal Settings/dictation behavior remains unchanged.
        if updater.blocksNewDictation { updater.check(); return }
        settingsLoaded = true
        settings.setServerHealth(serverHealth.status)
        settings.openAccessibility={ [weak self] in self?.openAccessibilitySettings() }
        settings.retryAccessibility={ [weak self] in self?.retryPermissionTrigger() }
        refreshAccessibilityStatus()
        settings.updatePreferences={ [weak self] in
            guard !AppIdentity.running.isDebug else { return (false,false) }
            return (self?.updater.automaticChecks ?? true,self?.updater.automaticInstallation ?? false)
        }
        settings.saveUpdatePreferences={ [weak self] checks,install in
            guard let self else { return }
            let previous=(self.updater.automaticChecks,self.updater.automaticInstallation)
            self.updater.automaticChecks=checks;self.updater.automaticInstallation=install
            if !UserDefaults.standard.synchronize() {
                self.updater.automaticChecks=previous.0;self.updater.automaticInstallation=previous.1
                _=UserDefaults.standard.synchronize()
                throw SettingsPersistence.Failure()
            }
        }
        if configuring { settings.window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps:true); return }
        modifierTrigger?.reset(); configuring=true
        let draft = deferredPreferences ?? (trigger: triggerChoice, cancellation: cancellationChoice,
                                            appearance: appearanceChoice)
        settings.window.appearance = draft.appearance.appKitAppearance
        settings.showPreferences(trigger:draft.trigger, cancellation:draft.cancellation,
                                 appearance:draft.appearance) { [weak self] trigger,cancellation,appearance in
            guard let self else { return }
            try self.commitGeneralPreferences(trigger:trigger, cancellation:cancellation,
                                              appearance:appearance)
        }
        settings.builtInAvailable = lv_lemonade_available() != 0
        settings.show(config:config, save: { [weak self] updated in
            guard let self else { return }
            try SettingsPersistence.write(["dictationConfig":try JSONEncoder().encode(updated)])
            self.config=updated
            self.serverHealth.setEndpoint(updated.endpoint)
        }, close: { [weak self] in
            guard let self else { return }
            self.configuring=false
            self.setShortcutEditingEnabled(!self.sessionActive)
            self.applyDeferredPreferencesIfIdle()
            if self.binding.reference == nil && self.modifierTrigger == nil {
                // Retry the configured trigger, never an unsaved Settings choice.
                // Startup permission recovery must survive closing Settings.
                _ = self.installTrigger(self.triggerChoice)
            } else {
                if self.pendingPermissionTrigger != nil { self.panel.orderOut(nil) }
                self.pendingPermissionTrigger=nil
            }
        })
        setShortcutEditingEnabled(!sessionActive)
    }
    @objc func toggle() {
        guard !inserting else { return }
        if !isRecordingSession && (configuring || updater.blocksNewDictation) { return }
        if sampleMode {
            toggleSample()
            return
        }
        if launchTracker.phase == LV_WORKFLOW_PHASE_RECORDING, launchTracker.activeOperation != nil {
            _ = workflow.stop(boundary: "LemonVox-\(UUID().uuidString)")
            return
        }
        guard !workflowBusy else { return }
        beginWorkflow()
    }

    private var isRecordingSession: Bool {
        sampleSession.state == LV_RECORDING || (launchTracker.activeOperation != nil && launchTracker.phase == LV_WORKFLOW_PHASE_RECORDING)
    }

    private var sessionActive: Bool { workflowBusy || sampleSession.state != LV_IDLE }

    private func validateCancellationCandidate(_ choice: TriggerChoice) -> Bool {
        guard case let .combo(key, modifiers) = choice else { return false }
        if choice == .defaultMacCancellation { return true }
        let probe = HotKeyBinding(eventID: HotKeyEventID.cancellation)
        defer { probe.clear() }
        return probe.replace(key: key, modifiers: modifiers) == noErr
    }

    private func activateCancellationBinding() {
        modifierTrigger?.reset()
        if cancellationChoice == .defaultMacCancellation {
            if modifierTrigger == nil && cancellationMonitor == nil {
                let monitor = ModifierTrigger(key: 0, allowed: { false }, fire: {},
                    canCancel: { [weak self] in
                        guard let self else { return false }
                        return ModifierTrigger.canObserveDefaultCancellation(self.cancellationChoice,
                                                                               sessionActive:self.sessionActive)
                    },
                    cancel: { [weak self] in self?.cancel() })
                if monitor.start() { cancellationMonitor = monitor }
                else { monitor.stop() }
            }
            if modifierTrigger == nil && cancellationMonitor == nil {
                panel.showNotice("Right Command–Escape unavailable · use X or menu")
            }
            return
        }
        guard cancellationBinding.reference == nil else { return }
        guard handler != nil, case let .combo(key, modifiers) = cancellationChoice,
              cancellationBinding.replace(key: key, modifiers: modifiers) == noErr else {
            cancellationBinding.clear()
            panel.showNotice("Cancellation shortcut unavailable · use X or menu")
            return
        }
    }

    private func deactivateCancellationBinding() {
        cancellationMonitor?.stop()
        cancellationMonitor = nil
        modifierTrigger?.reset()
        cancellationBinding.clear()
        panel.clearNotice()
    }

    private func setShortcutEditingEnabled(_ enabled: Bool) {
        guard settingsLoaded else { return }
        settings.trigger.cancelRecording()
        settings.cancellationTrigger.cancelRecording()
        for control in [settings.trigger.mode, settings.trigger.modifier, settings.trigger.record,
                        settings.cancellationTrigger.mode, settings.cancellationTrigger.modifier,
                        settings.cancellationTrigger.record] {
            control.isEnabled = enabled
        }
    }

    private func persistGeneralPreferences() throws {
        let encoder = JSONEncoder()
        let trigger = try encoder.encode(triggerChoice)
        let cancellation = try encoder.encode(cancellationChoice)
        try SettingsPersistence.write(["triggerChoice":trigger,"cancellationChoice":cancellation,
                                       "appearanceChoice":appearanceChoice.rawValue],removing:["currentField"])
    }

    private func commitGeneralPreferences(trigger: TriggerChoice, cancellation: TriggerChoice,
                                          appearance: AppearanceChoice) throws {
        guard trigger != cancellation, case .combo = cancellation else { throw TriggerError.unavailable }
        if sessionActive {
            // Appearance can apply independently while shortcut replacement waits
            // for the active session. Persist first so a failed write leaves the
            // saved and visible theme unchanged.
            if appearance != appearanceChoice {
                try SettingsPersistence.write(["appearanceChoice":appearance.rawValue])
                appearanceChoice=appearance
                applyAppearance()
                settings.window.appearance=appearance.appKitAppearance
            }
            deferredPreferences = (trigger, cancellation, appearance)
            return
        }
        guard validateCancellationCandidate(cancellation) else { throw TriggerError.unavailable }
        let triggerInstalled = binding.reference != nil || modifierTrigger != nil
        let previousPending = pendingPermissionTrigger
        let previous=(triggerChoice,cancellationChoice,appearanceChoice)
        if trigger != triggerChoice || !triggerInstalled {
            guard installTrigger(trigger) else {
                pendingPermissionTrigger = previousPending
                throw TriggerError.unavailable
            }
        }
        cancellationChoice = cancellation
        appearanceChoice = appearance
        do { try persistGeneralPreferences() }
        catch {
            if triggerChoice != previous.0 { _ = installTrigger(previous.0) }
            triggerChoice=previous.0; cancellationChoice=previous.1; appearanceChoice=previous.2
            throw error
        }
        applyAppearance()
        settings.window.appearance = appearanceChoice.appKitAppearance
    }

    private func applyDeferredPreferencesIfIdle() {
        guard !sessionActive, !configuring, let deferred = deferredPreferences else { return }
        deferredPreferences = nil
        do {
            try commitGeneralPreferences(trigger: deferred.trigger, cancellation: deferred.cancellation,
                                         appearance: deferred.appearance)
        } catch {
            panel.show("Shortcut unavailable · previous retained")
        }
    }

    private var workflowBusy: Bool {
        preflightTask != nil || launchTracker.activeOperation != nil || inserting ||
            (workflowCreated && workflowAdapter.isRecording)
    }

    private func workflowConfiguration() -> WorkflowBridgeConfig {
        let components = URLComponents(string: DictationConfig.requestEndpoint(config.endpoint))
        let url = components?.url
        let endpoint = WorkflowBridgeEndpointFacts(
            canonicalBaseURL: url?.absoluteString ?? config.endpoint,
            schemeAllowed: ["http", "https"].contains(components?.scheme ?? "") && !(components?.host ?? "").isEmpty,
            hostLoopback: ["127.0.0.1", "localhost", "::1", "[::1]"].contains(components?.host ?? ""),
            noUserinfo: components?.user == nil && components?.password == nil,
            noQueryFragment: components?.query == nil && components?.fragment == nil,
            pathEndsV1: components?.path.split(separator: "/").last == "v1")
        return WorkflowBridgeConfig(endpoint: endpoint, preferenceEndpoint: config.endpoint,
            asrModel: config.asrModel, cleanupModel: config.cleanupModel,
            cleanupPrompt: config.cleanupPrompt, insertCurrentTarget: true, pasteAtCurrentFocus: true,
            cleanupBackend: config.cleanupBackend.core, cleanupThinking: config.cleanupThinking.core,
            cleanupContextTokens: config.cleanupContextTokens)
    }

    private func beginWorkflow() {
        let sessionConfiguration = workflowConfiguration()
        pendingText = nil
        // No target or field is captured: ordinary paste follows focus at dispatch.
        targetPreflight.begin(initialTargetCaptured: false)
        let epoch = launchTracker.begin()
        pendingLaunchEpoch = epoch
        panel.overlay.isSample = false
        panel.overlay.progressLabel = "STARTING MICROPHONE"
        setShortcutEditingEnabled(false)
        panel.present(.processing)
        activateCancellationBinding()
        preflightTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.pendingLaunchEpoch == epoch {
                    self.pendingLaunchEpoch = nil
                    self.preflightTask = nil
                    self.applyDeferredPreferencesIfIdle()
                }
            }
            guard !Task.isCancelled, self.pendingLaunchEpoch == epoch,
                  self.launchTracker.armStart(epoch: epoch) else { return }
            self.workflowCreated = true
            self.targetPreflight.handoff()
            let operation: UInt64
            if self.syntheticRun, let start = self.syntheticWorkflowStart { operation = start(sessionConfiguration) }
            else { operation = self.workflow.start(sessionConfiguration) }
            let accepted = self.launchTracker.finishStart(operation: operation, epoch: epoch)
            if !accepted {
                self.workflowAdapter.finalizeOperation(operation)
                self.deactivateCancellationBinding()
                self.setShortcutEditingEnabled(true)
            }
        }
    }

    private func workflowPhaseChanged(_ operation: UInt64, _ phase: LVWorkflowPhase) {
        guard launchTracker.acceptPhase(operation: operation, phase: phase) else { return }
        switch phase {
        case LV_WORKFLOW_PHASE_PREPARING:
            panel.overlay.progressLabel = "STARTING MICROPHONE"
            panel.present(.processing)
        case LV_WORKFLOW_PHASE_RECORDING:
            panel.present(.recording)
            startMeter()
        case LV_WORKFLOW_PHASE_TRANSCRIBING:
            stopMeter()
            panel.overlay.progressLabel = "TRANSCRIBING"
            panel.present(.processing)
        case LV_WORKFLOW_PHASE_CLEANING:
            panel.overlay.progressLabel = "CLEANING UP"
            panel.present(.processing)
        case LV_WORKFLOW_PHASE_INSERTING:
            inserting = true
            // Keep the existing cleaning/processing presentation through the
            // terminal outcome; insertion did not previously add a new label.
        case LV_WORKFLOW_PHASE_IDLE:
            stopMeter()
        default:
            break
        }
    }

    private func startMeter() {
        meter?.invalidate()
        let started = ProcessInfo.processInfo.systemUptime
        meter = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.launchTracker.phase == LV_WORKFLOW_PHASE_RECORDING,
                    self.launchTracker.activeOperation != nil else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                let warningTime = elapsed - Double(LV_RECORDING_WARNING_SECONDS)
                self.panel.overlay.activity.warning = warningTime < 0 ? 0 :
                    (NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : (1 - cos(.pi * warningTime)) / 2)
                self.panel.overlay.level = self.workflowAdapter.level
                self.panel.overlay.needsDisplay = true
                if elapsed >= Double(LV_RECORDING_LIMIT_SECONDS) || !self.workflowAdapter.isRecording {
                    _ = self.workflow.stop(boundary: "LemonVox-\(UUID().uuidString)")
                }
            }
        }
        if let meter { RunLoop.main.add(meter, forMode: .common) }
    }

    private func stopMeter() {
        meter?.invalidate()
        meter = nil
        panel.overlay.activity.warning = 0
    }

    private func workflowTextReady(_ operation: UInt64, _ text: String) {
        guard launchTracker.acceptsSynchronousCallback(operation: operation) else { return }
        pendingText = text
    }

    private func workflowFailed(_ operation: UInt64, _ failure: WorkflowBridgeFailure) {
        guard launchTracker.acceptTerminal(operation: operation) else { return }
        stopMeter()
        inserting = false
        pendingText = nil
        workflowAdapter.finalizeOperation(operation)
        deactivateCancellationBinding()
        setShortcutEditingEnabled(!sessionActive)
        if failure.source == LV_WORKFLOW_FAILURE_ADAPTER,
            failure.adapterError == LV_WORKFLOW_ADAPTER_INSERTION_UNAVAILABLE {
            panel.show("Secure field · dictation unavailable")
        } else {
            panel.show(SafeDisplay.error(workflowError(failure)))
        }
        applyDeferredPreferencesIfIdle()
    }

    private func workflowCompleted(_ operation: UInt64, _ outcome: WorkflowBridgeOutcome) {
        guard launchTracker.acceptTerminal(operation: operation) else { return }
        stopMeter()
        inserting = false
        workflowAdapter.finalizeOperation(operation)
        deactivateCancellationBinding()
        setShortcutEditingEnabled(!sessionActive)
        lastInsertionFallback=outcome.fallbackReason.rawValue
        switch outcome.kind {
        case LV_WORKFLOW_OUTCOME_INSERTED:
            pendingText = nil
            panel.orderOut(nil)
        case LV_WORKFLOW_OUTCOME_COPY_FALLBACK:
            panel.show(fallbackMessage(outcome.fallbackReason))
        default:
            panel.show("Target unavailable · text ready to copy")
        }
        applyDeferredPreferencesIfIdle()
    }

    private func workflowError(_ failure: WorkflowBridgeFailure) -> DictationError {
        if failure.source == LV_WORKFLOW_FAILURE_PROTOCOL {
            return CoreProtocolBridge.error(status: failure.protocolStatus, httpStatus: Int32(failure.httpStatus), detail: failure.safeDetail)
        }
        switch failure.adapterError {
        case LV_WORKFLOW_ADAPTER_UNAVAILABLE: return .microphone
        case LV_WORKFLOW_ADAPTER_INVALID_INPUT: return .recording
        case LV_WORKFLOW_ADAPTER_NETWORK: return .serverUnavailable
        case LV_WORKFLOW_ADAPTER_TIMEOUT: return .serverTimeout
        case LV_WORKFLOW_ADAPTER_RESPONSE: return .response
        case LV_WORKFLOW_ADAPTER_INSERTION_UNAVAILABLE: return .response
        default: return .response
        }
    }

    private func fallbackMessage(_ reason: LVWorkflowFallbackReason) -> String {
        switch reason {
        case LV_WORKFLOW_FALLBACK_ACCESSIBILITY_UNAVAILABLE: return "Accessibility needed · text ready to copy"
        case LV_WORKFLOW_FALLBACK_TARGET_UNAVAILABLE: return "Target unavailable · text ready to copy"
        case LV_WORKFLOW_FALLBACK_TARGET_CHANGED: return "Target changed · text ready to copy"
        case LV_WORKFLOW_FALLBACK_SECURE_FIELD: return "Secure field · insertion stopped"
        case LV_WORKFLOW_FALLBACK_UNSUPPORTED_FIELD: return "Field unsupported · text ready to copy"
        case LV_WORKFLOW_FALLBACK_PASTE_UNAVAILABLE: return "Paste unavailable · text ready to copy"
        default: return "Target unavailable · text ready to copy"
        }
    }

    private func workflowDiagnostic(_ event: LVWorkflowDiagnosticEvent, _ error: LVWorkflowAdapterError, _ status: Int) {
        switch event {
        case LV_WORKFLOW_DIAGNOSTIC_RECORDING_STARTED: diagnostics.record(.recordingStarted)
        case LV_WORKFLOW_DIAGNOSTIC_TRANSCRIPTION_STARTED: diagnostics.record(.transcriptionStarted)
        case LV_WORKFLOW_DIAGNOSTIC_CLEANUP_STARTED: diagnostics.record(.cleanupStarted)
        case LV_WORKFLOW_DIAGNOSTIC_INSERTION_FALLBACK: diagnostics.record(.insertionFallback)
        case LV_WORKFLOW_DIAGNOSTIC_INSERTION_SUCCEEDED: diagnostics.record(.pasteDispatched)
        case LV_WORKFLOW_DIAGNOSTIC_CANCELED: diagnostics.record(.canceled)
        case LV_WORKFLOW_DIAGNOSTIC_TRANSPORT_FAILED, LV_WORKFLOW_DIAGNOSTIC_DICTATION_FAILED:
            diagnostics.record(.dictationFailed, error: diagnosticError(error, status: status))
        default:
            diagnostics.record(.dictationFailed, error: diagnosticError(error, status: status))
        }
    }

    private func diagnosticError(_ adapterError: LVWorkflowAdapterError, status: Int) -> Error? {
        if status != 0 { return DictationError.http(status) }
        switch adapterError {
        case LV_WORKFLOW_ADAPTER_NETWORK: return URLError(.cannotConnectToHost)
        case LV_WORKFLOW_ADAPTER_TIMEOUT: return URLError(.timedOut)
        case LV_WORKFLOW_ADAPTER_UNAVAILABLE: return DictationError.microphone
        case LV_WORKFLOW_ADAPTER_INVALID_INPUT: return DictationError.recording
        case LV_WORKFLOW_ADAPTER_RESPONSE, LV_WORKFLOW_ADAPTER_INSERTION_UNAVAILABLE: return DictationError.response
        case LV_WORKFLOW_ADAPTER_CANCELED: return CancellationError()
        default: return nil
        }
    }

    private func toggleSample() {
        if sampleSession.state == LV_PROCESSING { return }
        let previous = sampleSession.state
        let generation = lv_toggle(&sampleSession)
        panel.overlay.isSample = true
        if sampleSession.state == LV_RECORDING {
            setShortcutEditingEnabled(false)
            panel.present(.recording)
            activateCancellationBinding()
        } else if previous == LV_RECORDING {
            panel.overlay.progressLabel = "PROCESSING SAMPLE"
            panel.present(.processing)
            sampleTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, lv_finish(&self.sampleSession, generation) != 0 else { return }
                    self.sampleOperation = Task { [weak self] in
                        await Task.yield()
                        guard let self, !Task.isCancelled,
                            self.sampleSession.generation == generation else { return }
                        self.deactivateCancellationBinding()
                        self.setShortcutEditingEnabled(!self.sessionActive)
                        self.applyDeferredPreferencesIfIdle()
                        self.pendingText = self.sample
                        self.panel.show("Sample text ready to copy")
                    }
                }
            }
        }
    }

    @objc func cancel() {
        let hadPreflight = preflightTask != nil || pendingLaunchEpoch != nil
        let hadSample = sampleSession.state != LV_IDLE
        let operation = launchTracker.activeOperation
        let activeCore = operation != nil && workflowCreated
        launchTracker.cancel()
        deactivateCancellationBinding()
        pendingLaunchEpoch = nil
        preflightTask?.cancel(); preflightTask = nil
        if let operation, activeCore {
            workflow.cancel()
            workflowAdapter.finalizeOperation(operation)
        }
        if hadPreflight || activeCore { targetPreflight.cancel() }
        stopMeter()
        sampleOperation?.cancel(); sampleOperation = nil
        sampleTimer?.invalidate(); sampleTimer = nil
        if hadSample { lv_cancel(&sampleSession) }
        // Core reports an active operation synchronously. A preflight or
        // synthetic sample has no core callback, so record only those here.
        if (hadPreflight && !activeCore) || hadSample { diagnostics.record(.canceled) }
        inserting = false; pendingText = nil; panel.orderOut(nil)
        setShortcutEditingEnabled(!sessionActive)
        applyDeferredPreferencesIfIdle()
    }
    private var canCopyLastTranscription: Bool {
        workflowCreated && !inserting && !paste.active && !workflowAdapter.pasteActive &&
            !workflow.lastTranscription.isEmpty
    }
    @objc func copyLastTranscription() {
        guard canCopyLastTranscription else { return }
        let text = workflow.lastTranscription
        NSPasteboard.general.clearContents()
        if !NSPasteboard.general.setString(text, forType: .string) {
            panel.show("Could not copy transcription · try again")
        }
    }
    @objc func copyPending() {
        guard let pendingText else { panel.show("No pending text"); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pendingText, forType: .string)
        self.pendingText = nil; panel.orderOut(nil)
    }
    @objc func permissionStatus() { configure() }
    @objc func quit() { cancel(); NSApp.terminate(nil) }
    func applicationShouldTerminate(_ sender:NSApplication) -> NSApplication.TerminateReply {
        guard updater.canTerminate else { return .terminateCancel }
        cancel()
        guard workflowCreated && workflowAdapter.pasteActive else { return .terminateNow }
        Task { [weak self] in
            guard let self else { return }
            while self.workflowAdapter.pasteActive { try? await Task.sleep(nanoseconds:10_000_000) }
            NSApp.reply(toApplicationShouldTerminate:true)
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        serverHealth.stop()
        debugTimer?.invalidate(); debugTimer=nil
        modifierTrigger?.stop(); cancel()
        if workflowCreated {
            workflow.close()
            workflowAdapter.prepareForShutdown()
        } else {
            // Settings discovery shares this transport without constructing a
            // workflow, so preserve the former unconditional shutdown path.
            transport.close()
        }
        lv_lemonade_shutdown()
        binding.clear()
        cancellationBinding.clear()
        if let handler { RemoveEventHandler(handler) }
    }
}

@MainActor func probeWindowMatches(pid:pid_t,marker:String) -> Bool {
    guard !marker.isEmpty,NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
    var window:CFTypeRef?,title:CFTypeRef?
    guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),kAXFocusedWindowAttribute as CFString,&window) == .success,
          let window,CFGetTypeID(window) == AXUIElementGetTypeID() else { return false }
    guard AXUIElementCopyAttributeValue(window as! AXUIElement,kAXTitleAttribute as CFString,&title) == .success else { return false }
    return (title as? String)?.contains(marker) == true
}
@MainActor func runInsertionProbe() {
    guard AXIsProcessTrusted(),CGPreflightPostEventAccess() else {
        print("BLOCKED: app-context Accessibility/event-post permission unavailable; no field or clipboard changed")
        return
    }
    guard let markerArg=CommandLine.arguments.first(where: { $0.hasPrefix("--probe-marker=") }) else { return }
    let marker=String(markerArg.dropFirst("--probe-marker=".count))
    Timer.scheduledTimer(withTimeInterval:0.1,repeats:false) { _ in
        Task { @MainActor in
            defer { NSApp.terminate(nil) }
            let front=NSWorkspace.shared.frontmostApplication
            guard ["com.apple.TextEdit","com.google.Chrome"].contains(front?.bundleIdentifier ?? ""),let pid=front?.processIdentifier else { print("BLOCKED: disposable external app not focused"); return }
            guard probeWindowMatches(pid:pid,marker:marker) else { print("BLOCKED: probe document marker absent; no insertion"); return }
            FocusAccessibility.prepareIfNeeded()
            var focused=editableFocusedElement()
            for _ in 0..<8 where focused == nil {
                try? await Task.sleep(nanoseconds:60_000_000)
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { print("BLOCKED: target app changed"); return }
                focused=editableFocusedElement()
            }
            guard let target=focused else { print("BLOCKED: no native focused element after app/system focus query"); return }
            guard probeWindowMatches(pid:pid,marker:marker) else { print("BLOCKED: probe window changed during warmup"); return }
            let metadata=insertionMetadata(target)
            print("Probe role=\(metadata.role ?? "unknown") secure=\(metadata.secure) editable=\(metadata.editable)")
            guard metadata.editable else { print("BLOCKED: unsupported probe target"); return }
            var value:CFTypeRef?
            AXUIElementCopyAttributeValue(target,kAXValueAttribute as CFString,&value)
            guard (value as? String) == "" else { print("BLOCKED: probe field not verified empty; no overwrite"); return }
            let synthetic="LemonVox cross-app insertion probe."
            let validateProbe = {
                guard probeWindowMatches(pid:pid,marker:marker),let current=focusedElement() else { return false }
                return CFEqual(current,target) && insertionMetadata(current).editable
            }
            guard validateProbe() else { print("BLOCKED: probe target changed before dispatch"); return }
            if CommandLine.arguments.contains("--probe-ax") {
                let result=AXUIElementSetAttributeValue(target,kAXSelectedTextAttribute as CFString,synthetic as CFString)
                print("AX selected-text write result=\(result.rawValue)")
                try? await Task.sleep(nanoseconds:300_000_000)
            } else {
                let clipboard=SystemClipboard()
                let result=await PasteTransaction(clipboard:clipboard).insert(synthetic,validate:validateProbe,dispatch:{ postPasteAtCurrentFocus() })
                print("Paste probe dispatched=\(result == .dispatched)")
                print("Clipboard retains synthetic transcript: \(NSPasteboard.general.string(forType:.string) == synthetic)")
            }
            var after:CFTypeRef?
            AXUIElementCopyAttributeValue(target,kAXValueAttribute as CFString,&after)
            print("Disposable target matches synthetic text: \((after as? String) == synthetic)")
        }
    }
    NSApp.run()
}

let app = NSApplication.shared
if CommandLine.arguments.contains("--insertion-probe") {
    app.setActivationPolicy(.prohibited)
    MainActor.assumeIsolated { runInsertionProbe() }
} else if CommandLine.arguments.contains("--diagnose") {
    let panel = IndicatorPanel()
    precondition(!panel.canBecomeKey && !panel.canBecomeMain && !panel.ignoresMouseEvents)
    precondition(panel.styleMask.contains(.nonactivatingPanel))
    print("PASS: panel nonactivating, non-key, non-main, clickable controls")
    var diagnosticHotKey: EventHotKeyRef?
    let registration = RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(cmdKey | optionKey),
        EventHotKeyID(signature: 0x4c565844, id: 1), GetApplicationEventTarget(), 0, &diagnosticHotKey)
    print("Hotkey registration status: \(registration) (0 means registered; key delivery still needs manual test)")
    if let diagnosticHotKey { UnregisterEventHotKey(diagnosticHotKey) }
    print("Accessibility trusted: \(AXIsProcessTrusted()); permission prompts: disabled")
    print("Event-post access: \(CGPreflightPostEventAccess())")
    print("Microphone authorization: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue); no request made")
} else if CommandLine.arguments.contains("--smoke-overlay") {
    app.setActivationPolicy(.prohibited)
    let panel = IndicatorPanel()
    let dark = CommandLine.arguments.contains("--dark")
    panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let before = NSWorkspace.shared.frontmostApplication?.processIdentifier
    panel.present(.recording)
    Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { _ in
        let after = NSWorkspace.shared.frontmostApplication?.processIdentifier
        print("\(dark ? "Dark" : "Light") overlay frontmost PID before=\(before ?? -1) after=\(after ?? -1) unchanged=\(before == after)")
        panel.orderOut(nil); app.terminate(nil)
    }
    app.run()
} else {
    app.setActivationPolicy(.prohibited)
    let controller = MainActor.assumeIsolated { Controller() }
    app.delegate = controller
    withExtendedLifetime(controller) { app.run() }
}
