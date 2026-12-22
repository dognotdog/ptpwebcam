// UsbPanasonicCamera.swift
// Panasonic Lumix PTP integration.
//
// Panasonic broke the standard PTP property model: `GetDevicePropDesc`
// (0x1014) returns nothing on a Lumix body. They use their own opcode
// family instead:
//
//   0x9102 OpenSession      — required before any property access
//   0x9103 CloseSession
//   0x9108 ListProperty     — given a 32-bit property-group code, returns
//                              a packed descriptor with the current value
//                              + the full list of supported values
//   0x9402 GetProperty      — read a single value
//   0x9403 SetProperty      — write a value (8-byte header + value bytes),
//                              through the setting's write code (see
//                              `PanasonicCodec.writeCodes`)
//   0x9412 Liveview         — ON/OFF toggle. Param1=0x0D000010 (start) or
//                              0x0D000011 (stop). NO image payload.
//   0x9706 LiveviewImage    — fetch one JPEG frame (NO header to strip).
//
// Property codes are 32-bit (0x02000010 etc.) rather than 16-bit. The
// 16-bit `propertyName(_, vendor:)` lookup won't match — Panasonic prop
// names go through `PtpKnownCameras.panasonicPropertyName32` instead.
//
// Implemented in this class: discovery (ListProperty), property setting
// (SetProperty), live view (Liveview toggle + LiveviewImage fetch).
// Property reads outside discovery / writes still funnel through the
// base class's pending-set queue and `performPropertySet` below.
//
// DeviceInfo is not trusted for the vendor ops: the DC-S9 lists only
// 0x9102-0x9104, yet answers 0x9108, 0x9402, 0x9403 and 0x9412 (tethr's
// recorded S9 replies, core/src/test/fixtures/panasonicS9.json, and
// lumix-lut-tools docs/PROTOCOL.md; libgphoto2 library.c adds these ops
// itself for PID 0x2382). So the ops are sent even when DeviceInfo
// leaves them out, and the camera's answer decides.

import Foundation

private let PTP_CMD_PANASONIC_OPENSESSION:  UInt16 = 0x9102
private let PTP_CMD_PANASONIC_CLOSESESSION: UInt16 = 0x9103
private let PTP_CMD_PANASONIC_LISTPROPERTY: UInt16 = 0x9108
private let PTP_CMD_PANASONIC_GETPROPERTY:  UInt16 = 0x9402
private let PTP_CMD_PANASONIC_SETPROPERTY:  UInt16 = 0x9403
/// Live-view ON/OFF toggle. Param1 = 0x0D000010 (start) or 0x0D000011 (stop).
private let PTP_CMD_PANASONIC_LIVEVIEW:     UInt16 = 0x9412
/// Live-view frame fetch (returns JPEG data). NOT 0x9412 — that's the toggle.
private let PTP_CMD_PANASONIC_LIVEVIEWIMG:  UInt16 = 0x9706

private let PTP_RSP_OPERATIONNOTSUPPORTED: UInt16 = 0x2005
private let PTP_RSP_INVALIDPARAMETER:      UInt16 = 0x201D

private let PANASONIC_LIVEVIEW_START_PARAM: UInt32 = 0x0D000010
private let PANASONIC_LIVEVIEW_STOP_PARAM:  UInt32 = 0x0D000011

/// Hand-curated list of Panasonic property-group codes worth probing. Each
/// group returns its current value plus all supported values via 0x9108.
private let panasonicProbeProperties: [UInt32] = [
    0x02000010,  // PhotoStyle
    0x02000020,  // ISO
    0x02000022,  // ISO upper limit
    0x02000030,  // ShutterSpeed
    0x02000040,  // Aperture
    0x02000050,  // WhiteBalance
    0x02000052,  // WhiteBalance KSet (Kelvin)
    0x02000060,  // Exposure (EV bias)
    0x02000080,  // CameraMode
    0x02000081,  // DriveMode
    0x020000A2,  // ImageFormat
    0x020000B0,  // MeteringInfo
]

final class UsbPanasonicCamera: UsbPtpCameraBase {

    init(transport: UsbPtpTransport) {
        super.init(transport: transport, logTag: "UsbPanasonicCamera")
    }

