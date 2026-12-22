// UsbSigmaCamera.swift
// Sigma fp / fp L PTP integration.
//
// Sigma fp has its own opcode family (0x9012–0x9037) with a custom
// "CamDataGroup" payload format that's NOT standard PTP GetDevicePropDesc.
// Each DataGroup response is:
//
//   [0]      uint8     number of bytes in FieldPresent + fields
//   [1..2]   uint16 BE FieldPresent  (16 flag bits, one per optional field)
//   [3..N]   variable  fields whose bit is set, IN DECLARATION ORDER
//                      (NOT in bit-position order)
//   [N+1]    uint8     parity (sum of bytes 0..N mod 256)
//
// Length and parity match the fp capture in libgphoto2
// camlibs/ptp2/cameras/sigma-fp.txt.
//
// Each group covers a different chunk of camera state:
//   GetCamDataGroup1 (0x9012) — exposure: shutter/aperture/ISO/EVbias/AB
//   GetCamDataGroup2 (0x9013) — mode: drive/exposure/meter/flash/WB/quality
//   GetCamDataGroup3 (0x9014) — colour: ColorMode/ColorSpace + focal lengths
//   GetCamDataGroup4 (0x9023) — DC crop / LV magnify / HDR / DNG quality
//   GetCamDataGroup5 (0x9027) — interval timer / Kelvin / aspect ratio / tone
//
// SetCamDataGroup1/2/3/4/5 (0x9016/17/18/24/28) flip the wire direction:
// host sends the same bitfield + values; camera echoes acceptance.
//
// Shutter, aperture, ISO and exposure compensation are UInt8 codes with 8
// steps per EV. The code tables at the end of this file and the labels in
// PropertyFormatter.swift come from sigma-ptpy (sigma_ptpy/apex.py, enum.py)
// and libgphoto2 (camlibs/ptp2/config.c). Line numbers in the comments are
// those of the December 2026 versions.
//
// Property IDs are synthetic so they fit UsbCameraProperty.propertyId
// (UInt32): high byte 0xF1/F2/F3 identifies the DataGroup; low 16 bits
// hold the FieldPresent bit mask. e.g. 0xF1000100 = DataGroup1 ShutterSpeed.

import Foundation

// MARK: - Sigma opcode constants (private)

private let PTP_CMD_SIGMA_GET_DATAGROUP1:        UInt16 = 0x9012
private let PTP_CMD_SIGMA_GET_DATAGROUP2:        UInt16 = 0x9013
private let PTP_CMD_SIGMA_GET_DATAGROUP3:        UInt16 = 0x9014
private let PTP_CMD_SIGMA_GET_CAPT_STATUS:       UInt16 = 0x9015
private let PTP_CMD_SIGMA_SET_DATAGROUP1:        UInt16 = 0x9016
private let PTP_CMD_SIGMA_SET_DATAGROUP2:        UInt16 = 0x9017
private let PTP_CMD_SIGMA_SET_DATAGROUP3:        UInt16 = 0x9018
private let PTP_CMD_SIGMA_GET_DATAGROUP4:        UInt16 = 0x9023
private let PTP_CMD_SIGMA_SET_DATAGROUP4:        UInt16 = 0x9024
private let PTP_CMD_SIGMA_GET_DATAGROUP5:        UInt16 = 0x9027
private let PTP_CMD_SIGMA_SET_DATAGROUP5:        UInt16 = 0x9028
private let PTP_CMD_SIGMA_GET_VIEW_FRAME:        UInt16 = 0x902B
private let PTP_CMD_SIGMA_CONFIG_API:            UInt16 = 0x9035
private let PTP_CMD_SIGMA_CLOSE_APPLICATION:     UInt16 = 0x902F

/// Synthetic property-ID prefixes used to fit Sigma's per-DataGroup field
/// codes into the UInt32 UsbCameraProperty.propertyId slot. High byte is
/// the group (1/2/3), low 16 bits are the FieldPresent bit mask.
private let SIGMA_PROP_PREFIX_DG1: UInt32 = 0xF1000000
private let SIGMA_PROP_PREFIX_DG2: UInt32 = 0xF2000000
private let SIGMA_PROP_PREFIX_DG3: UInt32 = 0xF3000000

