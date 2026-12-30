import CommonCrypto
import CryptoKit
import Foundation
import Network
import Security

// MARK: - Lutron LAP Bootstrap & Root Certificates

/// Public Lutron Local Access Protocol (LAP) bootstrap client certificate, key, and CA
/// used exclusively during one-time local physical-button pairing on port 8083 to obtain
/// a unique per-installation client certificate signed by the user's Lutron hub.
public enum LutronBootstrapAssets {
    public static let lapCAPEM = """
    -----BEGIN CERTIFICATE-----
    MIIEsjCCA5qgAwIBAgIBATANBgkqhkiG9w0BAQ0FADCBlzELMAkGA1UEBhMCVVMx
    FTATBgNVBAgTDFBlbm5zeWx2YW5pYTElMCMGA1UEChMcTHV0cm9uIEVsZWN0cm9u
    aWNzIENvLiwgSW5jLjEUMBIGA1UEBxMLQ29vcGVyc2J1cmcxNDAyBgNVBAMTK0Nh
    c2V0YSBMb2NhbCBBY2Nlc3MgUHJvdG9jb2wgQ2VydCBBdXRob3JpdHkwHhcNMTUx
    MDMxMDAwMDAwWhcNMzUxMDMxMDAwMDAwWjCBlzELMAkGA1UEBhMCVVMxFTATBgNV
    BAgTDFBlbm5zeWx2YW5pYTElMCMGA1UEChMcTHV0cm9uIEVsZWN0cm9uaWNzIENv
    LiwgSW5jLjEUMBIGA1UEBxMLQ29vcGVyc2J1cmcxNDAyBgNVBAMTK0Nhc2V0YSBM
    b2NhbCBBY2Nlc3MgUHJvdG9jb2wgQ2VydCBBdXRob3JpdHkwggEiMA0GCSqGSIb3
    DQEBAQUAA4IBDwAwggEKAoIBAQDamUREO0dENJxvxdbsDATdDFq+nXdbe62XJ4hI
    t15nrUolwv7S28M/6uPPFtRSJW9mwvk/OKDlz0G2D3jw6SdzV3I7tNzvDptvbAL2
    aDy9YNp9wTub/pLF6ONDa56gfAxsPQnMBwgoZlKqNQQsjykiyBv8FX42h3Nsa+Bl
    q3hjnZEdOAkdn0rvCWD605c0+VWWOWm2vv7bwyOsfgsvCPxooAyBhTDeA0JPjVE/
    wHPfiDF3WqA8JzWv4Ibvkg1g33oD6lG8LulWKDS9TPBYF+cvJ40aFPMreMoAQcrX
    uD15vaS7iWXKI+anVrBpqE6pRkwLhR+moFjv5GZ+9oP8eawzAgMBAAGjggEFMIIB
    ATAMBgNVHRMEBTADAQH/MB0GA1UdDgQWBBSB7qznOajKywOtZypVvV7ECAsgZjCB
    xAYDVR0jBIG8MIG5gBSB7qznOajKywOtZypVvV7ECAsgZqGBnaSBmjCBlzELMAkG
    A1UEBhMCVVMxFTATBgNVBAgTDFBlbm5zeWx2YW5pYTElMCMGA1UEChMcTHV0cm9u
    IEVsZWN0cm9uaWNzIENvLiwgSW5jLjEUMBIGA1UEBxMLQ29vcGVyc2J1cmcxNDAy
    BgNVBAMTK0Nhc2V0YSBMb2NhbCBBY2Nlc3MgUHJvdG9jb2wgQ2VydCBBdXRob3Jp
    dHmCAQEwCwYDVR0PBAQDAgG+MA0GCSqGSIb3DQEBDQUAA4IBAQB9UDVi2DQI7vHp
    F2Lape8SCtcdGEY/7BV4a3F+Xp9WxpE4bVtwoHlb+HG4tYQk9LO7jReE3VBmzvmU
    aj+Y3xa25PSb+/q6U6MuY5OscyWo6ZGwtlsrWcP5xsey950WLwW6i8mfIkqFf6uT
    gPbUjLsOstB4p7PQVpFgS2rP8h50Psue+XtUKRpR+JSBrHXKX9VuU/aM4PYexSvF
    WSHa2HEbjvp6ccPm53/9/EtOtzcUMNspKt3YzABAoQ5/69nebRtC5lWjFI0Ga6kv
    zKyu/aZJXWqskHkMz+Mbnky8tP37NmVkMnmRLCfdCG0gHiq/C2tjWDfPQID6HY0s
    zq38av5E
    -----END CERTIFICATE-----
    """

