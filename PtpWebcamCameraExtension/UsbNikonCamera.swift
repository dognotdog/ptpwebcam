// UsbNikonCamera.swift
// Nikon PTP session running directly over USB inside the CMIO extension.
// All lifecycle, queue, pacing, and pending-set logic lives in UsbPtpCameraBase.

import Foundation
import CoreGraphics
import ImageIO
import CoreVideo
import os.log

// MARK: - Nikon PTP constants

private let PTP_CMD_NIKON_GETVENDORPROPS:    UInt16 = 0x90CA
private let PTP_CMD_NIKON_AFDRIVE:           UInt16 = 0x90C1
private let PTP_CMD_NIKON_CHANGECAMERAMODE:  UInt16 = 0x90C2  // param 0=PC camera, 1=remote/tethered
private let PTP_CMD_NIKON_STARTLIVEVIEW:     UInt16 = 0x9201
private let PTP_CMD_NIKON_STOPLIVEVIEW:      UInt16 = 0x9202
private let PTP_CMD_NIKON_GETLIVEVIEWIMG:    UInt16 = 0x9203
private let PTP_CMD_NIKON_DEVICEREADY:       UInt16 = 0x90C8
private let PTP_CMD_NIKON_GETEVENT:          UInt16 = 0x90C7
private let PTP_CMD_NIKON_GETVENDORCODES:    UInt16 = 0x9439
private let PTP_CMD_NIKON_GETLIVEVIEWIMGEX:  UInt16 = 0x9428  // Z-series

private let PTP_RSP_NIKON_NOTLIVEVIEW:       UInt16 = 0xA00B
private let PTP_RSP_NIKON_CHANGECAMERAMODEFAILED: UInt16 = 0xA003  // libgphoto2 ptp.h: PTP_RC_NIKON_ChangeCameraModeFailed

// MARK: - Nikon vendor property codes (PTP_DPC_NIKON_*)
//
// Where Nikon overloaded a single property ID across body generations, the
// constant name carries both meanings joined by `_OR_`. The second name is
// prefixed `Z_` when the divergence is DSLR-vs-Z body.

private let PTP_PROP_NIKON_WB_AUTO_BIAS:         UInt16 = 0xD017
private let PTP_PROP_NIKON_WB_TUNGSTEN_BIAS:     UInt16 = 0xD018
private let PTP_PROP_NIKON_WB_FLUORESCENT_BIAS:  UInt16 = 0xD019
private let PTP_PROP_NIKON_WB_DAYLIGHT_BIAS:     UInt16 = 0xD01A
private let PTP_PROP_NIKON_WB_FLASH_BIAS:        UInt16 = 0xD01B
private let PTP_PROP_NIKON_WB_CLOUDY_BIAS:       UInt16 = 0xD01C
private let PTP_PROP_NIKON_WB_SHADE_BIAS:        UInt16 = 0xD01D
private let PTP_PROP_NIKON_WB_COLOR_TEMP:        UInt16 = 0xD01E
private let PTP_PROP_NIKON_ISO_AUTO:             UInt16 = 0xD054
/// DSLR: LiveViewAFArea. Z bodies: StillFocusMeteringMode.
private let PTP_PROP_NIKON_LV_AF_AREA_OR_Z_STILL_FOCUS_METERING_MODE: UInt16 = 0xD05D
/// DSLR: LiveViewAFFocus (AfModeAtLiveView). Z bodies: StillFocusMode.
private let PTP_PROP_NIKON_LV_AF_FOCUS_OR_Z_STILL_FOCUS_MODE:        UInt16 = 0xD061
private let PTP_PROP_NIKON_SHUTTER_SPEED:        UInt16 = 0xD100
private let PTP_PROP_NIKON_RECORDING_MEDIA:     UInt16 = 0xD10B  // 0 = card, 1 = SDRAM (libgphoto2 config.c, nikon_recordingmedia)
private let PTP_PROP_NIKON_WB_AUTO_TYPE:         UInt16 = 0xD141
private let PTP_PROP_NIKON_FLUORESCENT_TYPE:     UInt16 = 0xD14F
private let PTP_PROP_NIKON_TUNE_COLOR_TEMP:      UInt16 = 0xD150
private let PTP_PROP_NIKON_APPLY_LV_SETTING:     UInt16 = 0xD17B
private let PTP_PROP_NIKON_LV_MODE:              UInt16 = 0xD1A0
private let PTP_PROP_NIKON_LV_STATUS:            UInt16 = 0xD1A2
private let PTP_PROP_NIKON_LV_ZOOM_RATIO:        UInt16 = 0xD1A3
private let PTP_PROP_NIKON_LV_EXPOSURE_PREVIEW:  UInt16 = 0xD1A5
private let PTP_PROP_NIKON_LV_SELECTOR:          UInt16 = 0xD1A6
private let PTP_PROP_NIKON_MOVIE_SHUTTER_SPEED:  UInt16 = 0xD1A8
private let PTP_PROP_NIKON_MOVIE_FNUMBER:        UInt16 = 0xD1A9
private let PTP_PROP_NIKON_MOVIE_EXPOSURE_BIAS:  UInt16 = 0xD1AB
/// Older DSLR: LiveViewMovieMode. D850 and later: LiveViewImageSize.
/// Not a DSLR-vs-Z split — both meanings are DSLR-era, just different
/// generations — so no `_Z_` prefix.
private let PTP_PROP_NIKON_LV_MOVIE_MODE_OR_LV_IMAGE_SIZE: UInt16 = 0xD1AC

// Nikon DSLR USB product IDs: the D models and the Df in the Nikon table of
// PtpCameraAgent/SupportedCameras.swift (0x041A to 0x0441, and 0x0445 D3500,
// 0x0446 D780, 0x0447 D6), all also in libgphoto2's camera list
// (camlibs/ptp2/library.c), plus 0x0424 D3000. The D3000 has no live view
// and is not in that table any more, but stays here so that a connected
// D3000 is not sent ChangeCameraMode(1) either. ChangeCameraMode(1) is not
// sent to these.
// It is a DSLR list and not a Z list so that Nikon bodies newer than any
// list (Z5II, ZR, Z5IIC and Z70 came out in 2025 and 2026) keep getting
// ChangeCameraMode(1), as every Nikon listing 0x90C2 did in 3a7a645.
// OpenCine (erik-sutton95/OpenCine, Sources/OpenCineNikon/
// NikonControlRefusal.swift, NikonPCCameraMode.dialOwnedProperties), citing
// "each body's Nikon MTP spec (Remote SDK 2.1)", lists Exposure Program Mode
// (0x500E) as refused in PC camera mode on the Z6III, Z5II and Z50II.
// GetLiveViewImageEx support (`usesLvEx`) is not used to tell them apart:
// the camera reports it, and nothing in this code or its sources says
// whether a DSLR such as the D850 or D780 lists it too.
private let nikonDslrProductIds: Set<UInt16> = [
    0x041A, 0x041C, 0x0420, 0x0421, 0x0422, 0x0423, 0x0424, 0x0425,
    0x0426, 0x0427, 0x0428, 0x0429, 0x042A, 0x042B, 0x042C, 0x042D,
    0x042E, 0x042F, 0x0430, 0x0431, 0x0432, 0x0433, 0x0434, 0x0435,
    0x0436, 0x0437, 0x0438, 0x0439, 0x043A, 0x043B, 0x043C, 0x043D,
    0x043F, 0x0440, 0x0441, 0x0445, 0x0446, 0x0447,
]

