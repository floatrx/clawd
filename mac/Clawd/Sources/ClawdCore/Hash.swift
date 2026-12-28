import CryptoKit
import Foundation

/// The hashes the bridge took from Hammerspoon (`hs.hash.SHA256`, `hs.hash.hmacSHA256`): lowercase hex text.
public enum Hash {
    /// SHA-256 of `data`, as 64 lowercase hex characters.
    public static func sha256Hex<D: DataProtocol>(_ data: D) -> String {
        hex(SHA256.hash(data: data))
    }

    /// SHA-256 of the UTF-8 bytes of `text`, as 64 lowercase hex characters.
    public static func sha256Hex(_ text: String) -> String { sha256Hex(Data(text.utf8)) }

    /// HMAC-SHA256 of `text` under `key`, as 64 lowercase hex characters. The key is the UTF-8 bytes of the text
    /// as given (a knob's key is hex text and is used as is, not hex-decoded), as `hs.hash.hmacSHA256` does.
    public static func hmacSHA256Hex(key: String, _ text: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: Data(key.utf8)))
        return hex(mac)
    }

    private static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        for b in bytes {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
