// PropertyFormatter.swift
// Pure property-value formatting functions shared between AppDelegate and tests.

import Foundation

// MARK: - Value name tables

let nikonExtPropValueNames: [UInt32: [UInt32: String]] = [
    0x500E: [  // Exposure Mode (PTP standard + Nikon scene modes)
        0x0001: "Manual (M)", 0x0002: "Program (P)",
        0x0003: "Aperture (A)", 0x0004: "Shutter (S)",
        0x8010: "Auto", 0x8011: "Portrait", 0x8012: "Landscape",
        0x8013: "Close-up", 0x8014: "Sports", 0x8015: "Night Portrait",
        0x8016: "Flash Off", 0x8017: "Child", 0x8018: "Scene",
        0x8019: "Effects", 0x8050: "U1", 0x8051: "U2", 0x8052: "U3",
    ],
    0x5005: [  // White Balance (PTP standard + Nikon extras + Sony extras)
        0x0001: "Manual", 0x0002: "Auto", 0x0003: "One-Push Auto",
        0x0004: "Daylight", 0x0005: "Fluorescent", 0x0006: "Tungsten", 0x0007: "Flash",
        // Nikon-specific
        0x8010: "Cloudy", 0x8011: "Shade", 0x8012: "Color Temperature",
        0x8013: "Preset", 0x8014: "Off", 0x8016: "Natural Light Auto",
        // Sony-specific (0x8001–0x8030 range not used by Nikon)
        0x8001: "Fluorescent: Warm White", 0x8002: "Fluorescent: Cool White",
        0x8003: "Fluorescent: Day White", 0x8004: "Fluorescent: Daylight",
        0x8020: "Custom 1", 0x8021: "Custom 2", 0x8022: "Custom 3",
        0x8030: "Auto (Underwater)",
    ],
    0x500A: [  // Focus Mode
        0x0001: "Manual", 0x0002: "Auto", 0x0003: "Auto Macro",
        0x8010: "[S] Single", 0x8011: "[C] Continuous",
        0x8012: "[A] Automatic", 0x8013: "[F] Constant",
    ],
    0x500B: [  // Metering Mode
        0x0001: "Average", 0x0002: "Center-weighted",
        0x0003: "Multi-spot", 0x0004: "Center-spot",
    ],
    0xD054: [  // Auto ISO
        0x0000: "Off", 0x0001: "On",
    ],
    0xD1A5: [  // Exposure Preview
        0x0000: "Off", 0x0001: "On",
    ],
    0xD17B: [  // Exposure Preview (apply settings)
        0x0000: "Off", 0x0001: "On",
    ],
    0xD10B: [  // Recording Media
        0x0000: "Card", 0x0001: "SDRAM", 0x0002: "Card + SDRAM",
    ],
    0xD141: [  // WB Auto Type
        0x0000: "Standard", 0x0001: "Incandescent",
    ],
    0xD14F: [  // WB Fluorescent Type
        0x0000: "Sodium Mixed", 0x0001: "Cool White",
        0x0002: "Warm White", 0x0003: "White",
        0x0004: "Day White", 0x0005: "Daylight",
        0x0006: "High Color Temp Mercury",
    ],
    0xD1A0: [  // LV Mirror Mode
        0x0000: "Mirror Down (AF)", 0x0001: "Mirror Up (AF)",
    ],
    0xD1A6: [  // LV Selector
        0x0000: "Still", 0x0001: "Movie",
    ],
    0xD05D: [  // AF Area Mode (StillFocusMeteringMode on Z-series)
        // DSLR values (D800-era)
        0x0000: "Face Detect", 0x0001: "Wide Area",
        0x0002: "Normal Area", 0x0003: "Target Tracking",
        // Z-series values (Z8, Z9, Z6III, etc.)
        0x8010: "Single-point",
        0x8011: "Auto-area",
        0x8012: "3D-Tracking",
        0x8013: "Dynamic (M)",
        0x8014: "Dynamic (L)",
        0x8017: "Pinpoint",
        0x8018: "Wide (S)",
        0x8019: "Wide (L)",
        0x801E: "Wide (C1)",
        0x801F: "Wide (C2)",
    ],
    0xD061: [  // Focus Mode (StillFocusMode on Z-series)
        0x0000: "AF-S Single", 0x0001: "AF-F Full-Time",
        0x0002: "AF-C Continuous", 0x0003: "Manual Lens", 0x0004: "Manual",
    ],
    0xD1AC: [  // LV Image Size
        0x0000: "Undefined", 0x0001: "QVGA (320×240)",
        0x0002: "VGA (640×480)", 0x0003: "XGA (1024×768)",
    ],
]

// MARK: - Formatting

