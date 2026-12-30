import Foundation
import XCTest
import PersonalAgentAdapters
import PersonalAgentContracts

#if os(Linux)
final class OfflineBridgeContractTests: XCTestCase {
    func testLinuxControlFailureAndRemoteHeaders() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CONTRACT_IOSCTL"] else {
            throw XCTSkip("Run scripts/offline_bridge_contracts.py with peer checkouts")
        }
        let adapter = ControlAPIAdapter(iosctlPath: path, executionLocality: .fixtureIsolated)
        let id = UUID().uuidString.lowercased()
        let receipt = await adapter.invoke(operation: "device.info", parameters: [:],
                                           requestID: id, toolCallID: "host-only")
        XCTAssertEqual(receipt.requestID, id)
        XCTAssertEqual(receipt.status, .unavailable)
        XCTAssertEqual(receipt.reason, "not_ios")
        XCTAssertEqual(receipt.verificationStatus, .unavailable)
        XCTAssertFalse(receipt.completeForScope)

        let headers = try XCTUnwrap(env["CONTRACT_HEADERS"]).split(separator: ",")
        XCTAssertEqual(headers.count, 3)
        for encoded in headers {
            let raw = try XCTUnwrap(Data(base64Encoded: String(encoded)))
            let header = try IRB1WireCodec.unpack(raw)
            XCTAssertEqual(header.sequence, 0xF0123456)
            XCTAssertEqual(header.ptsUs, 0x123456789)
            XCTAssertEqual(header.length, IRB1WireCodec.maxPayloadLimit(for: header.type))
            XCTAssertEqual(try IRB1WireCodec.pack(header), raw)
            var invalid = raw
            invalid[4] = 2
            XCTAssertThrowsError(try IRB1WireCodec.unpack(invalid))
            invalid = raw
            invalid[11] += 1
            XCTAssertThrowsError(try IRB1WireCodec.unpack(invalid))
        }
    }
}
#endif
