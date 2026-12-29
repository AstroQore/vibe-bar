#if DEBUG
import AppKit
import SwiftUI
import VibeBarCore

/// Invented shared totals for demo captures, and an off-screen renderer for
/// them: `VIBEBAR_DEMO_SHARED=<state>` lays a state over any scenario of
/// `DeviceSyncDemo`, and `VIBEBAR_DEMO_RENDER=<dir>` writes the views that
/// show it as PNG files and quits. No window reaches the screen. The state
/// cannot exist in a release build, where the service is unavailable.
@MainActor
enum SharedUsageDemo {
    enum Look: String {
        case off, preparing, current, here, away, removed, lost, conflict, storage, update, failed, question, elsewhere
        case busy, price, loss, incomplete, unreadable, lostPeriods
        case following, optedOut, asleep, left, noUsage, refused, waiting, samePrice, partialPrice, importing, reconfirm, fallback
        case fallbackUnread, stuck, stuckElsewhere, offSharing, leftUnnamed
    }

    static let look: Look? = {
        guard DemoMode.isEnabled else { return nil }
        return ProcessInfo.processInfo.environment["VIBEBAR_DEMO_SHARED"].flatMap(Look.init)
    }()

    private static func id(_ number: Int) -> String { "a\(number)c4e8d0-0000-4000-8000-00000000000\(number)" }
    private static let build = "s-demo-build", gpu = "s-demo-gpu"

    private static let stuckQuestion = SharedUsageState.Question.demo(
        subject: build, writer: id(4), from: Int64(Date().timeIntervalSince1970) - 8 * 86_400, kind: .conflict, answerable: false)
    static let stuck: Set<SharedUsageState.Question.ID> = [stuckQuestion.id]

    static var state: SharedUsageState? {
        guard let look else { return nil }
        let recent = Date().addingTimeInterval(-190), old = Date().addingTimeInterval(-3 * 86_400 - 60)
        let machines: [SharedUsageState.Machine] = [
            .demo(id: build, name: "build-01", importer: id(1), sharing: look == .current ? .localOnly : .sharing),
            .demo(id: gpu, name: "gpu-box", sharing: .localOnly),
        ]
        func remote(_ badge: SharedUsageState.Badge, at date: Date?, notice: SharedUsageState.Notice? = nil,
                    history: [String: SharedUsageState.History] = [:], following: Bool = false,
                    waitingFor: String? = nil, fallback: SharedUsageState.FallbackReason? = nil) -> SharedUsageState {
            .demo(publisher: id(3), name: "Office Mac mini", local: id(1), generatedAt: date, badge: badge,
                  notice: notice, machines: machines, history: history, following: following, waitingFor: waitingFor, fallback: fallback)
        }
        func here(_ badge: SharedUsageState.Badge, at date: Date?, notice: SharedUsageState.Notice? = nil,
                  questions: [SharedUsageState.Question] = []) -> SharedUsageState {
            .demo(publisher: id(1), name: "Studio Mac", isPublisher: true, local: id(1), generatedAt: date, badge: badge,
                  notice: notice, machines: machines, questions: questions)
        }
        return switch look {
        case .off, .noUsage: .demo(enabled: false, local: id(1))
        case .optedOut: .demo(enabled: false, publisher: id(3), name: "Office Mac mini", local: id(1))
        case .offSharing: .demo(enabled: false, publisher: id(3), name: "Office Mac mini", local: id(1), machines: [
            .demo(id: build, name: "build-01", importer: id(1), sharing: .sharing),
            .demo(id: gpu, name: "gpu-box", importer: id(3), sharing: .paused)])
        case .left: .demo(enabled: false, local: id(1), badge: .attention, notice: .demo(.removed, .enable))
        case .following: remote(.current, at: recent, following: true)
        case .fallback: remote(.catchingUp, at: old, following: true, fallback: .newerUsage)
        case .fallbackUnread: remote(.catchingUp, at: old, following: true, fallback: .missingEvidence)
        case .stuck: here(.attention, at: recent, notice: .demo(.decision, .answer), questions: [stuckQuestion])
        case .stuckElsewhere:
            .demo(publisher: id(3), name: "Office Mac mini", local: id(1), generatedAt: recent, badge: .attention,
                  notice: .demo(.decision, .waitForOwner(id(3))), machines: machines, questions: [stuckQuestion])
        case .leftUnnamed: .demo(publisher: "b", local: id(1), generatedAt: old, badge: .attention, notice: .demo(.removed, .takeOver))
        case .asleep: remote(.asleep, at: old)
        case .waiting: remote(.catchingUp, at: recent, waitingFor: id(2))
        case .partialPrice: remote(.attention, at: recent, notice: .demo(.price, .reviewPrice), waitingFor: id(2))
        case .samePrice: remote(.attention, at: recent, notice: .demo(.price, .reviewPrice))
        case .importing: remote(.current, at: recent, history: [build: .importing])
        case .reconfirm:
            here(.attention, at: recent, notice: .demo(.decision, .answer), questions: [
                .demo(subject: build, writer: id(4), from: Int64(Date().timeIntervalSince1970) - 8 * 86_400, kind: .confirmAgain)])
        case .preparing: here(.catchingUp, at: nil)
        case .current, .busy, .refused, .lostPeriods: remote(.current, at: recent)
        case .here: here(.current, at: Date())
        case .away: remote(.offline, at: old)
        case .removed: remote(.attention, at: old, notice: .demo(.removed, .takeOver))
        case .lost, .unreadable: remote(.attention, at: nil, notice: .demo(.missingEvidence, .takeOver))
        case .conflict: remote(.attention, at: old, notice: .demo(.conflict, .useLocal))
        case .storage: here(.attention, at: old, notice: .demo(.storage, .retry))
        case .update: remote(.attention, at: old, notice: .demo(.unsupported, .updateApp))
        case .failed: remote(.failed, at: old, notice: .demo(.failure("demo"), .retry))
        case .question:
            here(.attention, at: recent, notice: .demo(.decision, .answer), questions: [
                .demo(subject: build, writer: id(4), from: Int64(Date().timeIntervalSince1970) - 8 * 86_400)])
        case .elsewhere: remote(.attention, at: recent, notice: .demo(.decision, .waitForOwner(id(3))))
        case .price: remote(.attention, at: recent, notice: .demo(.price, .reviewPrice))
        case .loss: remote(.attention, at: nil, notice: .demo(.loss, .reviewLoss))
        case .incomplete: remote(.current, at: recent, history: [build: .missing])
        }
    }