func formatNikonShutterSpeed(_ val: UInt32) -> String {
    let nom = UInt16(val >> 16)
    let den = UInt16(val & 0xFFFF)
    if val == 0xFFFFFFFF { return "Bulb" }
    if val == 0xFFFFFFFE { return "Flash" }
    if den == 10 && nom != 1 {
        let secs = 0.1 * Double(nom)
        return secs == Double(Int(secs)) ? "\(Int(secs))\"" : String(format: "%.1f\"", secs)
    } else if nom == 10 && den != 1 {
        let fps = 0.1 * Double(den)
        return fps == Double(Int(fps)) ? "1/\(Int(fps))" : String(format: "1/%.0f", fps)
    } else if den > 1 {
        return "\(nom)/\(den)"
    } else {
        return "\(nom)\""
    }
}

// Sony-specific enum value names. The values for properties like FocusMode
// differ between vendors despite using the same standard PTP property code,
// so we check this table first when the camera is identified as Sony.
let sonyExtPropValueNames: [UInt32: [UInt32: String]] = [
    0x500A: [  // FocusMode — Sony A7-series values
        0x0001: "MF",       // Manual Focus
        0x0002: "AF-S",     // Single-shot AF
        0x0003: "AF-C",     // Continuous AF
        0x0004: "AF-A",     // Automatic AF
        0x0006: "DMF",      // Direct Manual Focus
        // Sony-extended (0x80xx) values used on newer bodies / movie modes
        0x8004: "AF-D",     // Predictive Continuous AF
        0x8005: "AF-F",     // Full-time continuous (movie)
        0x8006: "PF",       // Power Focus
        0x8007: "DMF (Push)",
        0x8008: "AF (0x8008)",   // observed on A7-series — exact name unknown
    ],
]

func formatExtPropRaw(_ value: NSNumber, propId: UInt32, vendor: ProtocolFamily = .unknown) -> String {
    if vendor == .sony, let name = sonyExtPropValueNames[propId]?[value.uint32Value] { return name }
    if vendor == .canon, let canon = formatCanonExtProp(value, propId: propId) { return canon }
    if vendor == .panasonic, let pana = formatPanasonicExtProp(value, propId: propId) { return pana }
    if vendor == .sigma, let sigma = formatSigmaExtProp(value, propId: propId) { return sigma }
    if let name = nikonExtPropValueNames[propId]?[value.uint32Value] { return name }
    switch propId {
    case 0x5001: return "\(value.intValue)%"  // Standard PTP Battery Level
    case 0xD218:                              // Sony Battery Level
        // Sony reports -1 (Int8 0xFF) when the camera is running on external
        // power (AC adapter / USB power delivery) rather than the internal
        // battery; the actual battery isn't being drawn from so there's no
        // meaningful percentage to show.
        return value.intValue == -1 ? "External" : "\(value.intValue)%"
    case 0x5007, 0xD1A9:
        // Sony reports 0xFFFE (and Nikon historically reports 0xFFFF) for
        // aperture when no electronic lens is attached — the camera can't
        // read an f-number off the lens, so dividing by 100 would print a
        // nonsense value like "f/655.3". Show "—" instead.
        let u = value.uint32Value
        if u == 0xFFFE || u == 0xFFFF { return "—" }
        return String(format: "f/%.1f", Double(value.intValue) * 0.01)
    case 0x5008:         return String(format: "%.1f mm", Double(value.intValue) * 0.01)
    case 0x500F:         return "\(value.intValue)"
    case 0xD100, 0xD1A8, 0xD20D: return formatNikonShutterSpeed(value.uint32Value)
    case 0x5010, 0xD1AB: return String(format: "%+.1f EV", Double(value.intValue) * 0.001)
    case 0xD01E:         return "\(value.intValue) K"
    case 0xD20F:         return "\(value.intValue) K"
    case 0xD21E:         return value.uint32Value == 0xFFFFFF ? "Auto" : "\(value.intValue)"
    case 0xD1A2, 0xD1A5, 0xD17B: return value.boolValue ? "On" : "Off"
    // Nikon WB fine-tune: camera reports unsigned 0..12 with 6 as neutral
    // (full range −6..+6). Display as a signed offset from neutral.
    case 0xD017, 0xD018, 0xD019, 0xD01A, 0xD01B, 0xD01C, 0xD01D, 0xD150:
        let offset = value.intValue - 6
        return offset >= 0 ? "+\(offset)" : "\(offset)"

    // Sony WB tune and related fine-tune properties: camera reports unsigned
    // 0..255 with 128 (0x80) as neutral. Display as a signed offset.
    case 0xD210, 0xD21C, 0xD212, 0xD213, 0xD215, 0xD216, 0xD219, 0xD21B:
        let offset = value.intValue - 128
        return offset >= 0 ? "+\(offset)" : "\(offset)"
    default:             return "\(value)"
    }
}

