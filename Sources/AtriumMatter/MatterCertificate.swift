import CryptoKit
import Foundation

// MARK: - Matter TLV Operational Certificate Parser (Matter Core Spec Section 6.5)

public enum MatterCertificateError: Error, Sendable, Equatable, LocalizedError {
    case invalidTLV
    case missingField(String)
    case invalidPublicKey
    case invalidSignature

    public var errorDescription: String? {
        switch self {
        case .invalidTLV: return "Invalid Matter TLV certificate"
        case .missingField(let f): return "Missing Matter certificate field: \(f)"
        case .invalidPublicKey: return "Invalid P-256 public key in Matter certificate"
        case .invalidSignature: return "Invalid ECDSA signature in Matter certificate"
        }
    }
}

/// Parsed fields of a Matter TLV-encoded Operational Certificate (NOC, ICAC, or RCAC).
public struct MatterTLVCertificate: Sendable, Equatable {
    public let rawTLV: Data
    public let serialNumber: Data
    public let publicKeyUncompressed: Data // 65 bytes (0x04 || X || Y)
    public let signature: Data             // 64 bytes (r || s)
    public let subjectFabricID: UInt64?
    public let subjectNodeID: UInt64?
    public let subjectRCACID: UInt64?
    public let subjectICACID: UInt64?
    public let subjectCATs: [UInt32]
    public let notBefore: UInt32
    public let notAfter: UInt32

    public init(rawTLV: Data) throws {
        let root = try MatterTLVReader.decodeValue(rawTLV)
        guard case .structure = root else { throw MatterCertificateError.invalidTLV }

        guard let serial = root[1]?.bytesValue else { throw MatterCertificateError.missingField("serial-num") }
        guard let pubKey = root[9]?.bytesValue, pubKey.count == 65, pubKey[0] == 0x04 else {
            throw MatterCertificateError.invalidPublicKey
        }
        guard let sig = root[11]?.bytesValue, sig.count == 64 else {
            throw MatterCertificateError.missingField("signature")
        }

        let notBefore = root[4]?.uint32Value ?? 0
        let notAfter = root[5]?.uint32Value ?? 0

        var fabricID: UInt64?
        var nodeID: UInt64?
        var rcacID: UInt64?
        var icacID: UInt64?
        var cats: [UInt32] = []

        if let subjectElements = root[6]?.elements {
            for el in subjectElements {
                guard let ctx = el.tag.contextTag else { continue }
                // Bit 7 (0x80) flags PrintableString vs UTF8String for string DN attributes; strip it.
                let dnTag = ctx & 0x7F
                switch dnTag {
                case 17: // matter-node-id
                    nodeID = el.value.uint64Value
                case 19: // matter-icac-id
                    icacID = el.value.uint64Value
                case 20: // matter-rcac-id
                    rcacID = el.value.uint64Value
                case 21: // matter-fabric-id
                    fabricID = el.value.uint64Value
                case 22: // matter-noc-cat
                    if let c = el.value.uint32Value { cats.append(c) }
                default:
                    break
                }
            }
        }

        self.rawTLV = rawTLV
        self.serialNumber = serial
        self.publicKeyUncompressed = pubKey
        self.signature = sig
        self.subjectFabricID = fabricID
        self.subjectNodeID = nodeID
        self.subjectRCACID = rcacID
        self.subjectICACID = icacID
        self.subjectCATs = cats
        self.notBefore = notBefore
        self.notAfter = notAfter
    }

    public func p256PublicKey() throws -> P256.Signing.PublicKey {
        try P256.Signing.PublicKey(x963Representation: publicKeyUncompressed)
    }

