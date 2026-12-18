import Foundation
import WebKit

/// Use unmodified official CRX3 files only; no install, WebKit script or
/// network until separate explicit native runtime checks.
@main enum StorePackageCompatibilityTests {
    @MainActor static func main() async {
        do {
            guard #available(macOS 15.4, *) else { return }
            let root = URL(fileURLWithPath:CommandLine.arguments[1])
            let google = "aapbdbdomjkkjkaonfhkkikfgjllcleb"
            let adobe = "kjchkpkjpiloipaonppkmepcbhcncedo"
            let shazam = "mmioliijnhnoblpgimnlajmefafdfilb"
            for id in [google,adobe,shazam] {
                let bytes = try Data(contentsOf:root.appendingPathComponent(id+".crx"))
                let archive = try StorePackage.archive(bytes,id:id)
                var tampered = bytes
                tampered[tampered.count - 1] ^= 1
                do {
                    _ = try StorePackage.archive(tampered,id:id)
                    throw TestFailure(description:"An altered signed package passed verification")
                } catch StoreFailure.signature {}
                let folder = try StoreArchive.unpack(archive)
                defer { try? FileManager.default.removeItem(at:folder) }
                let extensionInfo = try await WKWebExtension(resourceBaseURL:folder)
                print("PASS",id,"verified CRX3 and bounded ZIP",bytes.count)
                do {
                    let permissions = try ExtensionPolicy.check(extensionInfo)
                    try require(id == google && Set(permissions) == ["contextMenus","storage"])
                    print("PASS: Translate toolbar only; no page script grants")
                } catch let reason as ExtensionLimit {
                    switch id {
                    case adobe: try require(reason.message.contains("side panel"))
                    case shazam: try require(reason.message.contains("tab capture"))
                    default: throw reason
                    }
                    print("PASS",reason.message)
                }
            }
        } catch { reportTestFailure(error) }
    }
}
