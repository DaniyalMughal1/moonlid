import Foundation
import IOKit
import IOKit.pwr_mgt

/// Sleep Mac (PROTOCOL.md 6.16b): the console user's own IOKit request, the
/// same one Apple menu ▸ Sleep makes. No privileges, no settings changed,
/// never retried.
enum MacSystemSleep {
    /// Asks macOS to sleep now. False if the request was refused.
    static func sleepNow() -> Bool {
        let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        guard port != 0 else { return false }
        defer { IOServiceClose(port) }
        return IOPMSleepSystem(port) == kIOReturnSuccess
    }
}