/// One entry per parseable field in a DataGroup, in **declaration order**
/// (the order the field bytes appear on the wire when its bit is set).
private struct SigmaField {
    let name: String
    let bitMask: UInt16       // FieldPresent bit gating this field
    let byteCount: Int        // 1 or 2
    let isUInt16: Bool        // true → read as uint16 LE; false → uint8
    /// Synthetic property ID for the discoveredProperties dictionary.
    let propId: UInt32
}

/// DataGroup 1 field declarations. Wire order matches this list. Each
/// field is gated by `bitMask`; if `(FieldPresent & bitMask) == 0` the
/// field is absent and the parser skips to the next.
private let sigmaDataGroup1Fields: [SigmaField] = [
    .init(name: "ShutterSpeed",            bitMask: 0x0100, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x0100),
    .init(name: "Aperture",                bitMask: 0x0200, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x0200),
    .init(name: "ProgramShift",            bitMask: 0x0400, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x0400),
    .init(name: "ISOAuto",                 bitMask: 0x0800, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x0800),
    .init(name: "ISOSpeed",                bitMask: 0x1000, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x1000),
    .init(name: "ExpComp",                 bitMask: 0x2000, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x2000),
    .init(name: "ABValue",                 bitMask: 0x4000, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x4000),
    .init(name: "ABSetting",               bitMask: 0x8000, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x8000),
    .init(name: "FrameBufferState",        bitMask: 0x0001, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x0001),
    .init(name: "MediaFreeSpace",          bitMask: 0x0002, byteCount: 2, isUInt16: true,  propId: SIGMA_PROP_PREFIX_DG1 | 0x0002),
    .init(name: "MediaStatus",             bitMask: 0x0004, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x0004),
    .init(name: "CurrentLensFocalLength",  bitMask: 0x0008, byteCount: 2, isUInt16: true,  propId: SIGMA_PROP_PREFIX_DG1 | 0x0008),
    .init(name: "BatteryState",            bitMask: 0x0010, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x0010),
    .init(name: "ABShotRemainNumber",      bitMask: 0x0020, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x0020),
    .init(name: "ExpCompExcludeAB",        bitMask: 0x0040, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x0040),
    .init(name: "_Reserved0",              bitMask: 0x0080, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG1 | 0x0080),
]

/// DataGroup 2 — mode / drive / meter / flash / WB / resolution / quality.
private let sigmaDataGroup2Fields: [SigmaField] = [
    .init(name: "DriveMode",       bitMask: 0x0100, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0100),
    .init(name: "SpecialMode",     bitMask: 0x0200, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0200),
    .init(name: "ExposureMode",    bitMask: 0x0400, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0400),
    .init(name: "AEMeteringMode",  bitMask: 0x0800, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0800),
    .init(name: "_Reserved0",      bitMask: 0x1000, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x1000),
    .init(name: "_Reserved1",      bitMask: 0x2000, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x2000),
    .init(name: "_Reserved2",      bitMask: 0x4000, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x4000),
    .init(name: "_Reserved3",      bitMask: 0x8000, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x8000),
    .init(name: "FlashType",       bitMask: 0x0001, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0001),
    .init(name: "_Reserved4",      bitMask: 0x0002, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0002),
    .init(name: "FlashMode",       bitMask: 0x0004, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0004),
    .init(name: "FlashSetting",    bitMask: 0x0008, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0008),
    .init(name: "_Reserved5",      bitMask: 0x0010, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0010),
    .init(name: "WhiteBalance",    bitMask: 0x0020, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0020),
    .init(name: "Resolution",      bitMask: 0x0040, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0040),
    .init(name: "ImageQuality",    bitMask: 0x0080, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG2 | 0x0080),
]