    public static let lapCertPEM = """
    -----BEGIN CERTIFICATE-----
    MIIECjCCAvKgAwIBAgIBAzANBgkqhkiG9w0BAQ0FADCBlzELMAkGA1UEBhMCVVMx
    FTATBgNVBAgTDFBlbm5zeWx2YW5pYTElMCMGA1UEChMcTHV0cm9uIEVsZWN0cm9u
    aWNzIENvLiwgSW5jLjEUMBIGA1UEBxMLQ29vcGVyc2J1cmcxNDAyBgNVBAMTK0Nh
    c2V0YSBMb2NhbCBBY2Nlc3MgUHJvdG9jb2wgQ2VydCBBdXRob3JpdHkwHhcNMTUx
    MDMxMDAwMDAwWhcNMzUxMDMxMDAwMDAwWjB+MQswCQYDVQQGEwJVUzEVMBMGA1UE
    CBMMUGVubnN5bHZhbmlhMSUwIwYDVQQKExxMdXRyb24gRWxlY3Ryb25pY3MgQ28u
    LCBJbmMuMRQwEgYDVQQHEwtDb29wZXJzYnVyZzEbMBkGA1UEAxMSQ2FzZXRhIEFw
    cGxpY2F0aW9uMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAyAOELqTw
    WNkF8ofSYJ9QkOHAYMmkVSRjVvZU2AqFfaZYCfWLoors7EBeQrsuGyojqxCbtRUd
    l2NQrkPrGVw9cp4qsK54H8ntVadNsYi7KAfDW8bHQNf3hzfcpe8ycXcdVPZram6W
    pM9P7oS36jV2DLU59A/OGkcO5AkC0v5ESqzab3qaV3ZvELP6qSt5K4MaJmm8lZT2
    6deHU7Nw3kR8fv41qAFe/B0NV7IT+hN+cn6uJBxG5IdAimr4Kl+vTW9tb+/Hh+f+
    pQ8EzzyWyEELRp2C72MsmONarnomei0W7dVYbsgxUNFXLZiXBdtNjPCMv1u6Znhm
    QMIu9Fhjtz18LwIDAQABo3kwdzAJBgNVHRMEAjAAMB0GA1UdDgQWBBTiN03yqw/B
    WK/jgf6FNCZ8D+SgwDAfBgNVHSMEGDAWgBSB7qznOajKywOtZypVvV7ECAsgZjAL
    BgNVHQ8EBAMCBaAwHQYDVR0lBBYwFAYIKwYBBQUHAwEGCCsGAQUFBwMCMA0GCSqG
    SIb3DQEBDQUAA4IBAQABdgPkGvuSBCwWVGO/uzFEIyRius/BF/EOZ7hMuZluaF05
    /FT5PYPWg+UFPORUevB6EHyfezv+XLLpcHkj37sxhXdDKB4rrQPNDY8wzS9DAqF4
    WQtGMdY8W9z0gDzajrXRbXkYLDEXnouUWA8+AblROl1Jr2GlUsVujI6NE6Yz5JcJ
    zDLVYx7pNZkhYcmEnKZ30+ICq6+0GNKMW+irogm1WkyFp4NHiMCQ6D2UMAIMfeI4
    xsamcaGquzVMxmb+Py8gmgtjbpnO8ZAHV6x3BG04zcaHRDOqyA4g+Xhhbxp291c8
    B31ZKg0R+JaGyy6ZpE5UPLVyUtLlN93V2V8n66kR
    -----END CERTIFICATE-----
    """

