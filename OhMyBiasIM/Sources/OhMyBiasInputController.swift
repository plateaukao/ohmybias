import Cocoa
import InputMethodKit



/// Hardware keyCode → QWERTY character mapping (layout-independent)
private let keyCodeToChar: [UInt16: Character] = [
    0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x",
    8: "c", 9: "v", 11: "b", 12: "q", 13: "w", 14: "e", 15: "r",
    16: "y", 17: "t", 32: "u", 34: "i", 31: "o", 35: "p",
    38: "j", 40: "k", 37: "l", 45: "n", 46: "m",
    43: ",", 47: ".", 41: ";", 44: "/", 39: "'",
    33: "[", 30: "]",
    27: "-", 24: "=", 42: "\\", 50: "`",
]

/// Selection key keyCodes (number row: 1-9, 0)
private let keyCodeToDigit: [UInt16: Character] = [
    18: "1", 19: "2", 20: "3", 21: "4", 23: "5",
    22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
]

/// Shift+key → QWERTY shifted symbol (layout-independent)
private let keyCodeToShifted: [UInt16: Character] = [
    18: "!", 19: "@", 20: "#", 21: "$", 23: "%",
    22: "^", 26: "&", 28: "*", 25: "(", 29: ")",
    27: "_", 24: "+", 33: "{", 30: "}", 42: "|",
    41: ":", 39: "\"", 43: "<", 47: ">", 44: "?",
    50: "~",
]

/// Standard Zhuyin keyboard: keyCode → Zhuyin symbol
private let keyCodeToZhuyin: [UInt16: String] = [
    // Number row: 1→ㄅ, 2→ㄉ, 5→ㄓ, 8→ㄚ, 9→ㄞ, 0→ㄢ, -→ㄦ
    18: "ㄅ", 19: "ㄉ", 23: "ㄓ", 28: "ㄚ", 25: "ㄞ", 29: "ㄢ", 27: "ㄦ",
    // Q row
    12: "ㄆ", 13: "ㄊ", 14: "ㄍ", 15: "ㄐ", 17: "ㄔ", 16: "ㄗ",
    32: "ㄧ", 34: "ㄛ", 31: "ㄟ", 35: "ㄣ",
    // A row
    0: "ㄇ", 1: "ㄋ", 2: "ㄎ", 3: "ㄑ", 5: "ㄕ", 4: "ㄘ",
    38: "ㄨ", 40: "ㄜ", 37: "ㄠ", 41: "ㄤ",
    // Z row
    6: "ㄈ", 7: "ㄌ", 8: "ㄏ", 9: "ㄒ", 11: "ㄖ", 45: "ㄙ",
    46: "ㄩ", 43: "ㄝ", 47: "ㄡ", 44: "ㄥ",
]

/// Tone keyCodes: 3→ˇ, 4→ˋ, 6→ˊ, 7→˙  (space = tone 1)
private let keyCodeToTone: [UInt16: String] = [
    22: "ˊ", 20: "ˇ", 21: "ˋ", 26: "˙",
]

@objc(OhMyBiasInputController)
class OhMyBiasInputController: IMKInputController {

    // MARK: - Shared

    static let cinTable: CINTable = {
        let t = CINTable()
        t.reload()
        if t.isEmpty { DebugLog.log("OhMyBiasIM: No CIN table. Place liu.cin in \(AppConstants.sharedDir)") }
        return t
    }()

    private static let pinnedStore = PinnedStore()
    private static weak var activeSession: OhMyBiasInputController?
    private static var lastDeactivateTime: Date = .distantPast
    /// 每個 client 各有引擎，但中／英文選擇共用同一份狀態，不依賴啟用回呼複製。
    private static let languageState = InputLanguageState()
    private var lastCommittedLength: Int = 0
    private static var hasPromptedImport = false
    private static var showFirstUseTip = false
    private static var ohMyBiasWasActive = false