/// DataGroup 3 — colour rendering + lens focal lengths + AF beep / dest.
private let sigmaDataGroup3Fields: [SigmaField] = [
    .init(name: "_Reserved0",          bitMask: 0x0100, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0100),
    .init(name: "_Reserved1",          bitMask: 0x0200, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0200),
    .init(name: "_Reserved2",          bitMask: 0x0400, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0400),
    .init(name: "ColorSpace",          bitMask: 0x0800, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0800),
    .init(name: "ColorMode",           bitMask: 0x1000, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x1000),
    .init(name: "BatteryKind",         bitMask: 0x2000, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x2000),
    .init(name: "LensWideFocalLength", bitMask: 0x4000, byteCount: 2, isUInt16: true,  propId: SIGMA_PROP_PREFIX_DG3 | 0x4000),
    .init(name: "LensTeleFocalLength", bitMask: 0x8000, byteCount: 2, isUInt16: true,  propId: SIGMA_PROP_PREFIX_DG3 | 0x8000),
    .init(name: "AFAuxLight",          bitMask: 0x0001, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0001),
    .init(name: "AFBeep",              bitMask: 0x0002, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0002),
    .init(name: "_Reserved3",          bitMask: 0x0004, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0004),
    .init(name: "_Reserved4",          bitMask: 0x0008, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0008),
    .init(name: "_Reserved5",          bitMask: 0x0010, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0010),
    .init(name: "TimerSound",          bitMask: 0x0020, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0020),
    .init(name: "_Reserved6",          bitMask: 0x0040, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0040),
    .init(name: "DestToSave",          bitMask: 0x0080, byteCount: 1, isUInt16: false, propId: SIGMA_PROP_PREFIX_DG3 | 0x0080),
]

// MARK: - UsbSigmaCamera

final class UsbSigmaCamera: UsbPtpCameraBase {

    init(transport: UsbPtpTransport) {
        super.init(transport: transport, logTag: "UsbSigmaCamera")
    }

    /// True after ConfigApi (0x9035) returned OK in this session, so
    /// cleanup knows to send CloseApplication (0x902F).
    private var apiConfigured = false

    /// Sigma API handshake. Per the sigma-ptpy `config_api` docstring
    /// (from Sigma's API documentation), ConfigApi is the first
    /// instruction an API application sends, and other custom commands
    /// are accepted after it until the USB connection is shut down or
    /// CloseApplication is received. The same docstring says the camera
    /// resets its settings to default while the API is connected and
    /// restores the user's settings when the API connection closes.
    /// sigma-ptpy sends it with one parameter, 0.
    override func performVendorConnect() {
        super.performVendorConnect()
        guard supportedOps.contains(PTP_CMD_SIGMA_CONFIG_API) else {
            cameraLog.fault("ConfigApi (0x9035) not advertised — skipping")
            return
        }
        guard let (_, rsp) = try? transport.sendPtpCommand(
                transport.buildCommand(code: PTP_CMD_SIGMA_CONFIG_API, parameters: [0])) else {
            cameraLog.fault("ConfigApi (0x9035) transport error")
            return
        }
        let code = transport.responseCode(from: rsp)
        cameraLog.fault("ConfigApi (0x9035) → 0x\(String(code, radix: 16), privacy: .public)")
        apiConfigured = (code == PTP_RSP_OK)
    }

    /// Tell the camera the API session is ending, before CLOSE_SESSION.
    /// sigma-ptpy's `close_application` sends 0x902F with no parameters
    /// and a 10-byte all-zero data phase (marked undocumented there);
    /// the same payload is sent here.
    override func performVendorCleanup() {
        guard apiConfigured else { return }
        apiConfigured = false
        guard supportedOps.contains(PTP_CMD_SIGMA_CLOSE_APPLICATION) else {
            cameraLog.fault("CloseApplication (0x902F) not advertised — skipping")
            return
        }
        guard let (_, rsp) = try? transport.sendPtpCommand(
                transport.buildCommand(code: PTP_CMD_SIGMA_CLOSE_APPLICATION),
                outData: Data(count: 10)) else {
            cameraLog.fault("CloseApplication (0x902F) transport error")
            return
        }
        let code = transport.responseCode(from: rsp)
        cameraLog.fault("CloseApplication (0x902F) → 0x\(String(code, radix: 16), privacy: .public)")
    }

