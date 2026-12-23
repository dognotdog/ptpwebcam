import Combine
import Foundation
import IOKit
import os.log

private let uvcLog = Logger(subsystem: "org.ptpwebcam.PtpWebcamApp.PtpCameraAgent", category: "UVC")

// UVC 1.5 request codes (table A-8) and descriptor constants (tables A-5, B-2).
private let kUvcGetCur: UInt8 = 0x81
private let kUvcGetMin: UInt8 = 0x82
private let kUvcGetMax: UInt8 = 0x83
private let kUvcGetRes: UInt8 = 0x84
private let kUvcGetInfo: UInt8 = 0x86
private let kUvcInputTerminal: UInt8 = 0x02
private let kUvcProcessingUnit: UInt8 = 0x05
private let kUvcCameraTerminalType: UInt16 = 0x0201

/// The UVC controls shown in the menu, in menu order.
enum UvcControl: CaseIterable {
    case exposureMode, exposureTime, exposurePriority, aperture, gain
    case digitalMultiplier, digitalMultiplierLimit
    case focusAuto, focus, zoom, roll
    case whiteBalanceAuto, whiteBalanceTemperature, whiteBalanceComponentAuto
    case brightness, contrastAuto, contrast, saturation, hueAuto, hue, sharpness, gamma
    case backlightCompensation, powerLineFrequency, scanningMode, privacy

    enum Entity { case cameraTerminal, processingUnit }

    struct Spec {
        let entity: Entity
        /// Bit in the entity descriptor's bmControls.
        let bit: Int
        let selector: UInt8
        let size: Int
        var signed = false
        let name: String
        /// Value labels, for controls that aren't a plain number.
        var labels: [Int: String] = [:]
    }

    /// Bits, selectors and sizes match UVC 1.5 tables 3-6, 3-8, A-12 and A-13.
    var spec: Spec {
        let offOn = [0: "Off", 1: "On"]
        switch self {
        case .scanningMode:
            return Spec(entity: .cameraTerminal, bit: 0, selector: 0x01, size: 1, name: "Scan Mode",
                        labels: [0: "Interlaced", 1: "Progressive"])
        case .exposureMode:
            return Spec(entity: .cameraTerminal, bit: 1, selector: 0x02, size: 1, name: "Exposure Mode",
                        labels: [1: "Manual", 2: "Auto", 4: "Shutter Priority", 8: "Aperture Priority"])
        case .exposurePriority:
            return Spec(entity: .cameraTerminal, bit: 2, selector: 0x03, size: 1, name: "Auto Exposure Frame Rate",
                        labels: [0: "Constant", 1: "Variable"])
        case .exposureTime:
            return Spec(entity: .cameraTerminal, bit: 3, selector: 0x04, size: 4, name: "Exposure Time")
        case .focus:
            return Spec(entity: .cameraTerminal, bit: 5, selector: 0x06, size: 2, name: "Focus")
        case .aperture:
            return Spec(entity: .cameraTerminal, bit: 7, selector: 0x09, size: 2, name: "Aperture")
        case .zoom:
            return Spec(entity: .cameraTerminal, bit: 9, selector: 0x0B, size: 2, name: "Zoom")
        case .roll:
            return Spec(entity: .cameraTerminal, bit: 13, selector: 0x0F, size: 2, signed: true, name: "Roll")
        case .focusAuto:
            return Spec(entity: .cameraTerminal, bit: 17, selector: 0x08, size: 1, name: "Auto Focus", labels: offOn)
        case .privacy:
            return Spec(entity: .cameraTerminal, bit: 18, selector: 0x11, size: 1, name: "Privacy Shutter",
                        labels: [0: "Open", 1: "Closed"])
        case .brightness:
            return Spec(entity: .processingUnit, bit: 0, selector: 0x02, size: 2, signed: true, name: "Brightness")
        case .contrast:
            return Spec(entity: .processingUnit, bit: 1, selector: 0x03, size: 2, name: "Contrast")
        case .hue:
            return Spec(entity: .processingUnit, bit: 2, selector: 0x06, size: 2, signed: true, name: "Hue")
        case .saturation:
            return Spec(entity: .processingUnit, bit: 3, selector: 0x07, size: 2, name: "Saturation")
        case .sharpness:
            return Spec(entity: .processingUnit, bit: 4, selector: 0x08, size: 2, name: "Sharpness")
        case .gamma:
            return Spec(entity: .processingUnit, bit: 5, selector: 0x09, size: 2, name: "Gamma")
        case .whiteBalanceTemperature:
            return Spec(entity: .processingUnit, bit: 6, selector: 0x0A, size: 2, name: "WB Color Temp")
        case .backlightCompensation:
            return Spec(entity: .processingUnit, bit: 8, selector: 0x01, size: 2, name: "Backlight Compensation")
        case .gain:
            return Spec(entity: .processingUnit, bit: 9, selector: 0x04, size: 2, name: "Gain")
        case .powerLineFrequency:
            return Spec(entity: .processingUnit, bit: 10, selector: 0x05, size: 1, name: "Flicker Reduction",
                        labels: [0: "Off", 1: "50 Hz", 2: "60 Hz", 3: "Auto"])
        case .hueAuto:
            return Spec(entity: .processingUnit, bit: 11, selector: 0x10, size: 1, name: "Auto Hue", labels: offOn)
        case .whiteBalanceAuto:
            return Spec(entity: .processingUnit, bit: 12, selector: 0x0B, size: 1, name: "Auto White Balance", labels: offOn)
        case .whiteBalanceComponentAuto:
            return Spec(entity: .processingUnit, bit: 13, selector: 0x0D, size: 1, name: "Auto WB Tune", labels: offOn)
        case .digitalMultiplier:
            return Spec(entity: .processingUnit, bit: 14, selector: 0x0E, size: 2, name: "Digital Multiplier")
        case .digitalMultiplierLimit:
            return Spec(entity: .processingUnit, bit: 15, selector: 0x0F, size: 2, name: "Digital Multiplier Limit")
        case .contrastAuto:
            return Spec(entity: .processingUnit, bit: 18, selector: 0x13, size: 1, name: "Auto Contrast", labels: offOn)
        }
    }

