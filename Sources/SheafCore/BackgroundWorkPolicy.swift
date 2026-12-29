import Foundation

public struct BackgroundWorkInputs: Equatable, Sendable {
    public enum Thermal: Sendable { case nominal, fair, serious, critical }
    public enum Deferral: Sendable {
        case thermal, lowPower, reading, memoryPressure
        public var message: String {
            switch self {
            case .thermal: "Background work paused while this device cools down."
            case .lowPower: "Background work paused for Low Power Mode."
            case .reading: "Background work paused while you use the PDF reader."
            case .memoryPressure: "Background work paused to give this device memory."
            }
        }
    }
    public var thermal: Thermal = .nominal
    public var lowPower = false
    public var pdfInteraction = false
    public var memoryPressure = false
    public init() {}
    public var deferral: Deferral? {
        if thermal == .serious || thermal == .critical { return .thermal }
        if memoryPressure { return .memoryPressure }
        if lowPower { return .lowPower }
        if pdfInteraction { return .reading }
        return nil
    }
}
