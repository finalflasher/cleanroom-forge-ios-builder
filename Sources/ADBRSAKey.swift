import Foundation
import Security

final class ADBRSAKey {
    private static let keyTag = "com.finalflasher.tvpilot.adb.rsa2048"

    let privateKey: SecKey
    let publicKey: SecKey
    let adbPublicKeyPayload: Data
    let fingerprint: String

    init() throws {
        if let existing = Self.loadPrivateKey() {
            self.privateKey = existing
        } else {
            self.privateKey = try Self.generateAndStorePrivateKey()
        }
        guard let pub = SecKeyCopyPublicKey(self.privateKey) else {
            throw NSError(domain: "ADBRSAKey", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to derive public key"])
        }
        self.publicKey = pub

        var err: Unmanaged<CFError>?
        guard let derData = SecKeyCopyExternalRepresentation(pub, &err) as Data? else {
            throw err?.takeRetainedValue() ?? NSError(domain: "ADBRSAKey", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to export public key"])
        }
        let modulusBytes = try Self.extractModulusFromPKCS1(derData)
        let adbStruct = Self.buildAndroidRSAPublicKeyStruct(modulusBigEndian: modulusBytes)
        let b64 = adbStruct.base64EncodedString()
        let fullStr = "\(b64) tvpilot@ios\0"
        self.adbPublicKeyPayload = Data(fullStr.utf8)
        self.fingerprint = String(b64.prefix(16)) + "..."
    }

    static func resetKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag.data(using: .utf8)!,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA
        ]
        SecItemDelete(query as CFDictionary)
    }

    func signToken(_ token: Data) throws -> Data {
        var err: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(
            privateKey,
            .rsaSignatureDigestPKCS1v15SHA1,
            token as CFData,
            &err
        ) as Data? else {
            throw err?.takeRetainedValue() ?? NSError(domain: "ADBRSAKey", code: 3, userInfo: [NSLocalizedDescriptionKey: "RSA sign failed"])
        }
        return sig
    }

    private static func loadPrivateKey() -> SecKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag.data(using: .utf8)!,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecReturnRef as String: true
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let ref = item {
            return (ref as! SecKey)
        }
        return nil
    }

    private static func generateAndStorePrivateKey() throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keyTag.data(using: .utf8)!
            ]
        ]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &err) else {
            throw err?.takeRetainedValue() ?? NSError(domain: "ADBRSAKey", code: 4, userInfo: [NSLocalizedDescriptionKey: "RSA keygen failed"])
        }
        return key
    }

    private static func extractModulusFromPKCS1(_ der: Data) throws -> [UInt8] {
        let bytes = [UInt8](der)
        var idx = 0
        func readLength() throws -> Int {
            guard idx < bytes.count else { throw NSError(domain: "ADBRSAKey", code: 10) }
            let first = bytes[idx]; idx += 1
            if first & 0x80 == 0 { return Int(first) }
            let numBytes = Int(first & 0x7F)
            guard idx + numBytes <= bytes.count else { throw NSError(domain: "ADBRSAKey", code: 11) }
            var len = 0
            for _ in 0..<numBytes {
                len = (len << 8) | Int(bytes[idx])
                idx += 1
            }
            return len
        }
        guard idx < bytes.count, bytes[idx] == 0x30 else { throw NSError(domain: "ADBRSAKey", code: 12) }
        idx += 1
        _ = try readLength()
        guard idx < bytes.count, bytes[idx] == 0x02 else { throw NSError(domain: "ADBRSAKey", code: 13) }
        idx += 1
        let modLen = try readLength()
        guard idx + modLen <= bytes.count else { throw NSError(domain: "ADBRSAKey", code: 14) }
        var mod = Array(bytes[idx..<(idx + modLen)])
        if mod.count == 257 && mod[0] == 0x00 {
            mod.removeFirst()
        }
        while mod.count < 256 {
            mod.insert(0, at: 0)
        }
        return Array(mod.suffix(256))
    }

    /// Builds the 524-byte Android RSAPublicKey struct: len(64), n0inv, n[64], rr[64], exponent(65537)
    private static func buildAndroidRSAPublicKeyStruct(modulusBigEndian: [UInt8]) -> Data {
        let wordCount = 64
        var n = [UInt32](repeating: 0, count: wordCount)
        for i in 0..<wordCount {
            let byteOffset = 256 - (i + 1) * 4
            let b3 = UInt32(modulusBigEndian[byteOffset])
            let b2 = UInt32(modulusBigEndian[byteOffset + 1])
            let b1 = UInt32(modulusBigEndian[byteOffset + 2])
            let b0 = UInt32(modulusBigEndian[byteOffset + 3])
            n[i] = (b3 << 24) | (b2 << 16) | (b1 << 8) | b0
        }

        // n0inv = -1 / N[0] mod 2^32 via Newton-Raphson
        let n0 = n[0]
        var inv: UInt32 = 1
        for _ in 0..<5 {
            inv = inv &* (2 &- n0 &* inv)
        }
        let n0inv: UInt32 = 0 &- inv

        // rr = 2^4096 mod N using simple 65-word shift-and-subtract (4096 steps, <1ms)
        var rr = [UInt32](repeating: 0, count: wordCount + 1)
        rr[0] = 1
        for _ in 0..<(wordCount * 32 * 2) {
            var carry: UInt32 = 0
            for i in 0..<(wordCount + 1) {
                let nextCarry = rr[i] >> 31
                rr[i] = (rr[i] << 1) | carry
                carry = nextCarry
            }
            // Compare rr >= n
            var ge = (rr[wordCount] != 0)
            if !ge {
                ge = true
                for i in stride(from: wordCount - 1, through: 0, by: -1) {
                    if rr[i] != n[i] {
                        ge = rr[i] > n[i]
                        break
                    }
                }
            }
            if ge {
                var borrow: UInt64 = 0
                for i in 0..<wordCount {
                    let a = UInt64(rr[i])
                    let b = UInt64(n[i]) + borrow
                    if a >= b {
                        rr[i] = UInt32(a - b)
                        borrow = 0
                    } else {
                        rr[i] = UInt32((a + (1 << 32)) - b)
                        borrow = 1
                    }
                }
                rr[wordCount] = rr[wordCount] &- UInt32(borrow)
            }
        }

        var out = Data(capacity: 524)
        func appendLE(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        appendLE(UInt32(wordCount))
        appendLE(n0inv)
        for w in n { appendLE(w) }
        for i in 0..<wordCount { appendLE(rr[i]) }
        appendLE(UInt32(65537))
        return out
    }
}