// Header bytes to skip before the JPEG payload, keyed on USB product ID.
// All D800-era and later Nikon bodies use 384 bytes; older bodies use 64 or 128.
private let nikonLvHeaderLen: [UInt16: Int] = [
    0x041A: 64,  0x041C: 64,  0x0420: 64,  0x0421: 128,
    0x0422: 64,  0x0423: 128, 0x0425: 64,  0x0426: 128,
    0x0428: 384, 0x0429: 384, 0x042A: 384, 0x042B: 384,
    0x042C: 384, 0x042D: 384, 0x042E: 384, 0x042F: 384,
    0x0430: 384, 0x0431: 384, 0x0432: 384, 0x0433: 384,
    0x0434: 384, 0x0435: 384, 0x0436: 384, 0x0437: 384,
    0x0438: 384, 0x0439: 384, 0x043A: 384, 0x043B: 384,
    0x043C: 384, 0x043D: 384, 0x043F: 384, 0x0440: 384,
    0x0441: 384, 0x0442: 384, 0x0443: 384, 0x0444: 384,
    0x0445: 384, 0x0446: 384, 0x0447: 384, 0x0448: 384,
    0x044B: 384, 0x044C: 384, 0x044F: 384, 0x0450: 384, 0x0451: 384,
]

// Fallback property list if GetDeviceInfo / GetVendorProps fail. Grouped by
// theme rather than by code so the reader can see what each line covers.
private let nikonUiPropertyIds: [UInt16] = [
    // Battery + lens info (standard PTP)
    PTP_PROP_BATTERYLEVEL,
    PTP_PROP_FOCALLENGTH,
    // Live-view state
    PTP_PROP_NIKON_LV_SELECTOR,
    PTP_PROP_NIKON_LV_STATUS,
    // Exposure: program / aperture / ISO / shutter speed
    PTP_PROP_EXPOSUREPROGRAMMODE,
    PTP_PROP_FNUMBER,
    PTP_PROP_NIKON_MOVIE_FNUMBER,
    PTP_PROP_EXPOSUREINDEX,
    PTP_PROP_NIKON_ISO_AUTO,
    PTP_PROP_NIKON_SHUTTER_SPEED,
    PTP_PROP_NIKON_MOVIE_SHUTTER_SPEED,
    // White balance + exposure bias
    PTP_PROP_WHITEBALANCE,
    PTP_PROP_EXPOSUREBIAS,
    PTP_PROP_NIKON_MOVIE_EXPOSURE_BIAS,
    // Focus
    PTP_PROP_NIKON_LV_AF_FOCUS_OR_Z_STILL_FOCUS_MODE,
    PTP_PROP_NIKON_LV_AF_AREA_OR_Z_STILL_FOCUS_METERING_MODE,
    // LV display / zoom / exposure preview / mode
    PTP_PROP_NIKON_LV_ZOOM_RATIO,
    PTP_PROP_NIKON_LV_MODE,
    PTP_PROP_NIKON_LV_EXPOSURE_PREVIEW,
    PTP_PROP_NIKON_APPLY_LV_SETTING,
    PTP_PROP_NIKON_LV_MOVIE_MODE_OR_LV_IMAGE_SIZE,
    // White-balance fine-tune per preset
    PTP_PROP_NIKON_WB_AUTO_BIAS,
    PTP_PROP_NIKON_WB_TUNGSTEN_BIAS,
    PTP_PROP_NIKON_WB_FLUORESCENT_BIAS,
    PTP_PROP_NIKON_WB_DAYLIGHT_BIAS,
    PTP_PROP_NIKON_WB_FLASH_BIAS,
    PTP_PROP_NIKON_WB_CLOUDY_BIAS,
    PTP_PROP_NIKON_WB_SHADE_BIAS,
    PTP_PROP_NIKON_WB_COLOR_TEMP,
    // WB-related typing / fluorescent subtype / colour-temp tune
    PTP_PROP_NIKON_WB_AUTO_TYPE,
    PTP_PROP_NIKON_FLUORESCENT_TYPE,
    PTP_PROP_NIKON_TUNE_COLOR_TEMP,
]

// MARK: - UsbNikonCamera

final class UsbNikonCamera: UsbPtpCameraBase {

    private let headerLen: Int

    /// Z-series cameras: use GetLiveViewImageEx (0x9428). Set in `performVendorConnect`.
    private var usesLvEx = false

    /// Count of NOTLIVEVIEW responses since live view started or since the
    /// last good frame — used to give up after repeated restarts.
    private var notLiveViewCount = 0

    /// STOP/START restarts allowed before giving up on NOTLIVEVIEW.
    private static let maxNotLiveViewRestarts = 2

    /// True once ChangeCameraMode(1) was answered OK or
    /// ChangeCameraModeFailed in this PTP session. libgphoto2 keeps the
    /// same state in `params->controlmode`: it sends ChangeCameraMode(1)
    /// only while that is 0 and clears it when it sends
    /// ChangeCameraMode(0) at exit (camlibs/ptp2/library.c,
    /// camera_capture_preview and camera_exit). This code never sends
    /// ChangeCameraMode(0), so the flag is cleared only when the session
    /// closes (`performVendorCleanup`).
    private var remoteModeSet = false

    /// True once BatteryLevel was logged in this live view session; the
    /// read happens after the first frame, not before STARTLIVEVIEW.
    private var batteryLoggedThisLv = false

    /// Times STOPLIVEVIEW is sent in all while the body answers DeviceBusy.
    private static let maxStopAttempts = 3

    /// RecordingMedia (0xD10B) value and data type from before live view
    /// switched it to SDRAM; restored after STOPLIVEVIEW. nil when this
    /// session did not change it.
    private var savedRecordingMedia: (value: UInt32, dataType: UInt16)?

    init(transport: UsbPtpTransport) {
        self.headerLen = nikonLvHeaderLen[transport.productId] ?? 384
        super.init(transport: transport, logTag: "UsbNikonCamera")
        // Nikon's PTP stack needs more settle time after device attach.
        sessionOpenSettleSeconds = 1.0
    }