// MARK: - Canon EOS formatters
//
// Canon EOS encodes ISO/aperture/shutter as proprietary 8-bit / 16-bit codes
// (not the value itself). The decoding formulas come from
// the legacy PtpCameraCanon agent class. We mirror them here so the ext
// camera menu can show "ISO 100" instead of the raw code 0x48.

// Canon ISO speed table.
private let canonIsoTable: [UInt32: String] = [
    0x0000: "Auto",  0x0001: "Auto ISO",
    0x0028: "6",  0x0030: "12",  0x0038: "25", 0x0040: "50",
    0x0043: "64",  0x0045: "80",  0x0048: "100", 0x004b: "125",
    0x004d: "160",  0x0050: "200", 0x0053: "250", 0x0055: "320",
    0x0058: "400",  0x005b: "500", 0x005d: "640", 0x0060: "800",
    0x0063: "1000", 0x0065: "1250",0x0068: "1600",0x006b: "2000",
    0x006d: "2500", 0x0070: "3200",0x0073: "4000",0x0075: "5000",
    0x0078: "6400", 0x007b: "8000",0x007d: "10000",0x0080: "12800",
    0x0083: "16000",0x0085: "20000",0x0088: "25600",0x008b: "32000",
    0x008d: "40000",0x0090: "51200",0x0093: "64000",0x0095: "80000",
    0x0098: "102400",0x00a0: "204800",0x00a8: "409600",0x00b0: "819200",
    0xffff: "Factory Default",
]

// Canon aperture table.
// The codes are 16-bit but only the low byte differs on EOS bodies.
private let canonApertureTable: [UInt32: String] = [
    0x08: "f/1.0",  0x0b: "f/1.1",  0x0c: "f/1.2",  0x0d: "f/1.2",
    0x10: "f/1.4",  0x13: "f/1.6",  0x14: "f/1.8",  0x15: "f/1.8",
    0x18: "f/2.0",  0x1b: "f/2.2",  0x1c: "f/2.5",  0x1d: "f/2.5",
    0x20: "f/2.8",  0x23: "f/3.2",  0x24: "f/3.5",  0x25: "f/3.5",
    0x28: "f/4.0",  0x2b: "f/4.5",  0x2c: "f/4.5",  0x2d: "f/5.0",
    0x30: "f/5.6",  0x33: "f/6.3",  0x34: "f/6.7",  0x35: "f/7.1",
    0x38: "f/8.0",  0x3b: "f/9.0",  0x3c: "f/9.5",  0x3d: "f/10",
    0x40: "f/11",   0x43: "f/13",   0x44: "f/13",   0x45: "f/14",
    0x48: "f/16",   0x4b: "f/18",   0x4c: "f/19",   0x4d: "f/20",
    0x50: "f/22",   0x53: "f/25",   0x54: "f/27",   0x55: "f/29",
    0x58: "f/32",   0x5b: "f/36",   0x5c: "f/38",   0x5d: "f/40",
    0x60: "f/45",   0x63: "f/51",   0x64: "f/54",   0x65: "f/57",
    0x68: "f/64",   0x6b: "f/72",   0x6c: "f/76",   0x6d: "f/80",
    0x70: "f/91",
]

// Canon shutter-speed table — codes from.
private let canonShutterTable: [UInt32: String] = [
    0x0c: "Bulb", 0x10: "30\"", 0x13: "25\"", 0x14: "20\"", 0x15: "20\" (1/3)",
    0x18: "15\"", 0x1b: "13\"", 0x1c: "10\"", 0x1d: "10\" (1/3)",
    0x20: "8\"",  0x23: "6\" (1/3)", 0x24: "6\"", 0x25: "5\"",
    0x28: "4\"",  0x2b: "3\"2",      0x2c: "3\"",      0x2d: "2\"5",
    0x30: "2\"",  0x33: "1\"6",      0x34: "1\"5",     0x35: "1\"3",
    0x38: "1\"",  0x3b: "0\"8",      0x3c: "0\"7",     0x3d: "0\"6",
    0x40: "0\"5", 0x43: "0\"4",      0x44: "0\"3",     0x45: "0\"3 (1/3)",
    0x48: "1/4",  0x4b: "1/5",       0x4c: "1/6",      0x4d: "1/6 (1/3)",
    0x50: "1/8",  0x53: "1/10 (1/3)",0x54: "1/10",     0x55: "1/13",
    0x58: "1/15", 0x5b: "1/20 (1/3)",0x5c: "1/20",     0x5d: "1/25",
    0x60: "1/30", 0x63: "1/40",      0x64: "1/45",     0x65: "1/50",
    0x68: "1/60", 0x6b: "1/80",      0x6c: "1/90",     0x6d: "1/100",
    0x70: "1/125",0x73: "1/160",     0x74: "1/180",    0x75: "1/200",
    0x78: "1/250",0x7b: "1/320",     0x7c: "1/350",    0x7d: "1/400",
    0x80: "1/500",0x83: "1/640",     0x84: "1/750",    0x85: "1/800",
    0x88: "1/1000",0x8b: "1/1250",   0x8c: "1/1500",   0x8d: "1/1600",
    0x90: "1/2000",0x93: "1/2500",   0x94: "1/3000",   0x95: "1/3200",
    0x98: "1/4000",0x9b: "1/5000",   0x9c: "1/6000",   0x9d: "1/6400",
    0xa0: "1/8000",0xa3: "1/10000",  0xa5: "1/12800",  0xa8: "1/16000",
]