    func decode(_ data: Data) -> Int {
        let raw = data.reversed().reduce(0) { ($0 << 8) | Int($1) }
        let bits = spec.size * 8
        return spec.signed && raw >= 1 << (bits - 1) ? raw - (1 << bits) : raw
    }

    func encode(_ value: Int) -> Data {
        Data((0..<spec.size).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
}

/// What the camera reported about one control.
struct UvcControlState {
    let unit: UInt8
    var value: Int
    /// Present only if the camera reports a usable minimum and maximum.
    let range: ClosedRange<Int>?
    /// GET_RES: the step of a numeric control, or the supported modes for `.exposureMode`.
    let resolution: Int?
    /// GET_INFO flags.
    var info: UInt8

    var isWritable: Bool { info & 0x02 != 0 }
    var isDisabledByCamera: Bool { info & 0x04 != 0 }
    var step: Int { max(resolution ?? 1, 1) }
}

/// One UVC camera's controls. Requests run on a private queue; everything else is main-thread only.
/// Video isn't involved: macOS itself presents the camera to apps.
final class UvcCamera: ObservableObject {
    let name: String
    /// The USB serial number, or empty when the camera doesn't report one.
    let serial: String
    let locationId: UInt32
    /// Location, vendor and product ID in one number: the value of the hex string
    /// that macOS uses as the `AVCaptureDevice.uniqueID` of a UVC camera.
    let captureId: UInt64
    /// Published after every read, also when nothing changed.
    @Published private(set) var states: [UvcControl: UvcControlState] = [:]

    private let interface: UvcControlInterface
    private let queue: DispatchQueue

    fileprivate init(name: String, serial: String, locationId: UInt32, vendor: Int, product: Int,
                     interface: UvcControlInterface, queue: DispatchQueue) {
        self.name = name
        self.serial = serial
        self.locationId = locationId
        captureId = UInt64(locationId) << 32 | UInt64(UInt16(truncatingIfNeeded: vendor)) << 16
            | UInt64(UInt16(truncatingIfNeeded: product))
        self.interface = interface
        self.queue = queue
        states = readAllControls()
    }

    /// Reads the current values and flags again. Auto modes change them without notice.
    func refresh() {
        let known = states
        queue.async { [weak self] in
            guard let self else { return }
            var updated = known
            for (control, state) in known {
                let spec = control.spec
                if let info = self.get(kUvcGetInfo, spec.selector, state.unit, 1)?.first {
                    updated[control]?.info = info
                }
                if let data = self.get(kUvcGetCur, spec.selector, state.unit, spec.size) {
                    updated[control]?.value = control.decode(data)
                }
            }
            DispatchQueue.main.async {
                self.states = updated
            }
        }
    }

    /// Writes a value, then reads everything back so that the menu shows what the camera accepted.
    func set(_ control: UvcControl, to value: Int) {
        guard let state = states[control] else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let err = self.interface.setCurrent(control.encode(value), selector: control.spec.selector, entity: state.unit)
            if err == kIOReturnSuccess {
                uvcLog.info("\(self.name, privacy: .public): set \(control.spec.name, privacy: .public) to \(value)")
            } else {
                uvcLog.fault("\(self.name, privacy: .public): setting \(control.spec.name, privacy: .public) to \(value) failed: 0x\(String(UInt32(bitPattern: err), radix: 16), privacy: .public)")
            }
        }
        refresh()
    }

    /// Whether the user can change the control now. A value that the camera is
    /// controlling itself (auto exposure, auto white balance, …) can't be.
    func isAdjustable(_ control: UvcControl) -> Bool {
        guard let state = states[control], state.isWritable, !state.isDisabledByCamera else { return false }
        switch control {
        // Exposure modes: 1 manual, 2 auto, 4 shutter priority, 8 aperture priority.
        case .exposureTime:            return ![2, 8].contains(states[.exposureMode]?.value)
        case .aperture:                return ![2, 4].contains(states[.exposureMode]?.value)
        case .focus:                   return states[.focusAuto]?.value != 1
        case .whiteBalanceTemperature: return states[.whiteBalanceAuto]?.value != 1
        case .hue:                     return states[.hueAuto]?.value != 1
        case .contrast:                return states[.contrastAuto]?.value != 1
        default:                       return true
        }
    }

    // MARK: Presenting values

    /// Numeric controls with at most this many values are offered as a list; others as a slider.
    private static let maxListedValues = 16

    /// The values to offer as a list, or nil if the control should be a slider.
    func listedValues(of control: UvcControl) -> [Int]? {
        guard let state = states[control] else { return nil }
        let labels = control.spec.labels
        if !labels.isEmpty {
            return labels.keys.sorted().filter { value in
                // For the exposure mode, GET_RES is a bitmap of the supported modes.
                if control == .exposureMode { return state.resolution.map { $0 & value != 0 } ?? true }
                return state.range?.contains(value) ?? true
            }
        }
        guard let range = state.range,
              (range.upperBound - range.lowerBound) / state.step < Self.maxListedValues else { return nil }
        return Array(stride(from: range.lowerBound, through: range.upperBound, by: state.step))
    }

    func format(_ value: Int, for control: UvcControl) -> String {
        switch control {
        case .exposureMode where value == 8 && states[.aperture] == nil:
            // Webcams without an adjustable aperture report plain auto exposure this way.
            return "Auto"
        case .exposureTime:
            // In units of 100 µs.
            guard value > 0 else { return "\(value)" }
            return value < 2500
                ? "1/\(Int((10000 / Double(value)).rounded())) s"
                : String(format: "%.2f s", Double(value) / 10000)
        case .whiteBalanceTemperature:
            return "\(value) K"
        case .gamma:
            return String(format: "%.2f", Double(value) / 100)
        default:
            return control.spec.labels[value] ?? "\(value)"
        }
    }

    /// Exposure times span several orders of magnitude, so their slider is logarithmic.
    private static func isLogarithmic(_ control: UvcControl, _ range: ClosedRange<Int>) -> Bool {
        control == .exposureTime && range.lowerBound > 0
    }

    /// Where `value` is on a slider that goes from 0 to 1. Nil without a range.
    func sliderPosition(of value: Int, for control: UvcControl) -> Double? {
        guard let range = states[control]?.range else { return nil }
        let value = Double(min(max(value, range.lowerBound), range.upperBound))
        let low = Double(range.lowerBound), high = Double(range.upperBound)
        return Self.isLogarithmic(control, range)
            ? log(value / low) / log(high / low) : (value - low) / (high - low)
    }

    /// The nearest value the camera supports at a slider position from 0 to 1.
    func value(atSliderPosition position: Double, for control: UvcControl) -> Int? {
        guard let state = states[control], let range = state.range else { return nil }
        let low = Double(range.lowerBound), high = Double(range.upperBound)
        let exact = Self.isLogarithmic(control, range)
            ? low * pow(high / low, position) : low + position * (high - low)
        let steps = Int(((exact - low) / Double(state.step)).rounded())
        return min(range.lowerBound + steps * state.step, range.upperBound)
    }

    // MARK: Reading

    private func get(_ request: UInt8, _ selector: UInt8, _ unit: UInt8, _ size: Int) -> Data? {
        interface.getRequest(request, selector: selector, entity: unit, length: UInt16(size))
    }

    private func readAllControls() -> [UvcControl: UvcControlState] {
        var result: [UvcControl: UvcControlState] = [:]
        for (entity, unit, bitmap) in Self.controlEntities(in: interface.classDescriptors) {
            for control in UvcControl.allCases {
                let spec = control.spec
                guard spec.entity == entity, bitmap & (1 << spec.bit) != 0, result[control] == nil,
                      let info = get(kUvcGetInfo, spec.selector, unit, 1)?.first, info & 0x01 != 0,
                      let current = get(kUvcGetCur, spec.selector, unit, spec.size)
                else { continue }

                let low = get(kUvcGetMin, spec.selector, unit, spec.size).map(control.decode)
                let high = get(kUvcGetMax, spec.selector, unit, spec.size).map(control.decode)
                var range: ClosedRange<Int>?
                if let low, let high, low < high { range = low...high }

                result[control] = UvcControlState(
                    unit: unit,
                    value: control.decode(current),
                    range: range,
                    resolution: get(kUvcGetRes, spec.selector, unit, spec.size).map(control.decode),
                    info: info)
            }
        }
        return result
    }

    /// The camera terminals and processing units, with the bitmap of the controls each one has.
    private static func controlEntities(in descriptors: [Data]) -> [(UvcControl.Entity, UInt8, Int)] {
        descriptors.compactMap { descriptor in
            let bytes = [UInt8](descriptor)
            let entity: UvcControl.Entity
            let sizeIndex: Int
            if bytes.count > 14, bytes[2] == kUvcInputTerminal,
               UInt16(bytes[4]) | UInt16(bytes[5]) << 8 == kUvcCameraTerminalType {
                (entity, sizeIndex) = (.cameraTerminal, 14)
            } else if bytes.count > 7, bytes[2] == kUvcProcessingUnit {
                (entity, sizeIndex) = (.processingUnit, 7)
            } else {
                return nil
            }
            let bitmapBytes = bytes[(sizeIndex + 1)...].prefix(min(Int(bytes[sizeIndex]), 4))
            let bitmap = bitmapBytes.reversed().reduce(0) { ($0 << 8) | Int($1) }
            return (entity, bytes[3], bitmap)
        }
    }
}

/// Finds UVC cameras as they come and go. Used on the main thread only.
final class UvcCameraMonitor: ObservableObject {
    /// Connected cameras that have at least one readable control. Main thread only.
    @Published private(set) var cameras: [UvcCamera] = []
    /// Called on the main queue when `cameras` changed.
    var onChange: (() -> Void)?

