import Foundation
import PersonalAgentContracts

public enum IRB1WireCodecError: Error, Sendable, Equatable {
    case truncatedHeader(actualBytes: Int)
    case invalidMagic
    case unsupportedVersion(UInt8)
    case nonZeroReservedByte(UInt8)
    case unknownFrameType(UInt8)
    case networkForbiddenFrameType(IRB1FrameType)
    case invalidFlags(type: IRB1FrameType, flags: UInt8)
    case payloadTooLarge(type: IRB1FrameType, length: UInt32, limit: UInt32)
    case payloadLengthMismatch(expected: Int, actual: Int)
}

/// Capability advertisement negotiated with `iOSRemoteBridge` (`codex/device-observation`, Spec §18.1).
public struct IRBDeviceObservationCapabilities: Codable, Sendable, Equatable {
    public let observationSupported: Bool
    public let snapshotRevalidation: Bool
    public let binarySnapshot: Bool
    public let observationWaitSupported: Bool
    public let literalTextReady: Bool
    public let continuousH264StreamingDefault: Bool

    public init(
        observationSupported: Bool,
        snapshotRevalidation: Bool,
        binarySnapshot: Bool,
        observationWaitSupported: Bool,
        literalTextReady: Bool,
        continuousH264StreamingDefault: Bool = false
    ) {
        self.observationSupported = observationSupported
        self.snapshotRevalidation = snapshotRevalidation
        self.binarySnapshot = binarySnapshot
        self.observationWaitSupported = observationWaitSupported
        self.literalTextReady = literalTextReady
        self.continuousH264StreamingDefault = continuousH264StreamingDefault
    }

    /// Spec §18.1 requires on-demand observation + snapshot revalidation, and forbids
    /// defaulting ordinary Agent operation to continuous H.264 streaming.
    public var meetsAgentMinimumRequirements: Bool {
        observationSupported && snapshotRevalidation && !continuousH264StreamingDefault
    }
}

/// Pure-Swift codec matching `iOSRemoteBridge/shared/irb_protocol.h` 24-byte big-endian wire framing
/// plus `codex/device-observation` binary JPEG response support and `irb_unrotate` digitizer mapping.
public enum IRB1WireCodec {
    private static let magic: [UInt8] = [0x49, 0x52, 0x42, 0x31] // "IRB1"
    private static let protocolVersion: UInt8 = 1

    public static func maxPayloadLimit(for type: IRB1FrameType) -> UInt32 {
        switch type {
        case .video:
            return IRB1Header.maxPayloadBytes
        case .response:
            return IRB1Header.maxResponseBytes
        default:
            return IRB1Header.maxControlBytes
        }
    }

    public static func validateHeader(_ header: IRB1Header, allowLocalIPCOnlyTypes: Bool = false) throws {
        if header.type == .hidLocalOnly && !allowLocalIPCOnlyTypes {
            throw IRB1WireCodecError.networkForbiddenFrameType(header.type)
        }

        switch header.type {
        case .video:
            guard (header.flags & ~UInt8(1)) == 0 else {
                throw IRB1WireCodecError.invalidFlags(type: header.type, flags: header.flags)
            }
        case .response:
            // Classic JSON response uses flags=0; `codex/device-observation` binary JPEG snapshot uses flags=2.
            guard header.flags == 0 || header.flags == IRB1Header.flagBinaryJPEG else {
                throw IRB1WireCodecError.invalidFlags(type: header.type, flags: header.flags)
            }
        default:
            guard header.flags == 0 else {
                throw IRB1WireCodecError.invalidFlags(type: header.type, flags: header.flags)
            }
        }

        let limit = maxPayloadLimit(for: header.type)
        guard header.length <= IRB1Header.maxPayloadBytes, header.length <= limit else {
            throw IRB1WireCodecError.payloadTooLarge(type: header.type, length: header.length, limit: limit)
        }
    }

