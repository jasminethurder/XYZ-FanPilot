import Foundation
import IOKit

/// Power-management details shared by the app and the helper.
public enum SystemPower {
    // IOKit message codes. They are C macros (iokit_common_msg) that Swift does not import.
    public static let messageCanSystemSleep: UInt32 = 0xE000_0270
    public static let messageSystemWillSleep: UInt32 = 0xE000_0280
    public static let messageSystemWillNotSleep: UInt32 = 0xE000_0290
    public static let messageSystemHasPoweredOn: UInt32 = 0xE000_0300
    public static let messageSystemWillPowerOn: UInt32 = 0xE000_0320

    private static let rootDomain: io_registry_entry_t =
        IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))

    /// Whether the built-in display's lid is closed; nil on Macs without a lid.
    /// A cheap registry lookup (no SMC traffic), fine to call on every poll.
    public static func isLidClosed() -> Bool? {
        guard rootDomain != 0,
              let value = IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString,
                                                          kCFAllocatorDefault, 0)?.takeRetainedValue()
        else { return nil }
        return (value as? NSNumber)?.boolValue
    }
}
