import Foundation
import Observation
import SheafCore

/// Main-actor policy shared by the library's jobs and its PDF readers.
@MainActor @Observable
final class BackgroundWorkBudget {
    private(set) var inputs = BackgroundWorkInputs()
    private(set) var applicationBackgrounded = false
    var deferral: BackgroundWorkInputs.Deferral? { inputs.deferral }
    var allowsHeavyWork: Bool { !applicationBackgrounded && deferral == nil }
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var interactions: Set<UUID> = []
    @ObservationIgnored private let pulseID = UUID()
    @ObservationIgnored private var pulseTask: Task<Void, Never>?
    @ObservationIgnored private var memoryTask: Task<Void, Never>?
    @ObservationIgnored private var lastPulse: ContinuousClock.Instant?

    init(monitorsSystem: Bool = true) {
        guard monitorsSystem else { return }
        refreshSystemState()
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshSystemState() }
            })
        }
    }

    private func refreshSystemState() {
        let thermal: BackgroundWorkInputs.Thermal
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .serious
        }
        setSystemState(thermal: thermal, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    func setSystemState(thermal: BackgroundWorkInputs.Thermal, lowPower: Bool) {
        update { $0.thermal = thermal; $0.lowPower = lowPower }
    }

    func setApplicationBackgrounded(_ backgrounded: Bool) {
        guard applicationBackgrounded != backgrounded else { return }
        applicationBackgrounded = backgrounded
        onChange?()
    }

    func setPDFInteraction(_ id: UUID, active: Bool) {
        if active { interactions.insert(id) } else { interactions.remove(id) }
        update { $0.pdfInteraction = !interactions.isEmpty }
    }

    func pulsePDFInteraction() {
        if let lastPulse, lastPulse.duration(to: .now) < .milliseconds(200) { return }
        lastPulse = .now
        pulseTask?.cancel()
        setPDFInteraction(pulseID, active: true)
        pulseTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1_500)) } catch { return }
            guard let self else { return }
            setPDFInteraction(pulseID, active: false)
            pulseTask = nil
        }
    }

    func noteMemoryPressure() {
        memoryTask?.cancel()
        update { $0.memoryPressure = true }
        memoryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.update { $0.memoryPressure = false }
            self?.memoryTask = nil
        }
    }

    private func update(_ mutation: (inout BackgroundWorkInputs) -> Void) {
        let previous = deferral
        mutation(&inputs)
        if previous != deferral { onChange?() }
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        pulseTask?.cancel(); memoryTask?.cancel()
    }
}