    /// Builds a minimal Matter TLV Certificate (used by unit tests for self-signed RCAC & NOC).
    public static func makeTestCertificate(
        serialNumber: Data = Data([0x01]),
        issuerRCACID: UInt64,
        subjectNodeID: UInt64? = nil,
        subjectRCACID: UInt64? = nil,
        subjectFabricID: UInt64? = nil,
        subjectPublicKey: P256.Signing.PublicKey,
        signingKey: P256.Signing.PrivateKey,
        isCA: Bool = false
    ) throws -> MatterTLVCertificate {
        var subjectEls: [MatterTLVElement] = []
        if let rcac = subjectRCACID {
            subjectEls.append(MatterTLVElement(tag: .context(20), value: .unsignedInt(rcac)))
        }
        if let node = subjectNodeID {
            subjectEls.append(MatterTLVElement(tag: .context(17), value: .unsignedInt(node)))
        }
        if let fab = subjectFabricID {
            subjectEls.append(MatterTLVElement(tag: .context(21), value: .unsignedInt(fab)))
        }

        let issuerEls = [MatterTLVElement(tag: .context(20), value: .unsignedInt(issuerRCACID))]
        let bc = MatterTLVValue.structure([
            MatterTLVElement(tag: .context(1), value: .bool(isCA)),
        ])
        let exts = MatterTLVValue.list([
            MatterTLVElement(tag: .context(1), value: bc),
        ])

        var elements: [MatterTLVElement] = [
            MatterTLVElement(tag: .context(1), value: .bytes(serialNumber)),
            MatterTLVElement(tag: .context(2), value: .unsignedInt(1)), // ECDSAWithSHA256
            MatterTLVElement(tag: .context(3), value: .list(issuerEls)),
            MatterTLVElement(tag: .context(4), value: .unsignedInt(0)),
            MatterTLVElement(tag: .context(5), value: .unsignedInt(0)),
            MatterTLVElement(tag: .context(6), value: .list(subjectEls)),
            MatterTLVElement(tag: .context(7), value: .unsignedInt(1)), // ec-pub-key
            MatterTLVElement(tag: .context(8), value: .unsignedInt(1)), // prime256v1
            MatterTLVElement(tag: .context(9), value: .bytes(subjectPublicKey.x963Representation)),
            MatterTLVElement(tag: .context(10), value: exts),
        ]

        // Sign the pre-signature TLV payload (in tests we verify CASE TBS signature using NOC's public key)
        let tbs = MatterTLVWriter.encode(.structure(elements))
        let sig = try signingKey.signature(for: tbs).rawRepresentation
        elements.append(MatterTLVElement(tag: .context(11), value: .bytes(sig)))
        return try MatterTLVCertificate(rawTLV: MatterTLVWriter.encode(.structure(elements)))
    }
}

// MARK: - Pure-Swift P-256 PKCS#10 CSR Generator (for OperationalCredentials.CSRResponse)

public enum MatterCSRGenerator {
    /// Generates a DER-encoded RFC 2986 PKCS#10 Certificate Signing Request signed with `privateKey`
    /// (`ecPublicKey` + `prime256v1`, `ecdsa-with-SHA256`), matching Matter Core Spec 11.18.6.5.
    public static func generateDERCSR(privateKey: P256.Signing.PrivateKey) throws -> Data {
        let pubKeyBytes = privateKey.publicKey.x963Representation // 65 bytes (0x04 || X || Y)

        // Subject: SEQUENCE { SET { SEQUENCE { OID 2.5.4.10 (O), UTF8String("CSR") } } }
        let oidOrg = Data([0x06, 0x03, 0x55, 0x04, 0x0A])
        let orgVal = derTag(0x0C, Data("CSR".utf8))
        let subject = derSequence(derTag(0x31, derSequence(oidOrg + orgVal)))

        // SubjectPublicKeyInfo: SEQUENCE { SEQUENCE { OID ecPublicKey, OID prime256v1 }, BIT STRING(pubKeyBytes) }
        let oidECPub = Data([0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
        let oidP256 = Data([0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
        let spki = derSequence(derSequence(oidECPub + oidP256) + derBitString(pubKeyBytes))

        // CertificationRequestInfo: SEQUENCE { INTEGER 0, subject, spki, [0] {} }
        let version0 = Data([0x02, 0x01, 0x00])
        let emptyAttrs = Data([0xA0, 0x00])
        let certReqInfo = derSequence(version0 + subject + spki + emptyAttrs)

        // Sign CertificationRequestInfo using ECDSA-SHA256 in ASN.1 DER format
        let sigDER = try privateKey.signature(for: certReqInfo).derRepresentation

        // ecdsa-with-SHA256 (1.2.840.10045.4.3.2)
        let ecdsaSHA256AlgID = derSequence(Data([0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))

        return derSequence(certReqInfo + ecdsaSHA256AlgID + derBitString(sigDER))
    }

    private static func derSequence(_ body: Data) -> Data { derTag(0x30, body) }

    private static func derBitString(_ content: Data) -> Data {
        var payload = Data([0x00])
        payload.append(content)
        return derTag(0x03, payload)
    }

    private static func derTag(_ tag: UInt8, _ body: Data) -> Data {
        var out = Data([tag])
        let len = body.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else if len <= 0xFF {
            out.append(contentsOf: [0x81, UInt8(len)])
        } else {
            out.append(contentsOf: [0x82, UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
        }
        out.append(body)
        return out
    }
}
