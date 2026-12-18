import AVFoundation
import AVKit
import SwiftUI
import UserNotifications

/// The live readout as a floating window, drawn through Picture in Picture.
///
/// Why this surface exists at all: a widget shows what it read at its last timeline
/// reload, and iOS hands out roughly one reload every 15 to 60 minutes; a live
/// activity can only be updated by the app while the app is running, because push
/// updates need a server and a team certificate. Neither can show a number that
/// moves once a second while you are somewhere else. PiP can: the system keeps the
/// app alive to produce frames, so MiniWatts keeps reading the sensors and paints
/// each reading into the window.
///
/// The price is the audio background mode in `Info.plist` — PiP is built on the
/// media playback stack and will not start without it. Nothing is ever played: the
/// session is `.mixWithOthers` and carries no audio, so music keeps playing.
///
/// Everything here is one process-wide instance, injected from `MiniWattsApp`: the
/// layer PiP draws from has to stay in the window hierarchy for the whole life of
/// the app, and Settings — where the button lives — is a sheet that comes and goes.
@Observable
final class FloatingMeterController {
    private static let showPowerKey = "floatingMeterShowPower"
    private static let showTemperaturesKey = "floatingMeterShowTemperatures"
    private static let layoutKey = "floatingMeterLayout"
    private static let temperatureSelectionKey = "floatingMeterTemperatureSelection"
    private static let narrowStripKey = "floatingMeterNarrowStrip"

    enum Status: Equatable {
        /// No PiP on this device.
        case unsupported
        case idle
        /// The system will not open a window yet — usually because no frame has been
        /// painted into the layer.
        case notReady
        case starting
        case running
        /// The system refused. The message is AVKit's, and is shown as raw detail.
        case failed(String)
    }

    private(set) var status: Status
    /// The system will only open a window once the layer has painted a frame and is
    /// on screen, so the button waits for this.
    private(set) var isReady = false

    var showPower: Bool {
        didSet {
            UserDefaults.standard.set(showPower, forKey: Self.showPowerKey)
            renderLatest()
        }
    }

    var showTemperatures: Bool {
        didSet {
            UserDefaults.standard.set(showTemperatures, forKey: Self.showTemperaturesKey)
            renderLatest()
        }
    }

    var layout: FloatingMeterLayout {
        didSet {
            UserDefaults.standard.set(layout.rawValue, forKey: Self.layoutKey)
            renderLatest()
        }
    }

    var temperatureSelection: FloatingTemperatureSelection {
        didSet {
            UserDefaults.standard.set(temperatureSelection.rawValue,
                                      forKey: Self.temperatureSelectionKey)
            renderLatest()
        }
    }

    /// Narrow strip mode: a tall, slim frame that parks against the left or
    /// right edge in landscape instead of being hidden. A fully hidden PiP
    /// window leaves only iOS's own black edge tab, which never shows the
    /// frame's green/red status colour; a visible strip keeps the colour in
    /// peripheral vision without covering the middle of the game.
    var narrowStripMode: Bool {
        didSet {
            UserDefaults.standard.set(narrowStripMode, forKey: Self.narrowStripKey)
            renderLatest()
        }
    }

    private(set) var latestData: FloatingMeterData?
    /// Whether the heat alert is currently tripped, so the frame can turn red
    /// when the window is pulled back out from the screen edge.
    private(set) var heatAlertActive = false
    /// Whether heat alerting is switched on at all. Off means the frame keeps
    /// its original dark look instead of claiming green = safe.
    private(set) var heatAlertEnabled = true

    var isRunning: Bool { status == .running || status == .starting }
    var hasSelectedContent: Bool { narrowStripMode || showPower || showTemperatures }

    /// The layer PiP draws from, hosted off screen by `RootView`.
    let layer = AVSampleBufferDisplayLayer()

    /// PiP takes the frame's own dimensions as its aspect ratio. The standard
    /// frame renders at 640×360, which gives the four compact temperature
    /// columns enough layout room to keep decimal values on one line. The
    /// narrow strip is 270×600 (9:20): slim enough to park at a landscape
    /// screen edge, but not so extreme an aspect ratio that the system is
    /// likely to clamp it back toward a video shape.
    static let standardFrameSize = CGSize(width: 640, height: 360)
    static let narrowStripFrameSize = CGSize(width: 270, height: 600)

    var frameSize: CGSize {
        narrowStripMode ? Self.narrowStripFrameSize : Self.standardFrameSize
    }

    private var controller: AVPictureInPictureController?
    private var proxy: Proxy?
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var lastFrame = Date.distantPast
    private var hasPainted = false

