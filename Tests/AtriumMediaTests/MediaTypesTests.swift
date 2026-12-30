import Foundation
import Testing
@testable import AtriumMedia

@Suite("MediaTypes")
struct MediaTypesTests {
    @Test("Identifies H.264 NAL unit types from header byte")
    func identifiesNALUnitTypes() {
        let sps = H264NALUnit(data: Data([0x67, 0x42, 0x00, 0x1F]))
        let pps = H264NALUnit(data: Data([0x68, 0xCE, 0x3C, 0x80]))
        let idr = H264NALUnit(data: Data([0x65, 0x88, 0x84]))
        let pSlice = H264NALUnit(data: Data([0x41, 0x9A, 0x01]))
        let empty = H264NALUnit(data: Data())

        #expect(sps.type == .sps)
        #expect(sps.isParameterSet)
        #expect(!sps.isKeyframe)

        #expect(pps.type == .pps)
        #expect(pps.isParameterSet)

        #expect(idr.type == .idrSlice)
        #expect(idr.isKeyframe)

        #expect(pSlice.type == .nonIDRSlice)
        #expect(!pSlice.isKeyframe)

        #expect(empty.type == .unknown)
    }
}