// Canon EOS WB-mode codes (Canon EDSDK WhiteBalance values). Two
// slots use this enum:
//   • 0xD109 — still WB mode
//   • 0xD1B4 — EVF (live-view) WB mode (mode codes only; no Color
//     Temp entry in this enum)
// 0xD10A is the still colour temperature in Kelvin.
// R-series adds 0x17 = "AWB White Priority" alongside the legacy
// 0 = "Auto" (which Canon now calls "AWB Ambience Priority"); both
// are real auto modes with different temperature biases.
private let canonWhiteBalanceTable: [UInt32: String] = [
    0: "Auto", 1: "Daylight", 2: "Cloudy", 3: "Tungsten",
    4: "Fluorescent", 5: "Flash", 6: "Manual", 7: "Custom",
    8: "Shade",
    9: "Color Temperature", 10: "PC-1", 11: "PC-2", 12: "PC-3",
    15: "AWB White",
    0x17: "AWB White",
]

// Canon EOS Picture Style codes (0xD110), as defined by the Canon
// EDSDK PictureStyle constants.
private let canonPictureStyleTable: [UInt32: String] = [
    0x81: "Standard", 0x82: "Portrait", 0x83: "Landscape",
    0x84: "Neutral",  0x85: "Faithful", 0x86: "Monochrome",
    0x87: "Auto",     0x88: "Fine Detail",
    0x21: "User Def. 1", 0x22: "User Def. 2", 0x23: "User Def. 3",
    0x41: "PC 1", 0x42: "PC 2", 0x43: "PC 3",
]

private let canonFocusModeTable: [UInt32: String] = [
    0: "One-Shot AF", 1: "AI Servo AF", 2: "AI Focus AF", 3: "Manual",
]

private let canonMeteringModeTable: [UInt32: String] = [
    0: "Center-Weighted Average", 1: "Spot", 3: "Evaluative",
    4: "Partial", 5: "Center-Weighted Average",
]

private let canonExposureModeTable: [UInt32: String] = [
    0: "Program AE", 1: "Tv",  2: "Av",   3: "Manual",  4: "Bulb",
    5: "A-DEP",      6: "DEP", 7: "Custom", 8: "Lock", 9: "Green",
    10: "Night Portrait", 11: "Sports", 12: "Portrait",
    13: "Landscape", 14: "Close-Up", 15: "Flash Off",
    19: "Creative Auto", 20: "Movie",
    22: "SCN", 23: "Hand-held Night Scene", 24: "HDR Backlight Control",
    25: "Scene Intelligent Auto",
]

private func formatCanonExtProp(_ value: NSNumber, propId: UInt32) -> String? {
    let v = value.uint32Value
    switch propId {
    case 0xD101: return canonApertureTable[v]      ?? String(format: "f/?(0x%02x)", v)
    case 0xD102: return canonShutterTable[v]       ?? String(format: "?(0x%02x)", v)
    case 0xD103: return canonIsoTable[v].map { "ISO \($0)" } ?? "ISO ?(0x\(String(v, radix: 16)))"
    case 0xD104:
        let signed = Int8(bitPattern: UInt8(v & 0xFF))
        return String(format: "%+.1f EV", Double(signed) * (1.0 / 8.0))
    case 0xD105: return canonExposureModeTable[v]  ?? "Mode ?(0x\(String(v, radix: 16)))"
    case 0xD107: return canonMeteringModeTable[v]  ?? "Meter ?(0x\(String(v, radix: 16)))"
    case 0xD108: return canonFocusModeTable[v]     ?? "Focus ?(0x\(String(v, radix: 16)))"
    // 0xD10A is the still colour temperature in Kelvin (the still WB
    // mode is 0xD109). Small values fall back to the WB-mode names,
    // as before.
    case 0xD10A:
        if v >= 1000 && v <= 12000 { return "\(v) K" }
        return canonWhiteBalanceTable[v] ?? "WB ?(0x\(String(v, radix: 16)))"
    case 0xD109:
        return canonWhiteBalanceTable[v] ?? "WB ?(0x\(String(v, radix: 16)))"
    case 0xD110:
        return canonPictureStyleTable[v] ?? "Style ?(0x\(String(v, radix: 16)))"
    // EVF WB Mode (live-view WB selector). Mode-code enum only —
    // same value names as 0xD109.
    case 0xD1B4:
        return canonWhiteBalanceTable[v] ?? "WB ?(0x\(String(v, radix: 16)))"
    case 0xD1B6: return v >= 1000 && v <= 12000 ? "\(v) K" : "EVF CT ?(0x\(String(v, radix: 16)))"
    // WB fine-tune offsets — signed Int8 in the wire data,
    // displayed as a +N / -N stop offset from neutral.
    // 0xD10C = amber-blue axis, 0xD10D = green-magenta axis.
    case 0xD10C, 0xD10D:
        let signed = Int(Int8(bitPattern: UInt8(v & 0xFF)))
        return signed >= 0 ? "+\(signed)" : "\(signed)"
    default: return nil
    }
}