    private static let inputSourceObserver: Void = {
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged"),
            object: nil, queue: .main
        ) { _ in
            let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
            let id = src.flatMap { TISGetInputSourceProperty($0, kTISPropertyInputSourceID) }
                .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }
            // bundle id 含 inputmethod 子字串（TIS 註冊要求）— 比對新 id，
            // 舊字串 "plateaukao.ohmybias" 比不到會把每次視窗切換都當成換輸入法
            if id?.contains("inputmethod.ohmybias") != true {
                ohMyBiasWasActive = false
            }
        }
    }()

    private var panel: CandidatePanel { CandidatePanel.shared }

    // MARK: - Key Handling

    override func recognizedEvents(_ sender: Any!) -> Int {
        let flags: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        return Int(flags.rawValue)
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event = event else { return false }
        guard event.type == .keyDown || event.type == .flagsChanged else { return false }
        guard let client = sender as? (NSObjectProtocol & IMKTextInput) else { return false }
        if IsSecureEventInputEnabled() {
            if !engine.composing.isEmpty { engine.handleEscape() }
            panel.hide()
            return false
        }
        // IMK 有時在彈窗／密碼欄／Spotlight 關閉後直接送 handle() 卻不再呼叫 activateServer()；
        // 若 activeSession 已被 deactivateServer 清空，補回 session 與全域快速鍵註冊，避免熱鍵失效。
        if Self.activeSession !== self {
            ensureSessionActive()
        }
        return handleWithNewEngine(event, client: client)
    }

    // MARK: - Mode Toast

    private static var modeWindow: NSPanel?

    private func showModeToast(_ text: String) {
        Self.modeWindow?.orderOut(nil)
        guard let screen = NSScreen.main else { return }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: OhMyBiasPrefs.toastFontSize, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.sizeToFit()
        let w = max(label.frame.width + 32, 56)
        let h = label.frame.height + 20
        let rect = NSRect(x: screen.frame.midX - w/2, y: screen.frame.midY - h/2, width: w, height: h)
        let win = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        win.level = .popUpMenu
        win.isOpaque = false
        win.backgroundColor = .clear
        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: rect.size))
        bg.material = .hudWindow; bg.state = .active; bg.wantsLayer = true; bg.layer?.cornerRadius = 12
        win.contentView = bg
        label.frame = NSRect(x: 0, y: 10, width: rect.width, height: label.frame.height)
        bg.addSubview(label)
        win.orderFront(nil)
        Self.modeWindow = win
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.3; win.animator().alphaValue = 0 }) {
                win.orderOut(nil); if Self.modeWindow === win { Self.modeWindow = nil }
            }
        }
    }

    // MARK: - Code Hint Toast

    private static var codeHintWindow: NSPanel?

    private func showCodeHintToast(_ text: String, duration: Double = 1.2) {
        Self.codeHintWindow?.orderOut(nil)
        guard let screen = NSScreen.main else { return }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 14, weight: .regular)
        label.textColor = .white
        label.alignment = .center
        label.sizeToFit()
        let w = label.frame.width + 24
        let h = label.frame.height + 12
        let rect = NSRect(x: screen.frame.midX - w/2, y: screen.frame.midY + 60, width: w, height: h)
        let win = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        win.level = .popUpMenu
        win.isOpaque = false; win.backgroundColor = .clear
        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: rect.size))
        bg.material = .hudWindow; bg.state = .active; bg.wantsLayer = true; bg.layer?.cornerRadius = 8
        win.contentView = bg
        label.frame = NSRect(x: 0, y: 4, width: rect.width, height: label.frame.height)
        bg.addSubview(label)
        win.orderFront(nil)
        Self.codeHintWindow = win
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.3; win.animator().alphaValue = 0 }) {
                win.orderOut(nil); if Self.codeHintWindow === win { Self.codeHintWindow = nil }
            }
        }
    }

    // MARK: - Candidate Panel

    private static var cachedActiveScreen: (screen: NSScreen, time: Date)?

    private func activeScreen(for client: IMKTextInput) -> NSScreen? {
        if let cached = Self.cachedActiveScreen, Date().timeIntervalSince(cached.time) < 0.5 {
            return cached.screen
        }
        let fallback = NSScreen.main ?? NSScreen.screens.first
        let result: NSScreen?
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            result = screen
        } else if let fallback,
                  let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var best: (screen: NSScreen, area: CGFloat) = (fallback, 0)
            for info in list {
                guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32, ownerPID == pid,
                      let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                      let x = bounds["X"], let y = bounds["Y"],
                      let w = bounds["Width"], let h = bounds["Height"] else { continue }
                let area = w * h
                guard area > best.area else { continue }
                if let s = NSScreen.screens.first(where: {
                    $0.frame.contains(NSPoint(x: x + w / 2, y: $0.frame.maxY - y - h / 2))
                }) { best = (s, area) }
            }
            result = best.screen
        } else {
            result = fallback
        }
        if let result { Self.cachedActiveScreen = (result, Date()) }
        return result
    }

    override func candidates(_ sender: Any!) -> [Any]! {
        engine.currentCandidates as [Any]
    }

    // MARK: - Session

    override func menu() -> NSMenu! {
        let menu = NSMenu()
        let prefsItem = NSMenuItem(title: "偏好設定⋯", action: #selector(openPrefs), keyEquivalent: "")
        prefsItem.target = self
        menu.addItem(prefsItem)
        return menu
    }

    @objc private func openPrefs() {
        PrefsWindow.shared.show()
    }

    /// 這個 controller（＝這個 client app）已經套過的鍵盤佈局。
    /// 從別的輸入法切回來時一律重套（對方可能改過佈局），app 之間切換就不必重複呼叫。
    private var lastAppliedKeyboardLayout: String?

    private func ensureSessionActive() {
        Self.ohMyBiasWasActive = true
        Self.activeSession = self
        Self.registerToggleHotKey()
        panel.onCandidateSelected = { [weak self] text in
            guard let self else { return }
            let idx = self.engine.currentCandidates.firstIndex(of: text) ?? 0
            self.engine.selectCandidate(at: idx)
        }
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        _ = Self.inputSourceObserver
        let fromOtherIM = !Self.ohMyBiasWasActive
        if fromOtherIM {
            // 首次啟動或從其他輸入法切回無米蝦時，預設一律回到嘸蝦米（中文）模式，
            // 避免殘留先前的英文狀態（切入提示關閉時看起來就像輸入法壞掉）。
            Self.languageState.setEnglish(false)
        }
        let targetLayout = "com.apple.keylayout.ABC"
        if let client = sender as? IMKTextInput,
           fromOtherIM || lastAppliedKeyboardLayout != targetLayout {
            client.overrideKeyboard(withKeyboardNamed: targetLayout)
            lastAppliedKeyboardLayout = targetLayout
        }
        if Self.cinTable.isEmpty && !Self.hasPromptedImport {
            Self.hasPromptedImport = true
            panel.showGuide("尚未匯入字表 — 右鍵狀態列圖示 → 偏好設定 → 匯入字表")
            DispatchQueue.main.async { Self.promptImportCIN() }
        }
        if let client = sender as? (NSObjectProtocol & IMKTextInput) { engineClient = client }
        newEngineLastShiftDown = 0
        newEngineShiftUsed = false
        ensureSessionActive()
        // Reset engine state for new session
        engine.handleEscape()
        engine.clearCandidates()
        if fromOtherIM && OhMyBiasPrefs.showActivateToast {
            showModeToast(engine.currentModeLabel)
        }
        if Self.showFirstUseTip {
            Self.showFirstUseTip = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                let toggle = OhMyBiasPrefs.shiftToggleEnglish ? "Shift"
                    : (OhMyBiasPrefs.englishToggleShortcut?.displayString ?? "Shift")
                self?.showModeToast("空白鍵送字 ｜ \(toggle) 切英文 ｜ ,,H 說明")
            }
        }
    }

    override func deactivateServer(_ sender: Any!) {
        newEngineLastShiftDown = 0
        newEngineShiftUsed = false
        guard Self.activeSession === self else {
            super.deactivateServer(sender)
            return
        }
        if let client = sender as? (NSObjectProtocol & IMKTextInput) {
            if engine.isZhuyinMode || engine.isPinyinMode {
                if engine.isZhuyinMode { engine.exitZhuyinMode() }
                if engine.isPinyinMode { engine.exitPinyinMode() }
                client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0),
                                     replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
            } else if !engine.composing.isEmpty {
                if !engine.currentCandidates.isEmpty {
                    engineClient = client
                    engine.handleSpace()
                } else {
                    engine.handleEscape()
                    client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0),
                                         replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
                }
            }
        }
        panel.hide()
        Self.activeSession = nil
        GlobalHotKey.shared.register(nil)
        Self.lastDeactivateTime = Date()
        super.deactivateServer(sender)
    }

    // MARK: - 中／英切換全域快速鍵

    private static var hotKeyObserverInstalled = false

    /// 無米蝦成為目前輸入方式時註冊全域快速鍵（見 GlobalHotKey 的說明）；偏好改了也重新註冊。
    private static func registerToggleHotKey() {
        if !hotKeyObserverInstalled {
            hotKeyObserverInstalled = true
            GlobalHotKey.shared.onPressed = { activeSession?.toggleEnglishViaShortcut() }
            DistributedNotificationCenter.default().addObserver(
                forName: .init("info.plateaukao.ohmybias.prefsChanged"), object: nil, queue: .main
            ) { _ in
                if activeSession != nil { GlobalHotKey.shared.register(OhMyBiasPrefs.englishToggleShortcut) }
            }
        }
        GlobalHotKey.shared.register(OhMyBiasPrefs.englishToggleShortcut)
    }

    /// 自訂快速鍵觸發的中／英切換（全域 hot key 與 handle() 內比對共用）
    func toggleEnglishViaShortcut() {
        newEngineShiftUsed = true   // 組合裡若含 Shift，放開時不能再算成單擊
        if !engine.composing.isEmpty { engine.handleEscape() }
        engine.toggleEnglishMode()
    }

    // MARK: - CIN Import

    static func promptImportCIN() {
        activateForForegroundUI()
        let alert = NSAlert()
        alert.messageText = "尚未偵測到字表"
        alert.informativeText = "OhMyBias 需要嘸蝦米字表（liu.cin）才能輸入中文。\n請點「匯入」選擇你的 liu.cin 檔案。"
        alert.addButton(withTitle: "匯入⋯")
        alert.addButton(withTitle: "稍後")
        alert.alertStyle = .warning
        alert.window.level = .modalPanel
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        importCIN()
    }

    static func reloadTable() {
        cinTable.reload()
        DebugLog.log("OhMyBiasIM: table reloaded via UI, maxCodeLength=\(cinTable.maxCodeLength)")
    }

    static func importCIN(from url: URL, attachedTo window: NSWindow?) {
        importSelectedCIN(from: url, attachedTo: window)
    }

    static func importCIN(attachedTo window: NSWindow? = nil) {
        DispatchQueue.main.async {
            guard let src = chooseCINFileURL() else { return }
            importSelectedCIN(from: src, attachedTo: window)
        }
    }

    private static func chooseCINFileURL() -> URL? {
        var result: URL?
        let work = {
            let panel = NSOpenPanel()
            panel.prompt = "匯入"
            panel.message = "選擇嘸蝦米字表 (.cin)"
            // FIX: .cin is not a system-recognized UTType — using .plainText alone
            // causes .cin files to appear grayed-out. Use [.plainText, .data] to allow selection.
            panel.allowedContentTypes = [.plainText, .data]
            panel.allowsOtherFileTypes = true
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.level = .floating
            NSApp.activate(ignoringOtherApps: true)
            if panel.runModal() == .OK {
                result = panel.url
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync { work() }
        }
        return result
    }

    private static func activateForForegroundUI() {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func importSelectedCIN(from src: URL, attachedTo window: NSWindow?) {
        let dir = AppConstants.sharedDir
        let dst = dir + "/liu.cin"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: dst)
        do {
            try FileManager.default.copyItem(at: src, to: URL(fileURLWithPath: dst))
            try? FileManager.default.removeItem(atPath: dst + ".cache")
            cinTable.reload()
            hasPromptedImport = false
            showFirstUseTip = true
            DebugLog.log("OhMyBiasIM: Imported CIN table from \(src.path)")
            showImportAlert(
                messageText: "字表匯入成功",
                informativeText: "已匯入 \(cinTable.distinctCharCount) 字。",
                style: .informational,
                attachedTo: window
            )
        } catch {
            showImportAlert(
                messageText: "匯入失敗",
                informativeText: error.localizedDescription,
                style: .critical,
                attachedTo: window
            )
        }
    }

    private static func showImportAlert(messageText: String,
                                        informativeText: String,
                                        style: NSAlert.Style,
                                        attachedTo window: NSWindow?) {
        activateForForegroundUI()
        let alert = NSAlert()
        alert.messageText = messageText
        alert.informativeText = informativeText
        alert.alertStyle = style
        if let window {
            window.makeKeyAndOrderFront(nil)
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}

// MARK: - New InputEngine Integration

extension OhMyBiasInputController {

    private class WeakClientWrapper {
        weak var client: (NSObjectProtocol & IMKTextInput)?
        init(_ client: (NSObjectProtocol & IMKTextInput)?) { self.client = client }
    }

    private static var _engineClientKey = 0
    private weak var engineClient: (NSObjectProtocol & IMKTextInput)? {
        get { (objc_getAssociatedObject(self, &Self._engineClientKey) as? WeakClientWrapper)?.client }
        set { objc_setAssociatedObject(self, &Self._engineClientKey, WeakClientWrapper(newValue), .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    private static var _engineKey = 0
    var engine: InputEngine {
        if let e = objc_getAssociatedObject(self, &Self._engineKey) as? InputEngine { return e }
        // IMK 每個 client app 各建一個 controller — pinnedStore 必須共用，
        // 否則每個 app 各開一條 SQLite 連線、,,PIN 也不會跨 app 生效
        // 字表由 `static let cinTable` 的初始化器載一次就好 — 這裡不能再 reload()，
        // 否則每換一個 app（＝每個 controller 第一次取 engine）就整表重載一次
        let e = InputEngine(cinTable: Self.cinTable, pinnedStore: Self.pinnedStore,
                            languageState: Self.languageState)
        e.delegate = self
        objc_setAssociatedObject(self, &Self._engineKey, e, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return e
    }

    func handleWithNewEngine(_ event: NSEvent, client: NSObjectProtocol & IMKTextInput) -> Bool {
        engineClient = client

        if event.type == .flagsChanged {
            return handleNewEngineFlagsChanged(event)
        }

        let keyCode = event.keyCode
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // 使用者自訂的中／英切換快速鍵 — 正常情況全域 hot key 已在 app 之前攔下、這裡不會看到；
        // 這是 hot key 註冊失敗（被別的 app 佔走）時的備援。放在最前面，任何模式都吃得到。
        if let sc = OhMyBiasPrefs.englishToggleShortcut, sc.matches(event) {
            toggleEnglishViaShortcut()
            return true
        }

        if flags.contains(.command) || flags.contains(.control) || flags.contains(.option) {
            return false
        }

        // English mode
        if engine.isEnglishMode {
            if flags.contains(.shift) { newEngineShiftUsed = true }
            let wantShift = flags.contains(.shift) != flags.contains(.capsLock)
            if wantShift, let sh = keyCodeToShifted[keyCode] {
                client.insertText(String(sh), replacementRange: notFoundRange)
                return true
            }
            if let ch = keyCodeToChar[keyCode] ?? keyCodeToDigit[keyCode] {
                var s = String(ch)
                if wantShift { s = s.uppercased() }
                client.insertText(s, replacementRange: notFoundRange)
                return true
            }
            return false
        }

        // Shift held: temporary English / wildcard / full-width space
        if flags.contains(.shift) && !flags.contains(.command) && !flags.contains(.control) && !flags.contains(.option) {
            newEngineShiftUsed = true
            // Shift+digit while candidates showing
            if let digit = keyCodeToDigit[keyCode], !engine.currentCandidates.isEmpty {
                // Shift+digit: output digit
                if !engine.composing.isEmpty {
                    if !engine.currentCandidates.isEmpty { engine.handleSpace() }
                    else { engine.handleEscape() }
                } else {
                    engine.clearCandidates()
                    panel.hide()
                }
                client.insertText(String(digit), replacementRange: notFoundRange)
                return true
            }
            if keyCode == 28 && !engine.composing.isEmpty {
                engine.handleWildcard()
                return true
            }
            if keyCode == 49 {
                if !engine.composing.isEmpty {
                    if !engine.currentCandidates.isEmpty { engine.handleSpace() }
                    else { engine.handleEscape() }
                }
                client.insertText("\u{3000}", replacementRange: notFoundRange)
                return true
            }
            if !engine.composing.isEmpty {
                if !engine.currentCandidates.isEmpty { engine.handleSpace() }
                else { engine.handleEscape() }
            }
            if let ch = keyCodeToChar[keyCode], ch.isLetter {
                let s = flags.contains(.capsLock) ? String(ch).uppercased() : String(ch)
                client.insertText(s, replacementRange: notFoundRange)
                return true
            }
            if let sh = keyCodeToShifted[keyCode] {
                client.insertText(String(sh), replacementRange: notFoundRange)
                return true
            }
            return false
        }

        // Zhuyin mode
        if engine.isZhuyinMode {
            return handleNewEngineZhuyin(keyCode, client: client)
        }

        // Pinyin mode
        if engine.isPinyinMode {
            return handleNewEnginePinyin(keyCode, client: client)
        }

        // Special keys
        switch keyCode {
        case 49: // Space
            if engine.composing.isEmpty { return false }
            engine.handleSpace()
            return true
        case 51: // Backspace
            if engine.composing.isEmpty { return false }
            engine.handleBackspace()
            return true
        case 53: // Escape
            if engine.composing.isEmpty {
                // Exit special modes (same-sound, zhuyin, pinyin) even when composing is empty
                if engine.isInSpecialMode {
                    engine.handleEscape()
                    return true
                }
                if !engine.currentCandidates.isEmpty || panel.isVisible_ {
                    engine.clearCandidates()
                    panel.hide()
                    return true
                }
                return false
            }
            engine.handleEscape()
            return true
        case 36: // Enter
            if engine.composing.isEmpty && engine.currentCandidates.isEmpty { return false }
            if engine.composing.isEmpty && !engine.currentCandidates.isEmpty {
                // Emoji/extras mode — confirm highlighted candidate
                if let selected = panel.selectedCandidate() {
                    let idx = engine.currentCandidates.firstIndex(of: selected) ?? 0
                    engine.selectCandidate(at: idx)
                    return true
                }
                engine.clearCandidates(); panel.hide()
                return true
            }
            engine.handleEnter()
            return true
        default: break
        }

        // Arrow keys
        if panel.isVisible_ && (keyCode >= 123 && keyCode <= 126) {
            if engine.composing.isEmpty && engine.currentCandidates.isEmpty {
                engine.clearCandidates()
                panel.hide()
                return false
            }
            if panel.isFixedMode || OhMyBiasPrefs.cursorHorizontal {
                switch keyCode {
                case 123: panel.movePrev(); return true
                case 124: panel.moveNext(); return true
                case 126: panel.pageUp(); return true
                case 125: panel.pageDown(); return true
                default: break
                }
            } else {
                switch keyCode {
                case 126: panel.moveUp(); return true
                case 125: panel.moveDown(); return true
                case 123: panel.pageUp(); return true
                case 124: panel.pageDown(); return true
                default: break
                }
            }
        }

        // Tab, PageDown, PageUp
        if keyCode == 48 && panel.isVisible_ { panel.pageDown(); return true }
        if keyCode == 121 && panel.isVisible_ { panel.pageDown(); return true }
        if keyCode == 116 && panel.isVisible_ { panel.pageUp(); return true }

        // VRSF quick-select
        if let ch = keyCodeToChar[keyCode], engine.handleVRSF(String(ch)) {
            return true
        }

        // Digit keys — select candidate (composing or suggestion mode)
        if !engine.currentCandidates.isEmpty, let digit = keyCodeToDigit[keyCode] {
            if let selected = panel.selectByKey(digit) {
                let idx = engine.currentCandidates.firstIndex(of: selected) ?? 0
                engine.selectCandidate(at: idx)
                return true
            }
        }

        // Non-CIN punctuation passthrough: - = \ ` ' ; /
        let passthroughKeyCodes: Set<UInt16> = [27, 24, 42, 50, 39, 41, 44]
        if passthroughKeyCodes.contains(keyCode) {
            if !engine.composing.isEmpty {
                if !engine.currentCandidates.isEmpty { engine.handleSpace() }
                else { engine.handleEscape() }
            }
            if let sh = keyCodeToShifted[keyCode], flags.contains(.shift) {
                client.insertText(String(sh), replacementRange: notFoundRange)
            } else if let ch = keyCodeToChar[keyCode] {
                client.insertText(String(ch), replacementRange: notFoundRange)
            }
            return true
        }

        // Letter/punctuation keys
        if let ch = keyCodeToChar[keyCode] {
            engine.handleLetter(String(ch))
            return true
        }

        // Digits when idle (no composing AND no candidates)
        if engine.composing.isEmpty && engine.currentCandidates.isEmpty, let digit = keyCodeToDigit[keyCode] {
            client.insertText(String(digit), replacementRange: notFoundRange)
            return true
        }

        return !engine.composing.isEmpty
    }

    // MARK: - New Engine Helpers

    private var notFoundRange: NSRange {
        NSRange(location: NSNotFound, length: NSNotFound)
    }

    private static var _shiftDownKey = 0
    private var newEngineLastShiftDown: TimeInterval {
        get { (objc_getAssociatedObject(self, &Self._shiftDownKey) as? NSNumber)?.doubleValue ?? 0 }
        set { objc_setAssociatedObject(self, &Self._shiftDownKey, NSNumber(value: newValue), .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    private static var _shiftUsedKey = 0
    private var newEngineShiftUsed: Bool {
        get { (objc_getAssociatedObject(self, &Self._shiftUsedKey) as? NSNumber)?.boolValue ?? false }
        set { objc_setAssociatedObject(self, &Self._shiftUsedKey, NSNumber(value: newValue), .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    private func handleNewEngineFlagsChanged(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let shiftDown = flags.contains(.shift)
        let otherDown = !flags.intersection([.command, .control, .option]).isEmpty
        if shiftDown {
            if otherDown {
                // Shift 與 ⌘⌃⌥ 並用（⌘⇧S、自訂快速鍵 ⌃⇧Space⋯）→ 不是單擊；
                // 之後就算先放開 ⌘ 只剩 Shift，也不能重新起算
                newEngineShiftUsed = true
            } else if newEngineLastShiftDown == 0 && !newEngineShiftUsed {
                newEngineLastShiftDown = event.timestamp
            }
        } else {
            if newEngineLastShiftDown > 0 && event.timestamp - newEngineLastShiftDown < 0.3
                && !newEngineShiftUsed && OhMyBiasPrefs.shiftToggleEnglish {
                if !engine.composing.isEmpty { engine.handleEscape() }
                engine.toggleEnglishMode()
            }
            newEngineLastShiftDown = 0
            newEngineShiftUsed = false
        }
        return false
    }

    private func handleNewEngineZhuyin(_ keyCode: UInt16, client: NSObjectProtocol & IMKTextInput) -> Bool {
        if keyCode == 53 { // Escape
            if !engine.currentCandidates.isEmpty || !engine.composing.isEmpty {
                engine.handleEscape()
            } else {
                engine.exitZhuyinMode()
            }
            return true
        }
        if keyCode == 51 { engine.handleBackspace(); return true }

        // Candidates showing: selection/navigation
        if !engine.currentCandidates.isEmpty {
            if let digit = keyCodeToDigit[keyCode], let selected = panel.selectByKey(digit) {
                let idx = engine.currentCandidates.firstIndex(of: selected) ?? 0
                engine.selectCandidate(at: idx)
                return true
            }
            if keyCode == 49 { panel.pageDown(); return true }
            if panel.isFixedMode || OhMyBiasPrefs.cursorHorizontal {
                if keyCode == 123 { panel.movePrev(); return true }
                if keyCode == 124 { panel.moveNext(); return true }
                if keyCode == 126 { panel.pageUp(); return true }
                if keyCode == 125 { panel.pageDown(); return true }
            } else {
                if keyCode == 126 { panel.moveUp(); return true }
                if keyCode == 125 { panel.moveDown(); return true }
                if keyCode == 123 { panel.pageUp(); return true }
                if keyCode == 124 { panel.pageDown(); return true }
            }
            if keyCode == 48 { panel.pageDown(); return true }
            if keyCode == 36, let sel = panel.selectedCandidate() {
                let idx = engine.currentCandidates.firstIndex(of: sel) ?? 0
                engine.selectCandidate(at: idx)
                return true
            }
            return true
        }

        // Tone keys
        if let tone = keyCodeToTone[keyCode] {
            engine.handleZhuyinTone(tone)
            return true
        }
        if keyCode == 49 { engine.handleZhuyinSpace(); return true }

        // Zhuyin symbol
        if let zy = keyCodeToZhuyin[keyCode] {
            engine.handleZhuyinSymbol(zy)
            return true
        }

        return true
    }

    private func handleNewEnginePinyin(_ keyCode: UInt16, client: NSObjectProtocol & IMKTextInput) -> Bool {
        if keyCode == 53 { engine.handlePinyinEscape(); return true }
        if keyCode == 51 { engine.handlePinyinBackspace(); return true }

        // Candidates showing: selection/navigation
        if !engine.currentCandidates.isEmpty {
            if let digit = keyCodeToDigit[keyCode], let selected = panel.selectByKey(digit) {
                let idx = engine.currentCandidates.firstIndex(of: selected) ?? 0
                engine.selectPinyinCandidate(at: idx)
                return true
            }
            if keyCode == 49 { panel.pageDown(); return true }
            if panel.isFixedMode || OhMyBiasPrefs.cursorHorizontal {
                if keyCode == 123 { panel.movePrev(); return true }
                if keyCode == 124 { panel.moveNext(); return true }
                if keyCode == 126 { panel.pageUp(); return true }
                if keyCode == 125 { panel.pageDown(); return true }
            } else {
                if keyCode == 126 { panel.moveUp(); return true }
                if keyCode == 125 { panel.moveDown(); return true }
                if keyCode == 123 { panel.pageUp(); return true }
                if keyCode == 124 { panel.pageDown(); return true }
            }
            if keyCode == 48 { panel.pageDown(); return true }
            if keyCode == 36, let sel = panel.selectedCandidate() {
                let idx = engine.currentCandidates.firstIndex(of: sel) ?? 0
                engine.selectPinyinCandidate(at: idx)
                return true
            }
            return true
        }

        // Digit 1-5 = tone
        if let digit = keyCodeToDigit[keyCode], let d = digit.wholeNumberValue, (1...5).contains(d) {
            engine.handlePinyinTone(d)
            return true
        }
        if keyCode == 49 { engine.handlePinyinSpace(); return true }

        // Letter keys
        if let ch = keyCodeToChar[keyCode], ch.isLetter {
            engine.handlePinyinLetter(String(ch))
            return true
        }

        return true
    }
}

// MARK: - InputEngineDelegate

extension OhMyBiasInputController: InputEngineDelegate {

    func engineDidUpdateComposing(_ text: String) {
        guard let client = engineClient else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .foregroundColor: NSColor.textColor
        ]
        let marked = NSAttributedString(string: text, attributes: attrs)
        client.setMarkedText(marked, selectionRange: NSRange(location: text.count, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
    }

    func engineDidUpdateCandidates(_ candidates: [String]) {
        guard let client = engineClient else { return }
        if candidates.isEmpty {
            panel.hide()
        } else {
            showNewEngineCandidatePanel(client: client)
        }
    }

    func engineDidCommit(_ text: String) {
        guard let client = engineClient else { return }
        let range = client.markedRange()
        let output = text.replacingOccurrences(of: "\\n", with: "\n")
        if output.count > range.length && range.length > 0 {
            client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0),
                                 replacementRange: range)
            client.insertText(output, replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
        } else {
            client.insertText(output, replacementRange: range)
        }
    }

    func engineDidCommitPair(_ left: String, _ right: String) {
        guard let client = engineClient else { return }
        let range = client.markedRange()
        client.insertText(left + right, replacementRange: range)
        let sel = client.selectedRange()
        if sel.location != NSNotFound && sel.location > 0 {
            client.setMarkedText("", selectionRange: NSRange(location: sel.location - right.count, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
        }
    }

    func engineDidClearComposing() {
        guard let client = engineClient else { return }
        client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
        panel.hide()
    }

    func engineDidShowToast(_ text: String) {
        showModeToast(text)
    }

    func engineDidShowCodeHint(_ text: String, duration: Double) {
        showCodeHintToast(text, duration: duration)
    }

    func engineDidDeleteBack() {
        guard let client = engineClient else { return }
        let sel = client.selectedRange()
        if sel.location != NSNotFound && sel.location > 0 {
            client.insertText("", replacementRange: NSRange(location: sel.location - 1, length: 1))
        }
    }

    func engineDidPasteText(_ text: String) {
        // Replace clipboard with processed text, then simulate Cmd+V
        // This preserves newlines better than insertText through IMK
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            let src = CGEventSource(stateID: .hidSystemState)
            let vDown = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: true)
            let vUp = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: false)
            vDown?.flags = .maskCommand
            vUp?.flags = .maskCommand
            vDown?.post(tap: .cghidEventTap)
            vUp?.post(tap: .cghidEventTap)
        }
    }

    private func showNewEngineCandidatePanel(client: NSObjectProtocol & IMKTextInput) {
        let candidates = engine.currentCandidates
        guard !candidates.isEmpty else { panel.hide(); return }

        let markedLen = client.markedRange().length
        let cursorRect = Self.queryCursorRect(client: client, markedLength: markedLen > 0 ? markedLen : 0)

        let hasCursor: Bool = {
            guard cursorRect.minX > 0 || cursorRect.minY > 0
                  || cursorRect.size.height > 0 else { return false }
            let pt = NSPoint(x: cursorRect.midX, y: cursorRect.midY)
            return NSScreen.screens.contains(where: { $0.visibleFrame.contains(pt) })
        }()
        if hasCursor {
            let pt = NSPoint(x: cursorRect.midX, y: cursorRect.midY)
            panel.targetScreen = NSScreen.screens.first(where: { $0.frame.contains(pt) })
        }

        let origin: NSPoint
        if OhMyBiasPrefs.panelPosition == "fixed" {
            panel.fallbackFixed = false; origin = .zero
        } else if hasCursor {
            panel.fallbackFixed = false; origin = NSPoint(x: cursorRect.minX, y: cursorRect.minY)
        } else {
            panel.fallbackFixed = true; origin = .zero
        }

        panel.modeTag = engine.currentModeLabel
        panel.show(candidates: candidates, selKeys: engine.selKeys, at: origin, composing: engine.composing)
    }

    // MARK: - Cursor rect (OpenVanilla approach, fixes Chrome omnibox)

    private static func queryCursorRect(client: IMKTextInput, markedLength: Int) -> NSRect {
        // Primary: attributes(forCharacterIndex:lineHeightRectangle:)
        // Works in Chrome omnibox where firstRect returns garbage.
        var rect = NSRect.zero
        let idx = max(0, markedLength - 1)
        let attrs = client.attributes(forCharacterIndex: idx, lineHeightRectangle: &rect)
        if attrs != nil, !attrs!.isEmpty, rect != .zero {
            return rect
        }
        // Retry with index 0
        rect = .zero
        _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect)
        if rect != .zero { return rect }
        // Fallback: firstRect (works in most apps)
        let sel = client.selectedRange()
        let range = sel.location != NSNotFound ? sel : NSRange(location: 0, length: 0)
        return client.firstRect(forCharacterRange: range, actualRange: nil)
    }
}