    init() {
        let defaults = UserDefaults.standard
        showPower = defaults.object(forKey: Self.showPowerKey) as? Bool ?? true
        showTemperatures = defaults.object(forKey: Self.showTemperaturesKey) as? Bool ?? true
        layout = defaults.string(forKey: Self.layoutKey)
            .flatMap(FloatingMeterLayout.init(rawValue:)) ?? .together
        temperatureSelection = defaults.string(forKey: Self.temperatureSelectionKey)
            .flatMap(FloatingTemperatureSelection.init(rawValue:)) ?? .all
        narrowStripMode = defaults.object(forKey: Self.narrowStripKey) as? Bool ?? true
        status = AVPictureInPictureController.isPictureInPictureSupported() ? .idle : .unsupported
        layer.videoGravity = .resizeAspect
    }

    // MARK: Frames

    /// Paints one reading. Called from the one-second tick, which keeps running
    /// while the window is open — that is the whole point of the window.
    ///
    /// Only paints while the window is up, plus the one frame that builds the
    /// controller and gives the layer something to show. A frame is a full
    /// `ImageRenderer` pass on the main thread — 15–20 ms on an iPhone Air — and it
    /// used to be taken on every tick for the life of the app, window or no window:
    /// once a second, on every screen, the main thread stopped to draw a picture
    /// nobody could see (see *Performance* in CLAUDE.md). The layer keeps its last
    /// frame while idle, and `start()` paints a current one before asking.
    ///
    /// The gate is "painted once", not "the system says a window is possible". The
    /// latter was tried first and never came true on a device while the window was
    /// closed, so the frames kept coming exactly as before.
    func render(snapshot: PowerSnapshot,
                thermalState: ProcessInfo.ThermalState,
                temperatureUnit: TemperatureDisplayUnit,
                heatAlertActive: Bool = false,
                heatAlertEnabled: Bool = true) {
        guard status != .unsupported else { return }
        self.heatAlertActive = heatAlertActive
        self.heatAlertEnabled = heatAlertEnabled
        latestData = FloatingMeterData(snapshot: snapshot,
                                       thermalState: thermalState,
                                       temperatureUnit: temperatureUnit)
        guard isRunning || !hasPainted else { return }
        // The tick is already once a second; this only guards against a burst.
        guard Date.now.timeIntervalSince(lastFrame) >= 0.4 else { return }
        lastFrame = .now

        renderLatest()
    }

    private func renderLatest() {
        guard status != .unsupported, let sample = makeSample() else { return }
        let renderer = layer.sampleBufferRenderer
        // A failed renderer stays failed until it is flushed, and then swallows
        // every frame in silence — which looks exactly like a frozen reading.
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
        hasPainted = true

        // Built here rather than in `start()`: `isPictureInPicturePossible` is the
        // controller's own answer, so a controller that only exists once the window
        // has been asked for can never report that the window is available — which
        // left the button disabled forever.
        let possible = makeController()?.isPictureInPicturePossible ?? false
        if possible != isReady { isReady = possible }
        if possible, status == .notReady { status = .idle }
    }

    // MARK: Start and stop

