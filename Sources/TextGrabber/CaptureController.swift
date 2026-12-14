import AppKit
import TextGrabberCore

enum CaptureKind {
    case text(LineMode?)   // nil: use the setting
    case barcode
    /// Select an area, then keep capturing it while the user scrolls.
    case scrolling
}

/// Lets the user pick an area with the system crosshair, then hands the pixels to recognition.
final class CaptureController {
    private(set) var isBusy = false
    private let output: ResultHandler
    private(set) lazy var scrolling = ScrollingCapture(output: output) { [weak self] in self?.isBusy = false }
    /// The options of the capture being made; while the crosshair shows, the option keys switch them.
    private(set) var switches = CaptureSwitches()
    /// The option keys that work while the crosshair shows (registered then, released after).
    private(set) var optionKeys: [OptionKey] = []
    let optionsPanel = CaptureOptionsPanel()
    /// Whether the options panel showed during the last selection (for the self-test).
    private(set) var optionsPanelShown = false
    /// How the last `screencapture` ended: its exit status, and whether it left a picture (for the self-test).
    private(set) var lastExit: (status: Int32, picture: Bool)?
    /// The running `screencapture -i`, so a self-test can end it.
    private var selection: Process?
    /// Gives the option keys back if the crosshair is gone without the usual notice (a plain letter must never
    /// stay taken).
    private var optionKeysWatch: Timer?

    init(output: ResultHandler) {
        self.output = output
    }

    // MARK: Screen