    public static let lapKeyPEM = """
    -----BEGIN RSA PRIVATE KEY-----
    MIIEpQIBAAKCAQEAyAOELqTwWNkF8ofSYJ9QkOHAYMmkVSRjVvZU2AqFfaZYCfWL
    oors7EBeQrsuGyojqxCbtRUdl2NQrkPrGVw9cp4qsK54H8ntVadNsYi7KAfDW8bH
    QNf3hzfcpe8ycXcdVPZram6WpM9P7oS36jV2DLU59A/OGkcO5AkC0v5ESqzab3qa
    V3ZvELP6qSt5K4MaJmm8lZT26deHU7Nw3kR8fv41qAFe/B0NV7IT+hN+cn6uJBxG
    5IdAimr4Kl+vTW9tb+/Hh+f+pQ8EzzyWyEELRp2C72MsmONarnomei0W7dVYbsgx
    UNFXLZiXBdtNjPCMv1u6ZnhmQMIu9Fhjtz18LwIDAQABAoIBAQCXDtDNyZQcBgwP
    17RzdN8MDPOWJbQO+aRtES2S3J9k/jSPkPscj3/QDe0iyOtRaMn3cFuor4HhzAgr
    FPCB/sAJyJrFRX9DwuWUQv7SjkmLOhG5Rq9FsdYoMXBbggO+3g8xE8qcX1k2r7vW
    kDW2lRnLDzPtt+IYxoHgh02yvIYnPn1VLuryM0+7eUrTVmdHQ1IGS5RRAGvtoFjf
    4QhkkwLzZzCBly/iUDtNiincwRx7wUG60c4ZYu/uBbdJKT+8NcDLnh6lZyJIpGns
    jjZvvYA9kgCB2QgQ0sdvm0rA31cbc72Y2lNdtE30DJHCQz/K3X7T0PlfR191NMiX
    E7h2I/oBAoGBAPor1TqsQK0tT5CftdN6j49gtHcPXVoJQNhPyQldKXADIy8PVGnn
    upG3y6wrKEb0w8BwaZgLAtqOO/TGPuLLFQ7Ln00nEVsCfWYs13IzXjCCR0daOvcF
    3FCb0IT/HHym3ebtk9gvFY8Y9AcV/GMH5WkAufWxAbB7J82M//afSghPAoGBAMys
    g9D0FYO/BDimcBbUBpGh7ec+XLPaB2cPM6PtXzMDmkqy858sTNBLLEDLl+B9yINi
    FYcxpR7viNDAWtilVGKwkU3hM514k+xrEr7jJraLzd0j5mjp55dnmH0MH0APjEV0
    qum+mIJmWXlkfKKIiIDgr6+FwIiF5ttSbX1NwnYhAoGAMRvjqrXfqF8prEk9xzra
    7ZldM7YHbEI+wXfADh+En+FtybInrvZ3UF2VFMIQEQXBW4h1ogwfTkn3iRBVje2x
    v4rHRbzykjwF48XPsTJWPg2E8oPK6Wz0F7rOjx0JOYsEKm3exORRRhru5Gkzdzk4
    lok29/z8SOmUIayZHo+cV88CgYEAgPsmhoOLG19A9cJNWNV83kHBfryaBu0bRSMb
    U+6+05MtpG1pgaGVNp5o4NxsdZhOyB0DnBL5D6m7+nF9zpFBwH+s0ftdX5sg/Rfs
    1Eapmtg3f2ikRvFAdPVf7024U9J4fzyqiGsICQUe1ZUxxetsumrdzCrpzh80AHrN
    bO2X4oECgYEAxoVXNMdFH5vaTo3X/mOaCi0/j7tOgThvGh0bWcRVIm/6ho1HXk+o
    +kY8ld0vCa7VvqT+iwPt+7x96qesVPyWQN3+uLz9oL3hMOaXCpo+5w8U2Qxjinod
    uHnNjMTXCVxNy4tkARwLRwI+1aV5PMzFSi+HyuWmBaWOe19uz3SFbYs=
    -----END RSA PRIVATE KEY-----
    """