    /// Sigma fp doesn't honour standard PTP `GetDevicePropDesc (0x1014)`.
    /// We instead poll the three DataGroup opcodes (0x9012/13/14) and turn
    /// each set bit in the FieldPresent bitfield into a UsbCameraProperty.
    /// Properties whose bits aren't set just don't appear in the dump.
    override func discoverAllProperties() -> [UInt32: UsbCameraProperty] {
        var out: [UInt32: UsbCameraProperty] = [:]
        fetchDataGroup(opcode: PTP_CMD_SIGMA_GET_DATAGROUP1,
                        fields: sigmaDataGroup1Fields, into: &out)
        fetchDataGroup(opcode: PTP_CMD_SIGMA_GET_DATAGROUP2,
                        fields: sigmaDataGroup2Fields, into: &out)
        fetchDataGroup(opcode: PTP_CMD_SIGMA_GET_DATAGROUP3,
                        fields: sigmaDataGroup3Fields, into: &out)
        discoveredProperties = out
        cameraLog.fault("Sigma discoveredProperties: \(out.count, privacy: .public) fields across 3 data groups")
        return out
    }

    private func fetchDataGroup(opcode: UInt16,
                                fields: [SigmaField],
                                into out: inout [UInt32: UsbCameraProperty]) {
        guard supportedOps.contains(opcode) else {
            cameraLog.fault("Sigma DataGroup 0x\(String(opcode, radix: 16), privacy: .public) not advertised")
            return
        }
        let cmd = transport.buildCommand(code: opcode)
        guard let (inData, rsp) = try? transport.sendPtpCommand(cmd),
              transport.responseCode(from: rsp) == PTP_RSP_OK,
              let data = inData, data.count >= 4 else {
            cameraLog.fault("Sigma DataGroup 0x\(String(opcode, radix: 16), privacy: .public) returned no data")
            return
        }
        parseDataGroupResponse(data, fields: fields, into: &out)
    }

    /// Parse one DataGroup payload using the supplied declaration-ordered
    /// field schema. Inserts one UsbCameraProperty per present field.
    private func parseDataGroupResponse(_ data: Data,
                                        fields: [SigmaField],
                                        into out: inout [UInt32: UsbCameraProperty]) {
        // Wire: [_Header:1] [FieldPresent:2 BE] [fields...] [_Parity:1]
        guard data.count >= 4 else { return }
        let fieldPresent = (UInt16(data[1]) << 8) | UInt16(data[2])
        var off = 3
        for field in fields {
            guard (fieldPresent & field.bitMask) != 0 else { continue }
            guard off + field.byteCount <= data.count - 1 else {
                // Truncated frame — stop early; the parity byte we'd skip
                // past would be misaligned anyway.
                cameraLog.fault("Sigma DataGroup parse: truncated at offset \(off, privacy: .public) for field \(field.name, privacy: .public)")
                return
            }
            let raw: UInt32
            if field.isUInt16 {
                raw = UInt32(data[off]) | (UInt32(data[off + 1]) << 8)
            } else {
                raw = UInt32(data[off])
            }
            off += field.byteCount
            let dt: UInt16 = field.isUInt16 ? 4 /* UINT16 */ : 2 /* UINT8 */
            // Sigma doesn't ship a "valid values" list with each
            // DataGroup response (that's what GetCamCanSetInfo5 is for).
            // To give the menu enum pickers, we synthesise plausible
            // value lists for the user-facing properties from the
            // sigma-ptpy tables. Missing
            // entries means "show as static label, not pickable".
            let enums = Self.sigmaSyntheticEnum(forPropId: field.propId)
            out[field.propId] = UsbCameraProperty(
                propertyId: field.propId,
                dataType: dt,
                writable: enums != nil,    // only writable if we can offer
                                            // a value picker; read-only stat
                                            // fields (battery, focal length,
                                            // _Reserved) appear in the menu
                                            // but don't pop a submenu
                value: NSNumber(value: raw),
                enumValues: enums,
                rangeMin: nil, rangeMax: nil, rangeStep: nil)
        }
    }