    // MARK: - Vendor connect

    override func performVendorConnect() {
        // Override the default GetDeviceInfo parser: Nikon also wants the props list
        // and the GetVendorProps / GetVendorCodes extension.
        parseDeviceInfoExtended()
    }

    private var cachedPropertyIds: [UInt16] = []

    private func parseDeviceInfoExtended() {
        let cmd = transport.buildCommand(code: PTP_CMD_GETDEVICEINFO)
        guard let (inData, rsp) = try? transport.sendPtpCommand(cmd),
              transport.responseCode(from: rsp) == PTP_RSP_OK,
              let data = inData else {
            cameraLog.fault("GetDeviceInfo failed — using hardcoded property list")
            cachedPropertyIds = nikonUiPropertyIds
            return
        }
        let p = PtpPropParser(data)
        _ = p.readU16(); _ = p.readU32(); _ = p.readU16()
        p.skipPtpString(); _ = p.readU16()
        guard let ops = p.readU16Array() else {
            cameraLog.fault("GetDeviceInfo ops parse failed — using hardcoded list")
            cachedPropertyIds = nikonUiPropertyIds
            return
        }
        p.skipArray(elementSize: 2)  // supported events
        guard let props = p.readU16Array() else {
            cameraLog.fault("GetDeviceInfo props parse failed — using hardcoded list")
            cachedPropertyIds = nikonUiPropertyIds
            return
        }

        supportedOps = Set(ops)
        usesLvEx = supportedOps.contains(PTP_CMD_NIKON_GETLIVEVIEWIMGEX)
        var allProps = props
        cameraLog.fault("GetDeviceInfo — \(props.count, privacy: .public) standard props, \(ops.count, privacy: .public) ops, usesLvEx=\(self.usesLvEx, privacy: .public)")

        if supportedOps.contains(PTP_CMD_NIKON_GETVENDORPROPS) {
            if let (vd, vRsp) = try? transport.sendPtpCommand(
                    transport.buildCommand(code: PTP_CMD_NIKON_GETVENDORPROPS)),
               transport.responseCode(from: vRsp) == PTP_RSP_OK,
               let vData = vd, vData.count >= 4,
               let vendorProps = PtpPropParser(vData).readU16Array() {
                allProps.append(contentsOf: vendorProps)
                cameraLog.fault("GetVendorProps — \(vendorProps.count, privacy: .public) additional props")
            }
        } else if supportedOps.contains(PTP_CMD_NIKON_GETVENDORCODES) {
            if let (vd, vRsp) = try? transport.sendPtpCommand(
                    transport.buildCommand(code: PTP_CMD_NIKON_GETVENDORCODES, parameters: [0x0D])),
               transport.responseCode(from: vRsp) == PTP_RSP_OK,
               let vData = vd, vData.count >= 4 {
                let vp = PtpPropParser(vData)
                if let count = vp.readU32() {
                    var vendorProps: [UInt16] = []
                    for _ in 0..<count {
                        if let v = vp.readU32() { vendorProps.append(UInt16(v & 0xFFFF)) }
                    }
                    allProps.append(contentsOf: vendorProps)
                    cameraLog.fault("GetVendorCodes — \(vendorProps.count, privacy: .public) additional props")
                }
            }
        }

        // Deduplicate while preserving order.
        var seen = Set<UInt16>()
        cachedPropertyIds = allProps.filter { seen.insert($0).inserted }
        cameraLog.fault("total \(self.cachedPropertyIds.count, privacy: .public) unique properties to discover")
    }

    // MARK: - Property discovery

    override func discoverAllProperties() -> [UInt32: UsbCameraProperty] {
        var result: [UInt32: UsbCameraProperty] = [:]
        for pid in cachedPropertyIds {
            if closing { break }
            if let prop = discoverSingleProperty(pid) {
                result[UInt32(pid)] = prop
            }
        }
        discoveredProperties.merge(result) { $1 }
        return result
    }

    /// Nikon `LiveViewProhibitCondition` (0xD1A4) bits, as decoded by
    /// libgphoto2 (camlibs/ptp2/library.c, camera_capture_preview), in
    /// libgphoto2's "decreasing order of possibility".
    private static let prohibitReasons: [(mask: UInt32, reason: String)] = [
        (1 << 8,  "battery exhausted"),
        (1 << 17, "temperature too high"),
        (1 << 9,  "TTL error"),
        (1 << 22, "in mirror-up operation"),
        (1 << 5,  "minimum aperture warning"),
        (1 << 15, "processing of shooting operation"),
        (1 << 2,  "sequence error"),
        (1 << 31, "exposure mode is not P/A/S/M"),
        (1 << 21, "bulb warning"),
        (1 << 20, "card unformatted"),
        (1 << 19, "card error"),
        (1 << 18, "card protected"),
        (1 << 14, "recording destination is card, but no card or card protected"),
        // Bit 0 is not in libgphoto2's table. It is in the old DAL plugin
        // (PtpWebcamDalPlugin/PtpCameraNikon.m:759) and in the Nikon
        // documentation quoted in GitHub issue #13.
        (1 << 0,  "recording destination is the memory card"),
        (1 << 12, "a photo is waiting in the camera's internal memory (SDRAM)"),
        (1 << 4,  "shutter button fully pressed"),
        (1 << 24, "lens is retracting"),
    ]

    /// Decode Nikon's `LiveViewProhibitCondition` (0xD1A4) bitfield into a
    /// human-readable summary. Bits not in libgphoto2's table are reported
    /// as raw hex rather than guessed at.
    private func describeProhibitBits(_ bits: UInt32) -> String {
        var parts: [String] = []
        var known: UInt32 = 0
        for entry in Self.prohibitReasons where bits & entry.mask != 0 {
            parts.append(entry.reason)
            known |= entry.mask
        }
        let unknown = bits & ~known
        if unknown != 0 { parts.append("unknown bits 0x\(String(unknown, radix: 16))") }
        if parts.isEmpty { parts.append("none") }
        return parts.joined(separator: ", ")
    }

