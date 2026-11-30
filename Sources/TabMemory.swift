import Darwin
import ObjectiveC
import WebKit

struct TabMemorySample: Equatable {
    let processID: pid_t
    let bytes: UInt64
    let isShared: Bool
}

@MainActor enum TabMemoryReader {
    /// Best-effort access to WebKit's main content process. This selector is private
    /// WebKit API, so it is guarded at runtime and is not an App Store public API.
    static func processIdentifier(of view: WKWebView) -> pid_t? {
        let selector = NSSelectorFromString("_webProcessIdentifier")
        guard view.responds(to: selector),
              let method = class_getInstanceMethod(type(of: view), selector),
              method_getNumberOfArguments(method) == 2 else { return nil }
        let returnType = method_copyReturnType(method)
        defer { free(returnType) }
        // pid_t is a signed 32-bit integer. Fail closed if a WebKit update changes
        // the getter's ABI instead of calling an implementation with the wrong type.
        guard strcmp(returnType, "i") == 0,
              let implementation = view.method(for: selector) else { return nil }
        typealias ProcessIdentifierGetter = @convention(c) (AnyObject, Selector) -> pid_t
        let getter = unsafeBitCast(implementation, to: ProcessIdentifierGetter.self)
        let processID = getter(view, selector)
        return processID > 0 ? processID : nil
    }

    /// The public macOS physical footprint of one process, in bytes. WebKit may
    /// share that process between tabs; this is not a page's complete memory use.
    static func footprint(of processID: pid_t) -> UInt64? {
        guard processID > 0 else { return nil }
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(processID, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0, usage.ri_phys_footprint > 0 else { return nil }
        return usage.ri_phys_footprint
    }
}
