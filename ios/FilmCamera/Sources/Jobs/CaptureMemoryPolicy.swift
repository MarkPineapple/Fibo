import Foundation
import UIKit

protocol CaptureMemoryBudgeting {
    func fits(cameraLive: Bool) -> Bool
}

struct CaptureMemoryPolicy: CaptureMemoryBudgeting {
    static let requiredFullBytes: UInt64 = 1004 << 20
    static let appReserve: UInt64 = 150 << 20
    static let cameraReserve: UInt64 = 420 << 20
    static let floorReserve: UInt64 = 600 << 20
    static let keep = 0.85

    static func subtract(_ a: UInt64, _ b: UInt64) -> UInt64 { a > b ? a - b : 0 }

    static func fits(appAvailable: UInt64, phoneHeadroom: UInt64, cameraLive: Bool) -> Bool {
        let appSide = subtract(appAvailable, appReserve)
        let phoneSide = subtract(subtract(phoneHeadroom, cameraLive ? cameraReserve : 0), floorReserve)
        return Double(requiredFullBytes) <= Double(min(appSide, phoneSide)) * keep
    }

    func fits(cameraLive: Bool) -> Bool {
        let available = UInt64(max(0, os_proc_available_memory()))
        return Self.fits(appAvailable: available, phoneHeadroom: Self.hostHeadroom(), cameraLive: cameraLive)
    }

    static func hostHeadroom() -> UInt64 {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let page = UInt64(vm_kernel_page_size)
        return (UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.purgeable_count)) * page
    }
}
