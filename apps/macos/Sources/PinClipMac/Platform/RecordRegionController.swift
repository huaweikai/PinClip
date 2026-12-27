import AppKit
import Carbon

/// Pure-AppKit floating Region Recording HUD for the built-in short-lived `pinclip-recorder` helper.
/// Uses two lightweight borderless NSPanels:
/// - `framePanel`: click-through border drawn 3pt outside the captured screen rect (never captured in video)
/// - `controlPanel`: compact interactive floating pill for MP4/GIF, FPS, resolution cap, cursor toggle, Start, Timer, Stop, and Cancel.
final class RecordRegionController {
    private static let resolutionCaps: [UInt32] = [0, 1920, 1280] // Original, 1080p, 720p

    private let client: PinClipClient
    private let locale: ThemeLocaleService
    private let screenFrame: NSRect
    private let appKitRect: NSRect
    private let quartzRect: CGRect
    private let backingScale: CGFloat
    private let onFinished: (RecorderFinishResult, NSRect) -> Void
    private let onFailed: (String, NSRect) -> Void
    private let onClose: () -> Void

    private let framePanel: NSPanel
    private let frameBorderView: NSView
    private let controlPanel: NSPanel

    private let readyRow = NSView()
    private let mp4Button = NSButton()
    private let gifButton = NSButton()
    private let fpsButton = NSButton()
    private let resButton = NSButton()
    private let cursorButton = NSButton()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let startButton = NSButton()
    private let cancelReadyButton = NSButton()

    private let recRow = NSView()
    private let recDot = NSView()
    private let timerLabel = NSTextField(labelWithString: "00:00")
    private let formatBadge = NSTextField(labelWithString: "MP4 · 30fps")
    private let stopButton = NSButton()
    private let cancelRecButton = NSButton()

    private var selectedFormat: String = "mp4"
    private var mp4Fps: UInt32 = 30
    private var gifFps: UInt32 = 15
    private var resIndex: Int = 0
    private var showCursor: Bool = true
    private var isRecording = false
    private var isBusy = false
    private var didClose = false
    private var startDate: Date?
    private var tickTimer: Timer?
    private var dotDim = false
    private var keyMonitor: Any?

    private var currentFps: UInt32 {
        selectedFormat == "gif" ? gifFps : mp4Fps
    }

    private var currentMaxEdge: UInt32? {
        let cap = Self.resolutionCaps[resIndex]
        return cap == 0 ? nil : cap
    }

    init(
        client: PinClipClient,
        locale: ThemeLocaleService,
        screenFrame: NSRect,
        appKitRect: NSRect,
        quartzRect: CGRect,
        backingScale: CGFloat,
        onFinished: @escaping (RecorderFinishResult, NSRect) -> Void,
        onFailed: @escaping (String, NSRect) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.client = client
        self.locale = locale
        self.screenFrame = screenFrame
        self.appKitRect = appKitRect
        self.quartzRect = quartzRect
        self.backingScale = max(1.0, backingScale)
        self.onFinished = onFinished
        self.onFailed = onFailed
        self.onClose = onClose

        // 1. Click-through recording region frame drawn 3pt OUTSIDE the capture rect
        let pad: CGFloat = 3
        let outerRect = appKitRect.insetBy(dx: -pad, dy: -pad)
        let fPanel = NSPanel(
            contentRect: outerRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        fPanel.level = .floating
        fPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        fPanel.backgroundColor = .clear
        fPanel.isOpaque = false
        fPanel.hasShadow = false
        fPanel.ignoresMouseEvents = true

        let borderView = NSView(frame: NSRect(origin: .zero, size: outerRect.size))
        borderView.wantsLayer = true
        borderView.layer?.borderWidth = 2
        borderView.layer?.cornerRadius = 3
        borderView.layer?.borderColor = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1).cgColor
        fPanel.contentView = borderView
        self.framePanel = fPanel
        self.frameBorderView = borderView

        // 2. Floating interactive control pill
        let readyWidth: CGFloat = 508
        let cPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: readyWidth, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cPanel.level = .statusBar
        cPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        cPanel.backgroundColor = .clear
        cPanel.isOpaque = false
        cPanel.hasShadow = true
        self.controlPanel = cPanel

        setupControlBar(readyWidth: readyWidth)
        updateOptionsUI()
        positionControlPanel(width: readyWidth)
    }

    deinit {
        closeAndCleanup(cancelIfRecording: true)
    }

    func show() {
        framePanel.orderFrontRegardless()
        controlPanel.orderFrontRegardless()
        installKeyMonitor()
    }

