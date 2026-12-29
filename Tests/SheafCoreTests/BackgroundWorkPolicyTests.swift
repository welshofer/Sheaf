import Testing
@testable import SheafCore

@Test func backgroundWorkDefersUntilEveryPressureClears() {
    var inputs = BackgroundWorkInputs()
    #expect(inputs.deferral == nil)
    inputs.thermal = .fair
    #expect(inputs.deferral == nil)
    inputs.pdfInteraction = true
    #expect(inputs.deferral == .reading)
    inputs.lowPower = true
    #expect(inputs.deferral == .lowPower)
    inputs.memoryPressure = true
    #expect(inputs.deferral == .memoryPressure)
    inputs.thermal = .serious
    #expect(inputs.deferral == .thermal)
    inputs.thermal = .critical
    #expect(inputs.deferral == .thermal)
    inputs.thermal = .nominal; inputs.memoryPressure = false; inputs.lowPower = false
    #expect(inputs.deferral == .reading)
    inputs.pdfInteraction = false
    #expect(inputs.deferral == nil)
}