    override func performVendorConnect() {
        parseDeviceInfo()
        // Panasonic requires its own OpenSession variant in addition to (or
        // instead of) the standard 0x1002 we already sent during the base
        // class's runOpenSessionPhase.
		if supportedOps.contains(PTP_CMD_PANASONIC_OPENSESSION) {
            let cmd = transport.buildCommand(code: PTP_CMD_PANASONIC_OPENSESSION,
                                              parameters: [0x00010001])
            if let (_, rsp) = try? transport.sendPtpCommand(cmd) {
                let code = transport.responseCode(from: rsp)
                cameraLog.fault("Panasonic.OpenSession → 0x\(String(code, radix: 16), privacy: .public)")
            }
        }
    }

    override func discoverAllProperties() -> [UInt32: UsbCameraProperty] {
        var out: [UInt32: UsbCameraProperty] = [:]
        noteIfNotAdvertised(PTP_CMD_PANASONIC_LISTPROPERTY, "ListProperty")
        for groupCode in panasonicProbeProperties {
            if closing { break }
            let (prop, code) = listProperty(groupCode: groupCode)
            if let prop { out[groupCode] = prop }
            // A body without the op: stop after the first answer.
            if code == PTP_RSP_OPERATIONNOTSUPPORTED {
                cameraLog.fault("Panasonic.ListProperty (0x9108) → OperationNotSupported — no properties")
                break
            }
        }
        discoveredProperties = out
        return out
    }

    /// Ops logged once as missing from DeviceInfo.
    private var notedUnadvertisedOps: Set<UInt16> = []

    /// Log once that DeviceInfo leaves `op` out. The op is sent anyway
    /// (see the file header).
    private func noteIfNotAdvertised(_ op: UInt16, _ name: String) {
        guard !supportedOps.contains(op),
              notedUnadvertisedOps.insert(op).inserted else { return }
        cameraLog.fault("Panasonic.\(name, privacy: .public) (0x\(String(op, radix: 16), privacy: .public)) not in DeviceInfo — sending it anyway")
    }

    /// Issue 0x9108 ListProperty for one group code and parse the reply
    /// with `PanasonicCodec.parseListProperty`. Returns the property (nil if
    /// the camera refused or the reply didn't parse) and the response code
    /// (nil on a transport error).
    ///
    /// Only the settings in `PanasonicCodec.writeCodes` that come with a
    /// list of values are marked writable. Everything else is read-only.
    private func listProperty(groupCode: UInt32) -> (UsbCameraProperty?, UInt16?) {
        let cmd = transport.buildCommand(code: PTP_CMD_PANASONIC_LISTPROPERTY,
                                          parameters: [groupCode, 0, 0])
        guard let (inData, rsp) = try? transport.sendPtpCommand(cmd) else {
            return (nil, nil)
        }
        let code = transport.responseCode(from: rsp)
        guard code == PTP_RSP_OK, let data = inData,
              let parsed = PanasonicCodec.parseListProperty(data) else {
            return (nil, code)
        }
        if let known = PanasonicCodec.writeCodes[groupCode], known.size != parsed.valueSize {
            cameraLog.fault("Panasonic.ListProperty 0x\(String(groupCode, radix: 16), privacy: .public): value size read as \(parsed.valueSize, privacy: .public), sources say \(known.size, privacy: .public)")
        }
        let values = parsed.values.map { NSNumber(value: $0) }
        // DataType is approximate: Panasonic sends no PTP type code, so it
        // follows the value size.
        let dt: UInt16 = parsed.valueSize == 2 ? 4 /* UINT16 */ : 6 /* UINT32 */
        let prop = UsbCameraProperty(
            propertyId: groupCode,
            dataType: dt,
            writable: PanasonicCodec.writeCodes[groupCode] != nil && !values.isEmpty,
            value: NSNumber(value: parsed.current),
            enumValues: values.isEmpty ? nil : values,
            rangeMin: nil, rangeMax: nil, rangeStep: nil)
        return (prop, code)
    }

    // MARK: - Live view
    //
    // Panasonic's live view is a two-step protocol:
    //   1. 0x9412 PTP_OC_PANASONIC_Liveview with param1=0x0D000010 to start
    //      (or 0x0D000011 to stop)
    //   2. 0x9706 PTP_OC_PANASONIC_LiveviewImage — single frame fetch
    //      (returns a JPEG payload directly, no header to strip)
    //   3. 0x9412 with 0x0D000011 to stop when done