    static var activity: SharedUsageActivity {
        switch look {
        case .busy: .init(running: .takeOver)
        case .price: .init(prompt: .price(UUID(), .demo(previous: 1_284_200_000, proposed: 1_301_750_000,
                                                       effect: 12_100_000, other: 5_450_000)))
        case .refused: .init(failed: .init(.takeOver, .busy))
        case .samePrice: .init(prompt: .price(UUID(), .demo(previous: 1_284_200_000, proposed: 1_284_200_000,
                                                           effect: 12_100_000, other: -12_100_000, daily: true)))
        case .partialPrice: .init(prompt: .price(UUID(), .demo(previous: 1_284_200_000, proposed: 1_301_750_000,
                                                              effect: nil, other: 17_550_000, partial: true)))
        case .loss: .init(prompt: .loss(UUID(), through: "2025-11-25"))
        default: .init()
        }
    }

    static func overview(_ overview: DeviceSyncCostOverview) -> DeviceSyncCostOverview {
        var overview = overview
        if look == .unreadable { overview.unavailableStatus = .recoveryRequired }
        if look == .lostPeriods { overview = overview.demoLosing([.all]) }
        return overview
    }

    // MARK: - Rendering

    static func render(_ environment: AppEnvironment) -> Bool {
        guard DemoMode.isEnabled, let path = ProcessInfo.processInfo.environment["VIBEBAR_DEMO_RENDER"] else { return false }
        let directory = URL(fileURLWithPath: path)
        let model = environment.deviceSync
        let density = Theme.density(for: .regular)
        let wide = Theme.overviewDensity(for: .regular)
        // The lazily built stores publish once on the main actor first.
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            save("settings", 640, environment, directory) { DeviceSyncScopesCard(density: density, model: model) }
            let input = model.sharedSurface.flatMap { surface in
                surface.isOn || !surface.machines.isEmpty ? SharedMachinesInput(surface: surface, machines: surface.machines, activity: model.sharedActivity) { _ in } : nil
            }
            save("linux", 640, environment, directory) {
                if let input {
                    SharedMachinesSection(density: density, input: input) { _ in nil }
                } else {
                    RemoteSettingsSection(density: density, service: environment.remoteProbeService)
                }
            }
            save("overview", 457, environment, directory) { DemoCostCard(density: wide) }
            if let breakdown = OverviewDeviceBreakdown(model.costOverview(tools: []), devices: model.devices) {
                save("devices", 428, environment, directory) {
                    OverviewDeviceBreakdownView(breakdown: breakdown, scope: .constant(.allDevices), shared: model.sharedSurface)
                }
            }
            if let prompt = model.sharedActivity.prompt {
                save("sheet", 488, environment, directory) {
                    SharedUsagePromptSheet(prompt: prompt, waitingFor: model.sharedSurface?.waitingFor, isRunning: false, confirm: {}, cancel: {})
                }
            }
            if look == .current {
                save("consent", 488, environment, directory) { SharedMachineConsentSheet(name: "build-01", timeZoneNote: model.sharedSurface?.machines.first?.timeZoneNote()) {} }
            }
            if look == .question || look == .reconfirm || look == .stuck {
                save("pending", 608, environment, directory) { DeviceSyncAttentionSheet(model: model, open: { _ in }, choose: { _, _ in }) }
            }
            exit(0)
        }
        return true
    }

    /// Controls draw in their active style only in a key window, and this one
    /// never goes on screen.
    private final class KeyLookingWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
    }

    private static func save(_ name: String, _ width: CGFloat, _ environment: AppEnvironment, _ directory: URL,
                             @ViewBuilder _ content: () -> some View) {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let scheme: ColorScheme = dark ? .dark : .light
        let root = content()
            .environmentObject(environment)
            .environmentObject(environment.settingsStore)
            .environmentObject(environment.costService)
            .environment(\.colorScheme, scheme)
            .environment(\.controlActiveState, .key)
            .workbenchPorcelain()
            .padding(14)
            .frame(width: width + 28)
            .fixedSize(horizontal: false, vertical: true)
            .background(WorkbenchPorcelain.windowFill(for: scheme).opacity(1))
        let host = NSHostingView(rootView: root)
        let window = KeyLookingWindow(contentRect: .init(x: 0, y: 0, width: width + 28, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.setContentSize(host.fittingSize)
        for _ in 0..<4 { RunLoop.main.run(until: Date().addingTimeInterval(0.03)); host.layoutSubtreeIfNeeded() }
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * 2),
            pixelsHigh: Int(host.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let file = directory.appendingPathComponent(name + ".png")
        try? bitmap.representation(using: .png, properties: [:])?.write(to: file)
    }
}
#endif
