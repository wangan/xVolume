// Physical DriverKit peer test. Never logs in to a NAS or publishes a LUN.
// Sign separate app-like wrappers to test OS-provided peer identities.
import Foundation
import IOKit

func report(_ event: String, _ details: [String: Any] = [:]) {
    var value = details
    value["event"] = event
    value["pid"] = ProcessInfo.processInfo.processIdentifier
    value["bundleID"] = Bundle.main.bundleIdentifier ?? ""
    value["NASConnected"] = false
    value["LUNPublished"] = false
    let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
    fflush(stdout)
}
func hex(_ value: kern_return_t) -> String { "0x" + String(UInt32(bitPattern: value), radix: 16) }

let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "open"
guard ["open", "hold"].contains(mode) else { exit(64) }
let matching = ["IOPropertyMatch": [
    "IOUserClass": "xVolumeDext",
    "IOUserServerName": "io.wangan.xvolume.dext",
]] as CFDictionary
let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
guard service != 0 else { report("service_not_found"); exit(4) }
var registryID: UInt64 = 0
IORegistryEntryGetRegistryEntryID(service, &registryID)
var connection: io_connect_t = 0
let opened = IOServiceOpen(service, mach_task_self_, 0, &connection)
IOObjectRelease(service)
report("open", ["result": hex(opened), "registryID": registryID])
guard opened == KERN_SUCCESS, connection != 0 else { exit(2) }
if mode == "open" {
    IOServiceClose(connection)
    exit(0)
}
var address: mach_vm_address_t = 0
var size: mach_vm_size_t = 0
let mapped = IOConnectMapMemory64(connection, 2, mach_task_self_, &address, &size, IOOptionBits(kIOMapAnywhere))
report("map", ["result": hex(mapped), "bytes": size])
guard mapped == KERN_SUCCESS else { IOServiceClose(connection); exit(3) }
report("holding_arena")
_ = readLine()
var values = [UInt64](repeating: 0, count: 12)
var count: UInt32 = 12
let stats = values.withUnsafeMutableBufferPointer {
    IOConnectCallScalarMethod(connection, 6, nil, 0, $0.baseAddress, &count)
}
report("owner_after_observer", ["result": hex(stats), "inflight": values[8], "aborted": values[5]])
IOConnectUnmapMemory64(connection, 2, mach_task_self_, address)
IOServiceClose(connection)
report("closed")
exit(stats == KERN_SUCCESS ? 0 : 5)
