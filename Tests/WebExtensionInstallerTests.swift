import CryptoKit
import Foundation

@main enum WebExtensionInstallerTests {
    static func rejected(_ label: String, _ body: () throws -> Void) throws {
        do { try body() } catch { return }
        throw TestFailure(description: "Unexpected acceptance: \(label)")
    }

    static func main() async {
        do {
            let id = "ficfmibkjjnpogdcfhfokmihanoldbfe"
            let host = "chromewebstore.google.com"
            let path = "/detail/file-icons-for-github-and/\(id)"
            try require(StoreSite.extensionID(URL(string: "https://\(host)\(path)?hl=ru")) == id, "Expected official detail page")
            try require(StoreSite.extensionID(URL(string: "https://\(host)/detail/\(id)")) == id)
            for bad in ["http://\(host)\(path)", "https://\(host).invalid\(path)", "https://example.org/?u=\(path)",
                        "https://\(host):9443\(path)", "https://user@\(host)\(path)", "https://\(host)\(path)/more",
                        "https://\(host)/detail/abc%2Fdef/\(id)", "https://\(host)/detail/\(id)a", "https://\(host)/detail/zz\(id.dropFirst(2))"] {
                try require(StoreSite.extensionID(URL(string: bad)) == nil, "Reject unrelated or malformed detail URL")
            }
            try require(!StoreSite.allowsPayload(URL(string: "https://clients2.googleusercontent.com.invalid/crx/blobs/bad")))
            try require(!StoreSite.allowsPayload(URL(string: "https://clients2.googleusercontent.com/other")))
            try require(!StoreSite.allowsPayload(URL(string: "http://clients2.googleusercontent.com/crx/blobs/a")))
            try require(StoreSite.allowsPayload(URL(string: "https://clients2.googleusercontent.com/crx/blobs/test")))
            try rejected("not a CRX") { _ = try StorePackage.archive(Data(repeating: 1, count: 40), id: id) }
            for path in ["../bad", "a/../bad", "/tmp/x", "a\\x", "a//b", "./x", "c:bad", "a/\0", "a/./b"] {
                try rejected("path") { _ = try StoreArchive.components(path) }
            }
            for path in ["icon.png","build/icons/a.png","_locales/ru/messages.json"] {
                try require(try !StoreArchive.components(path).isEmpty)
            }
            print("PASS: HTTPS store detail and redirect eligibility, path isolation")
            // A developer signature alone is not a Chrome Web Store attestation.
            let key = P256.Signing.PrivateKey()
            let publicKey = key.publicKey.derRepresentation
            let keyID = SHA256.hash(data:publicKey).prefix(16)
            let developerID = String(decoding:keyID.flatMap { [97 + ($0 >> 4), 97 + ($0 & 15)] }, as:UTF8.self)
            let signed = Data([10,16]) + keyID
            let sample = Data("test".utf8)
            let message = Data("CRX3 SignedData\0".utf8) + Data([18,0,0,0]) + signed + sample
            let signature = try key.signature(for:message).derRepresentation
            let proof = Data([10,UInt8(publicKey.count)]) + publicKey + Data([18,UInt8(signature.count)]) + signature
            let header = Data([26, UInt8(proof.count & 127) | 128, 1]) + proof + Data([130,241,4,18]) + signed
            let developerOnly = Data("Cr24".utf8) + Data([3,0,0,0,UInt8(header.count),0,0,0]) + header + sample
            try rejected("missing store proof") { _ = try StorePackage.archive(developerOnly, id:developerID) }
            print("PASS: refusing a developer-only CRX3 signature")
            if CommandLine.arguments.count >= 2 {
                let id = "epailonghjlgjiofdakmjonkflbhpccm"
                let package = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
                let bytes = try StorePackage.archive(package, id: id)
                var changed = package
                changed[changed.count - 20] ^= 1
                try rejected("package change") { _ = try StorePackage.archive(changed, id: id) }
                try rejected("ID mismatch") { _ = try StorePackage.archive(package, id: String(repeating:"a",count:32)) }
                // Test ZIP constraints separately after validation of the genuine bytes.
                let central = bytes.suffix(6).prefix(4).reversed().reduce(0) { $0 * 256 + Int($1) }
                try require(central + 46 < bytes.count)
                for (label, offset, patch): (String, Int, [UInt8]) in [
                    ("symlink", 40, [0xff,0xa1]),
                    ("oversized entry", 24, [255,255,255,255]),
                    ("CRC", 16, [bytes[central + 16] ^ 1])
                ] {
                    var corrupt = bytes
                    corrupt.replaceSubrange((central + offset)..<(central + offset + patch.count), with:patch)
                    try rejected(label) {
                        let invalid = try StoreArchive.unpack(corrupt)
                        try? FileManager.default.removeItem(at:invalid)
                    }
                }
                let folder = try StoreArchive.unpack(bytes)
                defer { try? FileManager.default.removeItem(at:folder) }
                let manifest = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
                try require(!manifest.isEmpty)
                print("PASS: authenticated public extension, tampering, ID mismatch, bounded extraction")
            }
        } catch { reportTestFailure(error) }
    }
}