    func closeAndCleanup(cancelIfRecording: Bool = true) {
        guard !didClose else { return }
        didClose = true
        tickTimer?.invalidate()
        tickTimer = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if cancelIfRecording && isRecording {
            isRecording = false
            client.cancelRecorder()
        }
        framePanel.orderOut(nil)
        controlPanel.orderOut(nil)
        framePanel.close()
        controlPanel.close()
        onClose()
    }

    private func setupControlBar(readyWidth: CGFloat) {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: readyWidth, height: 38))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor(srgbRed: 0.078, green: 0.094, blue: 0.129, alpha: 0.93).cgColor
        host.layer?.cornerRadius = 10
        host.layer?.cornerCurve = .continuous
        host.layer?.borderWidth = 1
        host.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        controlPanel.contentView = host

        // Ready row
        readyRow.frame = host.bounds
        readyRow.autoresizingMask = [.width, .height]
        host.addSubview(readyRow)

        let fmtTrack = NSView(frame: NSRect(x: 8, y: 6, width: 84, height: 26))
        fmtTrack.wantsLayer = true
        fmtTrack.layer?.cornerRadius = 6
        fmtTrack.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
        readyRow.addSubview(fmtTrack)

        configureChip(mp4Button, title: locale.str(L10n.Record.formatMp4), frame: NSRect(x: 2, y: 2, width: 40, height: 22), action: #selector(tapMp4))
        configureChip(gifButton, title: locale.str(L10n.Record.formatGif), frame: NSRect(x: 42, y: 2, width: 40, height: 22), action: #selector(tapGif))
        fmtTrack.addSubview(mp4Button)
        fmtTrack.addSubview(gifButton)

        configureOptionPill(fpsButton, frame: NSRect(x: 98, y: 6, width: 52, height: 26), tooltip: locale.str(L10n.Record.fpsTooltip), action: #selector(tapFps))
        readyRow.addSubview(fpsButton)

        configureOptionPill(resButton, frame: NSRect(x: 156, y: 6, width: 58, height: 26), tooltip: locale.str(L10n.Record.resTooltip), action: #selector(tapResolution))
        readyRow.addSubview(resButton)

        configureOptionPill(cursorButton, frame: NSRect(x: 220, y: 6, width: 72, height: 26), tooltip: locale.str(L10n.Record.cursorTooltip), action: #selector(tapCursor))
        cursorButton.image = NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: nil)
        cursorButton.imagePosition = .imageLeading
        cursorButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        readyRow.addSubview(cursorButton)

        sizeLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        sizeLabel.textColor = NSColor.white.withAlphaComponent(0.68)
        sizeLabel.alignment = .center
        sizeLabel.frame = NSRect(x: 298, y: 11, width: 78, height: 16)
        readyRow.addSubview(sizeLabel)

        configurePrimaryRed(startButton, title: "● \(locale.str(L10n.Record.start))", frame: NSRect(x: 382, y: 6, width: 92, height: 26), action: #selector(tapStart))
        readyRow.addSubview(startButton)

        configureCloseIcon(cancelReadyButton, frame: NSRect(x: 478, y: 6, width: 24, height: 26), action: #selector(tapCancel))
        readyRow.addSubview(cancelReadyButton)

        // Recording row
        recRow.frame = NSRect(x: 0, y: 0, width: 292, height: 38)
        recRow.isHidden = true
        host.addSubview(recRow)

        recDot.frame = NSRect(x: 12, y: 15, width: 8, height: 8)
        recDot.wantsLayer = true
        recDot.layer?.cornerRadius = 4
        recDot.layer?.backgroundColor = NSColor.systemRed.cgColor
        recRow.addSubview(recDot)

        timerLabel.font = .monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        timerLabel.textColor = .white
        timerLabel.frame = NSRect(x: 26, y: 10, width: 48, height: 18)
        recRow.addSubview(timerLabel)

        formatBadge.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
        formatBadge.textColor = NSColor.white.withAlphaComponent(0.88)
        formatBadge.alignment = .center
        formatBadge.wantsLayer = true
        formatBadge.layer?.cornerRadius = 4
        formatBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        formatBadge.frame = NSRect(x: 78, y: 10, width: 78, height: 18)
        recRow.addSubview(formatBadge)

        configurePrimaryRed(stopButton, title: "■ \(locale.str(L10n.Record.stop))", frame: NSRect(x: 164, y: 6, width: 92, height: 26), action: #selector(tapStop))
        recRow.addSubview(stopButton)

        configureCloseIcon(cancelRecButton, frame: NSRect(x: 262, y: 6, width: 24, height: 26), action: #selector(tapCancel))
        recRow.addSubview(cancelRecButton)
    }

    private func configureChip(_ btn: NSButton, title: String, frame: NSRect, action: Selector) {
        btn.frame = frame
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 5
        btn.title = title
        btn.font = .systemFont(ofSize: 11, weight: .semibold)
        btn.target = self
        btn.action = action
    }

    private func configureOptionPill(_ btn: NSButton, frame: NSRect, tooltip: String, action: Selector) {
        btn.frame = frame
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
        btn.toolTip = tooltip
        btn.target = self
        btn.action = action
    }

    private func configurePrimaryRed(_ btn: NSButton, title: String, frame: NSRect, action: Selector) {
        btn.frame = frame
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.layer?.backgroundColor = NSColor(srgbRed: 0.937, green: 0.267, blue: 0.267, alpha: 1).cgColor
        btn.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)]
        )
        btn.target = self
        btn.action = action
    }

    private func configureCloseIcon(_ btn: NSButton, frame: NSRect, action: Selector) {
        btn.frame = frame
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        btn.contentTintColor = NSColor.white.withAlphaComponent(0.75)
        btn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        btn.toolTip = locale.str(L10n.Record.cancel)
        btn.target = self
        btn.action = action
    }

    private func computePreviewDimensions() -> (Int, Int) {
        let sw = max(16, Int(round(quartzRect.width * backingScale)) & ~1)
        let sh = max(16, Int(round(quartzRect.height * backingScale)) & ~1)
        let isGif = (selectedFormat == "gif")
        let cap: Int?
        if let edge = currentMaxEdge {
            cap = isGif ? min(Int(edge), 1280) : Int(edge)
        } else if isGif {
            cap = 1080
        } else {
            cap = nil
        }
        guard let limit = cap else { return (sw, sh) }
        let longEdge = max(sw, sh)
        guard longEdge > limit else { return (sw, sh) }
        let ratio = Double(limit) / Double(longEdge)
        let ow = max(16, Int(round(Double(sw) * ratio)) & ~1)
        let oh = max(16, Int(round(Double(sh) * ratio)) & ~1)
        return (ow, oh)
    }

    private func updateOptionsUI() {
        let isMp4 = (selectedFormat == "mp4")
        let activeBg = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1).cgColor
        mp4Button.layer?.backgroundColor = isMp4 ? activeBg : NSColor.clear.cgColor
        gifButton.layer?.backgroundColor = !isMp4 ? activeBg : NSColor.clear.cgColor
        mp4Button.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Record.formatMp4),
            attributes: [.foregroundColor: isMp4 ? NSColor.white : NSColor.white.withAlphaComponent(0.75), .font: NSFont.systemFont(ofSize: 11, weight: .semibold)]
        )
        gifButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Record.formatGif),
            attributes: [.foregroundColor: !isMp4 ? NSColor.white : NSColor.white.withAlphaComponent(0.75), .font: NSFont.systemFont(ofSize: 11, weight: .semibold)]
        )

        fpsButton.attributedTitle = NSAttributedString(
            string: "\(currentFps)fps",
            attributes: [.foregroundColor: NSColor.white.withAlphaComponent(0.92), .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)]
        )

        let resTitle: String
        switch resIndex {
        case 1: resTitle = locale.str(L10n.Record.res1080p)
        case 2: resTitle = locale.str(L10n.Record.res720p)
        default: resTitle = locale.str(L10n.Record.resOriginal)
        }
        resButton.attributedTitle = NSAttributedString(
            string: resTitle,
            attributes: [.foregroundColor: NSColor.white.withAlphaComponent(0.92), .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold)]
        )

        cursorButton.layer?.backgroundColor = showCursor
            ? NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 0.35).cgColor
            : NSColor.white.withAlphaComponent(0.11).cgColor
        cursorButton.contentTintColor = showCursor ? .white : NSColor.white.withAlphaComponent(0.55)
        cursorButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Record.cursorOn),
            attributes: [.foregroundColor: showCursor ? NSColor.white : NSColor.white.withAlphaComponent(0.55), .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold)]
        )

        let (pw, ph) = computePreviewDimensions()
        sizeLabel.stringValue = "\(pw)×\(ph)"

        let fmtStr = isMp4 ? locale.str(L10n.Record.formatMp4) : locale.str(L10n.Record.formatGif)
        formatBadge.stringValue = "\(fmtStr) · \(currentFps)fps"
    }

    private func positionControlPanel(width: CGFloat) {
        let height: CGFloat = 38
        var x = round(appKitRect.midX - width / 2)
        x = min(max(screenFrame.minX + 8, x), max(screenFrame.minX + 8, screenFrame.maxX - width - 8))

        let y: CGFloat
        if appKitRect.minY - 12 - height >= screenFrame.minY + 8 {
            y = appKitRect.minY - 12 - height
        } else if appKitRect.maxY + 12 + height <= screenFrame.maxY - 8 {
            y = appKitRect.maxY + 12
        } else {
            y = screenFrame.maxY - height - 16
        }

        controlPanel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.isBusy else { return event }
            switch Int(event.keyCode) {
            case kVK_Escape:
                self.tapCancel()
                return nil
            case kVK_Return, kVK_Space:
                if !self.isRecording {
                    self.tapStart()
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    @objc private func tapMp4() {
        guard !isRecording && !isBusy else { return }
        selectedFormat = "mp4"
        updateOptionsUI()
    }

    @objc private func tapGif() {
        guard !isRecording && !isBusy else { return }
        selectedFormat = "gif"
        updateOptionsUI()
    }

    @objc private func tapFps() {
        guard !isRecording && !isBusy else { return }
        if selectedFormat == "gif" {
            gifFps = (gifFps == 15) ? 10 : 15
        } else {
            mp4Fps = (mp4Fps == 30) ? 60 : 30
        }
        updateOptionsUI()
    }

    @objc private func tapResolution() {
        guard !isRecording && !isBusy else { return }
        resIndex = (resIndex + 1) % Self.resolutionCaps.count
        updateOptionsUI()
    }

    @objc private func tapCursor() {
        guard !isRecording && !isBusy else { return }
        showCursor.toggle()
        updateOptionsUI()
    }

    private func setReadyControlsEnabled(_ enabled: Bool) {
        startButton.isEnabled = enabled
        mp4Button.isEnabled = enabled
        gifButton.isEnabled = enabled
        fpsButton.isEnabled = enabled
        resButton.isEnabled = enabled
        cursorButton.isEnabled = enabled
    }

    @objc private func tapStart() {
        guard !isRecording && !isBusy else { return }
        isBusy = true
        setReadyControlsEnabled(false)
        let fmt = selectedFormat
        let fps = currentFps
        let maxEdge = currentMaxEdge
        let cursor = showCursor
        let scale = Double(backingScale)
        let x = Int32(round(quartzRect.minX * backingScale))
        let y = Int32(round(quartzRect.minY * backingScale))
        let w = UInt32(max(16, Int(round(quartzRect.width * backingScale))))
        let h = UInt32(max(16, Int(round(quartzRect.height * backingScale))))
        let clientRef = client

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result {
                try clientRef.startRecorder(
                    x: x,
                    y: y,
                    width: w,
                    height: h,
                    format: fmt,
                    fps: fps,
                    scale: scale,
                    maxEdge: maxEdge,
                    showCursor: cursor
                )
            }
            DispatchQueue.main.async {
                guard let self, !self.didClose else { return }
                self.isBusy = false
                self.setReadyControlsEnabled(true)
                switch outcome {
                case .success:
                    self.isRecording = true
                    self.startDate = Date()
                    self.timerLabel.stringValue = "00:00"
                    self.frameBorderView.layer?.borderColor = NSColor.systemRed.cgColor
                    self.readyRow.isHidden = true
                    self.recRow.isHidden = false
                    self.positionControlPanel(width: 292)
                    self.startTickTimer()
                case .failure(let error):
                    let msg = error.localizedDescription
                    let frame = self.screenFrame
                    self.closeAndCleanup(cancelIfRecording: false)
                    self.onFailed(msg, frame)
                }
            }
        }
    }

    @objc private func tapStop() {
        guard isRecording && !isBusy else { return }
        isBusy = true
        tickTimer?.invalidate()
        tickTimer = nil
        stopButton.isEnabled = false
        cancelRecButton.isEnabled = false
        stopButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Record.saving),
            attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 11, weight: .semibold)]
        )
        let clientRef = client
        let frame = screenFrame

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result { try clientRef.stopRecorder() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRecording = false
                self.isBusy = false
                self.closeAndCleanup(cancelIfRecording: false)
                switch outcome {
                case .success(let res):
                    self.onFinished(res, frame)
                case .failure(let error):
                    self.onFailed(error.localizedDescription, frame)
                }
            }
        }
    }

    @objc private func tapCancel() {
        guard !isBusy else { return }
        closeAndCleanup(cancelIfRecording: true)
    }

    private func startTickTimer() {
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, self.isRecording, let started = self.startDate else { return }
            let sec = max(0, Int(Date().timeIntervalSince(started)))
            self.timerLabel.stringValue = String(format: "%02d:%02d", sec / 60, sec % 60)
            self.dotDim.toggle()
            self.recDot.alphaValue = self.dotDim ? 0.35 : 1.0
        }
    }
}
