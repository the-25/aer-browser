import CryptoKit
import Foundation
import Security
import zlib

enum StoreFailure: Error {
    case wrongSite, download, size, runtimeSize, signature, archive, expandedSize, unsupported, storage
}

enum StoreSite {
    static func validID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (97...112).contains($0) }
    }

    private static func destination(_ url: URL?) -> URLComponents? {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443 else { return nil }
        return parts
    }

    static func extensionID(_ url: URL?) -> String? {
        guard let parts = destination(url), parts.host?.lowercased() == "chromewebstore.google.com" else { return nil }
        let path = parts.percentEncodedPath.components(separatedBy: "/")
        guard (3...4).contains(path.count), path[0].isEmpty, path[1] == "detail",
              let id = path.last, validID(id) else { return nil }
        if path.count == 4 {
            guard let slug = path[2].removingPercentEncoding, !slug.isEmpty, slug != ".", slug != "..",
                  !slug.contains("/"), !slug.contains("\\"), !slug.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        }
        return id
    }

    static func allowsPayload(_ url: URL?) -> Bool {
        guard let parts = destination(url), parts.host == "clients2.googleusercontent.com",
              parts.percentEncodedPath.hasPrefix("/crx/blobs/"), !parts.percentEncodedPath.contains(".."),
              !parts.percentEncodedPath.contains("%"), parts.fragment == nil else { return false }
        return true
    }
}

private extension Data {
    func number(_ index: Int, _ width: Int = 4) throws -> Int {
        guard index >= 0, index <= count - width else { throw StoreFailure.archive }
        var n = 0
        for i in 0..<width { n |= Int(self[startIndex + index + i]) << (8 * i) }
        return n
    }
}

/// CRX3: chromium/src/components/crx_file/{crx3.proto,crx_verifier.cc}.
/// Verify both the extension's identity and the production store credential.
enum StorePackage {
    static let maxSize = 64 * 1024 * 1024
    // The additional 24 MiB are available solely to data-only imports.
    static let transferLimit = 88 * 1024 * 1024
    private static let publisherSPKI = "61f7f2a6bfcf74cd0bc1fe2497cc9b04254c658f79f2145392867ea8366367cf"

    // All of the supported protobuf fields are length-delimited. Unknown wire
    // formats, duplicate singleton fields and oversized messages fail closed.
    private static func fields(_ bytes: Data) throws -> [Int: [Data]] {
        var cursor = 0
        var result: [Int: [Data]] = [:]
        func integer() throws -> Int {
            var value = 0
            for n in 0..<5 {
                guard cursor < bytes.count else { throw StoreFailure.signature }
                let digit = Int(bytes[cursor]); cursor += 1
                value |= (digit & 127) << (7 * n)
                if digit < 128 { return value }
            }
            throw StoreFailure.signature
        }
        var remaining = 24
        while cursor < bytes.count {
            let tag = try integer()
            let size = try integer()
            guard remaining > 0, tag & 7 == 2, tag >> 3 > 0, size <= bytes.count - cursor else { throw StoreFailure.signature }
            remaining -= 1
            result[tag >> 3, default: []].append(bytes.subdata(in: cursor..<(cursor + size)))
            cursor += size
        }
        return result
    }

    private static func one(_ fields: [Int: [Data]], _ key: Int) throws -> Data {
        guard let group = fields[key], group.count == 1, let value = group.first, !value.isEmpty else { throw StoreFailure.signature }
        return value
    }

    static func archive(_ bytes: Data, id: String, dataOnly: Bool = false) throws -> Data {
        guard bytes.startIndex == 0, StoreSite.validID(id),
              (12...(dataOnly ? transferLimit : maxSize)).contains(bytes.count),
              bytes.starts(with: "Cr24".utf8), try bytes.number(4) == 3 else { throw StoreFailure.signature }
        let offset = 12 + (try bytes.number(8))
        guard offset <= 1024 * 1024, offset < bytes.count else { throw StoreFailure.signature }
        let header = try fields(bytes.subdata(in: 12..<offset))
        let signed = try one(header, 10000)
        let identity = try one(fields(signed), 1)
        let claimed = identity.flatMap { [97 + ($0 >> 4), 97 + ($0 & 15)] }
        guard identity.count == 16, String(decoding: claimed, as: UTF8.self) == id else { throw StoreFailure.signature }
        var hash = SHA256()
        hash.update(data: Data("CRX3 SignedData\0".utf8))
        var length = UInt32(signed.count).littleEndian
        withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
        hash.update(data: signed)
        // Preserve the mapped, immutable backing for a large data-only import.
        let archive = dataOnly ? bytes[offset...] : bytes.subdata(in: offset..<bytes.count)
        hash.update(data: archive)
        let digest = hash.finalize()
        var owner = false, producer = false
        // Verify the independent store proof before considering any legacy
        // developer key. The P-256 signature binds BOTH the ID and full ZIP.
        for algorithm in [3, 2] {
            for data in header[algorithm] ?? [] {
                let proof = try fields(data)
                let key = try one(proof, 1), signature = try one(proof, 2)
                guard key.count < 2048, signature.count < 2048 else { throw StoreFailure.signature }
                let fingerprint = SHA256.hash(data: key)
                if algorithm == 3 {
                    let pub = try P256.Signing.PublicKey(derRepresentation: key)
                    guard pub.isValidSignature(try .init(derRepresentation: signature), for: digest) else { throw StoreFailure.signature }
                    if fingerprint.map({ String(format: "%02x", $0) }).joined() == publisherSPKI { producer = true }
                } else {
                    let options: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
                    guard let pub = SecKeyCreateWithData(key as CFData, options as CFDictionary, nil),
                          let attributes = SecKeyCopyAttributes(pub) as? [CFString:Any],
                          let bits = attributes[kSecAttrKeySizeInBits] as? Int,
                          bits >= 2048 || (producer && bits == 1024 && fingerprint.prefix(16).elementsEqual(identity)),
                          SecKeyVerifySignature(pub, .rsaSignatureDigestPKCS1v15SHA256, Data(digest) as CFData, signature as CFData, nil)
                    else { throw StoreFailure.signature }
                }
                if fingerprint.prefix(16).elementsEqual(identity) { owner = true }
            }
        }
        guard producer && owner else { throw StoreFailure.signature }
        return archive
    }
}

