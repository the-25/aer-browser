import AppKit
import WebKit

/// Each file is an unmodified public store CRX3. The native installer must
/// reach consent or a precise rejection, without ever running customer code.
@main enum StoreReviewMatrix {
    @MainActor static func main() async {
        do {
            setbuf(stdout,nil)
            guard #available(macOS 15.4, *) else { return }
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            let fixtures = URL(fileURLWithPath:CommandLine.arguments[1])
            let files = try FileManager.default.contentsOfDirectory(at:fixtures, includingPropertiesForKeys:nil)
                .filter { $0.pathExtension == "crx" }.sorted { $0.path < $1.path }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aer-reviews-"+UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:dir) }
            let lib = ExtensionLibrary(root:dir,dataStore:.nonPersistent())
            defer {lib.shutdown()}
            await lib.restore()
            var allowed = Set<String>()
            for file in files {
                let id = file.deletingPathExtension().lastPathComponent
                let bytes = try Data(contentsOf:file)
                _ = try StorePackage.archive(bytes,id:id)
                var review = false
                do {
                    let added = try await lib.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { item in
                        review = true
                        if let lists = item.domainFilters {
                            print(id,"filter import only",lists.names,lists.domains.count)
                        } else { print(id,"review",item.permissions,item.sites) }
                        return false
                    }
                    try require(!added && review)
                    allowed.insert(id)
                } catch let error as ExtensionLimit {
                    try require(!review)
                    print(id,"blocked",error)
                } catch StoreFailure.expandedSize {
                    try require(!review)
                    print(id,"blocked","expandedSize")
                } catch StoreFailure.archive {
                    try require(!review)
                    print(id,"blocked","archive")
                }
                try require(lib.items.isEmpty && lib.controller.extensionContexts.isEmpty && !FileManager.default.fileExists(atPath:dir.path))
            }
            print("Verified packages:",files.count,"consent then cancelled:",allowed.count)
            let reviewed: Set<String> = [
                "ddkjiahejlhfcafbddmgiahcphecmpfh", // Separate data-only consent; no installation of code.
                "ldgfbffkinooeloadekpmfoklnobpien", // Isolated panel only, no tab or host grants.
                "hmoohbfpbflfcbiffjilnkpkghkemnbf", "jcbmcnpepaddcedmjdcmhbekjhbfnlff",
                "khncfooichmfjbepaaaebmommgaepoid", "bnomihfieiccainjcjblhegjgglakjdd", "paponcgjfojgemddooebbgniglhkajkj",
                "aapbdbdomjkkjkaonfhkkikfgjllcleb", "jabopobgcpjmedljpbcaablpmlmfcogm", "libfohinhikkelmnjdjafgpfchcckfnl"
            ]
            let ids = Set(files.map { $0.deletingPathExtension().lastPathComponent })
            try require(!files.isEmpty && allowed == reviewed.intersection(ids), "Unexpected install review set")
            try require(!allowed.contains("mgijmajocgfcbeboacabfgobmjgjcoja"),"Unsupported dictionary must not install")
        } catch {reportTestFailure(error)}
    }
}