    /// User-facing hint for a live view refusal, matched to the reported
    /// prohibit bits instead of a generic SD-card/mode-dial checklist.
    private func prohibitHint(_ bits: UInt32) -> String {
        // Battery first: with an exhausted battery the other hints don't help.
        if bits & (1 << 8) != 0 {
            return "The camera battery is exhausted. Charge or replace it, or use a mains adapter."
        }
        // Bit 2 ("Sequence error" in libgphoto2, library.c). Seen on one
        // D800 (21 Dec 2026): still set after 17.5 minutes and after a USB
        // replug with a new OPEN_SESSION; gone after the camera was switched
        // off and on. That body has a sticking aperture lever and also showed
        // an error with USB unplugged; after the lever was freed, fast
        // close/reopen cycles worked. What sets the bit is not known.
        if bits & (1 << 2) != 0 {
            return "The camera reports a sequence error. Turn the camera off and back on to clear it."
        }
        if bits & (1 << 12) != 0 {
            return "The camera reports a photo waiting in its internal memory (SDRAM) that hasn't been downloaded. PTP Webcam can't download it; download it with other tethering software before starting live view."
        }
        if bits & (1 << 0) != 0 {
            return "The camera reports that it records to the memory card, which blocks live view. PTP Webcam could not change that."
        }
        if bits & ((1 << 18) | (1 << 19) | (1 << 20) | (1 << 14)) != 0 {
            return "Check the memory card in the camera."
        }
        if bits & (1 << 31) != 0 {
            return "Set the mode dial to P, A, S or M."
        }
        return "Check the camera's mode dial, memory card and battery."
    }

    /// Prohibit bits that selecting SDRAM can clear: 0 (destination is the
    /// card) and 14 (destination is the card, but no card or protected).
    private static let cardProhibitBits: UInt32 = (1 << 0) | (1 << 14)

    /// Prohibit bits that don't end live view for good on NOTLIVEVIEW:
    /// with only these set, the camera gets the same STOP/START restarts
    /// (`maxNotLiveViewRestarts`) as a drop with no reason. Names from
    /// libgphoto2 (library.c, LiveViewProhibitCondition): 4 shutter button
    /// fully pressed, 15 processing of shooting operation, 22 in mirror-up
    /// operation, 24 lens is retracting. Döme's choice (22 Dec 2026); bit
    /// 17 (temperature too high) is left out because it probably takes
    /// longer to clear. No source says whether or when these bits clear,
    /// and this has not been tested on a camera.
    private static let restartableProhibitBits: UInt32 = (1 << 4) | (1 << 15) | (1 << 22) | (1 << 24)

    /// Log BatteryLevel (0x5001) once per live view session, after the
    /// first frame, if the camera lists the property. A read only. It is
    /// kept out of the commands before STARTLIVEVIEW so that the start
    /// sequence sends nothing it doesn't need.
    private func logBatteryLevel() {
        guard cachedPropertyIds.contains(PTP_PROP_BATTERYLEVEL) else { return }
        let level = getDevicePropDesc(UInt32(PTP_PROP_BATTERYLEVEL))?.value.uint32Value
        cameraLog.fault("BatteryLevel (0x5001) after first frame: \(level.map { String($0) } ?? "unreadable", privacy: .public)")
    }

    /// Read and log LiveViewProhibitCondition (0xD1A4). nil if unreadable.
    private func readProhibitBits() -> UInt32? {
        guard let bits = discoverSingleProperty(0xD1A4)?.value.uint32Value else { return nil }
        if bits != 0 {
            cameraLog.fault("LV prohibit condition 0xD1A4 = 0x\(String(bits, radix:16), privacy: .public) — \(self.describeProhibitBits(bits), privacy: .public)")
        }
        return bits
    }

    /// Fault-level snapshot of the camera's own view of live view, for
    /// diagnosing refusals and unexpected NOTLIVEVIEW drops.
    @discardableResult
    private func logLiveViewState(_ context: String) -> (status: UInt32?, prohibit: UInt32?) {
        let status = getDevicePropDesc(UInt32(PTP_PROP_NIKON_LV_STATUS))?.value.uint32Value
        let prohibit = getDevicePropDesc(0xD1A4)?.value.uint32Value
        let statusText = status.map { String($0) } ?? "unreadable"
        let prohibitText = prohibit.map { "0x\(String($0, radix: 16)) (\(describeProhibitBits($0)))" } ?? "unreadable"
        cameraLog.fault("LV state [\(context, privacy: .public)]: LiveViewStatus=\(statusText, privacy: .public) prohibit=\(prohibitText, privacy: .public)")
        return (status, prohibit)
    }

    private func discoverSingleProperty(_ propId: UInt16) -> UsbCameraProperty? {
        let prop = getDevicePropDesc(UInt32(propId))
        if prop == nil {
            cameraLog.fault("GetDevicePropDesc 0x\(String(propId, radix:16), privacy: .public) — failed")
        }
        return prop
    }

    // MARK: - Live view session

