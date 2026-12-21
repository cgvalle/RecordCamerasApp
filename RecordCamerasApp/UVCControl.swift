import Foundation
import IOKit
import IOUSBHost

/// Talks directly to a USB (UVC) webcam, for controls AVFoundation doesn't offer on
/// macOS, such as manual focus and exposure. Values live in the camera itself, so they
/// persist until it is unplugged, whichever app set them.
final class UVCControl {
    struct Range {
        let min: Int
        let max: Int
        let step: Int
    }

    private let device: IOUSBHostDevice
    /// wIndex for camera terminal requests: (terminal ID << 8) | VideoControl interface.
    private let index: UInt16

    // UVC 1.5, table A-12 (camera terminal control selectors) and A-8 (request codes).
    private enum Selector: UInt8 {
        case autoExposureMode = 0x02
        case exposureTimeAbsolute = 0x04
        case focusAbsolute = 0x06
        case focusAuto = 0x08
    }
    private enum Request: UInt8 {
        case setCur = 0x01, getCur = 0x81, getMin = 0x82, getMax = 0x83, getRes = 0x84
    }

    // bAutoExposureMode bits (UVC 1.5, 4.2.2.1.2).
    private static let exposureManual = 0x01
    private static let exposureAuto = 0x02
    private static let exposureAperturePriority = 0x08

    /// Opens the USB device behind an AVCaptureDevice uniqueID. Returns nil for non-USB cameras.
    init?(uniqueID: String) {
        guard let location = Self.location(uniqueID: uniqueID),
              let service = Self.service(location: location) else { return nil }
        defer { IOObjectRelease(service) }

        guard let device = try? IOUSBHostDevice(__ioService: service, options: [], queue: nil,
                                                interestHandler: nil),
              let index = Self.cameraTerminalIndex(device) else { return nil }
        self.device = device
        self.index = index
    }

    deinit { device.destroy() }

    // MARK: Focus

    /// Manual focus range, or nil if the camera has no adjustable focus.
    lazy var focusRange: Range? = range(.focusAbsolute, size: 2)

    var autoFocus: Bool? { read(.getCur, .focusAuto, size: 1).map { $0 != 0 } }
    var focus: Int? { read(.getCur, .focusAbsolute, size: 2) }

    @discardableResult func setAutoFocus(_ on: Bool) -> Bool { write(.focusAuto, on ? 1 : 0, size: 1) }
    @discardableResult func setFocus(_ value: Int) -> Bool { write(.focusAbsolute, value, size: 2) }

    // MARK: Exposure

    /// The auto mode to return to: whichever one the camera supports, aperture priority
    /// first (constant iris, auto shutter — what most webcams use by default).
    private lazy var autoExposureMode: Int? = {
        guard let supported = read(.getRes, .autoExposureMode, size: 1),
              supported & Self.exposureManual != 0 else { return nil }
        if supported & Self.exposureAperturePriority != 0 { return Self.exposureAperturePriority }
        if supported & Self.exposureAuto != 0 { return Self.exposureAuto }
        return nil
    }()

    /// Manual exposure time range in units of 0.1 ms, or nil if the camera can't switch
    /// between auto and manual exposure.
    lazy var exposureRange: Range? = autoExposureMode == nil ? nil : range(.exposureTimeAbsolute, size: 4)

    var autoExposure: Bool? {
        read(.getCur, .autoExposureMode, size: 1).map { $0 != Self.exposureManual }
    }
    /// Exposure time in units of 0.1 ms.
    var exposure: Int? { read(.getCur, .exposureTimeAbsolute, size: 4) }

    @discardableResult func setAutoExposure(_ on: Bool) -> Bool {
        guard let auto = autoExposureMode else { return false }
        return write(.autoExposureMode, on ? auto : Self.exposureManual, size: 1)
    }
    @discardableResult func setExposure(_ value: Int) -> Bool { write(.exposureTimeAbsolute, value, size: 4) }

    // MARK: Requests