// MARK: - Panasonic Lumix formatters
//
// Panasonic uses 32-bit property codes (PTP_DPC_PANASONIC_*, e.g.
// 0x02000020 for ISO). A setting is read through one code and written
// through the next (0x02000021 ISO_Param), with the same encoding.
// Sources for ISO, shutter, aperture, white balance and exposure, which
// agree where they overlap: libgphoto2 config.c (_get/_put_Panasonic_*,
// panasonic_wbtable), tethr core/src/TethrPTPUSB/TethrPanasonic.ts and
// lumix-lut-tools lumix/settings.py. Checked against tethr's recorded
// DC-S9 replies (core/src/test/fixtures/panasonicS9.json).

/// PTP_DPC_PANASONIC_WhiteBalance values. Names from libgphoto2
/// config.c panasonic_wbtable; tethr and lumix-lut-tools use the same
/// codes. tethr leaves 0x8009 and 0x800A out.
private let panasonicWhiteBalanceTable: [UInt32: String] = [
    0x0002: "Auto",         0x0004: "Daylight",
    0x0005: "Fluorescent",  0x0006: "Tungsten",
    0x0007: "Flash",
    0x8008: "Cloudy",       0x8009: "White Set",
    0x800A: "Black & White",
    0x800B: "Preset 1",     0x800C: "Preset 2",
    0x800D: "Preset 3",     0x800E: "Preset 4",
    0x800F: "Shadow",
    0x8010: "Temperature 1",0x8011: "Temperature 2",
    0x8012: "Temperature 3",0x8013: "Temperature 4",
    0x8014: "Auto (Cool)",  0x8015: "Auto (Warm)",
]

/// Panasonic shutter speed. Bit 31 clear: the value / 1000 is the
/// denominator (60000 = 1/60). Bit 31 set: the rest / 1000 is seconds.
/// 0xFFFFFFFF is bulb (libgphoto2, tethr); tethr also reads 0xFFFFFFFE
/// as bulb (the S9 lists it) and 0x0FFFFFFF as auto.
func formatPanasonicShutterSpeed(_ v: UInt32) -> String {
    switch v {
    case 0xFFFF_FFFF, 0xFFFF_FFFE: return "Bulb"
    case 0x0FFF_FFFF:              return "Auto"
    case 0:                        return "—"   // libgphoto2 then reads the value again
    default: break
    }
    if v & 0x8000_0000 != 0 {
        let ms = v & 0x7FFF_FFFF
        return ms % 1000 == 0 ? "\(ms / 1000)\"" : String(format: "%.1f\"", Double(ms) / 1000)
    }
    return v % 1000 == 0 ? "1/\(v / 1000)" : String(format: "1/%.1f", Double(v) / 1000)
}

/// Panasonic aperture: f-number × 10 (63 = f/6.3). tethr writes 0 for auto.
func formatPanasonicAperture(_ v: UInt32) -> String {
    if v == 0 { return "Auto" }
    if v >= 100, v % 10 == 0 { return "f/\(v / 10)" }
    return String(format: "f/%.1f", Double(v) / 10)
}

/// Panasonic exposure compensation: thirds of a stop in the low 15 bits,
/// bit 15 set for negative (0x8002 = -2/3 EV).
func formatPanasonicExposure(_ v: UInt32) -> String {
    let thirds = Int(v & 0x7FFF)
    if thirds == 0 { return "0.0 EV" }
    let signed = (v & 0x8000) != 0 ? -thirds : thirds
    return String(format: "%+.1f EV", Double(signed) / 3.0)
}