    override func startLiveViewSession() -> Bool {
        batteryLoggedThisLv = false

        // Z-series cameras start in PC camera mode; switch to remote/tethered.
        // Every Nikon except the known DSLRs (`nikonDslrProductIds`), once
        // per PTP session as
        // libgphoto2 does (see `remoteModeSet`); libgphoto2 goes on after OK
        // or ChangeCameraModeFailed ("does not seem to be problematic").
        // Not sent to known DSLRs, to match two sources that start live view on
        // them without it: the old DAL plugin (PtpWebcamDalPlugin/
        // PtpCameraNikon.m, startLiveView: STARTLIVEVIEW, then DeviceReady),
        // which supported the D800, and digiCamControl's
        // NikonBase.StartLiveView, where LockCamera() (ChangeCameraMode 1)
        // is commented out. It was sent in the D800 starts that worked as
        // well as in those that failed, so it is not known to cause the
        // sequence error. Other answers are logged and live view is tried
        // anyway; the next start sends it again.
        if !nikonDslrProductIds.contains(transport.productId),
           !remoteModeSet && supportedOps.contains(PTP_CMD_NIKON_CHANGECAMERAMODE) {
            do {
                let (_, rsp) = try transport.sendPtpCommand(
                    transport.buildCommand(code: PTP_CMD_NIKON_CHANGECAMERAMODE, parameters: [1]))
                let code = transport.responseCode(from: rsp)
                cameraLog.fault("ChangeCameraMode(1) — remote/tethered mode: code=0x\(String(code, radix: 16), privacy: .public)")
                if code == PTP_RSP_OK || code == PTP_RSP_NIKON_CHANGECAMERAMODEFAILED {
                    remoteModeSet = true
                }
            } catch {
                cameraLog.fault("ChangeCameraMode(1) transport error: \(String(describing: error), privacy: .public)")
            }
            Thread.sleep(forTimeInterval: 0.3)
        }

        // Skip STARTLIVEVIEW when the camera reports live view as already
        // on. Same check as digiCamControl's NikonBase.StartLiveView, which
        // reads LiveViewStatus (0xD1A2) first and returns without sending
        // StartLiveView when it is non-zero.
        if let status = getDevicePropDesc(UInt32(PTP_PROP_NIKON_LV_STATUS))?.value.uint32Value,
           status != 0 {
            cameraLog.fault("LiveViewStatus=\(status, privacy: .public) — live view already on, not sending STARTLIVEVIEW")
            notLiveViewCount = 0
            return true
        }

        var prohibitBits = readProhibitBits() ?? 0

        // Live view without a memory card: when the camera says the card is
        // what blocks it, record to SDRAM and read the condition again.
        //   • Bit 0, recording destination is the card: the old DAL plugin
        //     made the same switch (PtpWebcamDalPlugin/PtpCameraNikon.m:882
        //     to 891). GitHub issue #13 reports a D90 with this error that
        //     worked once set to SDRAM.
        //   • Bit 14, destination is the card but there is no card or it is
        //     protected (libgphoto2, camlibs/ptp2/library.c).
        // Otherwise RecordingMedia is left alone, so photos taken during the
        // session still go to the card. libgphoto2 switches every body that
        // has the property. digiCamControl's NikonD300/NikonD700 also set
        // LiveViewMode (0xD1A0) to 1, which this code does not do.
        if prohibitBits & Self.cardProhibitBits != 0, selectSdramRecordingMedia() {
            waitWhileDeviceBusy(context: "after RecordingMedia set")
            prohibitBits = readProhibitBits() ?? prohibitBits
        }

        // STARTLIVEVIEW is sent whatever 0xD1A4 reports, as in the old DAL
        // plugin (PtpCameraNikon.m, startLiveView: "do not do prohibit check
        // here as info might be stale") and digiCamControl's
        // NikonBase.StartLiveView, which does not read 0xD1A4 first. The
        // bits only explain a refusal below. (libgphoto2 instead returns an
        // error without sending it.)

        // Wait while the body answers DeviceBusy, as digiCamControl's
        // NikonBase.StartLiveView calls DeviceReady before StartLiveView.
        waitWhileDeviceBusy(context: "before STARTLIVEVIEW")

        var startCode: UInt16 = 0
        do {
            let (_, rsp) = try transport.sendPtpCommand(
                transport.buildCommand(code: PTP_CMD_NIKON_STARTLIVEVIEW))
            startCode = transport.responseCode(from: rsp)
            if startCode == PTP_RSP_OK {
                cameraLog.fault("live view started")
            } else {
                cameraLog.fault("STARTLIVEVIEW code=0x\(String(startCode, radix:16), privacy: .public)")
            }
        } catch {
            cameraLog.fault("STARTLIVEVIEW error: \(String(describing: error), privacy: .public)")
            liveViewStartError = "Nikon: STARTLIVEVIEW failed at the USB transport level. The camera may be powered off or its USB connection is unstable."
            return false
        }

        // Any STARTLIVEVIEW response other than OK or DeviceBusy is a
        // refusal (digiCamControl raises an error on every non-OK code from
        // StartLiveView). This includes OperationNotSupported from bodies
        // without live view. DeviceBusy falls through to the DeviceReady
        // wait below.
        if startCode != PTP_RSP_OK && startCode != PTP_RSP_DEVICEBUSY {
            if prohibitBits != 0 {
                cameraLog.fault("aborting live view: prohibit=0x\(String(prohibitBits, radix:16), privacy: .public) and STARTLIVEVIEW=0x\(String(startCode, radix:16), privacy: .public)")
                liveViewStartError = "Nikon refused live view: \(describeProhibitBits(prohibitBits)). \(prohibitHint(prohibitBits))"
            } else {
                cameraLog.fault("aborting live view: STARTLIVEVIEW=0x\(String(startCode, radix:16), privacy: .public), no prohibit bits")
                liveViewStartError = "Nikon refused live view (response code 0x\(String(startCode, radix: 16))). \(prohibitHint(0))"
            }
            restoreRecordingMedia()
            return false
        }

        waitForDeviceReady(context: "after STARTLIVEVIEW")
        let afterStart = logLiveViewState("after STARTLIVEVIEW ready")
        // Live view off and 0xD1A4 reporting a reason it can't run: fail
        // the start with that reason instead of entering the frame loop
        // and restarting. The old DAL plugin did the same (PtpCameraNikon.m,
        // receivedProperty, PTP_PROP_NIKON_LV_STATUS: when the status is
        // off it reads the prohibit bits and shows an alert, with no
        // restart). STARTLIVEVIEW was sent, so the base class sends one
        // STOPLIVEVIEW afterwards.
        if afterStart.status == 0, let bits = afterStart.prohibit, bits != 0 {
            cameraLog.fault("live view off after STARTLIVEVIEW: prohibit=0x\(String(bits, radix: 16), privacy: .public) — failing the start")
            liveViewStartError = "Nikon refused live view: \(describeProhibitBits(bits)). \(prohibitHint(bits))"
            return false
        }
        notLiveViewCount = 0
        // Return value is the camera-side answer ("did STARTLIVEVIEW
        // succeed?"), NOT the user-intent answer. If STARTLIVEVIEW
        // returned OK, the camera is in live view (mirror up); the
        // state machine driver should set `actualLv = .on` even if
        // the user's `desiredLv` flipped to .off during the
        // device-ready poll, so that `performShutdownTransition`
        // runs cleanly and brings the mirror back down. The previous
        // `return !stopLv && !closing` conflated "vendor refused
        // live view" with "user changed mind during startup" — a
        // 15-ms CMIO start→stop race would surface a spurious
        // "live view could not be started" NSAlert even though the
        // camera had successfully started LV.
        if startCode == PTP_RSP_OK { return true }
        // DeviceBusy from STARTLIVEVIEW: the camera did not refuse.
        // Defer to the user-intent check — if they no longer want LV,
        // treat it as a failure so we don't enter the frame loop.
        return !stopLv && !closing
    }