    public static let lutronRootCAPEM = """
    -----BEGIN CERTIFICATE-----
    MIIH5DCCBMygAwIBAgIJAKk++JqaJetSMA0GCSqGSIb3DQEBCwUAMH8xCzAJBgNV
    BAYTAlVTMQswCQYDVQQIDAJQQTELMAkGA1UEBwwCQ0IxHzAdBgNVBAoMFkx1dHJv
    biBFbGVjdHJvbmljcyBJbmMxHzAdBgNVBAsMFkx1dHJvbiBFbGVjdHJvbmljcyBJ
    bmMxFDASBgNVBAMMC2x1dHJvbi1yb290MB4XDTE2MDkyODE5NTk0MVoXDTM2MDky
    MzE5NTk0MVowfzELMAkGA1UEBhMCVVMxCzAJBgNVBAgMAlBBMQswCQYDVQQHDAJD
    QjEfMB0GA1UECgwWTHV0cm9uIEVsZWN0cm9uaWNzIEluYzEfMB0GA1UECwwWTHV0
    cm9uIEVsZWN0cm9uaWNzIEluYzEUMBIGA1UEAwwLbHV0cm9uLXJvb3QwggMiMA0G
    CSqGSIb3DQEBAQUAA4IDDwAwggMKAoIDAQDBZbMODMzm+qpsOF5hhQ272GUlOaKz
    n5b5YxokSAoxY4TqQApb9/uRHIBuuGLntq0QhR0Y3b0lXBeJWzWC6zscZJrheUKW
    +2aHVvU4ugPAAXK/WVI68adBSY1UP0BcO1paYrXONcuXQgdy2/GV1mo1b+bmjNFT
    zeDopkUoBxivBDZZ7B5vFfbJSgSF47Xsz8cspCEUIaV1rZbaDYBzsimdvrKusJfZ
    Pci+Cx71sZuKunGTCgwHduYFsBfYRgTG1ihNEASi2++Er67AcabUGaqVQr/kIrUD
    sS9jB6uaqPgMajjwXiZPDm82tTHobbKSav7aq+kSBNIFyvhK5y+vAWoGeZr5WK7n
    9EekO3x7LXc6XSCASuhzK6zquAGUBSQNEO3c7sZ1rIdNs1lBSkCSxs+Bl8eEHO8k
    O20TqKzKF9bQtccNkFWtRKIhVLFxQt234P+XJtWvWKVOlkLCAo0QgDivFJQVnNKM
    Hr2/CIsOLC+ZSWAYl0lZEJaszt7wjR9cc7DRizq9aoKcGlPRvxzobFoQ4H0Z8vIR
    DQRUQWFaTTOGiEk7JKxqjXX8xuGZpoXWw8VX0gz3Y0Bz8sU58ZZbugmVjvnKKYzd
    ueZ/9+FsaYX6CKdJDANEJf+fqfkGXwQGt8Ns7SeG0JyCdJ4K2ECoOURYS4P1vSY1
    40L9OldDjsW2qhpSBPHppfJ4rPRUu5J9Ux3AX4Mz+ibl6MS3wRpP1Rg+9TLITK5o
    3AYrJO6oMsYrQkQvc+k20ocD7Iq0522iyw62/DpKMsPZXHNTT/rqzIihkaZaR8aa
    ZOgAKi5o398mcfsuv42f8DriYc0Gr+3btiDU7rINqM935YNIABBDtVT9Ybc5uPHa
    wXLmAIx2yLjqYaRDhr01Sql6WGy8Y0HcI5lM1pw4Vpx+VKWG/QdORGtZgKySGZ0+
    9bY9cRN9IBFz4J60xoqx0MsM5o6FqVDypDCB32KaobVZSAnHifwEGtJJimNIzHpY
    jGCTzBHSpuZcvV2dVAuPTHzck37ifpNTUFUCAwEAAaNjMGEwHQYDVR0OBBYEFErb
    2SmGkh+4kYe2twSie5+xaqRsMB8GA1UdIwQYMBaAFErb2SmGkh+4kYe2twSie5+x
    aqRsMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgGGMA0GCSqGSIb3DQEB
    CwUAA4IDAQAP9t0STrn0xENQEDNwRMQUBYTA/r7BmzXX6b0Ip6HW7QNmTkFc5pUb
    KT86v6g8cJ7ls96JwdTu1kRQt4Qpbyvzp2p5YlRFnm3NTVVdcffcZNo95x9Z/1Cv
    5xZgw0OKODwPBJLCyq5ET4W6WrIZucRVBs035YXIN+z3EzCxBj6O1lcjOTTHSFFR
    jI3t3AGdkFo7tCBu5TFlNEFfmaqjse140vfGWJpRKyOT4ahzXLcVxzfg/SKRID3Q
    2Rop4KqLNCddzz+UM+IiwyFkOfjrXWStW46cLUzM1k5GRrl0aBg5oqMCBY4/Eeh3
    W0ZATsxxfg2Ly4FIO5d7/xiZqARFuurYe/2PSzVSPIKQrPVjDEekD+qQ0bRRQGvL
    KBiMhYZHwnz/OEQl21PNp5rksuFjKG4/PimQ8V96jpbzzsOZuic3aScszgNUPbdI
    0LYjCQ8xCOFPpFC4x1+rGubRjKEuGCvvYErVkX9rQlFRGPOp+k8bYTlIUKZeNsuL
    KiZ4VH5+ZUAIf94DHayoo/SvBsQ5Qizb17KVRKil+vidUkMtndrNtjr3GWmH+nkn
    PhRXBlekUy3dgRvTE8RFDOG9TYAN1Bs/uMgNc8Sg5Yz0SG96SLXVer2zsjmQ7tf9
    6s+UVvrr+wlL7jSJCfJo6gaUQh1sD3umPXDS+Fq+J7tiRwOvP3cejo8dLyhesDun
    FGIHlKmUCIwS/3Kzvd9OtAJMsmV9Q2B1dXudJloj6ADaAmVvhI/eMUncL9sXMJZH
    3CCorh2OSZt0vtdA59osgDSMrsQZSMrtovrKgeFmP1Z0ENvo90Zenm7Bjn6Hw3Y/
    GebIgSgoc149ElxjN4nagIqSJJHRrYq85sjTUSESvQUL1oi4R/VU+qMIRSHju/ZM
    bkqONDohUc7/pg5rnLTZnnaQ09KvdF0yySx3hYph7L7MZWV/tF7O7yj1egRKh7lT
    rgZOI7EiN4DPfTTpXoWVmIpiB/ouKp6uZ/Zrq00WthT8lUaBsFYaC3FDkkcxwdkk
    lJ+cvdbUdsU=
    -----END CERTIFICATE-----
    """
}

