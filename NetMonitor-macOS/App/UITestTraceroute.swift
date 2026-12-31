import Foundation
import NetMonitorCore

/// The Traceroute page's UI-test seam (#811): with `--uitesting` and `UITEST_NOROUTE=1` in a Debug build, traces
/// come from `NoRouteTraceroute`. Everything else, and every release build, gets nil.
enum UITestTraceroute {
    static var service: (any TracerouteServiceProtocol)? {
        #if DEBUG
        let process = ProcessInfo.processInfo
        if process.arguments.contains("--uitesting"), process.environment["UITEST_NOROUTE"] == "1" { return NoRouteTraceroute() }
        #endif
        return nil
    }
}