    /// Cameras that must not be sent control requests: [vendor: products].
    private static let blocked: [Int: Set<Int>] = [
        0x534D: [0x2109],   // HDMI capture dongle that crashes
    ]

    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var camerasByEntry: [UInt64: UvcCamera] = [:]
    private var presentEntries: Set<UInt64> = []

    func start() {
        guard port == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)

        let context = Unmanaged.passUnretained(self).toOpaque()
        observe(kIOFirstMatchNotification, context) { context, iterator in
            Unmanaged<UvcCameraMonitor>.fromOpaque(context!).takeUnretainedValue().added(iterator)
        }
        observe(kIOTerminatedNotification, context) { context, iterator in
            Unmanaged<UvcCameraMonitor>.fromOpaque(context!).takeUnretainedValue().removed(iterator)
        }
    }

    /// Must be called before the monitor goes away, since the notifications refer to it.
    func stop() {
        if let port { IONotificationPortDestroy(port) }
        port = nil
        iterators.forEach { IOObjectRelease($0) }
        iterators = []
        presentEntries = []
        camerasByEntry = [:]
        cameras = []
    }

    private func observe(_ type: String, _ context: UnsafeMutableRawPointer,
                         _ callback: @escaping IOServiceMatchingCallback) {
        // Video control interfaces: class 14, subclass 1.
        let matching: [String: Any] = [
            "IOProviderClass": "IOUSBHostInterface",
            "IOPropertyMatch": ["bInterfaceClass": 14, "bInterfaceSubClass": 1],
        ]
        var iterator: io_iterator_t = 0
        let err = IOServiceAddMatchingNotification(port, type, matching as CFDictionary, callback, context, &iterator)
        guard err == KERN_SUCCESS else {
            uvcLog.fault("can't watch for UVC cameras (\(type, privacy: .public)): \(err)")
            return
        }
        iterators.append(iterator)
        // Going through the iterator handles what is already there and arms the notification.
        callback(context, iterator)
    }