    /// - Parameter probeRect: capture this exact area ("x,y,w,h") and only write the capture log:
    ///   no clipboard, history or confirmation. For checking what the app does on a known piece of screen.
    /// - Parameter adjust: changes the options this capture starts with (URL actions: add=1, keep-lines=1, speak=1).
    /// - Returns: whether a capture started (false when one is already running or access is missing).
    @discardableResult
    func captureScreen(_ kind: CaptureKind, lastArea: Bool = false, probeRect: String? = nil,
                       adjust: ((inout CaptureSwitches) -> Void)? = nil) -> Bool {
        // A probe always answers in the log, so a script waiting for it learns why nothing happened.
        let probeNote = { (reason: String) in if probeRect != nil { AccessibilityText.writeLog("probe: \(reason)\n") } }
        guard !isBusy else { probeNote("not started: a capture is already running"); return false }
        guard ensureScreenAccess() else { probeNote("not started: no Screen Recording access"); return false }
        if Prefs.bool(Prefs.Key.exactText) { AccessibilityText.wakeRunningApps() }

        var arguments: [String] = []
        var selecting = false
        if let probeRect {
            arguments += ["-R", probeRect]
        } else if lastArea, let rect = Prefs.lastRect {
            arguments += ["-R", rect]
        } else {
            arguments += ["-i"]
            selecting = true
        }
        // The capture's options start from the settings; the option keys switch them while the user selects.
        var usualLineMode = Prefs.lineMode
        if case .text(let override?) = kind { usualLineMode = override }
        var switches = CaptureSwitches.settings(lineMode: usualLineMode)
        adjust?(&switches)
        self.switches = switches
        optionsPanelShown = false
        if Prefs.bool(Prefs.Key.muteShutter) { arguments += ["-x"] }
        // No window shadow, so the image covers exactly the recorded rectangle.
        arguments += ["-o"]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("textgrabber-\(UUID().uuidString).png")
        arguments += ["-t", "png", file.path]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments
        process.terminationHandler = { [weak self] finished in
            // Take the pixels into memory and remove the file straight away: nothing stays on disk.
            let data = try? Data(contentsOf: file)
            let rect = Self.captureRect(of: file)
            try? FileManager.default.removeItem(at: file)
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastExit = (finished.terminationStatus, data != nil)
                if selecting { self.endOptionKeys() }
                let switches = self.switches
                guard let data, let image = ImagePrep.image(from: data) else {
                    probeNote("screencapture made no image (exit status \(finished.terminationStatus))"
                              + (Self.screenIsLocked ? "; the screen is locked, which stops every screenshot" : ""))
                    self.isBusy = false   // Esc pressed: nothing to do
                    self.output.cancelPending()
                    return
                }
                if let probeRect {
                    self.recognise([image], kind: kind, screenRect: Self.rect(from: probeRect), probe: true)
                    return
                }
                if let rect { Prefs.lastRect = rect }
                if case .scrolling = kind {
                    guard let area = Self.rect(from: rect) else {
                        self.isBusy = false
                        self.output.fail("Scrolling capture needs an area", detail: "Drag to select the part of the window to scroll through.")
                        return
                    }
                    self.scrolling.start(rect: area, firstFrame: image, switches: switches)   // stays busy until Done or Cancel
                    return
                }
                var readAs = kind
                if case .text = kind { readAs = .text(switches.lineMode(otherwise: usualLineMode)) }
                self.recognise([image], kind: readAs, screenRect: Self.rect(from: rect ?? (lastArea ? Prefs.lastRect : nil)),
                               switches: switches)
            }
        }
        isBusy = true
        if selecting {
            beginOptionKeys()
            selection = process
        }
        do {
            try process.run()
        } catch {
            if selecting { endOptionKeys() }
            isBusy = false
            probeNote("screencapture could not start: \(error.localizedDescription)")
            output.fail("Screen capture could not start", detail: error.localizedDescription)
            return false
        }
        return true
    }

    // MARK: Option keys

    private func beginOptionKeys() {
        let working = HotKeyCenter.shared.beginCaptureOptions { [weak self] option in self?.switchOption(option) }
        optionKeys = CaptureOption.allCases.filter(working.contains).compactMap { option in
            Shortcut.stored(for: option).map { OptionKey(option: option, key: $0.display) }
        }
        optionKeysWatch?.invalidate()
        optionKeysWatch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, !(self.selection?.isRunning ?? false) else { return }
            self.endOptionKeys()
        }
    }

    /// A key pressed while the crosshair shows: switch that option for this capture, and show which are on.
    private func switchOption(_ option: CaptureOption) {
        guard isBusy, selection != nil else { return }
        switches.toggle(option)
        optionsPanel.show(switches, keys: optionKeys)
        optionsPanelShown = true
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: "\(option.title) \(switches[option] ? "on" : "off")"])
    }

    /// The crosshair is gone: the option keys type letters again.
    private func endOptionKeys() {
        optionKeysWatch?.invalidate()
        optionKeysWatch = nil
        HotKeyCenter.shared.endCaptureOptions()
        optionsPanel.close()
        optionKeys = []
        selection = nil
    }

    /// Whether the selection crosshair is showing.
    var isSelecting: Bool { selection?.isRunning ?? false }

    /// Ends a selection that is still showing, as Esc would (self-test).
    func cancelSelection() {
        if let selection, selection.isRunning { selection.terminate() }
    }

    static var screenIsLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// The selected rectangle, which macOS records on the screenshot file itself.
    static func captureRect(of file: URL) -> String? {
        let name = "com.apple.metadata:kMDItemScreenCaptureGlobalRect"
        let size = getxattr(file.path, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(file.path, name, $0.baseAddress, size, 0, 0) }
        guard read == size,
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [NSNumber],
              values.count == 4 else { return nil }
        return values.map { String($0.intValue) }.joined(separator: ",")
    }

    /// For the first few screen captures without Accessibility access, say what it would add.
    private func accessHint(_ screenRect: CGRect?) -> String? {
        let key = "accessHintsShown"
        let shown = Prefs.defaults.integer(forKey: key)
        guard screenRect != nil, Prefs.bool(Prefs.Key.exactText), !AccessibilityText.isTrusted, shown < 3 else { return nil }
        Prefs.defaults.set(shown + 1, forKey: key)
        return "for exact emoji and symbols, grant Accessibility in Settings → Recognition"
    }

    /// True when every sampled pixel is nearly the same colour.
    static func looksBlank(_ image: CGImage) -> Bool {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let colour = pixels.enumerated().filter { $0.offset % 4 != 3 }.map(\.element)
        return (colour.max() ?? 0) - (colour.min() ?? 0) < 12
    }

    static func rect(from text: String?) -> CGRect? {
        guard let parts = text?.split(separator: ",").compactMap({ Double($0) }), parts.count == 4 else { return nil }
        return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    private func ensureScreenAccess() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        // The first call makes macOS show its own prompt; later calls do nothing, so explain.
        CGRequestScreenCaptureAccess()
        let alert = NSAlert()
        alert.messageText = "TextGrabber needs Screen Recording permission"
        alert.informativeText = "Turn on TextGrabber under System Settings → Privacy & Security → Screen & System Audio Recording, then quit and reopen TextGrabber."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        return false
    }

    // MARK: Other sources

    func recogniseClipboard() {
        guard !isBusy else { return }
        let pasteboard = NSPasteboard.general
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            recogniseFiles(urls)
        } else if let image = NSImage(pasteboard: pasteboard)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            recognise([image], kind: .text(nil))
        } else {
            output.fail("No image on the clipboard", detail: nil)
        }
    }

    func chooseFiles() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .pdf]
        panel.allowsMultipleSelection = true
        panel.message = "Choose images or PDFs to read text from"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { recogniseFiles(panel.urls) }
    }

    func recogniseFiles(_ urls: [URL]) {
        var images: [CGImage] = []
        for url in urls {
            do {
                images += try Recognizer.loadImages(from: url)
            } catch {
                output.fail("Could not read \(url.lastPathComponent)", detail: error.localizedDescription)
                return
            }
        }
        recognise(images, kind: .text(nil))
    }

    // MARK: Recognition

    private func recognise(_ images: [CGImage], kind: CaptureKind, screenRect: CGRect? = nil, probe: Bool = false,
                           switches: CaptureSwitches? = nil) {
        isBusy = true
        if !probe { output.showProgressIfSlow() }
        DispatchQueue.global(qos: .userInitiated).async {
            switch kind {
            case .barcode:
                let codes = images.flatMap { (try? Recognizer.readCodes(in: $0)) ?? [] }
                DispatchQueue.main.async {
                    self.isBusy = false
                    let text = CodeTriage.codesText(codes)
                    self.output.deliver(text, kind: .barcode, picture: images.first,
                                        codes: codes.isEmpty ? nil : CodeOffer(choice: .codesOnly, codes: codes, textOnly: "", codesOnly: text),
                                        switches: switches)
                }
            case .scrolling:
                // Started from the selection instead (see captureScreen); a file or clipboard image is read normally.
                DispatchQueue.main.async { self.isBusy = false }
                self.recognise(images, kind: .text(nil), screenRect: screenRect, probe: probe, switches: switches)
            case .text(let override):
                var options = Prefs.recognitionOptions(lineMode: override)
                // One picture (a screen area, the clipboard, an image file): it may be about a QR code or barcode.
                options.readCodes = images.count == 1 && Prefs.bool(Prefs.Key.readCodes)
                var pages: [[TextFragment]] = []
                var structures: [DocumentStructure?] = []
                var codes: [FoundCode] = []
                var failure: Error?
                var exactLines = 0
                var report = ""
                if probe, let image = images.first {
                    report += "image: \(image.width)×\(image.height) px, \(Self.looksBlank(image) ? "BLANK (one flat colour: the app may lack Screen Recording access)" : "has content")\n"
                }
                for image in images {
                    do {
                        let result = try Recognizer.readFragments(in: image, options: options)
                        pages.append(result.fragments)
                        structures.append(result.structure)
                        codes += result.codes
                    } catch {
                        failure = error
                        report += "recognition error: \(error.localizedDescription) (\((error as NSError).domain) \((error as NSError).code))\n"
                    }
                }
                // A screen capture of a real window: swap in the app's own text where it lines up (emoji, symbols).
                if let screenRect, pages.count == 1, Prefs.bool(Prefs.Key.exactText) {
                    let refined = AccessibilityText.refine(pages[0], capturedFrom: screenRect)
                    pages[0] = refined.fragments
                    exactLines = refined.replaced
                    report += refined.report
                }
                DispatchQueue.main.async {
                    self.isBusy = false
                    // Layout and the code decision use the spelling dictionary, which belongs on the main thread.
                    var decision: CodeTriage.Decision?
                    if !codes.isEmpty, pages.count == 1 {
                        let decided = CodeTriage(isWord: Dictionary.isWholeWord).decide(fragments: pages[0], codes: codes)
                        pages[0] = decided.fragments
                        report += decided.report
                        decision = decided
                    }
                    let structured = StructuredText(zip(pages, structures).flatMap { page, structure in
                        Recognizer.compose(page, structure: structure, options: options).blocks
                    })
                    var text = structured.render(OutputFormat.format, tables: OutputFormat.tableStyle)
                    var offer: CodeOffer?
                    var result = CaptureResult(pages: pages, structures: structures, options: options, kind: .text)
                    if let decision {
                        let textOnly = text
                        text = CodeTriage.clipboard(text: textOnly, decision: decision)
                        offer = CodeOffer(choice: decision.choice, codes: codes, textOnly: textOnly,
                                          codesOnly: CodeTriage.codesText(codes))
                        if decision.choice == .codesOnly {
                            result = .fixed(text, kind: .barcode)
                        } else {
                            result.appendix = CodeTriage.codesText(CodeTriage.codes(notIn: textOnly, codes))
                        }
                    }
                    if let structure = structures.first ?? nil {
                        report += "document structure: \(structure.paragraphs.count) paragraphs, \(structure.tables.count) tables\n"
                    }
                    if !report.isEmpty || probe || decision != nil {
                        report += "lines recognised: \(pages.reduce(0) { $0 + $1.count })\n"
                        AccessibilityText.writeLog(report + "\ntext delivered (\(options.lineMode.rawValue)):\n" + text + "\n")
                    }
                    if probe { return }
                    if text.isEmpty, let failure {
                        self.output.fail("Text recognition failed", detail: failure.localizedDescription)
                    } else {
                        self.output.deliver(text, kind: decision?.choice == .codesOnly ? .barcode : .text,
                                            note: exactLines > 0 ? "exact text from the app" : self.accessHint(screenRect),
                                            result: result, picture: images.first, codes: offer,
                                            switches: switches ?? .settings(lineMode: options.lineMode))
                    }
                }
            }
        }
    }
}