    override func startLiveViewSession() -> Bool {
        noteIfNotAdvertised(PTP_CMD_PANASONIC_LIVEVIEW, "Liveview")
        let cmd = transport.buildCommand(code: PTP_CMD_PANASONIC_LIVEVIEW,
                                          parameters: [PANASONIC_LIVEVIEW_START_PARAM])
        guard let (_, rsp) = try? transport.sendPtpCommand(cmd) else {
            liveViewStartError = "Panasonic live-view start (0x9412) transport error."
            return false
        }
        let code = transport.responseCode(from: rsp)
        cameraLog.fault("Panasonic.Liveview(start) → 0x\(String(code, radix:16), privacy: .public)")
        if code == PTP_RSP_OPERATIONNOTSUPPORTED {
            liveViewStartError = "This Panasonic camera doesn't support the live view command (0x9412)."
            return false
        }
        if code != PTP_RSP_OK {
            liveViewStartError = "Panasonic refused 0x9412 live-view start (response code 0x\(String(code, radix: 16))). The camera may be in playback mode, or movie recording."
            return false
        }
        return true
    }

    override func stopLiveViewSession() -> Bool {
        let cmd = transport.buildCommand(code: PTP_CMD_PANASONIC_LIVEVIEW,
                                          parameters: [PANASONIC_LIVEVIEW_STOP_PARAM])
        do {
            _ = try transport.sendPtpCommand(cmd)
            return true
        } catch {
            cameraLog.fault("Panasonic LIVEVIEW(STOP) error: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    override func fetchOneFrame() throws -> Data? {
        let cmd = transport.buildCommand(code: PTP_CMD_PANASONIC_LIVEVIEWIMG)
        let (inData, rsp) = try transport.sendPtpCommand(cmd)
        let code = transport.responseCode(from: rsp)
        guard code == PTP_RSP_OK, let data = inData, data.count > 0 else {
            return nil
        }
        // Panasonic ships the raw JPEG with no PTP-wrapper header — the
        // bulk-IN data IS the JPEG. Defensively check for SOI marker; if
        // it's somewhere past the start, peel any leading bytes the
        // camera tacked on.
        return extractJpegFromLiveViewData(data) ?? data
    }

    // MARK: - Set property
    //
    // 0x9403 SetProperty, param1 = the write code. Data: write code (u32),
    // value size (u32), value (little-endian, `size` bytes). A setting is
    // read through one code (0x02000020 ISO) and written through the next
    // (0x02000021 ISO_Param). The menu and the property list use the read
    // code, so it is mapped here. Sources: libgphoto2 ptp.c
    // (ptp_panasonic_setdeviceproperty) and config.c, tethr
    // TethrPanasonic.ts, lumix-lut-tools lumix/settings.py. libgphoto2
    // writes the size as u16 plus two zero bytes, which is the same bytes.
    override func performPropertySet(_ pending: PendingSet) {
        let hexId = String(pending.propId, radix: 16)
        guard let target = PanasonicCodec.writeCodes[pending.propId] else {
            cameraLog.fault("Panasonic.SetProperty: no write code for 0x\(hexId, privacy: .public) — not sent")
            return
        }
        noteIfNotAdvertised(PTP_CMD_PANASONIC_SETPROPERTY, "SetProperty")
        let payload = PanasonicCodec.setPropertyPayload(code: target.code, size: target.size,
                                                        value: pending.value)
        var code = sendSetProperty(code: target.code, payload: payload)
        // tethr retries once after 300 ms: its comment says the S9 can
        // refuse a valid value while it is still applying the previous one.
        if code == PTP_RSP_INVALIDPARAMETER, !closing {
            Thread.sleep(forTimeInterval: 0.3)
            code = sendSetProperty(code: target.code, payload: payload)
        }
        let codeStr = code.map { "0x" + String($0, radix: 16) } ?? "transport error"
        cameraLog.fault("Panasonic.SetProperty 0x\(hexId, privacy: .public) via 0x\(String(target.code, radix: 16), privacy: .public) = 0x\(String(pending.value, radix: 16), privacy: .public) (\(target.size, privacy: .public) bytes) → \(codeStr, privacy: .public)")
        guard code != nil, !closing else { return }
        // Read the setting again, also after a refusal, so the menu shows
        // what the camera has now.
        if let updated = listProperty(groupCode: pending.propId).0 {
            discoveredProperties[pending.propId] = updated
            onPropertiesDiscovered?([pending.propId: updated])
        }
    }

    /// One SetProperty, sent again while the camera answers DeviceBusy:
    /// at most 20 tries 30 ms apart, as lumix-lut-tools does
    /// (lumix/settings.py). Returns the last response code, nil on a
    /// transport error.
    private func sendSetProperty(code: UInt32, payload: Data) -> UInt16? {
        var rsp: UInt16? = nil
        for attempt in 0..<20 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.03) }
            let cmd = transport.buildCommand(code: PTP_CMD_PANASONIC_SETPROPERTY,
                                              parameters: [code])
            guard let (_, r) = try? transport.sendPtpCommand(cmd, outData: payload) else {
                return nil
            }
            rsp = transport.responseCode(from: r)
            if rsp != PTP_RSP_DEVICEBUSY || closing { break }
        }
        return rsp
    }
}