    private func added(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var entry: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &entry)

            func number(_ key: String) -> Int { Self.property(key, of: service) as? Int ?? 0 }
            let vendor = number("idVendor"), product = number("idProduct")
            let location = UInt32(truncatingIfNeeded: number("locationID"))
            let name = Self.cameraName(of: service)
            let serial = (Self.property("USB Serial Number", of: service) as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let id = "\(name) \(String(format: "%04x:%04x @%08x", vendor, product, location))"

            if Self.blocked[vendor]?.contains(product) == true {
                uvcLog.info("not using \(id, privacy: .public), it is on the block list")
                continue
            }
            guard let interface = UvcControlInterface(service: service) else {
                uvcLog.fault("can't access the control interface of \(id, privacy: .public)")
                continue
            }

            presentEntries.insert(entry)
            let queue = DispatchQueue(label: "org.ptpwebcam.uvc.\(entry)")
            queue.async { [weak self] in
                let camera = UvcCamera(name: name, serial: serial, locationId: location, vendor: vendor, product: product,
                                       interface: interface, queue: queue)
                DispatchQueue.main.async {
                    // It may have been unplugged while its controls were being read.
                    guard let self, self.presentEntries.contains(entry) else { return }
                    uvcLog.info("found \(id, privacy: .public) with \(camera.states.count) controls")
                    guard !camera.states.isEmpty else { return }
                    self.camerasByEntry[entry] = camera
                    self.publish()
                }
            }
        }
    }

    private func removed(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var entry: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &entry)
            presentEntries.remove(entry)
            if let camera = camerasByEntry.removeValue(forKey: entry) {
                uvcLog.info("\(camera.name, privacy: .public) was removed")
                publish()
            }
        }
    }

    private func publish() {
        cameras = camerasByEntry.values.sorted { ($0.name, $0.locationId) < ($1.name, $1.locationId) }
        onChange?()
    }

    private static func property(_ key: String, of service: io_service_t) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// The interface's own name, which is what macOS shows in apps, else the product name.
    private static func cameraName(of service: io_service_t) -> String {
        for key in ["kUSBString", "USB Interface Name", "USB Product Name"] {
            if let name = (property(key, of: service) as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                return name
            }
        }
        return "USB Camera"
    }
}