    /// Synthesize a list of valid values for a Sigma property so the menu
    /// can offer an enum picker. Returns nil for properties that aren't
    /// user-facing (BatteryState, FrameBufferState, focal length, reserved
    /// fields). `formatSigmaExtProp` in PropertyFormatter.swift has the
    /// label for every code listed here.
    private static func sigmaSyntheticEnum(forPropId propId: UInt32) -> [NSNumber]? {
        let group = (propId >> 24) & 0xFF
        let mask  = propId & 0xFFFF
        switch (group, mask) {
        case (0xF1, 0x0100):    // ShutterSpeed
            return sigmaShutterCodes.map { NSNumber(value: $0) }
        case (0xF1, 0x0200):    // Aperture
            return sigmaApertureCodes.map { NSNumber(value: $0) }
        case (0xF1, 0x0800):    // ISOAuto — enum.py:28 (0 manual, 1 auto)
            return [0, 1].map { NSNumber(value: UInt8($0)) }
        case (0xF1, 0x1000):    // ISOSpeed
            return sigmaIsoCodes.map { NSNumber(value: $0) }
        case (0xF1, 0x2000):    // ExpComp
            return sigmaExpCompCodes.map { NSNumber(value: $0) }
        case (0xF2, 0x0100):    // DriveMode — enum.py:43
            return [1, 2, 3, 4, 7].map { NSNumber(value: UInt8($0)) }
        case (0xF2, 0x0400):    // ExposureMode — enum.py:57 (P/A/S/M, C1/C2/C3)
            return [1, 2, 3, 4, 0x10, 0x20, 0x40].map { NSNumber(value: UInt8($0)) }
        case (0xF2, 0x0800):    // AEMeteringMode — enum.py:69
            return [1, 2, 3, 4].map { NSNumber(value: UInt8($0)) }
        case (0xF2, 0x0020):    // WhiteBalance — enum.py:102, without Null and
                                // the CustomCapt1/2/3 codes (0x09/0x0B/0x0D)
            return [0x01, 0x0F, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x0E, 0x08, 0x0A, 0x0C]
                .map { NSNumber(value: UInt8($0)) }
        case (0xF2, 0x0080):    // ImageQuality — enum.py:128
            return [0x02, 0x04, 0x08, 0x10, 0x12].map { NSNumber(value: UInt8($0)) }
        case (0xF3, 0x1000):    // ColorMode — enum.py:142
            return Array(0...0x0C).map { NSNumber(value: UInt8($0)) }
        case (0xF3, 0x0800):    // ColorSpace — enum.py:136
            return [1, 2].map { NSNumber(value: UInt8($0)) }
        default:
            return nil
        }
    }

    // MARK: - Property set (Sigma SetCamDataGroup*)

