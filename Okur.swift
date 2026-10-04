// Okur: ⌥G ile ekrandan alan seç, metni (Norveççe / Türkçe / İngilizce) tanı, panoya kopyala; ⌥T ile DeepL çevirisi.
import Cocoa
import Vision
import Carbon
import ScreenCaptureKit
import ServiceManagement
import UniformTypeIdentifiers
import NaturalLanguage

// MARK: - OCR

enum OCR {
    static func recognize(_ image: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Dil düzeltmesi Türkçe/Norveççe sözcükleri bozabiliyor (ılık→ilık, Østlandet→Øtlandet); kapalıyken daha isabetli
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        let supported = Set((try? request.supportedRecognitionLanguages()) ?? [])
        request.recognitionLanguages = ["nb-NO", "tr-TR", "en-US"].filter(supported.contains)
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return "" }
        var text = ""
        var previous: CGRect?
        for observation in request.results ?? [] {
            guard let line = observation.topCandidates(1).first?.string else { continue }
            let box = observation.boundingBox
            if let previous {
                // Satırlar arası boşluk büyükse yeni paragraf.
                text += previous.minY - box.maxY > previous.height * 0.9 ? "\n\n" : "\n"
            }
            text += line
            previous = box
        }
        return text
    }

    static func image(at url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// Panodaki / sürüklenen resim dosyası veya resim verisi (metin varsa metin tercih edilir).
    static func image(from pasteboard: NSPasteboard) -> CGImage? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]
        if let url = (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL])?.first {
            return image(at: url)
        }
        if pasteboard.string(forType: .string) != nil { return nil }
        guard NSImage.canInit(with: pasteboard), let image = NSImage(pasteboard: pasteboard) else { return nil }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}

// MARK: - Çeviri (DeepL, yalnızca Norveççe ↔ Türkçe)

enum DeepL {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private struct Response: Decodable {
        struct Translation: Decodable {
            let detected_source_language: String
            let text: String
        }
        let translations: [Translation]
    }

    static let keyURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Okur/deepl-key")

