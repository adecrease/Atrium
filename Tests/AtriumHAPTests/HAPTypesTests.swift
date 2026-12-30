import Foundation
import Testing
@testable import AtriumHAP

@Suite("HAPTypes")
struct HAPTypesTests {
    @Test("Validates spec-compliant HAP setup codes and rejects forbidden PINs")
    func validatesSetupCodes() {
        #expect(HAPSetupCode("418-29-053")?.digitsOnly == "41829053")
        #expect(HAPSetupCode("000-00-000") == nil)
        #expect(HAPSetupCode("111-11-111") == nil)
        #expect(HAPSetupCode("123-45-678") == nil)
        #expect(HAPSetupCode("876-54-321") == nil)
        #expect(HAPSetupCode("41829053") == nil)
        #expect(HAPSetupCode("41a-29-053") == nil)
    }

    @Test("Generates valid random HAP setup codes")
    func generatesRandomSetupCode() {
        for _ in 0..<25 {
            let code = HAPSetupCode.generateRandom()
            #expect(HAPSetupCode.isValid(code.rawValue))
            #expect(code.digitsOnly.count == 8)
        }
    }
}