    /// Inverse of `parseDataGroupResponse`. Builds a SetCamDataGroup
    /// payload with exactly one field set in the FieldPresent bitfield,
    /// then sends it via the matching SetCamDataGroup opcode.
    ///
    /// Wire format mirrors the read side:
    ///   [size of FieldPresent + value] [FieldPresent:2 BE] [field value: 1-2 bytes] [sum of all previous bytes]
    /// libgphoto2 camlibs/ptp2/cameras/sigma-fp.txt:100 has a captured
    /// SetCamDataGroup2 with ExposureMode = 4 in this form: 03 04 00 04 0b.
    /// The captured group 3 and 4 writes have the same first four bytes and
    /// checksum rule but are padded with zeros to 22 bytes. There is no
    /// captured group 1 write, and the references differ on it: sigma-ptpy
    /// (schema.py) puts the value right after FieldPresent, as here, with 0
    /// for the first and last byte. libgphoto2 (config.c
    /// `_put_SigmaFP_Aperture`) sends 22 bytes with first byte 0x13 and the
    /// aperture at byte 4, after an empty shutter byte.
    override func performPropertySet(_ pending: PendingSet) {
        let group   = (pending.propId >> 24) & 0xFF
        let mask    = UInt16(pending.propId & 0xFFFF)

        let setOpcode:  UInt16
        let fields:     [SigmaField]
        switch group {
        case 0xF1:
            setOpcode = PTP_CMD_SIGMA_SET_DATAGROUP1
            fields    = sigmaDataGroup1Fields
        case 0xF2:
            setOpcode = PTP_CMD_SIGMA_SET_DATAGROUP2
            fields    = sigmaDataGroup2Fields
        case 0xF3:
            setOpcode = PTP_CMD_SIGMA_SET_DATAGROUP3
            fields    = sigmaDataGroup3Fields
        default:
            cameraLog.fault("Sigma performPropertySet: unknown group byte 0x\(String(group, radix: 16), privacy: .public) for propId 0x\(String(pending.propId, radix: 16), privacy: .public)")
            return
        }
        guard let field = fields.first(where: { $0.bitMask == mask }) else {
            cameraLog.fault("Sigma performPropertySet: no schema entry for mask 0x\(String(mask, radix: 16), privacy: .public) in group 0x\(String(group, radix: 16), privacy: .public)")
            return
        }
        guard supportedOps.contains(setOpcode) else {
            cameraLog.fault("Sigma SetCamDataGroup 0x\(String(setOpcode, radix: 16), privacy: .public) not advertised — drop set for \(field.name, privacy: .public)")
            return
        }

        // Build payload: size + FieldPresent BE + value bytes + parity.
        var payload = Data()
        payload.append(UInt8(field.byteCount + 2))                      // FieldPresent + value
        payload.append(UInt8((mask >> 8) & 0xFF))                       // FP hi
        payload.append(UInt8(mask & 0xFF))                              // FP lo
        if field.isUInt16 {
            payload.append(UInt8(pending.value & 0xFF))
            payload.append(UInt8((pending.value >> 8) & 0xFF))
        } else {
            payload.append(UInt8(pending.value & 0xFF))
        }
        payload.append(payload.reduce(0, &+))                           // parity

        let cmd = transport.buildCommand(code: setOpcode)
        guard let (_, rsp) = try? transport.sendPtpCommand(cmd, outData: payload) else {
            cameraLog.fault("Sigma SetCamDataGroup transport error for \(field.name, privacy: .public)")
            return
        }
        let code = transport.responseCode(from: rsp)
        let hex = payload.map { String(format: "%02x", $0) }.joined(separator: " ")
        cameraLog.fault("Sigma SetCamDataGroup \(field.name, privacy: .public) = \(pending.value, privacy: .public) payload=\(hex, privacy: .public) → 0x\(String(code, radix: 16), privacy: .public)")
        guard code == PTP_RSP_OK else { return }

        // Re-fetch all groups so the agent's menu sees what the camera has
        // now, including fields of other groups (the exposure mode is in
        // group 2, shutter / aperture / ISO in group 1).
        var refreshed: [UInt32: UsbCameraProperty] = [:]
        fetchDataGroup(opcode: PTP_CMD_SIGMA_GET_DATAGROUP1,
                       fields: sigmaDataGroup1Fields, into: &refreshed)
        fetchDataGroup(opcode: PTP_CMD_SIGMA_GET_DATAGROUP2,
                       fields: sigmaDataGroup2Fields, into: &refreshed)
        fetchDataGroup(opcode: PTP_CMD_SIGMA_GET_DATAGROUP3,
                       fields: sigmaDataGroup3Fields, into: &refreshed)
        if !refreshed.isEmpty {
            for (k, v) in refreshed { discoveredProperties[k] = v }
            onPropertiesDiscovered?(refreshed)
        }
    }

