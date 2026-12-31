import AppKit
import ClipFlowKit
import SwiftUI
@testable import ClipFlow

// Opt-in, interactive benchmark. Measures main-run-loop delivery, not GPU presentation.
@available(macOS 14, *)
@MainActor
final class FrameProbe: NSObject {
    var times: [Double] = []
    var ticks: [Double] = []
    var step: (Int) -> Void = { _ in }

    @objc func tick(_ link: CADisplayLink) {
        times.append(CACurrentMediaTime())
        ticks.append(link.timestamp)
        step(times.count)
    }

    func sample(window: NSWindow, name: String, step: @escaping (Int) -> Void) async throws {
        self.step = step
        times.removeAll(keepingCapacity: true)
        ticks.removeAll(keepingCapacity: true)
        let link = window.displayLink(target: self, selector: #selector(tick))
        let hz = Float(window.screen?.maximumFramesPerSecond ?? 60)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        let deadline = Date().addingTimeInterval(6)
        while times.count < 181 && Date() < deadline {
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        link.invalidate()
        guard times.count >= 181, window.occlusionState.contains(.visible) else {
            print("\(name) 采样不足或面板不可见，请在亮屏时复测")
            return
        }
        let intervals = zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }.sorted()
        let budget = 1000 / Double(window.screen?.maximumFramesPerSecond ?? 60)
        let gaps = zip(ticks.dropFirst(), ticks).filter { ($0 - $1) * 1000 > budget * 1.5 }.count
        print(String(format: "%@ n=%d mean=%.2fms p95=%.2fms max=%.2fms >1.5T=%d tickGaps=%d",
                     name, intervals.count, intervals.reduce(0, +) / Double(intervals.count),
                     intervals[Int(Double(intervals.count - 1) * 0.95)], intervals.last!,
                     intervals.filter { $0 > budget * 1.5 }.count, gaps))
    }
}

@available(macOS 14, *)
@MainActor
func benchmark() async throws {
    let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "测量显示刷新间隔")
    defer { ProcessInfo.processInfo.endActivity(activity) }
    let suite = "ClipFlowMotionBenchmark.\(UUID())"
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    let defaults = UserDefaults(suiteName: suite)!
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    let store = try SQLiteClipStore(baseDirectory: directory)
    let body = String(repeating: "SwiftUI 0123456789 测试长文本，切换时保持输入响应。\n", count: 3000)
    for i in 0..<150 {
        let title = "本地测试记录 \(i)"
        _ = try store.insert(CapturedClip(kind: .text, category: .text, sourceAppName: "Motion",
            sourceBundleID: suite, copiedAt: Date(timeIntervalSince1970: Double(i)), title: title,
            fullText: i >= 138 ? title + body : title, meta: [], contentHash: ClipClassifier.hash(Data(title.utf8))))
    }
    let model = AppModel(preferences: PreferencesStore(defaults: defaults),
                         credentialStore: CredentialStore(service: suite), store: store)
    try model.clipboard.load()
    model.clipboard.normalizeHistorySelection()
    let window = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
    window.level = .floating
    window.hidesOnDeactivate = false
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    window.animationBehavior = .none
    defer { window.orderOut(nil) }
    let probe = FrameProbe()
    print("Hz=\(NSScreen.main?.maximumFramesPerSecond ?? 0) rows=150 longChars=\(body.count)")
    for (width, scheme) in [(520, ColorScheme.light), (948, .dark), (1200, .light)] {
        let view = NSHostingView(rootView: ClipboardPage(app: model, phase: .ready)
            .environment(\.colorScheme, scheme))
        view.wantsLayer = true
        view.sizingOptions = []
        window.contentView = view
        window.setContentSize(NSSize(width: width, height: 540))
        window.center()
        window.orderFrontRegardless()
        try await Task.sleep(nanoseconds: 550_000_000)
        print("visible=\(window.occlusionState.contains(.visible)) width=\(view.bounds.width)")
        if width == 520 { try await probe.sample(window: window, name: "idle") { _ in } }
        try await probe.sample(window: window, name: "\(width) \(scheme) reduced=\(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)") { frame in
            if frame.isMultiple(of: 6) {
                model.clipboard.selectedID = model.clipboard.items[(frame / 6) % 12].id
            }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
Task { @MainActor in
    do {
        if #available(macOS 14, *) { try await benchmark() }
        else { print("显示刷新采样需要 macOS 14 或更高版本") }
        exit(0)
    } catch {
        print("测量失败，\(error)")
        exit(1)
    }
}
app.run()
