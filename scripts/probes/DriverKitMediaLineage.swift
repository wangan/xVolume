// Read-only IORegistry ancestry proof for one named BSD device.
import Foundation
import IOKit

guard CommandLine.arguments.count == 2 else { exit(64) }
let bsd = CommandLine.arguments[1]
guard bsd.range(of: "^disk[0-9]+(s[0-9]+)*$", options: .regularExpression) != nil else { exit(64) }
let wanted = "io.wangan.xvolume.dext"
var entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
guard entry != 0 else { exit(2) }
var ancestors: [[String: Any]] = []
var found = false
for _ in 0..<64 {
    var item: [String: Any] = [:]
    var id: UInt64 = 0
    IORegistryEntryGetRegistryEntryID(entry, &id)
    item["registryID"] = id
    if let value = IORegistryEntryCreateCFProperty(entry, "IOUserServerName" as CFString,
                                                  kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
        item["server"] = value
        found = value == wanted
    }
    ancestors.append(item)
    if found { IOObjectRelease(entry); entry = 0; break }
    var parent: io_registry_entry_t = 0
    let kr = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
    IOObjectRelease(entry)
    entry = 0
    guard kr == KERN_SUCCESS, parent != 0 else { break }
    entry = parent
}
if entry != 0 { IOObjectRelease(entry) }
let data = try! JSONSerialization.data(withJSONObject: [
    "bsd": bsd, "isolatedHostDriverAncestor": found, "ancestors": ancestors,
], options: [.prettyPrinted, .sortedKeys])
print(String(decoding: data, as: UTF8.self))
exit(found ? 0 : 1)