    public static func pack(_ header: IRB1Header, allowLocalIPCOnlyTypes: Bool = false) throws -> Data {
        try validateHeader(header, allowLocalIPCOnlyTypes: allowLocalIPCOnlyTypes)
        var bytes = [UInt8](repeating: 0, count: IRB1Header.size)
        bytes[0] = magic[0]
        bytes[1] = magic[1]
        bytes[2] = magic[2]
        bytes[3] = magic[3]
        bytes[4] = protocolVersion
        bytes[5] = header.type.rawValue
        bytes[6] = header.flags
        bytes[7] = 0
        putUInt32(header.length, into: &bytes, at: 8)
        putUInt32(header.sequence, into: &bytes, at: 12)
        putUInt32(UInt32(truncatingIfNeeded: header.ptsUs >> 32), into: &bytes, at: 16)
        putUInt32(UInt32(truncatingIfNeeded: header.ptsUs & 0xFFFF_FFFF), into: &bytes, at: 20)
        return Data(bytes)
    }

    public static func unpack(_ data: Data, allowLocalIPCOnlyTypes: Bool = false) throws -> IRB1Header {
        guard data.count >= IRB1Header.size else {
            throw IRB1WireCodecError.truncatedHeader(actualBytes: data.count)
        }
        let bytes = [UInt8](data.prefix(IRB1Header.size))
        guard bytes[0] == magic[0], bytes[1] == magic[1], bytes[2] == magic[2], bytes[3] == magic[3] else {
            throw IRB1WireCodecError.invalidMagic
        }
        guard bytes[4] == protocolVersion else {
            throw IRB1WireCodecError.unsupportedVersion(bytes[4])
        }
        guard bytes[7] == 0 else {
            throw IRB1WireCodecError.nonZeroReservedByte(bytes[7])
        }
        guard let frameType = IRB1FrameType(rawValue: bytes[5]) else {
            throw IRB1WireCodecError.unknownFrameType(bytes[5])
        }

        let length = getUInt32(bytes, at: 8)
        let sequence = getUInt32(bytes, at: 12)
        let ptsHi = UInt64(getUInt32(bytes, at: 16))
        let ptsLo = UInt64(getUInt32(bytes, at: 20))
        let header = IRB1Header(
            type: frameType,
            flags: bytes[6],
            length: length,
            sequence: sequence,
            ptsUs: (ptsHi << 32) | ptsLo
        )
        try validateHeader(header, allowLocalIPCOnlyTypes: allowLocalIPCOnlyTypes)
        return header
    }

    public static func encodeFrame(
        header: IRB1Header,
        payload: Data,
        allowLocalIPCOnlyTypes: Bool = false
    ) throws -> Data {
        guard payload.count == Int(header.length) else {
            throw IRB1WireCodecError.payloadLengthMismatch(expected: Int(header.length), actual: payload.count)
        }
        var out = try pack(header, allowLocalIPCOnlyTypes: allowLocalIPCOnlyTypes)
        out.append(payload)
        return out
    }

    public static func decodeFrame(
        _ data: Data,
        allowLocalIPCOnlyTypes: Bool = false
    ) throws -> (header: IRB1Header, payload: Data) {
        let header = try unpack(data, allowLocalIPCOnlyTypes: allowLocalIPCOnlyTypes)
        let payloadBytes = data.count - IRB1Header.size
        guard payloadBytes == Int(header.length) else {
            throw IRB1WireCodecError.payloadLengthMismatch(expected: Int(header.length), actual: payloadBytes)
        }
        let payload = data.subdata(in: IRB1Header.size..<data.count)
        return (header, payload)
    }

    /// Displayed normalized coordinates -> natural portrait digitizer plane (`irb_unrotate` in `shared/irb_protocol.h`).
    /// Rotation is clockwise in degrees (`0`, `90`, `180`, `270`). Rejects NaN, Inf, out-of-range coordinates, or invalid angles.
    public static func unrotate(x: Double, y: Double, rotationDegrees: Int) -> (x: Double, y: Double)? {
        guard x.isFinite, y.isFinite, x >= 0.0, x <= 1.0, y >= 0.0, y <= 1.0 else {
            return nil
        }
        switch rotationDegrees {
        case 0:
            return (x, y)
        case 90:
            return (y, 1.0 - x)
        case 180:
            return (1.0 - x, 1.0 - y)
        case 270:
            return (1.0 - y, x)
        default:
            return nil
        }
    }

    private static func getUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func putUInt32(_ value: UInt32, into bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(truncatingIfNeeded: value >> 24)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 3] = UInt8(truncatingIfNeeded: value)
    }
}
