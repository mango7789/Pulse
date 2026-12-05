import Foundation
import IOKit

/// Reads battery levels of connected Bluetooth peripherals (AirPods, Magic Mouse/Keyboard/Trackpad,
/// and standard HID Bluetooth devices) using pure IOKit HID services — ZERO Bluetooth TCC prompt.
/// Only runs when the popover is open, throttled to every 10s.
final class BluetoothCollector {
    private var cachedDevices: [BluetoothBatteryDevice] = []
    private var lastSampleUptime: TimeInterval = 0

    func invalidateCache() {
        lastSampleUptime = 0
    }

    func sample() -> [BluetoothBatteryDevice] {
        let now = ProcessInfo.processInfo.systemUptime
        if lastSampleUptime > 0 && (now - lastSampleUptime) < 10.0 {
            return cachedDevices
        }
        lastSampleUptime = now

        var byID: [String: BluetoothBatteryDevice] = [:]
        collectIOKitHIDDevices(into: &byID)

        let sorted = byID.values.sorted { lhs, rhs in
            if lhs.batteryPercent != rhs.batteryPercent {
                return lhs.batteryPercent < rhs.batteryPercent
            }
            return lhs.name < rhs.name
        }
        cachedDevices = sorted
        return sorted
    }

    private func collectIOKitHIDDevices(into map: inout [String: BluetoothBatteryDevice]) {
        let classNames = [
            "AppleDeviceManagementHIDEventService",
            "IOBluetoothHIDDriver",
            "BNBMouseDevice",
            "BNBTrackpadDevice",
            "AppleBluetoothHIDKeyboard"
        ]

        for className in classNames {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(
                kIOMainPortDefault,
                IOServiceMatching(className),
                &iterator
            ) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(iterator) }

            var service = IOIteratorNext(iterator)
            while service != 0 {
                defer {
                    IOObjectRelease(service)
                    service = IOIteratorNext(iterator)
                }

                guard let pctNum = IORegistryEntryCreateCFProperty(
                    service,
                    "BatteryPercent" as CFString,
                    kCFAllocatorDefault,
                    0
                )?.takeRetainedValue() as? NSNumber else {
                    continue
                }
                let pct = pctNum.intValue
                guard pct >= 0 && pct <= 100 else { continue }

                let product = (IORegistryEntryCreateCFProperty(
                    service,
                    "Product" as CFString,
                    kCFAllocatorDefault,
                    0
                )?.takeRetainedValue() as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

                let addr = (IORegistryEntryCreateCFProperty(
                    service,
                    "DeviceAddress" as CFString,
                    kCFAllocatorDefault,
                    0
                )?.takeRetainedValue() as? String)?.lowercased()

                let name = (product?.isEmpty == false) ? product! : "蓝牙外设"
                let id = addr ?? name.lowercased()
                let icon = inferIcon(name: name)

                map[id] = BluetoothBatteryDevice(
                    id: id,
                    name: name,
                    iconName: icon,
                    batteryPercent: pct,
                    detailText: nil
                )
            }
        }
    }

    private func inferIcon(name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("airpods max") || lower.contains("headphone") || lower.contains("beats") || lower.contains("wh-1000") {
            return "headphones"
        }
        if lower.contains("airpods") || lower.contains("buds") || lower.contains("pods") {
            return "airpodspro"
        }
        if lower.contains("mouse") || lower.contains("鼠标") || lower.contains("mx master") || lower.contains("anywhere") {
            return "computermouse"
        }
        if lower.contains("trackpad") || lower.contains("触控板") {
            return "rectangle.and.hand.point.up.left"
        }
        if lower.contains("keyboard") || lower.contains("键盘") || lower.contains("hhkb") || lower.contains("keychron") {
            return "keyboard"
        }
        return "dot.radiowaves.left.and.right"
    }
}