    func start() {
        guard status != .unsupported, hasSelectedContent, !isRunning else { return }
        guard let controller = makeController() else {
            status = .notReady
            return
        }
        // Idle, the layer still holds whatever it painted last, which can be an hour
        // old, and the window opens on that frame.
        renderLatest()
        do {
            let session = AVAudioSession.sharedInstance()
            // Mixed, and silent: PiP needs a playback session to exist, not to be
            // heard. Without `.mixWithOthers` this would stop whatever is playing.
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            status = .failed(error.localizedDescription)
            return
        }
        // Asking anyway when the system says no gets silence — no window, no delegate
        // callback, nothing to report — so that case is answered here instead.
        guard controller.isPictureInPicturePossible else {
            status = .notReady
            return
        }
        status = .starting
        controller.startPictureInPicture()
        // And a start that is accepted but never confirmed would leave the button
        // spinning on `.starting` for the rest of the run.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, status == .starting else { return }
            status = .notReady
        }
    }

    func stop() {
        controller?.stopPictureInPicture()
    }

    private func makeController() -> AVPictureInPictureController? {
        if let controller { return controller }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return nil }
        let proxy = Proxy(owner: self)
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer,
                                                                playbackDelegate: proxy)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = proxy
        controller.requiresLinearPlayback = true
        // Undocumented, and the reason the window is a readout rather than a video
        // player: it drops the play/pause and skip buttons that AVKit otherwise
        // draws over the frame. Guarded by a responds check — if it ever goes away
        // the window still works, with transport controls nobody can use.
        let selector = NSSelectorFromString("setControlsStyle:")
        if controller.responds(to: selector) {
            controller.setValue(1, forKey: "controlsStyle")
        }
        self.controller = controller
        self.proxy = proxy
        return controller
    }

    fileprivate func didStart() {
        status = .running
    }

    fileprivate func didStop() {
        status = .idle
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    fileprivate func didFail(_ error: Error) {
        status = .failed(error.localizedDescription)
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    // MARK: Rendering

    private func makeSample() -> CMSampleBuffer? {
        let renderer = ImageRenderer(content: FloatingMeterTelemetryFrame(
            data: latestData,
            showPower: showPower,
            showTemperatures: showTemperatures,
            layout: layout,
            temperatureSelection: temperatureSelection,
            heatAlertActive: heatAlertActive,
            heatAlertEnabled: heatAlertEnabled,
            narrowStrip: narrowStripMode
        )
        .frame(width: frameSize.width, height: frameSize.height)
        .environment(\.colorScheme, .dark)
        .environment(\.locale, .current))
        renderer.scale = 1
        renderer.isOpaque = true
        guard let image = renderer.cgImage else { return nil }

        let pixels = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        guard let pool = pixelBufferPool(pixels) else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        let drawn = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                              width: image.width,
                              height: image.height,
                              bitsPerComponent: 8,
                              bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                                  | CGBitmapInfo.byteOrder32Little.rawValue)
        drawn?.draw(image, in: CGRect(origin: .zero, size: pixels))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard drawn != nil else { return nil }

        var format: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                           imageBuffer: buffer,
                                                           formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                       imageBuffer: buffer,
                                                       formatDescription: format,
                                                       sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        // There is no timebase driving this layer — one frame a second, each shown
        // the moment it arrives.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let entry = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(entry,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private func pixelBufferPool(_ size: CGSize) -> CVPixelBufferPool? {
        if let pool, poolSize == size { return pool }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Int(size.width),
            kCVPixelBufferHeightKey: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var created: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil,
                                      attributes as CFDictionary, &created) == kCVReturnSuccess,
              let created else { return nil }
        pool = created
        poolSize = size
        return created
    }

    /// AVKit's callbacks are not main-actor annotated, so they cannot be witnessed
    /// by this project's (main-actor by default) methods. They do arrive on the main
    /// thread, hence `assumeIsolated` rather than a hop, which would report a
    /// stopped window a frame late.
    private final class Proxy: NSObject, AVPictureInPictureControllerDelegate,
                               AVPictureInPictureSampleBufferPlaybackDelegate {
        private weak var owner: FloatingMeterController?

        init(owner: FloatingMeterController) {
            self.owner = owner
        }

        nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
            MainActor.assumeIsolated { owner?.didStart() }
        }

        nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
            MainActor.assumeIsolated { owner?.didStop() }
        }

        nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                    failedToStartPictureInPictureWithError error: any Error) {
            MainActor.assumeIsolated { owner?.didFail(error) }
        }

        /// Tapping the window's restore button brings MiniWatts back. There is no
        /// player UI to put back together, so the window just closes.
        nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            completionHandler(true)
        }

        // The window is a readout, not a player: it is always live, never paused,
        // and there is nothing to seek.
        nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                    setPlaying playing: Bool) {}

        nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
            CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
        }

        nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
            false
        }

        nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

        nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                    skipByInterval skipInterval: CMTime,
                                                    completion completionHandler: @escaping () -> Void) {
            completionHandler()
        }

        /// No sound of ours to protect, and silencing another app's would be rude.
        nonisolated func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(_ controller: AVPictureInPictureController) -> Bool {
            false
        }
    }
}

/// Heat alert for landscape gaming: while the floating meter is running (hidden
/// at the screen edge, sampling once a second), watch the battery and SoC
/// temperatures and, when either reaches its warning threshold, post a silent
/// local notification. iOS shows it as a small banner at the top-center of the
/// screen — visible in landscape, gone in a few seconds, nothing over the middle
/// of the game. No sound, no vibration: the authorization request asks for
/// `.alert` only, and the content carries no sound.
///
/// Anti-spam is hysteresis plus a repeat cap: once tripped, the alert re-arms
/// only after the battery falls 2 °C below its threshold and the SoC 5 °C below
/// its own, and while it stays over threshold the banner repeats at most every
/// two minutes, in case the first one was missed mid-game.
@Observable
final class HeatAlertController {
    private static let enabledKey = "heatAlertEnabled"
    private static let batteryThresholdKey = "heatAlertBatteryThreshold"
    private static let socThresholdKey = "heatAlertSoCThreshold"
    private static let repeatInterval: TimeInterval = 120
    private static let batteryHysteresis: Double = 2
    private static let socHysteresis: Double = 5