/// One ZIP interpretation, no shell or system-wide unpack action. Never restore
/// permissions, extended attributes, symlinks or special files from a package.
enum StoreArchive {
    static func components(_ name: String) throws -> [String] {
        guard !name.isEmpty, name.utf8.count <= 700, !name.contains("\\"), !name.contains(":"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw StoreFailure.archive }
        let parts = name.components(separatedBy: "/")
        guard parts.count <= 24, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count < 240 }) else {
            throw StoreFailure.archive
        }
        return parts
    }

    private static func decode(_ data: Data, size: Int, method: Int) throws -> Data {
        if method == 0, data.count == size { return data }
        guard method == 8 else { throw StoreFailure.archive }
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw StoreFailure.archive }
        defer { inflateEnd(&stream) }
        var output = Data(count: size + 1)
        let status = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { dest in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = dest.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(dest.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_out == size, stream.total_in == data.count else { throw StoreFailure.archive }
        output.removeLast()
        return output
    }

    /// Explicit selections never materialize unrequested package resources.
    /// The normal executable unpacker retains its independent, lower limits.
    static func unpack(_ zip: Data, selection: [String:Int]? = nil) throws -> URL {
        let end = zip.count - 22
        let onlyData = selection != nil
        func slice(_ range:Range<Int>) -> Data {
            zip.subdata(in:(zip.startIndex+range.lowerBound)..<(zip.startIndex+range.upperBound))
        }
        var extracted = Set<String>(), written = 0
        guard zip.count <= (onlyData ? StorePackage.transferLimit : StorePackage.maxSize), end >= 0, try zip.number(end) == 0x06054b50,
              try zip.number(end + 4) == 0, try zip.number(end + 20, 2) == 0 else { throw StoreFailure.archive }
        let count = try zip.number(end + 10, 2)
        let central = try zip.number(end + 16)
        guard (1...4096).contains(count), try zip.number(end + 8, 2) == count,
              try central + zip.number(end + 12) == end else { throw StoreFailure.archive }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("aer-extension-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var success = false
        defer { if !success { try? fm.removeItem(at: root) } }
        var names = Set<String>()
        var cursor = central, total = 0
        for _ in 0..<count {
            try Task.checkCancellation()
            guard cursor + 46 <= end, try zip.number(cursor) == 0x02014b50 else { throw StoreFailure.archive }
            let flags = try zip.number(cursor + 8, 2), method = try zip.number(cursor + 10, 2)
            let crc = try zip.number(cursor + 16), compressed = try zip.number(cursor + 20), size = try zip.number(cursor + 24)
            let nameSize = try zip.number(cursor + 28, 2), mode = try zip.number(cursor + 38) >> 16
            let local = try zip.number(cursor + 42), nameStart = cursor + 46
            total += size
            guard [0,8].contains(method), flags & ~0x80e == 0, try zip.number(cursor + 34, 2) == 0,
                  nameStart + nameSize <= end, local + 30 <= central else { throw StoreFailure.archive }
            guard size <= 48*1024*1024, total <= (onlyData ? 384 : 96)*1024*1024 else { throw StoreFailure.expandedSize }
            let encoded = slice(nameStart..<(nameStart + nameSize))
            guard let name = String(data: encoded, encoding: .utf8), try zip.number(local) == 0x04034b50,
                  try zip.number(local + 6, 2) == flags, try zip.number(local + 8, 2) == method,
                  try zip.number(local + 26, 2) == nameSize else { throw StoreFailure.archive }
            let directory = name.hasSuffix("/")
            let parts = try components(directory ? String(name.dropLast()) : name)
            let fileKind = mode & 0xf000
            let normalized = parts.joined(separator: "/").precomposedStringWithCanonicalMapping.lowercased()
            guard (fileKind == 0 || fileKind == (directory ? 0x4000 : 0x8000)), names.insert(normalized).inserted else { throw StoreFailure.archive }
            let start = try local + 30 + nameSize + zip.number(local + 28, 2)
            guard start + compressed <= central,
                  slice((local + 30)..<(local + 30 + nameSize)) == encoded else { throw StoreFailure.archive }
            cursor = try nameStart + nameSize + zip.number(cursor + 30, 2) + zip.number(cursor + 32, 2)
            if let selection {
                guard let limit = selection[name] else { continue }
                written += size
                guard !directory, size <= limit, size <= 10*1024*1024, written <= 20*1024*1024 else {
                    throw StoreFailure.expandedSize
                }
                extracted.insert(name)
            }
            let file = parts.reduce(root) { $0.appendingPathComponent($1, isDirectory: false) }
            let parent = directory ? file : file.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if directory {
                guard size == 0 else { throw StoreFailure.archive }
            } else {
                let data = try decode(slice(start..<(start + compressed)), size: size, method: method)
                let check = data.withUnsafeBytes { raw in crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(raw.count)) }
                guard check == crc else { throw StoreFailure.archive }
                try data.write(to: file, options: .withoutOverwriting)
            }
        }
        if let selection, Set(selection.keys) != extracted { throw StoreFailure.archive }
        guard cursor == end, names.contains("manifest.json") else { throw StoreFailure.archive }
        success = true
        return root
    }
}