/// Aperture values to list in the menu. The S9 lists apertures in 0.1
/// steps (67 values in tethr's recorded reply), so keep the standard
/// third stops, the lowest (widest) value, auto (0) and the current one.
func panasonicApertureMenuValues(_ values: [NSNumber], current: NSNumber) -> [NSNumber] {
    // Standard third-stop f-numbers × 10, f/1.0 to f/90.
    let thirdStops: Set<UInt32> = [
        10, 11, 12, 14, 16, 18, 20, 22, 25, 28, 32, 35, 40, 45, 50, 56, 63, 71,
        80, 90, 100, 110, 130, 140, 160, 180, 200, 220, 250, 290, 320, 360,
        400, 450, 510, 570, 640, 720, 810, 900,
    ]
    let lowest = values.map { $0.uint32Value }.filter { $0 != 0 }.min()
    let cur = current.uint32Value
    return values.filter { n in
        let v = n.uint32Value
        return v == 0 || v == cur || v == lowest || thirdStops.contains(v)
    }
}

private func formatPanasonicExtProp(_ value: NSNumber, propId: UInt32) -> String? {
    let v = value.uint32Value
    switch propId {
    // 0x02000020 ISO, 0x02000021 ISO_Param: the ISO number.
    // 0xFFFFFFFF is auto (all three sources); tethr also reads
    // 0xFFFFFFFE as auto and calls it i-ISO.
    case 0x02000020, 0x02000021:
        if v == 0xFFFF_FFFF { return "Auto" }
        if v == 0xFFFF_FFFE { return "Auto (i-ISO)" }
        return "ISO \(v)"
    // 0x02000022 ISO upper limit — same encoding as ISO itself.
    case 0x02000022:
        return v == 0 ? "—" : "ISO \(v)"
    case 0x02000030, 0x02000031:
        return formatPanasonicShutterSpeed(v)
    case 0x02000040, 0x02000041:
        return formatPanasonicAperture(v)
    case 0x02000050, 0x02000051:
        return panasonicWhiteBalanceTable[v]
            ?? String(format: "WB ?(0x%04x)", v)
    // 0x02000052 WhiteBalance_KSet — Kelvin temperature (UInt16 typically).
    case 0x02000052:
        return v >= 1000 && v <= 12000 ? "\(v) K" : String(format: "K ?(%d)", v)
    // 0x02000053/54/55 WB fine-tune (Amber/Blue, Green/Magenta)
    // store the sign in the high bit (val & 0x8000 → negate the lower 15).
    case 0x02000053, 0x02000054, 0x02000055:
        let signed = (v & 0x8000) != 0 ? -Int(v & 0x7FFF) : Int(v & 0x7FFF)
        return signed >= 0 ? "+\(signed)" : "\(signed)"
    case 0x02000060, 0x02000061:
        return formatPanasonicExposure(v)
    default:
        return nil
    }
}

// MARK: - Sigma fp formatters
//
// Labels for the value codes of the Sigma fp. Sources: sigma-ptpy
// (sigma_ptpy/apex.py, enum.py) and libgphoto2 (camlibs/ptp2/config.c);
// line numbers are those of the December 2026 versions. A code that is not
// in a table is shown as its number.
//
// Synthetic property IDs come from `UsbSigmaCamera`:
//   0xF1xxxxxx → DataGroup1 (exposure)
//   0xF2xxxxxx → DataGroup2 (mode)
//   0xF3xxxxxx → DataGroup3 (colour + lens)
// Low 16 bits hold the FieldPresent bit mask, so 0xF1000100 is ShutterSpeed,
// 0xF1000200 is Aperture, etc. We dispatch on those.

/// apex.py:104 and config.c:6337. The codes both have agree; 8 (bulb),
/// 44 (3 s) and 162 (sync) are in config.c only.
private let sigmaShutterTable: [UInt32: String] = [
    8: "Bulb", 16: "30\"", 19: "25\"", 21: "20\"", 24: "15\"", 27: "13\"", 29: "10\"",
    32: "8\"", 35: "6\"", 37: "5\"", 40: "4\"", 43: "3.2\"", 44: "3\"", 45: "2.5\"",
    48: "2\"", 51: "1.6\"", 53: "1.3\"", 56: "1\"", 59: "0.8\"", 61: "0.6\"",
    64: "0.5\"", 67: "0.4\"", 69: "0.3\"",
    72: "1/4", 75: "1/5", 77: "1/6", 80: "1/8", 83: "1/10", 85: "1/13", 88: "1/15",
    91: "1/20", 93: "1/25", 96: "1/30", 99: "1/40", 101: "1/50", 104: "1/60",
    107: "1/80", 109: "1/100", 112: "1/125", 115: "1/160", 117: "1/200", 120: "1/250",
    123: "1/320", 125: "1/400", 128: "1/500", 131: "1/640", 133: "1/800", 136: "1/1000",
    139: "1/1250", 141: "1/1600", 144: "1/2000", 147: "1/2500", 149: "1/3200",
    152: "1/4000", 155: "1/5000", 157: "1/6000", 160: "1/8000", 162: "Sync",
    163: "1/10000", 165: "1/12800", 168: "1/16000", 171: "1/20000", 173: "1/25600",
    176: "1/32000",
]