// MARK: - Crypto Errors

public enum LutronCryptoError: Error, LocalizedError, Sendable {
    case keyGenerationFailed(String)
    case csrSigningFailed(String)
    case invalidPEM(String)
    case keychainSetupFailed(OSStatus)
    case identityImportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .keyGenerationFailed(let m): return "RSA key generation failed: \(m)"
        case .csrSigningFailed(let m): return "PKCS#10 CSR signing failed: \(m)"
        case .invalidPEM(let m): return "Invalid PEM certificate/key: \(m)"
        case .keychainSetupFailed(let s): return "Temporary TLS keychain setup failed (OSStatus \(s))"
        case .identityImportFailed(let m): return "Failed to load mTLS client identity: \(m)"
        }
    }
}

// MARK: - Pure-Swift RFC 2986 PKCS#10 CSR Generator

public struct LutronKeyAndCSR: Sendable, Equatable {
    public let privateKeyPEM: String
    public let csrPEM: String
}

public enum LutronCSRGenerator {
    /// Generates a fresh in-memory RSA-2048 key pair and a SHA256withRSA PKCS#10 CSR
    /// with zero external tools and zero macOS Login Keychain interaction.
    public static func generateKeyAndCSR(commonName: String = "atrium_lutron") throws -> LutronKeyAndCSR {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecAttrIsPermanent as String: false,
        ]
        var cfError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &cfError) else {
            throw LutronCryptoError.keyGenerationFailed(cfError?.takeRetainedValue().localizedDescription ?? "unknown")
        }
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw LutronCryptoError.keyGenerationFailed("Could not derive public key")
        }
        guard let privDER = SecKeyCopyExternalRepresentation(privateKey, &cfError) as Data? else {
            throw LutronCryptoError.keyGenerationFailed(cfError?.takeRetainedValue().localizedDescription ?? "export private key")
        }
        guard let pubPKCS1DER = SecKeyCopyExternalRepresentation(publicKey, &cfError) as Data? else {
            throw LutronCryptoError.keyGenerationFailed(cfError?.takeRetainedValue().localizedDescription ?? "export public key")
        }

        // Subject: SEQUENCE { SET { SEQUENCE { OID 2.5.4.3 (CN), UTF8String(commonName) } } }
        let oidCN = Data([0x06, 0x03, 0x55, 0x04, 0x03])
        let cnValue = derTag(0x0C, Data(commonName.utf8)) // UTF8String
        let attrTypeAndValue = derSequence(oidCN + cnValue)
        let rdn = derTag(0x31, attrTypeAndValue) // SET
        let subject = derSequence(rdn)

        // SubjectPublicKeyInfo: SEQUENCE { AlgorithmIdentifier(rsaEncryption, NULL), BIT STRING(pubPKCS1DER) }
        let rsaAlgID = Data([0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])
        let spki = derSequence(rsaAlgID + derBitString(pubPKCS1DER))

        // CertificationRequestInfo: SEQUENCE { INTEGER 0, subject, spki, [0] {} }
        let version0 = Data([0x02, 0x01, 0x00])
        let emptyAttributes = Data([0xA0, 0x00])
        let certReqInfo = derSequence(version0 + subject + spki + emptyAttributes)

        guard let signature = SecKeyCreateSignature(
            privateKey,
            .rsaSignatureMessagePKCS1v15SHA256,
            certReqInfo as CFData,
            &cfError
        ) as Data? else {
            throw LutronCryptoError.csrSigningFailed(cfError?.takeRetainedValue().localizedDescription ?? "sign CSR")
        }

        // sha256WithRSAEncryption (1.2.840.113549.1.1.11) + NULL
        let sha256WithRSAAlgID = Data([0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B, 0x05, 0x00])
        let csrDER = derSequence(certReqInfo + sha256WithRSAAlgID + derBitString(signature))

        return LutronKeyAndCSR(
            privateKeyPEM: wrapPEM(label: "RSA PRIVATE KEY", der: privDER),
            csrPEM: wrapPEM(label: "CERTIFICATE REQUEST", der: csrDER)
        )
    }

    public static func wrapPEM(label: String, der: Data) -> String {
        let b64 = der.base64EncodedString()
        var lines: [String] = ["-----BEGIN \(label)-----"]
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let next = b64.index(idx, offsetBy: 64, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[idx..<next]))
            idx = next
        }
        lines.append("-----END \(label)-----")
        return lines.joined(separator: "\n") + "\n"
    }

    public static func decodePEMCertificates(_ pem: String) -> [SecCertificate] {
        var certs: [SecCertificate] = []
        let pattern = "-----BEGIN CERTIFICATE-----"
        let endPattern = "-----END CERTIFICATE-----"
        var searchStart = pem.startIndex
        while let begin = pem.range(of: pattern, range: searchStart..<pem.endIndex),
              let end = pem.range(of: endPattern, range: begin.upperBound..<pem.endIndex)
        {
            let body = pem[begin.upperBound..<end.lowerBound]
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            if let der = Data(base64Encoded: body),
               let cert = SecCertificateCreateWithData(nil, der as CFData)
            {
                certs.append(cert)
            }
            searchStart = end.upperBound
        }
        return certs
    }

    fileprivate static func derSequence(_ body: Data) -> Data {
        derTag(0x30, body)
    }

    fileprivate static func derSet(_ body: Data) -> Data {
        derTag(0x31, body)
    }

    fileprivate static func derOctetString(_ body: Data) -> Data {
        derTag(0x04, body)
    }

    fileprivate static func derInteger(_ value: Int) -> Data {
        var bytes: [UInt8] = []
        var n = value
        repeat {
            bytes.insert(UInt8(n & 0xFF), at: 0)
            n >>= 8
        } while n > 0
        if let first = bytes.first, first & 0x80 != 0 {
            bytes.insert(0x00, at: 0)
        }
        return derTag(0x02, Data(bytes))
    }

    fileprivate static func derContextExplicit(_ tagNumber: UInt8, _ body: Data) -> Data {
        derTag(0xA0 | tagNumber, body)
    }

    fileprivate static func derBitString(_ content: Data) -> Data {
        var payload = Data([0x00]) // 0 unused bits
        payload.append(content)
        return derTag(0x03, payload)
    }

    fileprivate static func derTag(_ tag: UInt8, _ body: Data) -> Data {
        var out = Data([tag])
        let len = body.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else if len <= 0xFF {
            out.append(contentsOf: [0x81, UInt8(len)])
        } else if len <= 0xFFFF {
            out.append(contentsOf: [0x82, UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
        } else {
            out.append(contentsOf: [
                0x83,
                UInt8((len >> 16) & 0xFF),
                UInt8((len >> 8) & 0xFF),
                UInt8(len & 0xFF),
            ])
        }
        out.append(body)
        return out
    }
}

// MARK: - In-Memory Zero-Prompt mTLS Identity for Network.framework

/// Holds an in-memory mTLS client identity imported via `SecPKCS12Import` with
/// `kSecImportToMemoryOnly` (macOS 15+) so `Network.framework` (`NWProtocolTLS`)
/// authenticates to Lutron LAP/LEAP hubs with zero temp files, zero Login Keychain
/// writes, and zero ACL prompts.
public final class LutronTLSIdentity: @unchecked Sendable {
    public let secIdentity: sec_identity_t
    public let caCertificates: [SecCertificate]

    public init(
        certificatePEM: String,
        privateKeyPEM: String,
        caCertificatesPEM: [String]
    ) throws {
        let caCerts = caCertificatesPEM.flatMap { LutronCSRGenerator.decodePEMCertificates($0) }
        guard !caCerts.isEmpty else {
            throw LutronCryptoError.invalidPEM("No valid CA certificates found")
        }
        self.caCertificates = caCerts

        guard let certDER = Self.decodeFirstPEMBlock(certificatePEM, label: "CERTIFICATE") else {
            throw LutronCryptoError.invalidPEM("Could not decode client certificate PEM")
        }

        let pkcs8DER: Data
        if let rawPKCS8 = Self.decodeFirstPEMBlock(privateKeyPEM, label: "PRIVATE KEY") {
            pkcs8DER = rawPKCS8
        } else if let rawPKCS1 = Self.decodeFirstPEMBlock(privateKeyPEM, label: "RSA PRIVATE KEY") {
            // Wrap PKCS#1 RSAPrivateKey inside PKCS#8 PrivateKeyInfo
            let version0 = Data([0x02, 0x01, 0x00])
            let rsaAlgID = Data([0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])
            pkcs8DER = LutronCSRGenerator.derSequence(
                version0 + rsaAlgID + LutronCSRGenerator.derOctetString(rawPKCS1)
            )
        } else {
            throw LutronCryptoError.invalidPEM("Could not decode client private key PEM")
        }

        let passphrase = UUID().uuidString
        let p12Data = try Self.buildPKCS12(
            certDER: certDER,
            pkcs8PrivateKeyDER: pkcs8DER,
            passphrase: passphrase
        )

        var importedItems: CFArray?
        let options: NSDictionary = [
            kSecImportExportPassphrase: passphrase,
            kSecImportToMemoryOnly: true,
        ]
        let status = SecPKCS12Import(p12Data as CFData, options, &importedItems)
        guard status == errSecSuccess,
              let dicts = importedItems as? [[String: Any]],
              let rawIdentity = dicts.first?[kSecImportItemIdentity as String],
              CFGetTypeID(rawIdentity as CFTypeRef) == SecIdentityGetTypeID()
        else {
            throw LutronCryptoError.identityImportFailed("In-memory PKCS#12 import failed (OSStatus \(status))")
        }

        let identity = unsafeBitCast(rawIdentity as CFTypeRef, to: SecIdentity.self)
        guard let wrapped = sec_identity_create(identity) else {
            throw LutronCryptoError.identityImportFailed("sec_identity_create returned nil")
        }
        self.secIdentity = wrapped
    }

    // MARK: - Pure-Swift RFC 7292 PKCS#12 Builder (PBE-SHA1-3DES + HMAC-SHA1)

    private static func decodeFirstPEMBlock(_ pem: String, label: String) -> Data? {
        let beginMarker = "-----BEGIN \(label)-----"
        let endMarker = "-----END \(label)-----"
        guard let begin = pem.range(of: beginMarker),
              let end = pem.range(of: endMarker, range: begin.upperBound..<pem.endIndex)
        else {
            return nil
        }
        let body = pem[begin.upperBound..<end.lowerBound]
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        return Data(base64Encoded: body)
    }

    private static func buildPKCS12(
        certDER: Data,
        pkcs8PrivateKeyDER: Data,
        passphrase: String
    ) throws -> Data {
        let iterations = 2048
        let keySalt = randomBytes(count: 8)
        let macSalt = randomBytes(count: 8)
        let localKeyID = Data(Insecure.SHA1.hash(data: certDER))

        // localKeyID bag attribute: OID 1.2.840.113549.1.9.21
        let oidLocalKeyID = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x15])
        let localKeyIDAttr = LutronCSRGenerator.derSequence(
            oidLocalKeyID + LutronCSRGenerator.derSet(LutronCSRGenerator.derOctetString(localKeyID))
        )
        let bagAttrs = LutronCSRGenerator.derSet(localKeyIDAttr)

        // Encrypt PKCS#8 PrivateKeyInfo with pbeWithSHAAnd3-KeyTripleDES-CBC (1.2.840.113549.1.12.1.3)
        let key3DES = pkcs12KDF(passphrase: passphrase, salt: keySalt, iterations: iterations, id: 1, length: 24)
        let iv3DES = pkcs12KDF(passphrase: passphrase, salt: keySalt, iterations: iterations, id: 2, length: 8)
        let encryptedKey = try encrypt3DESCBC(plaintext: pkcs8PrivateKeyDER, key: key3DES, iv: iv3DES)

        let oidPbeSHA13DES = Data([0x06, 0x0A, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x01, 0x03])
        let pbeParams = LutronCSRGenerator.derSequence(
            LutronCSRGenerator.derOctetString(keySalt) + LutronCSRGenerator.derInteger(iterations)
        )
        let pbeAlgID = LutronCSRGenerator.derSequence(oidPbeSHA13DES + pbeParams)
        let encryptedPrivateKeyInfo = LutronCSRGenerator.derSequence(
            pbeAlgID + LutronCSRGenerator.derOctetString(encryptedKey)
        )

        // pkcs8ShroudedKeyBag (1.2.840.113549.1.12.10.1.2)
        let oidShroudedKeyBag = Data([0x06, 0x0B, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x02])
        let keySafeBag = LutronCSRGenerator.derSequence(
            oidShroudedKeyBag
                + LutronCSRGenerator.derContextExplicit(0, encryptedPrivateKeyInfo)
                + bagAttrs
        )

        // certBag (1.2.840.113549.1.12.10.1.3) with x509Certificate (1.2.840.113549.1.9.22.1)
        let oidCertBag = Data([0x06, 0x0B, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x03])
        let oidX509Cert = Data([0x06, 0x0A, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x16, 0x01])
        let certBagValue = LutronCSRGenerator.derSequence(
            oidX509Cert + LutronCSRGenerator.derContextExplicit(0, LutronCSRGenerator.derOctetString(certDER))
        )
        let certSafeBag = LutronCSRGenerator.derSequence(
            oidCertBag
                + LutronCSRGenerator.derContextExplicit(0, certBagValue)
                + bagAttrs
        )

        let oidPKCS7Data = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01])
        let safeContents = LutronCSRGenerator.derSequence(keySafeBag + certSafeBag)
        let safeContentInfo = LutronCSRGenerator.derSequence(
            oidPKCS7Data + LutronCSRGenerator.derContextExplicit(0, LutronCSRGenerator.derOctetString(safeContents))
        )
        let authenticatedSafe = LutronCSRGenerator.derSequence(safeContentInfo)
        let authSafeContentInfo = LutronCSRGenerator.derSequence(
            oidPKCS7Data + LutronCSRGenerator.derContextExplicit(0, LutronCSRGenerator.derOctetString(authenticatedSafe))
        )

        // MacData with HMAC-SHA1 over authenticatedSafe
        let macKey = pkcs12KDF(passphrase: passphrase, salt: macSalt, iterations: iterations, id: 3, length: 20)
        let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: authenticatedSafe, using: SymmetricKey(data: macKey)))
        let sha1AlgID = Data([0x30, 0x09, 0x06, 0x05, 0x2B, 0x0E, 0x03, 0x02, 0x1A, 0x05, 0x00])
        let digestInfo = LutronCSRGenerator.derSequence(sha1AlgID + LutronCSRGenerator.derOctetString(mac))
        let macData = LutronCSRGenerator.derSequence(
            digestInfo
                + LutronCSRGenerator.derOctetString(macSalt)
                + LutronCSRGenerator.derInteger(iterations)
        )

        return LutronCSRGenerator.derSequence(
            LutronCSRGenerator.derInteger(3) + authSafeContentInfo + macData
        )
    }

    /// RFC 7292 Appendix B.2 key derivation function using SHA-1 (`u = 20`, `v = 64`).
    private static func pkcs12KDF(
        passphrase: String,
        salt: Data,
        iterations: Int,
        id: UInt8,
        length: Int
    ) -> Data {
        let u = 20
        let v = 64

        // BMPString (UTF-16BE + 0x0000 null terminator)
        var passBytes: [UInt8] = []
        for unit in passphrase.utf16 {
            passBytes.append(UInt8((unit >> 8) & 0xFF))
            passBytes.append(UInt8(unit & 0xFF))
        }
        passBytes.append(0x00)
        passBytes.append(0x00)

        let D = [UInt8](repeating: id, count: v)

        func padToMultipleOfV(_ input: [UInt8]) -> [UInt8] {
            guard !input.isEmpty else { return [] }
            let targetLen = ((input.count + v - 1) / v) * v
            var out = [UInt8](repeating: 0, count: targetLen)
            for i in 0..<targetLen {
                out[i] = input[i % input.count]
            }
            return out
        }

        let S = padToMultipleOfV(Array(salt))
        let P = padToMultipleOfV(passBytes)
        var I = S + P

        let c = (length + u - 1) / u
        var derived = Data()

        for blockIndex in 1...c {
            var A = Data(Insecure.SHA1.hash(data: Data(D + I)))
            for _ in 1..<iterations {
                A = Data(Insecure.SHA1.hash(data: A))
            }
            derived.append(A)

            if blockIndex < c {
                let aBytes = Array(A)
                var B = [UInt8](repeating: 0, count: v)
                for i in 0..<v {
                    B[i] = aBytes[i % aBytes.count]
                }
                // I_j = (I_j + B + 1) mod 2^(8*v)
                var offset = 0
                while offset < I.count {
                    var carry: UInt16 = 1
                    for j in stride(from: v - 1, through: 0, by: -1) {
                        let sum = UInt16(I[offset + j]) + UInt16(B[j]) + carry
                        I[offset + j] = UInt8(sum & 0xFF)
                        carry = sum >> 8
                    }
                    offset += v
                }
            }
        }

        return derived.prefix(length)
    }

    private static func encrypt3DESCBC(plaintext: Data, key: Data, iv: Data) throws -> Data {
        var outLength = 0
        var outData = Data(count: plaintext.count + kCCBlockSize3DES)
        let status = outData.withUnsafeMutableBytes { outBuf in
            plaintext.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithm3DES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            kCCKeySize3DES,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            plaintext.count,
                            outBuf.baseAddress,
                            outBuf.count,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw LutronCryptoError.identityImportFailed("3DES PKCS#12 encryption failed (\(status))")
        }
        outData.removeSubrange(outLength..<outData.count)
        return outData
    }

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    /// Creates `NWProtocolTLS.Options` configured with our mTLS client identity and strict
    /// Lutron CA chain verification (ignoring IP hostname SAN mismatch per Lutron LEAP spec).
    public func makeTLSOptions(verifyQueue: DispatchQueue) -> NWProtocolTLS.Options {
        let tlsOptions = NWProtocolTLS.Options()
        let secOpts = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_local_identity(secOpts, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)

        let anchors = caCertificates
        sec_protocol_options_set_verify_block(secOpts, { _, secTrust, completion in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            let policy = SecPolicyCreateBasicX509()
            SecTrustSetPolicies(trust, policy)
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            var error: CFError?
            let trusted = SecTrustEvaluateWithError(trust, &error)
            completion(trusted)
        }, verifyQueue)

        return tlsOptions
    }
}