    private func range(_ selector: Selector, size: Int) -> Range? {
        guard let min = read(.getMin, selector, size: size),
              let max = read(.getMax, selector, size: size), max > min else { return nil }
        return Range(min: min, max: max, step: Swift.max(1, read(.getRes, selector, size: size) ?? 1))
    }

    /// Reads an unsigned little-endian value of `size` bytes.
    private func read(_ request: Request, _ selector: Selector, size: Int) -> Int? {
        let data = NSMutableData(length: size)!
        guard send(0xA1, request, selector, data) else { return nil }
        let b = data.bytes.assumingMemoryBound(to: UInt8.self)
        return (0..<size).reduce(0) { $0 | Int(b[$1]) << (8 * $1) }
    }

    private func write(_ selector: Selector, _ value: Int, size: Int) -> Bool {
        let bytes = (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        return send(0x21, .setCur, selector, NSMutableData(bytes: bytes, length: size))
    }

    /// Class request to the camera terminal (bmRequestType 0x21 = set, 0xA1 = get).
    private func send(_ type: UInt8, _ request: Request, _ selector: Selector, _ data: NSMutableData) -> Bool {
        var r = IOUSBDeviceRequest()
        r.bmRequestType = type
        r.bRequest = request.rawValue
        r.wValue = UInt16(selector.rawValue) << 8
        r.wIndex = index
        r.wLength = UInt16(data.length)
        var transferred = 0
        return (try? device.__send(r, data: data, bytesTransferred: &transferred, completionTimeout: 1)) != nil
    }

    // MARK: Discovery

    /// The USB location ID in an AVCaptureDevice uniqueID such as "0x3123000046d082d"
    /// (location ID, then 4-hex vendor and product IDs; leading zeros are dropped).
    static func location(uniqueID: String) -> UInt32? {
        guard uniqueID.hasPrefix("0x"), let value = UInt64(uniqueID.dropFirst(2), radix: 16) else { return nil }
        let location = UInt32(value >> 32)
        return location == 0 ? nil : location
    }

    /// Unique IDs of the audio devices (microphones) that belong to the USB device at
    /// `location` — the same strings as their AVCaptureDevice uniqueIDs.
    static func audioDeviceIDs(location: UInt32) -> Set<String> {
        guard let service = service(location: location) else { return [] }
        defer { IOObjectRelease(service) }

        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(service, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively),
                                            &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var ids = Set<String>()
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            if let id = IORegistryEntryCreateCFProperty(entry, "IOAudioEngineGlobalUniqueID" as CFString,
                                                        kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                ids.insert(id)
            }
            IOObjectRelease(entry)
        }
        return ids
    }

    private static func service(location: UInt32) -> io_service_t? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            let id = IORegistryEntryCreateCFProperty(service, "locationID" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber
            if id?.uint32Value == location { return service }
            IOObjectRelease(service)
        }
        return nil
    }

    /// Finds the VideoControl interface and its camera input terminal in the configuration descriptor.
    private static func cameraTerminalIndex(_ device: IOUSBHostDevice) -> UInt16? {
        guard let config = device.configurationDescriptor else { return nil }
        let total = Int(config.pointee.wTotalLength)
        let bytes = UnsafeRawPointer(config).bindMemory(to: UInt8.self, capacity: total)

        var offset = 0
        var interface = 0, isVideoControl = false
        while offset + 6 <= total {
            let length = Int(bytes[offset])
            guard length > 0, offset + length <= total else { break }
            switch bytes[offset + 1] {
            case 0x04:  // interface: class 14 (video), subclass 1 (control)
                interface = Int(bytes[offset + 2])
                isVideoControl = bytes[offset + 5] == 14 && bytes[offset + 6] == 1
            case 0x24 where isVideoControl:  // class-specific: VC_INPUT_TERMINAL of type ITT_CAMERA
                let terminalType = UInt16(bytes[offset + 4]) | UInt16(bytes[offset + 5]) << 8
                if bytes[offset + 2] == 0x02, terminalType == 0x0201 {
                    return UInt16(bytes[offset + 3]) << 8 | UInt16(interface)
                }
            default:
                break
            }
            offset += length
        }
        return nil
    }
}