    /// Waits for DeviceReady before STOPLIVEVIEW, as digiCamControl
    /// (NikonBase.StopLiveView: DeviceReady, EndLiveView, DeviceReady) and
    /// libgphoto2 (camlibs/ptp2/config.c: "busy check here needed for some
    /// nikons to prevent bad camera state") do. Those two poll once; this
    /// waits while the body answers DeviceBusy. It is meant for a quick
    /// start/stop, when `waitForDeviceReady` was abandoned; that it is
    /// needed there has not been shown on hardware.
    /// If STOPLIVEVIEW itself answers DeviceBusy, wait and send it again,
    /// up to `maxStopAttempts` times in all.
    override func stopLiveViewSession() -> Bool {
        do {
            var code: UInt16 = 0
            for attempt in 1...Self.maxStopAttempts {
                waitWhileDeviceBusy(context: "before STOPLIVEVIEW")
                let (_, rsp) = try transport.sendPtpCommand(
                    transport.buildCommand(code: PTP_CMD_NIKON_STOPLIVEVIEW))
                code = transport.responseCode(from: rsp)
                guard code == PTP_RSP_DEVICEBUSY else { break }
                cameraLog.fault("STOPLIVEVIEW attempt \(attempt, privacy: .public)/\(Self.maxStopAttempts, privacy: .public) → DeviceBusy")
            }
            // PTP_RSP_OK (0x2001) is the normal success path.
            // Any other code here (including DeviceBusy on the last
            // attempt) is still a successful round-
            // trip — the camera received the command and
            // responded, even if it's complaining that we
            // weren't in LV. Treat as success because retrying
            // wouldn't change the outcome and the state machine
            // wants to know whether to advance, not whether the
            // camera was happy.
            if code == PTP_RSP_OK {
                cameraLog.fault("STOPLIVEVIEW code=0x\(String(code, radix: 16), privacy: .public)")
            } else {
                cameraLog.fault("STOPLIVEVIEW non-OK code=0x\(String(code, radix:16), privacy: .public) — treating as terminated")
            }
            // RecordingMedia is restored in `confirmLiveViewSettled`,
            // after the DeviceReady wait. Neither step checks that the
            // body really left live view (a refused STOP gets here too).
            return true
        } catch {
            // Transport-level failure (USB stall, NotResponding,
            // device dead). Signal failure so the base class
            // retries — leaving the mirror up because of a
            // single stalled write is the exact failure mode
            // the state machine refactor was meant to fix.
            cameraLog.fault("STOPLIVEVIEW transport error: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// DSLR mirror-settle poll. Nikon DSLR bodies physically
    /// drop the mirror over 200–400 ms after STOPLIVEVIEW; the
    /// camera firmware reports DeviceReady = OK once the mirror
    /// has finished moving. Runs on every body: PIDs from 0x0440
    /// up include DSLRs (D7500 0x0440, D850 0x0441, D3500 0x0445,
    /// D780 0x0446), so PID can't tell mirrorless apart.
    /// digiCamControl also calls DeviceReady after EndLiveView on every
    /// Nikon, Z bodies included (NikonBase.StopLiveView, inherited by
    /// its NikonZ classes). Retrying on DeviceBusy follows libgphoto2's
    /// nikon_wait_busy; digiCamControl's DeviceReady returns after one
    /// pass. Any code other than DeviceBusy ends the wait.
    ///
    /// RecordingMedia is restored after the wait, whatever ended it.
    override func confirmLiveViewSettled() {
        waitWhileDeviceBusy(context: "mirror settle")
        logLiveViewState("after stop + settle")
        restoreRecordingMedia()
        refreshLiveViewProperties()
    }

    /// Read the properties that depend on live view again once it has
    /// stopped: events are only polled in the frame loop, so nothing else
    /// would report the change. A D800 refuses writes to
    /// LiveViewExposurePreview (0xD1A5) with 0xA005 while live view is off.
    private func refreshLiveViewProperties() {
        guard !closing else { return }
        for propId in [PTP_PROP_NIKON_LV_STATUS, PTP_PROP_NIKON_LV_EXPOSURE_PREVIEW]
        where discoveredProperties[UInt32(propId)] != nil {
            refreshProperty(propId)
        }
        if let preview = discoveredProperties[UInt32(PTP_PROP_NIKON_LV_EXPOSURE_PREVIEW)] {
            cameraLog.fault("LiveViewExposurePreview after stop: \(preview.value, privacy: .public) writable=\(preview.writable, privacy: .public)")
        }
    }

    /// Poll DeviceReady for up to 1.5 s while it answers DeviceBusy.
    /// Unlike `waitForDeviceReady`, keeps waiting when a stop is requested.
    private func waitWhileDeviceBusy(context: String) {
        let deadline = Date().addingTimeInterval(1.5)
        var polls = 0
        while Date() < deadline {
            polls += 1
            do {
                let (_, rsp) = try transport.sendPtpCommand(
                    transport.buildCommand(code: PTP_CMD_NIKON_DEVICEREADY))
                let code = transport.responseCode(from: rsp)
                if code == PTP_RSP_OK {
                    cameraLog.fault("DEVICEREADY [\(context, privacy: .public)]: ready (\(polls, privacy: .public) poll\(polls == 1 ? "" : "s", privacy: .public))")
                    return
                }
                if code != PTP_RSP_DEVICEBUSY {
                    cameraLog.fault("DEVICEREADY [\(context, privacy: .public)] → 0x\(String(code, radix: 16), privacy: .public) — proceeding")
                    return
                }
            } catch {
                // DeviceReady not supported, or transport
                // already dead — either way no point in
                // polling. The mirror will eventually settle
                // on its own; we just lose the confirmation.
                cameraLog.info("DEVICEREADY [\(context, privacy: .public)] transport error — proceeding")
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        cameraLog.warning("DEVICEREADY [\(context, privacy: .public)]: still busy after \(polls, privacy: .public) polls — proceeding anyway")
    }

    /// Polls DeviceReady until OK (or ~3 s). Every response code other than
    /// OK/DeviceBusy is logged at fault level: libgphoto2 treats a non-busy
    /// DeviceReady error after STARTLIVEVIEW as the reason live view failed,
    /// so these codes are the camera's own explanation and must survive in
    /// the unified log.
    private func waitForDeviceReady(context: String) {
        var polls = 0
        var lastLoggedCode: UInt16?
        for _ in 0..<30 {
            if stopLv || closing {
                cameraLog.fault("DEVICEREADY [\(context, privacy: .public)]: abandoned after \(polls, privacy: .public) poll(s) — stop requested")
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
            polls += 1
            do {
                let (_, rsp) = try transport.sendPtpCommand(
                    transport.buildCommand(code: PTP_CMD_NIKON_DEVICEREADY))
                let code = transport.responseCode(from: rsp)
                if code == PTP_RSP_OK {
                    cameraLog.fault("DEVICEREADY [\(context, privacy: .public)]: ready after \(polls, privacy: .public) poll(s)")
                    return
                }
                if code != PTP_RSP_DEVICEBUSY && code != lastLoggedCode {
                    cameraLog.fault("DEVICEREADY [\(context, privacy: .public)]: poll \(polls, privacy: .public) returned 0x\(String(code, radix: 16), privacy: .public)")
                    lastLoggedCode = code
                }
            } catch {
                cameraLog.fault("DEVICEREADY [\(context, privacy: .public)]: transport error after \(polls, privacy: .public) poll(s): \(String(describing: error), privacy: .public) — proceeding")
                return
            }
        }
        cameraLog.fault("DEVICEREADY [\(context, privacy: .public)]: never ready after \(polls, privacy: .public) polls, proceeding anyway")
    }

    // MARK: - Frame fetch

    override func fetchOneFrame() throws -> Data? {
        let lvCmd = usesLvEx ? PTP_CMD_NIKON_GETLIVEVIEWIMGEX : PTP_CMD_NIKON_GETLIVEVIEWIMG
        let lvHeaderLen = usesLvEx ? 1024 : headerLen

        let (inData, rsp) = try transport.sendPtpCommand(transport.buildCommand(code: lvCmd))
        let rspCode = transport.responseCode(from: rsp)

        if rspCode == PTP_RSP_NIKON_NOTLIVEVIEW {
            notLiveViewCount += 1
            let state = logLiveViewState("NOTLIVEVIEW #\(notLiveViewCount)")
            // 0xD1A4 reports a reason live view can't run: give up now
            // with that reason, without another STOP/START pair, unless
            // every bit set is in `restartableProhibitBits`. The
            // shutdown transition then sends one STOPLIVEVIEW.
            let bits = state.prohibit ?? 0
            if bits & ~Self.restartableProhibitBits != 0 {
                cameraLog.fault("NOTLIVEVIEW with prohibit=0x\(String(bits, radix: 16), privacy: .public) — giving up without restart")
                setLvForceStop("NOTLIVEVIEW with prohibit bits set",
                               gaveUpMessage: "Nikon refused live view: \(describeProhibitBits(bits)). \(prohibitHint(bits))")
                return nil
            }
            // Keep the restart budget small. On a D800 (21 Dec 2026) a
            // "sequence error" (0xD1A4 bit 2) stayed set for 17.5 minutes
            // and through a USB replug with a new OPEN_SESSION, and was
            // gone after the camera was switched off and on. What sets the
            // bit is not known (see `prohibitHint`).
            if notLiveViewCount > Self.maxNotLiveViewRestarts {
                cameraLog.fault("NOTLIVEVIEW after \(self.notLiveViewCount - 1, privacy: .public) restart(s), prohibit=0x\(String(bits, radix: 16), privacy: .public) — giving up")
                // `stopLv` is now a computed property derived
                // from the state machine; bail via the
                // force-stop latch so the loop exits cleanly
                // and the outer shutdown transition still runs
                // (issues STOPLIVEVIEW + polls the mirror down).
                // The message keeps the driver from starting live view
                // again by itself, which would reset the budget.
                // With a restartable bit still set, name it.
                let reason = bits != 0 ? " (\(describeProhibitBits(bits)))" : ""
                setLvForceStop("NOTLIVEVIEW retry budget exhausted",
                               gaveUpMessage: "Nikon: the camera keeps leaving live view\(reason). PTP Webcam stopped after \(Self.maxNotLiveViewRestarts) restarts. Close and reopen the preview to try again.")
                return nil
            }
            cameraLog.fault("NOTLIVEVIEW prohibit=0x\(String(bits, radix: 16), privacy: .public) (\(self.describeProhibitBits(bits), privacy: .public)) — restarting (\(self.notLiveViewCount, privacy: .public)/\(Self.maxNotLiveViewRestarts, privacy: .public))")
            restartLiveView()
            return nil
        }

        if let data = inData, data.count > lvHeaderLen {
            if let jpeg = extractJpegFromLiveViewData(data) {
                // A good frame means live view is really running: an
                // occasional NOTLIVEVIEW later in a long session gets the
                // full restart budget again.
                notLiveViewCount = 0
                if !batteryLoggedThisLv {
                    batteryLoggedThisLv = true
                    logBatteryLevel()
                }
                return jpeg
            }
            cameraLog.fault("no JPEG found in \(data.count, privacy: .public)B frame")
            return nil
        }
        if inData == nil && rspCode == PTP_RSP_DEVICEBUSY {
            Thread.sleep(forTimeInterval: 0.033)
            return nil
        }
        if let data = inData {
            cameraLog.fault("frame too small (\(data.count, privacy: .public)B, lvHeaderLen=\(lvHeaderLen, privacy: .public))")
        }
        return nil
    }

    private func restartLiveView() {
        // Send STOPLIVEVIEW + STARTLIVEVIEW as a pair. The early
        // exits below (after STOP, before START) are safe — STOP
        // alone leaves the camera in the same state we'd want
        // after a clean shutdown. The early exit after START
        // would be the dangerous one (mirror up, no follow-up
        // STOP), so we wait through `waitForDeviceReady`
        // unconditionally even if stopLv flips during the poll —
        // the outer state machine's `performShutdownTransition`
        // will issue the closing STOPLIVEVIEW once the loop
        // exits, so the mirror still comes down.
        _ = try? transport.sendPtpCommand(transport.buildCommand(code: PTP_CMD_NIKON_STOPLIVEVIEW))
        Thread.sleep(forTimeInterval: 0.5)
        if stopLv { return }
        do {
            let (_, rsp) = try transport.sendPtpCommand(
                transport.buildCommand(code: PTP_CMD_NIKON_STARTLIVEVIEW))
            cameraLog.fault("restart STARTLIVEVIEW code=0x\(String(self.transport.responseCode(from: rsp), radix:16), privacy: .public)")
            // Don't short-circuit `waitForDeviceReady` on stopLv
            // here — letting it complete means the camera is in
            // a known-good state when the outer shutdown
            // transition runs and issues its STOPLIVEVIEW.
            // (`waitForDeviceReady` still has its own bounded
            // timeout, so this won't hang.)
            waitForDeviceReady(context: "after restart STARTLIVEVIEW")
        } catch {
            cameraLog.error("restart error: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Event polling

    override func pollEvents() {
        if supportedOps.contains(PTP_CMD_NIKON_GETEVENT) {
            pollNikonGetEvent()
        }
        while let eventData = transport.readInterruptEvent(timeout: 0.01) {
            guard eventData.count >= 16 else { continue }
            let eventCode = eventData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self) }
            let param1 = eventData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) }
            handleEvent(code: eventCode, param1: param1, source: "interrupt")
        }
    }

    /// Nikon GetEvent (0x90C7). Data: UINT16 event count, then per event
    /// UINT16 code + UINT32 parameter (6 bytes each). Layout as parsed by
    /// digiCamControl's NikonBase.GetEvent, which polls this opcode on a
    /// timer for property changes.
    private func pollNikonGetEvent() {
        guard let (inData, rsp) = try? transport.sendPtpCommand(
                transport.buildCommand(code: PTP_CMD_NIKON_GETEVENT)) else { return }
        let code = transport.responseCode(from: rsp)
        guard code == PTP_RSP_OK, let data = inData else {
            if code != PTP_RSP_DEVICEBUSY {
                cameraLog.fault("GetEvent (0x90C7) → 0x\(String(code, radix: 16), privacy: .public)")
            }
            return
        }
        let p = PtpPropParser(data)
        guard let count = p.readU16() else { return }
        for _ in 0..<count {
            guard let eventCode = p.readU16(), let param1 = p.readU32() else { break }
            handleEvent(code: eventCode, param1: param1, source: "GetEvent")
        }
    }

    private func handleEvent(code eventCode: UInt16, param1: UInt32, source: String) {
        guard eventCode == PTP_EVENT_DEVICEPROPCHANGED else {
            // Other events (capture complete, object added, Nikon
            // vendor events…) aren't acted on, but they can explain
            // why the body left live view, so keep them in the log.
            cameraLog.fault("event 0x\(String(eventCode, radix:16), privacy: .public) param1=0x\(String(param1, radix:16), privacy: .public) (\(source, privacy: .public))")
            return
        }
        let propId16 = UInt16(truncatingIfNeeded: param1)
        cameraLog.fault("DEVICEPROPCHANGED 0x\(String(propId16, radix:16), privacy: .public) (\(source, privacy: .public))")
        refreshProperty(propId16)
    }

    // MARK: - Recording media

    /// Set RecordingMedia (0xD10B) to SDRAM (1) if the body lists the
    /// property and it isn't already 1. Returns true if it was changed.
    /// The original value is kept for `restoreRecordingMedia`; one still
    /// saved from an earlier failed restore is not overwritten.
    private func selectSdramRecordingMedia() -> Bool {
        guard cachedPropertyIds.contains(PTP_PROP_NIKON_RECORDING_MEDIA),
              let current = getDevicePropDesc(UInt32(PTP_PROP_NIKON_RECORDING_MEDIA)) else {
            cameraLog.fault("RecordingMedia (0xD10B) not available — can't select SDRAM")
            return false
        }
        let before = current.value.uint32Value
        guard before != 1 else { return false }
        let code = sendStandardSetPropVal(propId: UInt32(PTP_PROP_NIKON_RECORDING_MEDIA),
                                          value: 1, dataType: current.dataType) ?? 0
        cameraLog.fault("RecordingMedia \(before, privacy: .public) → 1 (SDRAM): 0x\(String(code, radix: 16), privacy: .public)")
        guard code == PTP_RSP_OK else { return false }
        if savedRecordingMedia == nil { savedRecordingMedia = (before, current.dataType) }
        return true
    }

    /// Write back the RecordingMedia value saved by
    /// `selectSdramRecordingMedia`. Retries on DeviceBusy for up to 1.5 s.
    /// The saved value is cleared only when the camera answers OK, so a
    /// failed restore is tried again at the next live view stop or at
    /// session close (`performVendorCleanup`).
    private func restoreRecordingMedia() {
        guard let saved = savedRecordingMedia else { return }
        let deadline = Date().addingTimeInterval(1.5)
        var attempts = 0
        var code: UInt16?
        repeat {
            if attempts > 0 { Thread.sleep(forTimeInterval: 0.1) }
            attempts += 1
            code = sendStandardSetPropVal(propId: UInt32(PTP_PROP_NIKON_RECORDING_MEDIA),
                                          value: saved.value, dataType: saved.dataType)
        } while code == PTP_RSP_DEVICEBUSY && Date() < deadline

        let result = code.map { "0x" + String($0, radix: 16) } ?? "transport error"
        if code == PTP_RSP_OK {
            savedRecordingMedia = nil
            cameraLog.fault("RecordingMedia restored to \(saved.value, privacy: .public): \(result, privacy: .public) after \(attempts, privacy: .public) attempt(s)")
        } else {
            cameraLog.fault("RecordingMedia NOT restored to \(saved.value, privacy: .public): \(result, privacy: .public) after \(attempts, privacy: .public) attempt(s) — keeping the saved value")
        }
    }

    // MARK: - Property set

    override func performPropertySet(_ pending: PendingSet) {
        let code = sendStandardSetPropVal(propId: pending.propId, value: pending.value, dataType: pending.dataType) ?? 0
        cameraLog.fault("setProperty 0x\(String(pending.propId, radix:16), privacy: .public) = \(pending.value, privacy: .public) → 0x\(String(code, radix:16), privacy: .public)")
        // Read back after a refusal too, so the menu and the HUD show the
        // camera's value and not a stale one. 0 means the transfer failed.
        if code != 0 { refreshProperty(UInt16(pending.propId & 0xFFFF)) }
    }

    /// Read a property from the camera and publish it.
    private func refreshProperty(_ propId: UInt16) {
        guard let updated = discoverSingleProperty(propId) else { return }
        discoveredProperties[UInt32(propId)] = updated
        onPropertiesDiscovered?([UInt32(propId): updated])
    }

    // MARK: - Autofocus

    override func performAutofocus() {
        guard sessionOpen else { return }
        do {
            let (_, rsp) = try transport.sendPtpCommand(
                transport.buildCommand(code: PTP_CMD_NIKON_AFDRIVE))
            let code = transport.responseCode(from: rsp)
            cameraLog.fault("AfDrive → 0x\(String(code, radix:16), privacy: .public)")
        } catch {
            cameraLog.fault("AfDrive error: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Cleanup

    /// STOPLIVEVIEW lives in the state machine's shutdown transition,
    /// which close() runs ahead of CLOSE_SESSION via
    /// `driveLiveViewState`. All that is left here is a last try at
    /// restoring RecordingMedia while the session is still open, for
    /// when the restore after live view stop did not succeed. Does
    /// nothing if there is no saved value.
    override func performVendorCleanup() {
        super.performVendorCleanup()
        restoreRecordingMedia()
        remoteModeSet = false
    }
}

// MARK: - JPEG → CVPixelBuffer
// (Shared by all USB camera implementations; the provider's onJpegFrame callback
// calls this regardless of vendor.)

/// Decode a JPEG into a freshly-allocated 32-BGRA CVPixelBuffer at the JPEG's
/// native dimensions. Aspect ratio is preserved exactly.
/// Must be called inside an autoreleasepool to ensure CG objects are released
/// promptly on the camera thread.
func jpegIntoPixelBuffer(_ jpegData: Data) -> CVPixelBuffer? {
    // Disable ImageIO's global decoded-pixel cache. Without this every frame's
    // decoded image data is retained in a process-wide cache and memory grows
    // continuously at ~30 fps.
    let sourceOpts = [kCGImageSourceShouldCache: false] as CFDictionary
    let imageOpts  = [kCGImageSourceShouldCacheImmediately: false] as CFDictionary
    guard let src = CGImageSourceCreateWithData(jpegData as CFData, sourceOpts),
          let cgImage = CGImageSourceCreateImageAtIndex(src, 0, imageOpts) else { return nil }

    let width  = cgImage.width
    let height = cgImage.height
    guard width > 0, height > 0 else { return nil }

    var pixelBuffer: CVPixelBuffer?
    CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                        kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
                        &pixelBuffer)
    guard let pixelBuffer = pixelBuffer else { return nil }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

    guard let ctx = CGContext(
        data:             CVPixelBufferGetBaseAddress(pixelBuffer),
        width:            width,
        height:           height,
        bitsPerComponent: 8,
        bytesPerRow:      CVPixelBufferGetBytesPerRow(pixelBuffer),
        space:            CGColorSpaceCreateDeviceRGB(),
        bitmapInfo:       CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else { return nil }

    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
    return pixelBuffer
}