    static let batteryThresholdRange: ClosedRange<Double> = 35...45
    static let socThresholdRange: ClosedRange<Double> = 70...100

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if !isEnabled { reset() }
        }
    }

    /// Warning thresholds in Celsius, whatever scale the readings are written in.
    var batteryThreshold: Double {
        didSet { UserDefaults.standard.set(batteryThreshold, forKey: Self.batteryThresholdKey) }
    }

    var socThreshold: Double {
        didSet { UserDefaults.standard.set(socThreshold, forKey: Self.socThresholdKey) }
    }

    /// True from the moment a threshold is crossed until both temperatures have
    /// fallen back through their hysteresis bands. Drives the floating meter's
    /// solid red frame (green while normal), so the sliver left visible when
    /// the window is hidden at the screen edge shows the state by colour.
    private(set) var isAlerting = false
    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    private var lastNotificationDate: Date?

    /// Kept alive here because `UNUserNotificationCenter.delegate` is weak.
    /// A separate nonisolated object: this controller is main-actor isolated
    /// (the project's default), and an isolated conformance to the delegate
    /// protocol cannot be handed to the notification center.
    private let presentationDelegate = HeatAlertPresentationDelegate()

    init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        let battery = defaults.double(forKey: Self.batteryThresholdKey)
        batteryThreshold = battery > 0
            ? min(max(battery, Self.batteryThresholdRange.lowerBound),
                  Self.batteryThresholdRange.upperBound)
            : 40
        let soc = defaults.double(forKey: Self.socThresholdKey)
        socThreshold = soc > 0
            ? min(max(soc, Self.socThresholdRange.lowerBound),
                  Self.socThresholdRange.upperBound)
            : 85
        // Without a delegate, iOS swallows the banner while MiniWatts itself is
        // in front — which is exactly where the threshold gets tested.
        UNUserNotificationCenter.current().delegate = presentationDelegate
        refreshAuthorizationStatus()
    }

    /// Asks for banner permission only — no sound, no badge — so the alert stays
    /// silent. Safe to call repeatedly: once decided, iOS answers from the
    /// existing setting without showing a prompt again.
    func requestAuthorization() {
        Task {
            _ = try? await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert])
            refreshAuthorizationStatus()
        }
    }

    func refreshAuthorizationStatus() {
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            authorizationStatus = settings.authorizationStatus
        }
    }

    /// One tick's reading. Only while the floating meter is running: that is the
    /// gaming case, and it is also the only time the tick survives off screen.
    func evaluate(_ snapshot: PowerSnapshot, isFloatingMeterRunning: Bool) {
        guard isEnabled, isFloatingMeterRunning else {
            if !isEnabled { reset() }
            return
        }

        let battery = snapshot.batteryTemperature
        let soc = snapshot.socTemperature
        let batteryOver = battery.map { $0 >= batteryThreshold } ?? false
        let socOver = soc.map { $0 >= socThreshold } ?? false

        if batteryOver || socOver {
            isAlerting = true
            let due = lastNotificationDate.map {
                snapshot.date.timeIntervalSince($0) >= Self.repeatInterval
            } ?? true
            if due {
                lastNotificationDate = snapshot.date
                postNotification(battery: batteryOver ? battery : nil,
                                 soc: socOver ? soc : nil)
            }
            return
        }

        // Re-arm only once both readings are back under their hysteresis bands.
        // A missing sensor counts as cooled: the other reading is the one that
        // tripped the alert, and it has to come down either way.
        let batteryCooled = battery.map { $0 < batteryThreshold - Self.batteryHysteresis } ?? true
        let socCooled = soc.map { $0 < socThreshold - Self.socHysteresis } ?? true
        if batteryCooled && socCooled {
            reset()
        }
    }

    private func reset() {
        isAlerting = false
        lastNotificationDate = nil
    }

    private func postNotification(battery: Double?, soc: Double?) {
        var parts: [String] = []
        if let battery {
            parts.append("电池已到 \(Self.formatted(battery))°C")
        }
        if let soc {
            parts.append("SoC 已到 \(Self.formatted(soc))°C")
        }
        guard !parts.isEmpty else { return }

        let content = UNMutableNotificationContent()
        content.title = "温度预警"
        content.body = parts.joined(separator: "，") + "，停下来散热"
        // Silent on purpose: no sound is set, and `.active` is the plain banner
        // level — no time-sensitive entitlement, so free-Apple-ID signing is
        // unaffected.
        content.interruptionLevel = .active
        content.threadIdentifier = "heat-alert"

        let request = UNNotificationRequest(identifier: "heat-alert-\(UUID().uuidString)",
                                            content: content,
                                            trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private static func formatted(_ celsius: Double) -> String {
        celsius.formatted(.number.precision(.fractionLength(1)).grouping(.never))
    }
}

/// Presents the heat-alert banner even while MiniWatts itself is in front.
/// Nonisolated and stateless, so it can be the notification center's delegate
/// without dragging the main-actor-isolated controller into that conformance.
nonisolated final class HeatAlertPresentationDelegate: NSObject,
    UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner]
    }
}