    // MARK: - Live view (Sigma.GetViewFrame 0x902B)
    //
    // Sigma doesn't need an explicit "start LV" toggle — the camera ships
    // a fresh JPEG whenever 0x902B is invoked. The response payload
    // starts with a 10-byte vendor header, followed by the raw JPEG.

    override func startLiveViewSession() -> Bool {
        guard supportedOps.contains(PTP_CMD_SIGMA_GET_VIEW_FRAME) else {
            liveViewStartError = "Sigma fp doesn't advertise GetViewFrame (0x902B). Live view unavailable."
            return false
        }
        cameraLog.fault("Sigma live view: no explicit start needed; entering frame loop")
        return true
    }

    override func stopLiveViewSession() -> Bool {
        // No-op — Sigma doesn't have a counterpart stop opcode for 0x902B.
        // The frame stream ends when we stop polling. There's no
        // transport action to fail at, so always report success.
        return true
    }

    override func fetchOneFrame() throws -> Data? {
        let cmd = transport.buildCommand(code: PTP_CMD_SIGMA_GET_VIEW_FRAME)
        let (inData, rsp) = try transport.sendPtpCommand(cmd)
        let code = transport.responseCode(from: rsp)
        guard code == PTP_RSP_OK, let data = inData, data.count > 10 else { return nil }
        // Vendor header is 10 bytes (sigma-ptpy ViewFrame schema). The
        // payload that follows IS the JPEG. Defensive fall-through to
        // `extractJpegFromLiveViewData` covers bodies that prepend extra
        // bytes — it scans for an SOI marker.
        let trimmed = data.subdata(in: 10..<data.count)
        return extractJpegFromLiveViewData(trimmed) ?? trimmed
    }
}

// MARK: - Sigma value codes offered in the menu (file-private)
//
// The camera's own list of valid values (GetCamCanSetInfo5) is not read, so
// a body or lens may refuse some of these.

/// 30 s through 1/8000 s in 1/3-EV steps. sigma-ptpy apex.py:104 and
/// libgphoto2 config.c:6337 agree on every code here.
private let sigmaShutterCodes: [UInt8] = [
    16, 19, 21, 24, 27, 29, 32, 35, 37, 40, 43, 45, 48, 51, 53, 56, 59, 61,
    64, 67, 69, 72, 75, 77, 80, 83, 85, 88, 91, 93, 96, 99, 101, 104, 107,
    109, 112, 115, 117, 120, 123, 125, 128, 131, 133, 136, 139, 141, 144,
    147, 149, 152, 155, 157, 160,
]

/// f/1.0 through f/22 in 1/3-EV steps. sigma-ptpy apex.py:126 and libgphoto2
/// config.c:6216 agree on every code here, except that libgphoto2 has no
/// entry for 37 (f/3.5).
private let sigmaApertureCodes: [UInt8] = [
    8, 11, 13, 16, 19, 21, 24, 27, 29, 32, 35, 37, 40, 43, 45, 48, 51, 53,
    56, 59, 61, 64, 67, 69, 72, 75, 77, 80,
]

/// ISO 100 through 102400 in 1/3-EV steps. sigma-ptpy apex.py:66;
/// libgphoto2 has no ISO table for the fp.
private let sigmaIsoCodes: [UInt8] = [
    32, 35, 37, 40, 43, 45, 48, 51, 53, 56, 59, 61, 64, 67, 69, 72, 75, 77,
    80, 83, 85, 88, 91, 93, 96, 99, 101, 104, 107, 109, 112,
]

/// −3 EV through +3 EV in 1/3-EV steps (two's complement). sigma-ptpy
/// apex.py:82; libgphoto2 has no exposure compensation table for the fp.
private let sigmaExpCompCodes: [UInt8] = [
    232, 235, 237, 240, 243, 245, 248, 251, 253, 0,
    3, 5, 8, 11, 14, 16, 19, 21, 24,
]