    static var key: String? {
        let key = (try? String(contentsOf: keyURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return key?.isEmpty == false ? key : nil
    }

    static func save(key: String) throws {
        try FileManager.default.createDirectory(at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(key.utf8).write(to: keyURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
    }

    static func languageName(_ code: String) -> String {
        switch code.uppercased() {
        case "TR": return "Türkçe"
        case "NB", "NO", "NN": return "Norveççe"
        case "EN": return "İngilizce"
        default: return code
        }
    }

    /// Türkçe metni Norveççeye, diğerlerini Türkçeye çevirir.
    static func translate(_ text: String, key: String) async throws -> (text: String, source: String, target: String) {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.turkish, .norwegian, .english]
        recognizer.processString(text)
        var target = recognizer.dominantLanguage == .turkish ? "NB" : "TR"
        var result = try await request(text, target: target, key: key)
        // Tahmin yanlışsa (kaynak = hedef) ters yöne çevir.
        if languageName(result.detected_source_language) == languageName(target) {
            target = target == "TR" ? "NB" : "TR"
            result = try await request(text, target: target, key: key)
        }
        return (result.text, result.detected_source_language, target)
    }

    private static func request(_ text: String, target: String, key: String) async throws -> Response.Translation {
        let host = key.hasSuffix(":fx") ? "https://api-free.deepl.com" : "https://api.deepl.com"
        var request = URLRequest(url: URL(string: host + "/v2/translate")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("DeepL-Auth-Key \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "text": [text], "target_lang": target, "split_sentences": "nonewlines", "preserve_formatting": true,
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200: break
        case 401, 403: throw Failure(errorDescription: "DeepL API anahtarı geçersiz.")
        case 456: throw Failure(errorDescription: "DeepL kotası doldu.")
        case 429: throw Failure(errorDescription: "Çok fazla istek; biraz bekleyin.")
        default: throw Failure(errorDescription: "DeepL hatası (\(code)).")
        }
        guard let first = try JSONDecoder().decode(Response.self, from: data).translations.first else {
            throw Failure(errorDescription: "DeepL boş yanıt döndü.")
        }
        return first
    }
}

// MARK: - Alan seçimi (macshot yöntemi)
// `screencapture -i` bazı tam ekran uygulamalarda fare hareket edince iptal oluyor.
// Bunun yerine ekran önce donduruluyor, seçim kendi panelimizde yapılıyor. Panel
// uygulamayı aktive etmiyor; böylece tam ekran uygulamanın Space'inden çıkılmıyor.
struct ScreenShot {
    let screen: NSScreen
    let image: CGImage
}

enum ScreenGrabber {
    @MainActor
    static func grabAllScreens() async throws -> [ScreenShot] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        // Yüzen düğme ve bildirim görüntüye girmesin
        let ownApps = content.applications.filter { $0.processID == getpid() }
        var shots: [ScreenShot] = []
        for screen in NSScreen.screens {
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            guard let display = content.displays.first(where: { $0.displayID == number?.uint32Value }) else { continue }
            let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.width = Int(screen.frame.width * screen.backingScaleFactor)
            config.height = Int(screen.frame.height * screen.backingScaleFactor)
            config.showsCursor = false
            config.captureResolution = .best
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            shots.append(ScreenShot(screen: screen, image: image))
        }
        return shots
    }
}

final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class SelectionView: NSView {
    var onFinish: ((NSRect?) -> Void)?
    private var start: NSPoint?
    private var selection = NSRect.zero
    private let dim = CAShapeLayer()
    private let border = CAShapeLayer()
    private let sizeLabel = NSTextField(labelWithString: "")

    init(frame: NSRect, image: CGImage) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contents = image
        layer?.contentsGravity = .resize
        dim.fillRule = .evenOdd
        dim.fillColor = NSColor.black.withAlphaComponent(0.3).cgColor
        border.fillColor = nil
        border.strokeColor = NSColor.white.cgColor
        border.lineWidth = 1
        layer?.addSublayer(dim)
        layer?.addSublayer(border)
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        sizeLabel.textColor = .white
        sizeLabel.drawsBackground = true
        sizeLabel.backgroundColor = NSColor.black.withAlphaComponent(0.65)
        sizeLabel.isHidden = true
        addSubview(sizeLabel)
        updateLayers()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // .activeAlways: uygulama aktif olmasa da (tam ekran uygulama önde) imleç güncellenir
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .cursorUpdate],
                                       owner: self))
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseMoved(with event: NSEvent) { NSCursor.crosshair.set() }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        selection = .zero
        updateLayers()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let p = convert(event.locationInWindow, from: nil)
        selection = NSRect(x: min(start.x, p.x), y: min(start.y, p.y),
                           width: abs(p.x - start.x), height: abs(p.y - start.y)).intersection(bounds)
        updateLayers()
        NSCursor.crosshair.set()
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        start = nil
        onFinish?(selection.width >= 3 && selection.height >= 3 ? selection : nil)
    }

    override func rightMouseDown(with event: NSEvent) { onFinish?(nil) }

    override func keyDown(with event: NSEvent) {
        if Int(event.keyCode) == kVK_Escape { onFinish?(nil) } else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) { onFinish?(nil) }

    private func updateLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = CGMutablePath()
        path.addRect(bounds)
        if !selection.isEmpty { path.addRect(selection) }
        dim.frame = bounds
        dim.path = path
        border.frame = bounds
        border.path = selection.isEmpty ? nil : CGPath(rect: selection.insetBy(dx: 0.5, dy: 0.5), transform: nil)
        CATransaction.commit()

        sizeLabel.isHidden = selection.isEmpty
        guard !selection.isEmpty else { return }
        sizeLabel.stringValue = " \(Int(selection.width)) × \(Int(selection.height)) "
        sizeLabel.sizeToFit()
        let size = sizeLabel.frame.size
        var origin = NSPoint(x: selection.minX, y: selection.minY - size.height - 4)
        if origin.y < bounds.minY + 2 { origin.y = selection.minY + 4 }
        origin.x = min(max(origin.x, bounds.minX + 2), bounds.maxX - size.width - 2)
        sizeLabel.setFrameOrigin(origin)
    }
}

/// Her ekranda dondurulmuş görüntüyü gösterir; seçilen alanı kırpıp döndürür.
final class SelectionOverlay {
    struct Result {
        let image: CGImage
        let pointSize: NSSize
    }