/// apex.py:126 and config.c:6216. They differ only at f/57 (191 against
/// 101) and at 108 (f/76, apex.py only) and 109 (f/81, config.c only);
/// those codes are left out. 37 (f/3.5) is in apex.py only.
private let sigmaApertureTable: [UInt32: String] = [
    8: "f/1.0", 11: "f/1.1", 13: "f/1.2", 16: "f/1.4", 19: "f/1.6", 21: "f/1.8",
    24: "f/2.0", 27: "f/2.2", 29: "f/2.5", 32: "f/2.8", 35: "f/3.2", 37: "f/3.5",
    40: "f/4.0", 43: "f/4.5", 45: "f/5.0", 48: "f/5.6", 51: "f/6.3", 53: "f/7.1",
    56: "f/8.0", 59: "f/9.0", 61: "f/10", 64: "f/11", 67: "f/13", 69: "f/14",
    72: "f/16", 75: "f/18", 77: "f/20", 80: "f/22", 83: "f/25", 85: "f/29",
    88: "f/32", 91: "f/36", 93: "f/40", 96: "f/45", 99: "f/51", 104: "f/64",
    107: "f/72", 112: "f/91",
]

/// apex.py:66.
private let sigmaIsoTable: [UInt32: String] = [
    0: "ISO 6", 3: "ISO 8", 5: "ISO 10", 8: "ISO 12", 11: "ISO 16", 13: "ISO 20",
    16: "ISO 25", 19: "ISO 32", 21: "ISO 40", 24: "ISO 50", 27: "ISO 64", 29: "ISO 80",
    32: "ISO 100", 35: "ISO 125", 37: "ISO 160", 40: "ISO 200", 43: "ISO 250",
    45: "ISO 320", 48: "ISO 400", 51: "ISO 500", 53: "ISO 640", 56: "ISO 800",
    59: "ISO 1000", 61: "ISO 1250", 64: "ISO 1600", 67: "ISO 2000", 69: "ISO 2500",
    72: "ISO 3200", 75: "ISO 4000", 77: "ISO 5000", 80: "ISO 6400", 83: "ISO 8000",
    85: "ISO 10000", 88: "ISO 12800", 91: "ISO 16000", 93: "ISO 20000",
    96: "ISO 25600", 99: "ISO 32000", 101: "ISO 40000", 104: "ISO 51200",
    107: "ISO 64000", 109: "ISO 80000", 112: "ISO 102400",
]

/// apex.py:82. Two entries there break the pattern and are
/// kept as they are: +1.7 is 14 (−1.7 is −13), and 253 is labelled −0.4
/// (3 is +0.3).
private let sigmaExpCompTable: [UInt32: String] = [
    205: "-6.3 EV", 208: "-6.0 EV", 211: "-5.7 EV", 213: "-5.3 EV", 216: "-5.0 EV",
    219: "-4.7 EV", 221: "-4.3 EV", 224: "-4.0 EV", 227: "-3.7 EV", 229: "-3.3 EV",
    232: "-3.0 EV", 235: "-2.7 EV", 237: "-2.3 EV", 240: "-2.0 EV", 243: "-1.7 EV",
    245: "-1.3 EV", 248: "-1.0 EV", 251: "-0.7 EV", 253: "-0.4 EV", 0: "0.0 EV",
    3: "+0.3 EV", 5: "+0.7 EV", 8: "+1.0 EV", 11: "+1.3 EV", 14: "+1.7 EV",
    16: "+2.0 EV", 19: "+2.3 EV", 21: "+2.7 EV", 24: "+3.0 EV",
    27: "+3.3 EV", 29: "+3.7 EV", 32: "+4.0 EV", 35: "+4.3 EV", 37: "+4.7 EV",
    40: "+5.0 EV", 43: "+5.3 EV", 45: "+5.7 EV", 48: "+6.0 EV", 51: "+6.3 EV",
]

/// enum.py:102.
private let sigmaWhiteBalanceTable: [UInt32: String] = [
    0x01: "Auto", 0x02: "Sunlight", 0x03: "Shade", 0x04: "Overcast",
    0x05: "Incandescent", 0x06: "Fluorescent", 0x07: "Flash",
    0x08: "Custom 1", 0x09: "Custom 1 (Capture)",
    0x0A: "Custom 2", 0x0B: "Custom 2 (Capture)",
    0x0C: "Custom 3", 0x0D: "Custom 3 (Capture)",
    0x0E: "Color Temperature", 0x0F: "Auto (Light Source Priority)",
]