// MARK: - Codec
//
// Pure functions for the ListProperty reply and the SetProperty payload,
// without camera state, so they can be run against recorded replies.

enum PanasonicCodec {
    /// Read code → write code and value size in bytes, for the settings
    /// PTP Webcam writes. libgphoto2 (ptp.h PTP_DPC_PANASONIC_*, config.c),
    /// tethr (TethrPanasonic.ts) and lumix-lut-tools (lumix/settings.py)
    /// agree on these.
    static let writeCodes: [UInt32: (code: UInt32, size: Int)] = [
        0x02000020: (0x02000021, 4),   // ISO
        0x02000030: (0x02000031, 4),   // ShutterSpeed
        0x02000040: (0x02000041, 2),   // Aperture
        0x02000050: (0x02000051, 2),   // WhiteBalance
        0x02000060: (0x02000061, 2),   // Exposure
    ]

    /// Little-endian unsigned value of `size` (1...4) bytes at `offset`.
    static func readLE(_ data: Data, at offset: Int, size: Int) -> UInt32? {
        guard offset >= 0, (1...4).contains(size), data.count >= offset + size else { return nil }
        var v: UInt32 = 0
        for i in 0..<size { v |= UInt32(data[data.startIndex + offset + i]) << (8 * i) }
        return v
    }

    /// Parse a 0x9108 ListProperty reply (data phase, without the PTP
    /// container header) for one value size:
    ///   [0]                   u32 property code
    ///   [4]                   u32 header length in dwords (n)
    ///   [n*4 + 8]             current value (valueSize bytes)
    ///   [n*4 + 8 + vs]        u32 number of values (count)
    ///   [n*4 + 12 + vs]       count values (valueSize bytes each)
    /// Same offsets as tethr and libgphoto2. Returns nil if the reply is
    /// too short for this size or the count is 1024 or more.
    static func parseListProperty(_ data: Data, valueSize: Int) -> (current: UInt32, values: [UInt32])? {
        guard let headerDwords = readLE(data, at: 4, size: 4), headerDwords < 0x1_0000 else { return nil }
        let curOff = Int(headerDwords) * 4 + 8
        guard let current = readLE(data, at: curOff, size: valueSize),
              let count = readLE(data, at: curOff + valueSize, size: 4),
              count < 1024 else { return nil }
        let listOff = curOff + valueSize + 4
        guard data.count >= listOff + Int(count) * valueSize else { return nil }
        var values: [UInt32] = []
        for i in 0..<Int(count) {
            guard let v = readLE(data, at: listOff + i * valueSize, size: valueSize) else { return nil }
            values.append(v)
        }
        return (current, values)
    }

    /// The camera doesn't say the value size, so try 4 bytes, then 2: the
    /// first size whose count and list fit in the reply wins. libgphoto2
    /// and tethr pass a fixed size per setting instead. On tethr's
    /// recorded DC-S9 replies this gives 4 for ISO and shutter and 2 for
    /// aperture, white balance and exposure, as the sources say. It would
    /// read a 2-byte setting as 4 bytes if its first listed value is 0
    /// (the count then reads as 0).
    static func parseListProperty(_ data: Data) -> (current: UInt32, values: [UInt32], valueSize: Int)? {
        for vs in [4, 2] {
            if let r = parseListProperty(data, valueSize: vs) { return (r.current, r.values, vs) }
        }
        return nil
    }

    /// SetProperty data: write code (u32), size (u32), value (`size` bytes),
    /// all little-endian.
    static func setPropertyPayload(code: UInt32, size: Int, value: UInt32) -> Data {
        var d = Data()
        for i in 0..<4 { d.append(UInt8((code >> (8 * i)) & 0xFF)) }
        for i in 0..<4 { d.append(UInt8((UInt32(size) >> (8 * i)) & 0xFF)) }
        for i in 0..<size { d.append(UInt8((value >> (8 * i)) & 0xFF)) }
        return d
    }
}