    private var panels: [NSPanel] = []
    private var completion: ((Result?) -> Void)?

    init(shots: [ScreenShot], completion: @escaping (Result?) -> Void) {
        self.completion = completion
        let mouse = NSEvent.mouseLocation
        var keyPanel: (NSPanel, NSView)?
        for shot in shots {
            let frame = shot.screen.frame
            let panel = SelectionPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
            panel.level = NSWindow.Level(257)
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.isOpaque = true
            panel.hasShadow = false
            panel.backgroundColor = .black
            panel.animationBehavior = .none
            panel.acceptsMouseMovedEvents = true
            let view = SelectionView(frame: NSRect(origin: .zero, size: frame.size), image: shot.image)
            view.onFinish = { [weak self] rect in
                self?.finish(rect.flatMap { Self.crop(shot.image, viewSize: frame.size, selection: $0) })
            }
            panel.contentView = view
            panel.setFrame(frame, display: true)
            panel.orderFrontRegardless()
            panels.append(panel)
            if keyPanel == nil || NSMouseInRect(mouse, frame, false) { keyPanel = (panel, view) }
        }
        if let (panel, view) = keyPanel {
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(view)
        }
        NSCursor.crosshair.set()
    }

    private static func crop(_ image: CGImage, viewSize: NSSize, selection: NSRect) -> Result? {
        let sx = CGFloat(image.width) / viewSize.width
        let sy = CGFloat(image.height) / viewSize.height
        let rect = CGRect(x: selection.minX * sx, y: (viewSize.height - selection.maxY) * sy,
                          width: selection.width * sx, height: selection.height * sy).integral
        guard let cropped = image.cropping(to: rect) else { return nil }
        return Result(image: cropped, pointSize: selection.size)
    }

    private func finish(_ result: Result?) {
        guard let completion else { return }
        self.completion = nil
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        NSCursor.arrow.set()
        completion(result)
    }
}

// MARK: - Pencere

final class Panel: NSPanel {
    override var canBecomeKey: Bool { true }

    // Uygulama etkin değilken de (non-activating panel) düzenleme kısayolları çalışsın.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let actions: [String: Selector] = [
            "c": #selector(NSText.copy(_:)), "v": #selector(NSText.paste(_:)), "x": #selector(NSText.cut(_:)),
            "a": #selector(NSText.selectAll(_:)), "z": Selector(("undo:")), "w": #selector(NSWindow.performClose(_:)),
        ]
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased(), let action = actions[key],
           NSApp.sendAction(action, to: nil, from: self) {
            return true
        }
        if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z",
           NSApp.sendAction(Selector(("redo:")), to: nil, from: self) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class OCRTextView: NSTextView {
    var onImage: ((CGImage) -> Void)?
    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() } else { super.keyDown(with: event) }
    }

    override func paste(_ sender: Any?) {
        if let image = OCR.image(from: .general) { onImage?(image) } else { super.paste(sender) }
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { super.acceptableDragTypes + [.png, .tiff, .fileURL] }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        OCR.image(from: sender.draggingPasteboard) != nil ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        OCR.image(from: sender.draggingPasteboard) != nil ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let image = OCR.image(from: sender.draggingPasteboard) {
            onImage?(image)
            return true
        }
        return super.performDragOperation(sender)
    }
}

// MARK: - Uygulama

final class AppDelegate: NSObject, NSApplicationDelegate, NSTextViewDelegate, NSWindowDelegate {
    static let showNotification = Notification.Name("com.gurayyilmaz.okur.show")
    static let loginService = SMAppService.mainApp