/// enum.py:57.
private let sigmaExposureModeTable: [UInt32: String] = [
    1: "P", 2: "A", 3: "S", 4: "M", 0x10: "C1", 0x20: "C2", 0x40: "C3",
]

/// enum.py:43.
private let sigmaDriveModeTable: [UInt32: String] = [
    1: "Single", 2: "Continuous", 3: "Self-Timer (2s)",
    4: "Self-Timer (10s)", 7: "Interval",
]

/// enum.py:69.
private let sigmaMeteringTable: [UInt32: String] = [
    1: "Evaluative", 2: "Center-weighted Average", 3: "Center Area", 4: "Spot",
]

/// enum.py:128.
private let sigmaImageQualityTable: [UInt32: String] = [
    0x02: "JPEG Fine", 0x04: "JPEG Normal", 0x08: "JPEG Basic",
    0x10: "DNG",       0x12: "DNG + JPEG",
]

/// enum.py:142.
private let sigmaColorModeTable: [UInt32: String] = [
    0x00: "Normal",   0x01: "Sepia",     0x02: "Monochrome",
    0x03: "Standard", 0x04: "Vivid",     0x05: "Neutral",
    0x06: "Portrait", 0x07: "Landscape", 0x08: "FOV Classic Blue",
    0x09: "Sunset",   0x0A: "Forest",    0x0B: "Cinema",
    0x0C: "FOV Classic Yellow",
]

/// enum.py:136.
private let sigmaColorSpaceTable: [UInt32: String] = [
    1: "sRGB", 2: "AdobeRGB",
]

private func formatSigmaExtProp(_ value: NSNumber, propId: UInt32) -> String? {
    let v = value.uint32Value
    // Top byte identifies the DataGroup; low 16 bits are the FieldPresent
    // bit mask. Switch on the lower 24 bits so the synthetic IDs come
    // through unambiguously.
    let group = (propId >> 24) & 0xFF
    let mask  = propId & 0xFFFF

    switch (group, mask) {
    case (0xF1, 0x0100):    // ShutterSpeed
        return sigmaShutterTable[v] ?? "Shutter ?(\(v))"
    case (0xF1, 0x0200):    // Aperture
        return sigmaApertureTable[v] ?? "f/?(\(v))"
    case (0xF1, 0x0800):    // ISOAuto — enum.py:28
        return v == 0 ? "Off" : (v == 1 ? "On" : "?(\(v))")
    case (0xF1, 0x1000):    // ISOSpeed
        return sigmaIsoTable[v] ?? "ISO ?(\(v))"
    case (0xF1, 0x2000):    // ExpComp
        return sigmaExpCompTable[v] ?? "EV ?(\(v))"
    case (0xF1, 0x4000):    // ABValue (signed int8 / 8 EV)
        let signed = Int(Int8(bitPattern: UInt8(v & 0xFF)))
        return String(format: "%+.2f EV", Double(signed) / 8.0)
    case (0xF1, 0x0008):    // CurrentLensFocalLength (uint16 fixed-point, 4 frac bits)
        let mm = Double(v) / 16.0
        return String(format: "%.1f mm", mm)
    case (0xF1, 0x0010):    // BatteryState
        return "\(v)%"
    case (0xF2, 0x0100):    // DriveMode
        return sigmaDriveModeTable[v] ?? "Drive ?(\(v))"
    case (0xF2, 0x0400):    // ExposureMode
        return sigmaExposureModeTable[v] ?? "Mode ?(\(v))"
    case (0xF2, 0x0800):    // AEMeteringMode
        return sigmaMeteringTable[v] ?? "Meter ?(\(v))"
    case (0xF2, 0x0020):    // WhiteBalance
        return sigmaWhiteBalanceTable[v] ?? "WB ?(\(v))"
    case (0xF2, 0x0080):    // ImageQuality
        return sigmaImageQualityTable[v] ?? "Quality ?(0x\(String(v, radix: 16)))"
    case (0xF3, 0x1000):    // ColorMode
        return sigmaColorModeTable[v] ?? "Color ?(\(v))"
    case (0xF3, 0x0800):    // ColorSpace
        return sigmaColorSpaceTable[v] ?? "Space ?(\(v))"
    case (0xF3, 0x4000), (0xF3, 0x8000):  // Lens wide/tele focal length
        let mm = Double(v) / 16.0
        return String(format: "%.1f mm", mm)
    default:
        // Other DataGroup fields (Reserved, FrameBufferState, etc.) — just
        // pass through raw integer.
        return nil
    }
}