    var panel: Panel!
    let textView = OCRTextView()
    let translationView = OCRTextView()
    let translationBox = NSStackView()
    let translationHeader = NSTextField(labelWithString: "")
    var translating = false
    let placeholder = NSTextField(wrappingLabelWithString:
        "⌥G ile ekrandan bir alan seçin; metin okunup panoya kopyalanır.\n⌥T ile Norveççe ↔ Türkçe çevirin.\nResim sürükleyip bırakabilir veya ⌘V ile yapıştırabilirsiniz.")
    let statusLabel = NSTextField(labelWithString: "")
    let settingsMenu = NSMenu()
    let loginItem = NSMenuItem(title: "Girişte Başlat", action: #selector(toggleLogin), keyEquivalent: "")
    var capturing = false
    var overlay: SelectionOverlay?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildPanel()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(showFromOutside),
                                                            name: Self.showNotification, object: nil)
        HotKey.register(keyCode: 5, modifiers: UInt32(optionKey)) { [weak self] in self?.capture() }
        HotKey.register(keyCode: 17, modifiers: UInt32(optionKey)) { [weak self] in self?.translate() }

        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "loginConfigured"), Bundle.main.bundlePath.hasPrefix("/Applications/") {
            defaults.set(true, forKey: "loginConfigured")
            try? Self.loginService.register()
        }
        if !CommandLine.arguments.contains("--background") {
            show(activate: true)
            if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show(activate: true)
        return true
    }

    @objc func showFromOutside() { show(activate: true) }

    func show(activate: Bool) {
        placeOnMouseScreen()
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
        panel.orderFrontRegardless()
    }

    /// Panel fare hangi ekrandaysa orada tam görünsün (sağ üst köşe).
    func placeOnMouseScreen() {
        guard let visible = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })?
            .visibleFrame, !visible.contains(panel.frame) else { return }
        panel.setFrameOrigin(NSPoint(x: visible.maxX - panel.frame.width - 20, y: visible.maxY - panel.frame.height - 20))
    }

    func hide() {
        panel.orderOut(nil)
        if NSApp.isActive { NSApp.hide(nil) }
    }

    func windowWillClose(_ notification: Notification) {
        if NSApp.isActive { NSApp.hide(nil) }
    }

    func textDidChange(_ notification: Notification) {
        placeholder.isHidden = !textView.string.isEmpty
    }

    // MARK: Okuma

    @objc func capture() {
        guard !capturing else { return }
        guard CGPreflightScreenCaptureAccess() else {
            present(nil, message: "Ekran Kaydı izni gerekli: ⚙︎ > Ekran Kaydı İzni…")
            return
        }
        capturing = true
        Task { @MainActor [weak self] in
            let shots = (try? await ScreenGrabber.grabAllScreens()) ?? []
            guard let self else { return }
            guard !shots.isEmpty else {
                self.capturing = false
                self.present(nil, message: "Ekran yakalanamadı.")
                return
            }
            self.overlay = SelectionOverlay(shots: shots) { [weak self] result in
                guard let self else { return }
                self.overlay = nil
                self.capturing = false
                guard let result else { return }
                self.read(result.image)
            }
        }
    }

    func read(_ image: CGImage) {
        statusLabel.stringValue = "Okunuyor…"
        DispatchQueue.global(qos: .userInitiated).async {
            let text = OCR.recognize(image)
            DispatchQueue.main.async { self.present(text) }
        }
    }

    func present(_ text: String?, message: String? = nil) {
        let text = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty {
            statusLabel.stringValue = message ?? "Metin bulunamadı. (Ekran Kaydı izni gerekebilir.)"
        } else {
            translationBox.isHidden = true
            translationView.string = ""
            textView.string = text
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            textView.scrollToBeginningOfDocument(nil)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            let lines = text.split(whereSeparator: \.isNewline).count
            statusLabel.stringValue = "Panoya kopyalandı · \(lines) satır"
        }
        placeholder.isHidden = !textView.string.isEmpty
        placeOnMouseScreen()
        panel.orderFrontRegardless()
    }

    @objc func copyText() {
        let view = panel.firstResponder === translationView ? translationView : textView
        guard !view.string.isEmpty else { return }
        let range = view.selectedRange()
        let text = range.length > 0 ? (view.string as NSString).substring(with: range) : view.string
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusLabel.stringValue = "Panoya kopyalandı"
    }

    @objc func clearTexts() {
        textView.string = ""
        translationView.string = ""
        translationBox.isHidden = true
        placeholder.isHidden = false
        statusLabel.stringValue = ""
    }

    // MARK: Çeviri

    @objc func translate() {
        guard !capturing, !translating else { return }
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            statusLabel.stringValue = "Çevrilecek metin yok; önce ⌥G ile bir alan seçin."
            placeOnMouseScreen()
            panel.orderFrontRegardless()
            return
        }
        guard let key = DeepL.key ?? askForKey() else { return }
        translating = true
        showTranslationBox()
        translationHeader.stringValue = "Çevriliyor…"
        translationView.string = ""
        statusLabel.stringValue = "Çevriliyor…"
        Task { @MainActor in
            defer { self.translating = false }
            do {
                let result = try await DeepL.translate(text, key: key)
                self.translationHeader.stringValue =
                    "\(DeepL.languageName(result.source)) → \(DeepL.languageName(result.target))"
                self.translationView.string = result.text
                self.translationView.scrollToBeginningOfDocument(nil)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.text, forType: .string)
                self.statusLabel.stringValue = "Çeviri panoya kopyalandı"
            } catch {
                self.translationHeader.stringValue = "Çeviri yapılamadı"
                self.statusLabel.stringValue = error.localizedDescription
            }
        }
    }

    func showTranslationBox() {
        if translationBox.isHidden {
            translationBox.isHidden = false
            var frame = panel.frame
            if frame.height < 440 {
                frame.origin.y -= 440 - frame.height
                frame.size.height = 440
                panel.setFrame(frame, display: true)
            }
        }
        placeOnMouseScreen()
        panel.orderFrontRegardless()
    }

    @discardableResult @objc func askForKey() -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "DeepL API Anahtarı"
        alert.informativeText = "deepl.com > Hesap > API Anahtarları bölümünden kopyalayıp yapıştırın. Anahtar yalnızca bu Mac'te saklanır."
        // NSSecureTextField Secure Input açıp genel kısayolları engellediği için düz alan.
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.placeholderString = DeepL.key == nil ? "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx:fx" : "Kayıtlı – değiştirmek için yenisini yapıştırın"
        alert.accessoryView = field
        alert.addButton(withTitle: "Kaydet")
        alert.addButton(withTitle: "Vazgeç")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return DeepL.key }
        do {
            try DeepL.save(key: key)
        } catch {
            statusLabel.stringValue = "Anahtar kaydedilemedi: \(error.localizedDescription)"
            return nil
        }
        statusLabel.stringValue = "DeepL anahtarı kaydedildi"
        return key
    }

    // MARK: Ayarlar

    @objc func showSettings(_ sender: NSButton) {
        loginItem.state = Self.loginService.status == .enabled ? .on : .off
        settingsMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc func toggleLogin() {
        do {
            if Self.loginService.status == .enabled {
                try Self.loginService.unregister()
            } else {
                try Self.loginService.register()
            }
        } catch {
            statusLabel.stringValue = "Giriş öğesi değiştirilemedi: \(error.localizedDescription)"
        }
        if Self.loginService.status == .requiresApproval {
            statusLabel.stringValue = "Sistem Ayarları > Giriş Öğeleri'nden izin verin."
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    @objc func openScreenRecordingSettings() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Arayüz

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Okur'u Gizle", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Okur'dan Çık", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Düzen")
        edit.addItem(withTitle: "Geri Al", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Yinele", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Kes", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Kopyala", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Yapıştır", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Tümünü Seç", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main

        loginItem.target = self
        settingsMenu.addItem(loginItem)
        let permission = settingsMenu.addItem(withTitle: "Ekran Kaydı İzni…", action: #selector(openScreenRecordingSettings), keyEquivalent: "")
        permission.target = self
        let deepl = settingsMenu.addItem(withTitle: "DeepL API Anahtarı…", action: #selector(askForKey), keyEquivalent: "")
        deepl.target = self
        settingsMenu.addItem(.separator())
        settingsMenu.addItem(withTitle: "Okur'dan Çık", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    }

    func buildPanel() {
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 300),
                      styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                      backing: .buffered, defer: false)
        panel.title = "Okur"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        // Tam ekran uygulamalar dahil her şeyin üzerinde görünsün.
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        panel.minSize = NSSize(width: 520, height: 180)
        panel.delegate = self

        var scrolls: [NSScrollView] = []
        for view in [textView, translationView] {
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.borderType = .noBorder
            scroll.drawsBackground = false
            view.isRichText = false
            view.allowsUndo = true
            view.font = .systemFont(ofSize: 14)
            view.textContainerInset = NSSize(width: 10, height: 10)
            view.drawsBackground = false
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.isAutomaticDashSubstitutionEnabled = false
            view.isAutomaticTextReplacementEnabled = false
            view.autoresizingMask = [.width]
            view.isVerticallyResizable = true
            view.textContainer?.widthTracksTextView = true
            view.onImage = { [weak self] in self?.read($0) }
            view.onEscape = { [weak self] in self?.hide() }
            scroll.documentView = view
            scrolls.append(scroll)
        }
        textView.delegate = self
        let scroll = scrolls[0]

        translationHeader.font = .systemFont(ofSize: 11, weight: .semibold)
        translationHeader.textColor = .secondaryLabelColor
        let headerRow = NSStackView(views: [translationHeader])
        headerRow.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 0, right: 14)
        let translationDivider = NSBox()
        translationDivider.boxType = .separator
        translationBox.orientation = .vertical
        translationBox.alignment = .leading
        translationBox.spacing = 0
        translationBox.addArrangedSubview(translationDivider)
        translationBox.addArrangedSubview(headerRow)
        translationBox.addArrangedSubview(scrolls[1])
        for view in [translationDivider, scrolls[1]] {
            view.widthAnchor.constraint(equalTo: translationBox.widthAnchor).isActive = true
        }
        translationBox.isHidden = true

        let texts = NSStackView(views: [scroll, translationBox])
        texts.orientation = .vertical
        texts.distribution = .fillEqually
        texts.spacing = 0
        for view in [scroll, translationBox] {
            view.widthAnchor.constraint(equalTo: texts.widthAnchor).isActive = true
        }

        placeholder.textColor = .secondaryLabelColor
        placeholder.alignment = .center
        placeholder.font = .systemFont(ofSize: 13)

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let gear = NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Ayarlar")!,
                            target: self, action: #selector(showSettings(_:)))
        gear.bezelStyle = .accessoryBarAction
        gear.isBordered = false
        let translateButton = NSButton(title: "Çevir  ⌥T", target: self, action: #selector(translate))
        let clear = NSButton(title: "Temizle", target: self, action: #selector(clearTexts))
        let copy = NSButton(title: "Kopyala", target: self, action: #selector(copyText))
        let select = NSButton(title: "Yeni Seçim  ⌥G", target: self, action: #selector(capture))

        let bar = NSStackView(views: [gear, statusLabel, clear, translateButton, copy, select])
        bar.spacing = 8
        bar.distribution = .fill
        bar.setCustomSpacing(12, after: gear)

        let content = NSView()
        for view in [texts, placeholder, bar] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(divider)
        NSLayoutConstraint.activate([
            texts.topAnchor.constraint(equalTo: content.topAnchor),
            texts.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            texts.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            divider.topAnchor.constraint(equalTo: texts.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            placeholder.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            placeholder.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -40),
        ])
        panel.contentView = content

        if !panel.setFrameUsingName("Main"), let screen = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.maxX - 600, y: screen.maxY - 320))
        }
        panel.setFrameAutosaveName("Main")
        if panel.frame.width < 580 {
            var frame = panel.frame
            frame.origin.x -= 580 - frame.width
            frame.size.width = 580
            panel.setFrame(frame, display: false)
        }
    }
}

// MARK: - Genel kısayol

enum HotKey {
    static var handlers: [UInt32: () -> Void] = [:]
    static var refs: [EventHotKeyRef?] = []

    static func register(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        if handlers.isEmpty {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hotKey = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
                let number = hotKey.id
                DispatchQueue.main.async { HotKey.handlers[number]?() }
                return noErr
            }, 1, &spec, nil, nil)
        }
        let number = UInt32(handlers.count + 1)
        handlers[number] = handler
        var ref: EventHotKeyRef?
        RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: OSType(0x4F_4B_55_52), id: number),
                            GetApplicationEventTarget(), 0, &ref)
        refs.append(ref)
    }
}

// Tek kopya: zaten çalışıyorsa onu öne getir ve çık.
if let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0 != .current }) {
    if !CommandLine.arguments.contains("--background") {
        DistributedNotificationCenter.default().postNotificationName(AppDelegate.showNotification, object: nil,
                                                                     deliverImmediately: true)
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
