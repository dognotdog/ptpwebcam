// PreviewHud.swift
//
// Interactive HUD overlay drawn on top of the camera preview window.
// Each "chip" is a translucent pill with a static role label on the
// left (e.g. "ISO") and a value wheel on the right.
//
// Selector-wheel animation: while a chip is expanded, all enum values
// for that property are rendered at fixed slot positions inside a
// 3-slot-wide clipped viewport. Each value sits at an offset of
// `(itsIndex − currentIndex) * slotWidth`. When the current index
// changes — whether the user tapped prev/next, used the camera dial,
// or changed the value from the agent menu — every value's offset
// updates by one slot width, and SwiftUI animates the entire strip
// sliding left or right. No matched-geometry shenanigans, no
// fade-in/out of entering and exiting values — everything just
// slides as a single ribbon. Values past ±1 slots from centre fade
// out via opacity so the wheel appears to fit cleanly inside the
// pill.
//
// Geometry constraint (centre stays under cursor): in a centred
// HStack of chips, when one chip's width grows by ΔW, the row's
// total grows by ΔW, the row's centred position shifts by ΔW/2, and
// the chip's offset within the row grows by ΔW/2 — the two cancel
// exactly. The expansion can be asymmetric (different left/right
// slot widths, different prev-vs-next slot counts, etc.) and the
// chip's absolute centre still stays fixed.

import SwiftUI
import AppKit  // NSFont.titleBarFont

// MARK: - Layout model

/// Defaults follow DSLR-viewfinder reading order:
///   • Top centre: color-related (white balance).
///   • Bottom centre: exposure-related (shutter, aperture, ISO, EV, M).
struct HudLayout {
    var top: [SemanticCameraProperty]
    var bottom: [SemanticCameraProperty]

    static let `default` = HudLayout(
        top: [.autofocusTrigger, .autofocusMode, .whiteBalance],
        bottom: [.shutterSpeed, .aperture, .iso, .exposureCompensation, .exposureMode]
    )
}

/// Which edge of the preview pane a chip row anchors to. Drives
/// the slide-in direction in `ChipSlideIn` — top-row chips animate
/// in from above, bottom-row from below — so the HUD reveal reads
/// like the chips dropping into / popping up from off-screen
/// instead of fading in place.
enum VerticalEdge {
    case top
    case bottom

    /// Sign on the off-screen Y offset. Top edge → chips start at
    /// `-distance` and slide DOWN to 0; bottom edge → chips start
    /// at `+distance` and slide UP to 0. Mirrors on hide.
    var offsetSign: CGFloat {
        switch self {
        case .top:    return -1
        case .bottom: return  1
        }
    }
}

/// Per-chip slide-in / slide-out animator. Each chip translates
/// vertically from its row's off-screen side (`edge`) toward 0 on
/// show, reverses on hide, and the per-chip `index` staggers the
/// animation start so chips cascade rather than landing in
/// lockstep. Opacity fades alongside the offset so a chip caught
/// mid-cascade doesn't visibly clip against the preview frame.
struct ChipSlideIn: ViewModifier {
    let visible: Bool
    let index: Int
    let edge: VerticalEdge
    let distance: CGFloat
    let stagger: TimeInterval
    let duration: TimeInterval

    func body(content: Content) -> some View {
        content
            .offset(y: visible ? 0 : distance * edge.offsetSign)
            .opacity(visible ? 1 : 0)
            // Per-index delay only on the *show* direction so the
            // chips cascade in but disappear in a single sweep. A
            // staggered hide reads as laggy on a quick HUD toggle.
            .animation(
                .spring(response: duration, dampingFraction: 1.0)
                    .delay(visible ? Double(index) * stagger : 0),
                value: visible)
    }
}

// MARK: - Width measurement

/// `GeometryReader`-backed width observer. Lives as the
/// `.background` of whatever view we want to measure; the inner
/// `Color.clear` writes the current width into `@Binding width`
/// via `.onAppear` + `.onChange(of: width)`. Bypasses
/// `PreferenceKey` / `onPreferenceChange`, which were not
/// delivering values inside the `NSHostingView` setup the
/// preview window uses for the HUD (Probes A, C, and D in the
/// previous iteration all confirmed the observer never saw
/// values past the initial default).
private struct WidthReader: View {
    @Binding var width: CGFloat
    var body: some View {
        GeometryReader { geo in
            Color.clear
                .onAppear { width = geo.size.width }
                .onChange(of: geo.size.width) { newValue in
                    width = newValue
                }
        }
    }
}

// MARK: - View

struct PreviewHud: View {
    let camera: ExtCamera?
    /// Set instead of `camera` when the preview shows a UVC camera.
    var uvcCamera: UvcCamera? = nil
    let layout: HudLayout
    let visible: Bool
    /// Active-state of the host window. SwiftUI populates this
    /// from the window's key/main state via the environment;
    /// `controlActiveState` flips between `.key` / `.active` /
    /// `.inactive` automatically as the user moves focus between
    /// windows. Used by `cameraNameLabel` to dim the title's
    /// contrast on inactive windows, matching what AppKit does
    /// for a real `NSWindow.title`.
    @Environment(\.controlActiveState) private var controlActiveState
    /// Display name to show in the top-left of the HUD, just past
    /// the traffic-light cluster. Passed in from the controller
    /// rather than read off `camera.name` so the window still
    /// labels itself before the camera has been claimed (when
    /// `camera` is still nil).
    let cameraName: String

    /// PTP id of the chip currently expanded into the inline value
    /// wheel. `nil` = all chips collapsed. At most one chip can be
    /// expanded at a time; tapping another collapses the previous.
    /// Reset to nil whenever `visible` flips to false so the HUD
    /// comes back in a clean state next time.
    ///
    /// Identified by PTP property id rather than `SemanticCameraProperty`
    /// because the WB role spawns additional tune chips (whose ids
    /// vary by mode — Daylight Tune 0xD01A, Color Temp Tune 0xD150,
    /// Sony G-M 0xD210, etc.) that don't map to the semantic enum.
    @State private var expandedPropId: UInt32? = nil
    /// ISO and shutter speed values on their way to the camera.
    @StateObject private var valueBuffer = ChipValueBuffer()

    /// Insets that position the chip rows and the camera-name
    /// label inside the borderless preview window.
    /// The top row aligns vertically with the traffic-light
    /// buttons under the `.fullSizeContentView` setup (see
    /// `CameraPreviewWindowController.init`). The buttons sit at
    /// the standard macOS position in the top-left corner with
    /// the cluster's vertical centre at ~18 pt from the window
    /// top; placing the chips at `topChipInset = 9 pt` lines them
    /// up so the row reads as one inline strip alongside the
    /// buttons.
    private static let topChipInset:    CGFloat = 9
    private static let bottomChipInset: CGFloat = 12
    private static let sideChipInset:   CGFloat = 12
    /// Horizontal clearance for the traffic-light cluster
    /// (close + minimize + zoom). Apple lays the three buttons
    /// out at ~10 pt from the left edge and the cluster ends at
    /// ~74 pt; we round up to 78 pt to give the camera-name label
    /// a small gap from the last button.
    /// Minimum visual gap to leave between the camera-name pill
    /// and the nearer edge of the top chip row when the window is
    /// just-barely wide enough to fit both. Below that the name
    /// is hidden until the user widens the window.
    private static let cameraNameGap: CGFloat = 12

    /// Measured pill widths used to decide camera-name visibility.
    /// Populated via background `GeometryReader` +
    /// `PreferenceKey` (see `CameraNameWidthKey` /
    /// `TopChipRowWidthKey`), so the layout reacts to the actual
    /// rendered sizes — important because the chip row's width
    /// depends on which roles the current camera exposes.
    @State private var cameraNameWidth: CGFloat = 0
    @State private var topChipRowWidth:  CGFloat = 0

    /// Returns true when the camera-name pill (anchored to the
    /// top-right of the preview with `sideChipInset` trailing
    /// padding) sits clear of the centred top chip row, with
    /// `cameraNameGap` of breathing room between them. Before
    /// either width has been measured (initial frame) we treat
    /// the name as visible — `WidthReader` populates both
    /// measurements on the next layout pass and the
    /// `.animation(value: nameFits)` modifier interpolates the
    /// transition.
    private func cameraNameFits(containerWidth: CGFloat) -> Bool {
        guard topChipRowWidth > 0 else { return true }
        let chipsRightEdge = (containerWidth + topChipRowWidth) / 2
        let nameLeftEdge   = containerWidth - Self.sideChipInset - cameraNameWidth
        return nameLeftEdge >= chipsRightEdge + Self.cameraNameGap
    }

    var body: some View {
        GeometryReader { geo in
            let nameFits = cameraNameFits(containerWidth: geo.size.width)
            // The actual titlebar height of the host window
            // (`.fullSizeContentView` makes the top safe-area
            // inset equal the titlebar zone). Using this instead
            // of a hardcoded vertical inset means the camera-name
            // label vertically centres against the real
            // traffic-light cluster — whose position macOS may
            // shift between OS versions or accessibility settings
            // — without us tracking those changes by hand.
            // Falls back to a sensible default if the host hasn't
            // surfaced a safe-area inset for some reason.
            let titlebarHeight = geo.safeAreaInsets.top > 0
                ? geo.safeAreaInsets.top
                : Self.titlebarHeightFallback
            // The transparent background must NOT swallow mouse events
            // or empty-area clicks inside the preview would never reach
            // PreviewView.mouseDown for the HUD-visibility toggle. The
            // overlay-rendered chip pills are siblings, not children,
            // of this disabled-hit-test layer, so they remain tappable.
            Color.clear
                .allowsHitTesting(false)
                // Camera-name pinned to the top-trailing corner.
                // Wrapping the label in a frame of
                // `titlebarHeight` and pinning to top — without
                // any `.padding(.top)` — centres the text
                // vertically inside the titlebar zone, the same
                // band the traffic-light cluster occupies. No
                // hardcoded vertical inset.
                .overlay(alignment: .topTrailing) {
                    cameraNameLabel
                        .background(
                            WidthReader(width: $cameraNameWidth))
                        .frame(height: titlebarHeight)
                        .padding(.trailing, Self.sideChipInset)
                        // Hide (not remove) when the name would
                        // collide with the centred chip row. The
                        // label stays in the tree so its
                        // `WidthReader` keeps reporting an
                        // accurate width on resize — once the
                        // window grows past the threshold,
                        // `nameFits` flips back to true and the
                        // opacity animation fades it in.
                        .opacity(nameFits ? 1 : 0)
                        .animation(.easeInOut(duration: 0.18),
                                   value: nameFits)
                }
                .overlay(alignment: .top) {
                    chipGroup(for: layout.top, edge: .top,
                              widthBinding: $topChipRowWidth)
                        .padding(.top, Self.topChipInset)
                        .padding(.horizontal, Self.sideChipInset)
                }
                .overlay(alignment: .bottom) {
                    chipGroup(for: layout.bottom, edge: .bottom)
                        .padding(.bottom, Self.bottomChipInset)
                        .padding(.horizontal, Self.sideChipInset)
                }
        }
        // The window uses `.fullSizeContentView`, which means the
        // hosting `NSHostingView` covers the area underneath the
        // (transparent) titlebar too. SwiftUI's default behaviour is
        // to treat that titlebar strip as a top safe-area inset and
        // push content past it — that's the inset the chips and
        // camera-name label were getting placed against (visually
        // ~28 pt below the window's top), instead of next to the
        // traffic-light buttons. Ignoring the safe area lets the
        // chip rows position themselves directly against the
        // window's top edge, the same coordinate space as the
        // standard window buttons.
        .ignoresSafeArea(.all)
        // Collapse any expanded chip whenever the HUD hides so the
        // next show starts clean. Single-parameter `onChange` overload
        // keeps us compatible with macOS 13.5 (current deployment).
        .onChange(of: visible) { newValue in
            if !newValue { expandedPropId = nil }
        }
        .onChange(of: camera?.cameraId) { _ in valueBuffer.cancelAll() }
    }

    /// Per-chip slide-in distance. Picked so the leftmost (offset=0)
    /// chip travels just past the edge of the preview pane on hide
    /// — long enough to read as "from off-screen" without the
    /// animation feeling sluggish.
    static let chipSlideDistance: CGFloat = 24
    /// Cascade between successive chips in a row — small enough that
    /// the whole row resolves in under ~200 ms even with the full
    /// six-chip layout, but large enough to read as a sequence
    /// rather than a single block.
    static let chipSlideStagger: TimeInterval = 0.035
    /// Per-chip slide duration. Spring kept critically damped so
    /// the chips don't overshoot the resting position.
    static let chipSlideDuration: TimeInterval = 0.28

    /// One row of chips for the given roles. The chips that get
    /// rendered: one per semantic role that the camera supports,
    /// plus — for the white-balance role only — any per-mode tune
    /// sub-property chips returned by
    /// `whiteBalanceTunePropertyIds()`. So a Nikon body set to
    /// Daylight WB gets a [WB][Tune] pair in the top group; set to
    /// Color Temperature it gets [WB(Kelvin)][Tune]; Auto mode adds
    /// both the Auto Tune and Auto Type chips.
    ///
    /// `edge` controls the slide-in direction — top-row chips
    /// animate from above the preview, bottom-row from below — and
    /// the per-chip cascade fires in reading order (leftmost first)
    /// so the row resolves like a sequence rather than a single
    /// block. The "fade in" we used to have was a single opacity
    /// modifier on the outer container; that fades the *whole HUD*
    /// at once which loses the row's structure on appearance.
    /// Fallback titlebar height used when the surrounding
    /// `GeometryReader` can't report a real `safeAreaInsets.top`
    /// (e.g. the view is hosted outside an `NSWindow` with a
    /// titlebar). 28 pt is macOS's standard titled-window
    /// titlebar height, matching where the traffic-light cluster
    /// would otherwise sit.
    private static let titlebarHeightFallback: CGFloat = 28

    /// Camera-name label rendered top-right of the preview, styled
    /// **exactly** like a macOS window-title: same font macOS
    /// itself uses for titlebars, via
    /// `NSFont.titleBarFont(ofSize: NSFont.systemFontSize)`.
    /// Going through `NSFont` rather than spelling out a size /
    /// weight in SwiftUI means we track system changes (font
    /// substitutions across major OS versions, accessibility
    /// large-text settings, future `systemFontSize` shifts)
    /// automatically. Plain text, no capsule, no material
    /// background. The two-pass shadow keeps the title readable
    /// over the live video — a tight near-opaque edge plus a
    /// soft halo, both in mid-grey rather than pure black so the
    /// result reads as a clean rim rather than a fuzzy black
    /// smudge.
    @ViewBuilder
    private var cameraNameLabel: some View {
        Text(cameraName)
            .font(Font(NSFont.titleBarFont(ofSize: NSFont.systemFontSize)))
            // Colour role + opacity attenuation. AppKit draws the
            // real titlebar title using
            // `NSColor.windowFrameTextColor`, but its draw path
            // composites *through the translucent titlebar
            // material* — that vibrancy layer effectively softens
            // the text. Our overlay sits directly on the video
            // content (no titlebar material exists because the
            // window uses `titlebarAppearsTransparent = true`),
            // so the same colour at full opacity reads harder /
            // darker than a system titlebar title. The opacity
            // drop here fakes the vibrancy attenuation:
            //   • Active: 0.8 — close to "as if drawn through
            //     the titlebar material".
            //   • Inactive: 0.4 — matches the further dimming
            //     AppKit applies internally when the window
            //     loses focus.
            .foregroundStyle(controlActiveState == .inactive
                             ? Color(NSColor.windowFrameTextColor).opacity(0.4)
                             : Color(NSColor.windowFrameTextColor).opacity(0.8))
            .fixedSize(horizontal: true, vertical: false)
            .shadow(color: Color(white: 0.5).opacity(0.7),
                    radius: 1, y: 0.5)
            .shadow(color: Color(white: 0.5).opacity(0.45),
                    radius: 2.5)
            .modifier(ChipSlideIn(visible: visible,
                                  index: 0,
                                  edge: .top,
                                  distance: Self.chipSlideDistance,
                                  stagger: Self.chipSlideStagger,
                                  duration: Self.chipSlideDuration))
    }

    @ViewBuilder
    private func chipGroup(for roles: [SemanticCameraProperty],
                           edge: VerticalEdge,
                           widthBinding: Binding<CGFloat>? = nil) -> some View {
        if let uvcCamera {
            UvcChipRow(camera: uvcCamera, edge: edge, visible: visible, expandedPropId: $expandedPropId)
                .background(
                    Group {
                        if let widthBinding {
                            WidthReader(width: widthBinding)
                        }
                    }
                )
        } else if let cam = camera {
            let plan = chipPlan(for: roles, camera: cam)
            if !plan.isEmpty {
                // Top-align the row's children so when one chip
                // expands into a tall 2D matrix it grows DOWN from
                // its original position rather than centring the
                // whole row vertically around the matrix (which
                // would push every neighbour chip half its height
                // upward).
                HStack(alignment: .top, spacing: 6) {
                    ForEach(Array(plan.enumerated()), id: \.element.id) { index, item in
                        chipView(for: item, camera: cam)
                            .modifier(ChipSlideIn(visible: visible,
                                                  index: index,
                                                  edge: edge,
                                                  distance: Self.chipSlideDistance,
                                                  stagger: Self.chipSlideStagger,
                                                  duration: Self.chipSlideDuration))
                    }
                }
                .animation(.easeInOut(duration: 0.22), value: expandedPropId)
                // Re-animate when WB mode changes — tune chips
                // appear/disappear and the row needs to slide its
                // chips to accommodate. Without this trigger, the
                // tune-chip swap on a WB mode change would pop in
                // instead of sliding.
                .animation(.easeInOut(duration: 0.22),
                           value: cam.property(for: .whiteBalance)?.value.uint32Value)
                // Optional width measurement for the camera-name
                // overlap check. The `WidthReader` writes the
                // HStack's rendered width directly into the
                // caller's `@State` binding via `.onAppear` /
                // `.onChange(of: geo.size.width)` — no
                // `PreferenceKey` involved, since
                // PreferenceKey-based observers were not
                // delivering values in the `NSHostingView` host
                // we use for the HUD overlay.
                .background(
                    Group {
                        if let widthBinding {
                            WidthReader(width: widthBinding)
                        }
                    }
                )
            }
        }
    }

    /// Renders the chip view for a single `ChipPlanItem`. Split out
    /// of `chipGroup` so the slide-in modifier wraps the whole
    /// kind-dispatch without ballooning the closure body.
    @ViewBuilder
    private func chipView(for item: ChipPlanItem, camera cam: ExtCamera) -> some View {
        switch item.kind {
        case .autofocusTrigger:
            AutofocusTriggerChip(camera: cam)
        case .property(let propId):
            if let prop = cam.properties[propId] {
                // Tune properties (the WB
                // fine-tune matrices and 1D ±N
                // bars) get a colour-cell
                // visualisation rather than the
                // numeric wheel — the raw PTP
                // integer encodes a position on a
                // colour grid and means nothing
                // to the user as a number.
                if cam.isColorTemperatureProperty(propId) {
                    ColorTemperatureChip(label: item.label,
                                         propId: propId,
                                         prop: prop,
                                         onSelect: { cam.postSet(propertyId: propId, value: UInt32($0)) },
                                         expandedPropId: $expandedPropId)
                } else if let style = cam.tuneStyle(forPropertyId: propId) {
                    TuneChip(label: item.label,
                             camera: cam,
                             propId: propId,
                             prop: prop,
                             style: style,
                             expandedPropId: $expandedPropId)
                } else if propId == cam.propertyId(for: .iso), let autoIso = cam.autoIsoProperty {
                    // Choosing a number turns Auto ISO off, so while one is
                    // on its way the chip already shows the number.
                    let isOn = cam.isAutoIsoOn && valueBuffer.value(for: propId) == nil
                    ChipPill(label: item.label,
                             propId: propId,
                             prop: prop,
                             format: { formatExtPropRaw($0, propId: propId, vendor: cam.vendor) },
                             onSelect: { setIso($0.uint32Value, propId: propId, on: cam) },
                             toggle: autoIso.writable
                                ? ChipToggle(title: "Auto", isOn: isOn) {
                                    valueBuffer.cancel(propId)
                                    cam.postSet(propertyId: autoIso.propertyId, value: isOn ? 0 : 1)
                                }
                                : nil,
                             closedText: isOn ? cam.autoIsoText : nil,
                             currentIsSelectable: isOn,
                             bufferedValue: { valueBuffer.value(for: propId) },
                             expandedPropId: $expandedPropId)
                        .help(isOn ? "Auto ISO is on: the camera picks the ISO itself." : "")
                } else {
                    let isBuffered = canBufferValues(for: propId, on: cam)
                    ChipPill(label: item.label,
                             propId: propId,
                             prop: prop,
                             format: { formatExtPropRaw($0, propId: propId, vendor: cam.vendor) },
                             onSelect: {
                                 if isBuffered {
                                     bufferValue($0.uint32Value, propId: propId, on: cam)
                                 } else {
                                     cam.postSet(propertyId: propId, value: $0.uint32Value)
                                 }
                             },
                             bufferedValue: { valueBuffer.value(for: propId) },
                             expandedPropId: $expandedPropId)
                }
            }
        }
    }

    /// Description of one chip slot in the rendered row. Most
    /// items represent a PTP property (id + label); the AF trigger
    /// is a virtual non-property action so it gets its own kind.
    /// Distinguished via `Kind` rather than a magic propId because
    /// the dispatch is type-safe and the trigger doesn't carry an
    /// `ExtCameraProperty` SwiftUI can route on.
    private struct ChipPlanItem: Identifiable {
        enum Kind: Equatable {
            case property(UInt32)
            case autofocusTrigger
        }
        let kind: Kind
        let label: String
        var id: String {
            switch kind {
            case .property(let propId): return "p-\(propId)"
            case .autofocusTrigger:     return "af-trigger"
            }
        }
    }

    /// Build the ordered list of chips to render for a row, walking
    /// the requested semantic roles and inserting any white-balance
    /// tune chips immediately after the WB chip itself.
    private func chipPlan(for roles: [SemanticCameraProperty],
                          camera: ExtCamera) -> [ChipPlanItem] {
        var items: [ChipPlanItem] = []
        for role in roles {
            switch role {
            case .autofocusTrigger:
                // Virtual role — render only if the extension
                // actually supports the trigger command on this
                // vendor / body.
                if camera.supportsAutofocusTrigger {
                    items.append(ChipPlanItem(kind: .autofocusTrigger,
                                              label: role.displayName))
                }
            default:
                guard let propId = camera.propertyId(for: role) else { continue }
                items.append(ChipPlanItem(kind: .property(propId),
                                          label: role.displayName))
                // After the WB chip, append the relevant tune
                // controls for the currently-selected WB mode (or
                // the Sony G-M / A-B tunes regardless of mode).
                if role == .whiteBalance {
                    for tuneId in camera.whiteBalanceTunePropertyIds() {
                        items.append(ChipPlanItem(kind: .property(tuneId),
                                                  label: whiteBalanceTuneLabel(for: tuneId)))
                    }
                }
            }
        }
        return items
    }

    /// Short label for the tune chips. WB tune properties have
    /// long official names ("WB Fluorescent Tune") that would
    /// dominate the chip — the WB chip next to them already tells
    /// the user which mode the tune belongs to, so we use compact
    /// generic labels here.
    private func whiteBalanceTuneLabel(for propId: UInt32) -> String {
        switch propId {
        case 0xD01E, 0xD20F, 0xD1B6: // WB Color Temperature (Kelvin reading)
            return "CT"                // (Nikon / Sony / Canon EVF)
        case 0xD141, 0xD14F:       // WB Auto Type / Fluorescent Type
            return "Type"
        case 0xD210, 0xD10D:       // G-M tune (Sony / Canon EOS)
            return "G-M"
        case 0xD21C, 0xD10C:       // A-B tune (Sony / Canon EOS)
            return "A-B"
        default:                   // every per-mode Nikon tune ID
            return "Tune"
        }
    }
}

extension PreviewHud {
    /// True for ISO and shutter speed on a camera that takes an exact value.
    /// Some Sony bodies only step these up or down; their chips wait for the
    /// camera after each click.
    private func canBufferValues(for propId: UInt32, on cam: ExtCamera) -> Bool {
        guard propId == cam.propertyId(for: .iso) || propId == cam.propertyId(for: .shutterSpeed),
              let prop = cam.properties[propId] else { return false }
        return !prop.incremental && !prop.isButton
    }

    /// Sets the ISO, and turns Auto ISO off first if it is on. The camera's
    /// command slot holds one command at a time, so the ISO follows after a
    /// short delay and doesn't overwrite the first command.
    private func setIso(_ value: UInt32, propId: UInt32, on cam: ExtCamera) {
        var delay: TimeInterval = 0
        if cam.isAutoIsoOn, let autoIso = cam.autoIsoProperty, valueBuffer.value(for: propId) == nil {
            cam.postSet(propertyId: autoIso.propertyId, value: 0)
            delay = 0.25
        }
        bufferValue(value, propId: propId, on: cam, delay: delay)
    }

    private func bufferValue(_ value: UInt32, propId: UInt32, on cam: ExtCamera, delay: TimeInterval = 0) {
        guard let current = cam.properties[propId]?.value.uint32Value else { return }
        valueBuffer.select(value, for: propId, current: current, delay: delay) {
            cam.postSet(propertyId: propId, value: $0)
        }
    }
}

// MARK: - Quick clicks

/// Lets a chip follow quick clicks without waiting for the camera.
///
/// The chip shows the chosen value at once. Nothing is queued: the buffer
/// holds only the newest value per property and sends it as soon as
/// `sendInterval` has passed since the last one, so the last choice always
/// reaches the camera and older ones are dropped. The camera's report takes
/// longer than that; the chip goes back to showing the camera's value
/// `holdTime` after the last value was sent. By then it is the chosen value,
/// unless the camera refused it or picked another one.
@MainActor
final class ChipValueBuffer: ObservableObject {
    private struct Change {
        var newest: UInt32
        var sent: UInt32?
        var sentAt: TimeInterval = 0
        let send: (UInt32) -> Void
        /// Either sends the newest value or ends the change.
        var timer: DispatchWorkItem?
        var isSendScheduled = false
    }

    @Published private var changes: [UInt32: Change] = [:]
    /// A D800 and a Z8 took at most 0.13 s to accept a value.
    private let sendInterval: TimeInterval = 0.15
    /// Their reports arrived within about 1 s.
    private let holdTime: TimeInterval = 1.5

    /// The value to show instead of the camera's, if a change is under way.
    func value(for propId: UInt32) -> UInt32? { changes[propId]?.newest }

    /// `delay` holds back the first value of a change.
    func select(_ value: UInt32, for propId: UInt32, current: UInt32,
                delay: TimeInterval = 0, send: @escaping (UInt32) -> Void) {
        if let change = changes[propId] {
            changes[propId]?.newest = value
            if !change.isSendScheduled {
                scheduleSend(after: change.sentAt + sendInterval - Self.now, for: propId)
            }
        } else if value != current || delay > 0 {
            changes[propId] = Change(newest: value, send: send)
            scheduleSend(after: delay, for: propId)
        }
    }

    func cancel(_ propId: UInt32) {
        changes.removeValue(forKey: propId)?.timer?.cancel()
    }

    func cancelAll() {
        for propId in Array(changes.keys) { cancel(propId) }
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func scheduleSend(after delay: TimeInterval, for propId: UInt32) {
        guard delay > 0 else { return sendNewest(for: propId) }
        changes[propId]?.isSendScheduled = true
        startTimer(delay, for: propId) { $0.sendNewest(for: propId) }
    }

    private func sendNewest(for propId: UInt32) {
        guard var change = changes[propId] else { return }
        change.isSendScheduled = false
        if change.newest != change.sent {
            change.sent = change.newest
            change.sentAt = Self.now
            change.send(change.newest)
        }
        changes[propId] = change
        startTimer(change.sentAt + holdTime - Self.now, for: propId) { $0.cancel(propId) }
    }

    private func startTimer(_ delay: TimeInterval, for propId: UInt32, _ action: @escaping (ChipValueBuffer) -> Void) {
        changes[propId]?.timer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            action(self)
        }
        changes[propId]?.timer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: timer)
    }
}

// MARK: - Chip label

/// The small label at the start of every chip (e.g. "ISO", "WB").
struct ChipLabel: View {
    let text: String
    var height: CGFloat = 18

    /// Space between the label and the value, the same in every chip.
    static let gap: CGFloat = 5
    /// Label and value are both centred in the chip, but the label's font is
    /// smaller (caption, callout), so its baseline would sit 1 pt higher.
    private static let baselineShift: CGFloat = 1

    var body: some View {
        Text(text)
            .font(.caption.bold().monospacedDigit())
            .foregroundStyle(.primary)
            .opacity(0.6)
            // Keep the label at its intrinsic width even when the chip
            // group HStack is squeezed (which would otherwise truncate it
            // to an ellipsis, since the wheel has an explicit
            // `.frame(width:)` and SwiftUI compresses unconstrained
            // siblings first).
            .fixedSize(horizontal: true, vertical: false)
            .offset(y: Self.baselineShift)
            .frame(height: height)
    }
}

// MARK: - ChipPill

/// An on/off button inside an open chip, for a switch that belongs to its value.
struct ChipToggle {
    let title: String
    let isOn: Bool
    let action: () -> Void
}

struct ChipPill: View {
    /// Short label drawn in the static left-hand region of the
    /// chip (e.g. "ISO", "WB", "Tune"). For the semantic chips
    /// this comes from `SemanticCameraProperty.displayName`; for
    /// the WB tune sub-property chips it comes from the layout-
    /// side `whiteBalanceTuneLabel(for:)`. Stored as a string so
    /// `ChipPill` doesn't have to know about either source.
    let label: String
    let propId: UInt32
    let prop: ExtCameraProperty
    let format: (NSNumber) -> String
    let onSelect: (NSNumber) -> Void
    var toggle: ChipToggle? = nil
    /// Shown instead of the value while the chip is closed.
    var closedText: String? = nil
    /// Clicking the current value in the open chip selects it, instead of
    /// closing the chip. For when another setting overrides the value.
    var currentIsSelectable = false
    /// The value to show instead of the camera's while it is on its way
    /// there. A closure, so that a click always continues from the newest
    /// value, even if the chip hasn't been redrawn since the last one.
    var bufferedValue: () -> UInt32? = { nil }
    /// The PreviewHud-wide "which chip is open" state. Each pill
    /// matches against its own `propId`; tapping to expand sets it,
    /// tapping again or hovering out clears it.
    @Binding var expandedPropId: UInt32?

    /// Pending collapse-on-cursor-leave task, kept on the view so a
    /// rapid hover-out/hover-in (which happens when the cursor brushes
    /// the chip's edge while the user is actually trying to land on
    /// a side slot) cancels the collapse before it fires. See the
    /// `.onHover` handler at the bottom of `body`.
    @State private var pendingCollapse: DispatchWorkItem?
    /// The last step made by a click, see `wheelClicked(atX:interactive:)`.
    @State private var lastStep: (direction: Int, time: TimeInterval)?

    /// How long the wheel takes to slide to the next value. Clicks don't
    /// wait for it.
    private let slideDuration: TimeInterval = 0.12

    /// Vertical content height the chip uses. Picked to match the
    /// natural height of the callout-bold-monospaced text so we don't
    /// add extra vertical breathing room beyond what the text needs.
    private let chipHeight: CGFloat = 18

    /// Grace window before a hover-out triggers collapse. Short
    /// enough to feel responsive, long enough that a momentary
    /// flicker (cursor brushing the rounded corner of the pill, or
    /// crossing the gap between the chip and the side slot that
    /// just shifted into view) doesn't dismiss the expansion the
    /// user is mid-interaction with.
    private let hoverOutCollapseDelay: TimeInterval = 0.15

    var body: some View {
        let isExpanded = (expandedPropId == propId)
        let canChangeValue = prop.writable
            && prop.enumValues != nil
            && !(prop.enumValues!.isEmpty)
        let interactive = canChangeValue || toggle != nil

        HStack(spacing: ChipLabel.gap) {
            labelSegment(isExpanded: isExpanded, interactive: interactive)
            if isExpanded, let toggle { toggleButton(toggle) }
            // The wheel renders at every render — collapsed just
            // narrows its viewport to a single slot. Doing it this
            // way keeps the label segment's identity stable across
            // expansion (no view tree restructuring → no glitch in
            // the label's position or material rendering).
            if let closedText, !isExpanded {
                Text(closedText)
                    .font(.callout.monospacedDigit().bold())
                    .foregroundStyle(.primary)
                    .fixedSize()
                    .frame(height: chipHeight)
            } else {
                valueWheel(isExpanded: isExpanded && canChangeValue, interactive: interactive)
            }
        }
        // Disable hit-testing on the inner content while collapsed.
        // SwiftUI Buttons (even .buttonStyle(.plain) ones) flash a
        // brief press-state visual when clicked, which the user
        // sees as a "label glitch" or "value glitch" when really
        // they want the whole chip to expand without any inner
        // press feedback. Falling clicks through to the chip's
        // outer `.onTapGesture` below makes the chip behave like
        // one big button until it's expanded — only then do the
        // individual wheel slots / label-to-collapse become live.
        .allowsHitTesting(isExpanded)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        // Distinguish display-only from editable chips. Both keep
        // a translucent pill background (text floating bare over
        // the preview's video isn't legible enough), but editable
        // chips wear the more solid `.thinMaterial` plus a
        // visible outline + drop shadow — they read as raised
        // tap targets. Display-only chips use the much-more-
        // transparent `.ultraThinMaterial` with no outline and no
        // shadow, and the whole thing dims to 0.65 opacity — they
        // recede visually but stay legible against the video.
        .background(
            interactive
                ? AnyShapeStyle(.thinMaterial)
                : AnyShapeStyle(.ultraThinMaterial),
            in: Capsule())
        .overlay(Capsule().stroke(
            Color.white.opacity(interactive ? 0.30 : 0),
            lineWidth: 0.5))
        .shadow(color: .black.opacity(interactive ? 0.3 : 0),
                radius: interactive ? 4 : 0, y: interactive ? 2 : 0)
        .opacity(interactive ? 1.0 : 0.65)
        // The entire pill is a tap target. Without this, clicks on
        // the HStack's inter-child spacing (between the label and
        // the wheel) had no inner Button to absorb them and fell
        // through to PreviewView's mouseDown — surprising, since
        // the chip looks like one continuous control. Inner
        // Buttons (label, wheel slots) still take priority because
        // SwiftUI matches inner gestures first; this gesture only
        // fires on the gap / pill background.
        .contentShape(Capsule())
        .onTapGesture {
            guard interactive else { return }
            if expandedPropId != propId {
                expandedPropId = propId
            }
        }
        // The pill animates its overall width when transitioning
        // between collapsed and expanded.
        .animation(.easeInOut(duration: 0.22), value: isExpanded)
        // Collapse-on-hover-leave: when the cursor moves off the
        // pill we schedule a collapse after `hoverOutCollapseDelay`.
        // If the cursor returns within that window, we cancel.
        // Result: the user can fly the cursor between chips and the
        // previously-expanded chip closes on its own, without
        // needing a click-to-dismiss interaction.
        .onHover { hovering in
            pendingCollapse?.cancel()
            pendingCollapse = nil
            if hovering { return }
            guard expandedPropId == propId else { return }
            let task = DispatchWorkItem {
                // Re-check on fire — a fresh hover-in could have
                // arrived before the timer ran on the main queue.
                if expandedPropId == propId {
                    expandedPropId = nil
                }
            }
            pendingCollapse = task
            DispatchQueue.main.asyncAfter(
                deadline: .now() + hoverOutCollapseDelay,
                execute: task)
        }
    }

    // MARK: Label

    /// Static role label segment (e.g. "ISO"). Anchors the chip's
    /// identity while the values slide past it during wheel
    /// rotation. Uses `.primary` + manual opacity rather than
    /// `.secondary` so its appearance is decoupled from the
    /// SwiftUI hierarchy that the wheel slots also use — keeps
    /// the label's rendering stable when the wheel's own opacity
    /// modifiers are animating around it.
    private func labelSegment(isExpanded: Bool, interactive: Bool) -> some View {
        // Wrap the label in a plain Button so a click anywhere on
        // the label area expands the chip (when collapsed) or
        // collapses it (when expanded), matching the centre-slot
        // tap behaviour. Without this the only interactive region
        // when collapsed was the current value text inside the
        // wheel — clicking the label was a dead spot.
        Button {
            guard interactive else { return }
            expandedPropId = isExpanded ? nil : propId
        } label: {
            ChipLabel(text: label, height: chipHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!interactive)
    }

    private func toggleButton(_ toggle: ChipToggle) -> some View {
        Button(action: toggle.action) {
            Text(toggle.title)
                .font(.callout.bold())
                .foregroundStyle(toggle.isOn ? Color.white : Color.primary)
                .fixedSize()
                .padding(.horizontal, 6)
                .frame(height: chipHeight - 2)
                .background(toggle.isOn ? Color.accentColor : Color.primary.opacity(0.15), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(toggle.isOn ? .isSelected : [])
    }

    // MARK: Wheel

    /// Per-value layout metrics for the wheel. Each value gets its
    /// own natural width (so "1/60" doesn't have to sit in a slot
    /// sized for "1/8000"), with cumulative centre x-positions for
    /// the offset-based wheel slide.
    private struct WheelMetrics {
        let widths: [CGFloat]
        let centers: [CGFloat]      // centre x of each slot
        /// Width of the chip's visible window (the chip's intrinsic
        /// width). Collapsed = just the current value; expanded =
        /// current + immediate neighbours.
        let viewportWidth: CGFloat
        /// Left edge of the visible window on the strip.
        let viewportStart: CGFloat
    }

    /// Spacing between adjacent wheel slots. Small because each
    /// slot has its own natural width; we just need a gap so
    /// values don't visually touch.
    private static let wheelSlotSpacing: CGFloat = 6

    /// The selector-wheel viewport. Renders all enum values at
    /// cumulative positions; the chip's intrinsic width tracks the
    /// current ± visible-neighbour widths so a long value's slot
    /// is wide enough for it without padding every other value to
    /// the same width. Same structure whether the chip is collapsed
    /// (viewport = current value's width) or expanded (viewport =
    /// span of current + immediate neighbours).
    @ViewBuilder
    private func valueWheel(isExpanded: Bool, interactive: Bool) -> some View {
        // Fallback to a single-element list if the property has no
        // enum (range/incremental) — collapsed display still works,
        // expansion is gated by `interactive` so we never try to
        // step through a non-enum property.
        let allValues = prop.enumValues ?? [prop.value]
        let currentIdx = currentIndex(in: allValues)
        let metrics = computeWheelMetrics(
            for: allValues, currentIdx: currentIdx, isExpanded: isExpanded)
        ZStack(alignment: .leading) {
            ForEach(allValues.indices, id: \.self) { idx in
                wheelSlot(idx: idx,
                          allValues: allValues,
                          currentIdx: currentIdx,
                          metrics: metrics,
                          isExpanded: isExpanded,
                          interactive: interactive)
            }
        }
        .frame(width: metrics.viewportWidth, height: chipHeight)
        // Offset the whole strip so the visible slots fill the
        // viewport. At either end of the list there is only one
        // neighbour, so the current value sits off-centre there
        // instead of the neighbour being cut off. When `currentIdx`
        // changes the offset changes; SwiftUI's implicit animation
        // (driven by the `.animation` modifier below) interpolates
        // the offset value smoothly, producing the wheel-rotation
        // slide.
        .offset(x: -metrics.viewportStart)
        .clipped()
        .contentShape(WheelClickArea())
        .gesture(SpatialTapGesture().onEnded { wheelClicked(atX: $0.location.x, interactive: interactive) })
        // Driver: when the current index moves, every slot's
        // opacity, the strip's offset, and the chip's intrinsic
        // width all change in lockstep.
        .animation(.easeInOut(duration: slideDuration), value: currentIdx)
        .animation(.easeInOut(duration: 0.22), value: isExpanded)
    }

    private func currentIndex(in values: [NSNumber]) -> Int {
        let current = bufferedValue() ?? prop.value.uint32Value
        return values.firstIndex { $0.uint32Value == current } ?? 0
    }

    /// The wheel plus the chip's right margin. When the value there gets
    /// shorter, the pointer can end up on the margin between two clicks.
    private struct WheelClickArea: Shape {
        func path(in rect: CGRect) -> Path {
            Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width + 6, height: rect.height))
        }
    }

    /// Handles a click on the open wheel. It is worked out from where the
    /// values come to rest, not from the sliding text, so clicks during the
    /// slide count too and continue from the newest value.
    private func wheelClicked(atX x: CGFloat, interactive: Bool) {
        let values = prop.enumValues ?? [prop.value]
        let idx = currentIndex(in: values)
        let metrics = computeWheelMetrics(for: values, currentIdx: idx, isExpanded: true)
        let distance = x + metrics.viewportStart - metrics.centers[idx]
        let reach = (metrics.widths[idx] + Self.wheelSlotSpacing) / 2
        var direction = distance < -reach ? -1 : (distance > reach ? 1 : 0)
        let now = ProcessInfo.processInfo.systemUptime
        // The value just chosen may already be under the pointer. A quick
        // click there means another step, not "close the chip".
        if direction == 0, bufferedValue() != nil, let lastStep, now - lastStep.time < 0.3 {
            direction = lastStep.direction
        }
        if direction != 0 {
            lastStep = (direction, now)
            if values.indices.contains(idx + direction) { onSelect(values[idx + direction]) }
        } else {
            currentValueClicked(values[idx], isExpanded: true, interactive: interactive)
        }
    }

    private func currentValueClicked(_ value: NSNumber, isExpanded: Bool, interactive: Bool) {
        guard interactive else { return }
        if isExpanded && currentIsSelectable {
            onSelect(value)
        } else {
            expandedPropId = isExpanded ? nil : propId
        }
    }

    /// One slot of the wheel. Each slot uses its own natural width
    /// (`metrics.widths[idx]`) and sits at its cumulative centre
    /// position. Style is identical across slots — bold callout,
    /// primary foreground — with only `.opacity` differing so
    /// SwiftUI can interpolate the contrast smoothly during
    /// rotation. Font weight and foregroundStyle would jump abruptly
    /// because SwiftUI doesn't tween them; staying uniform avoids
    /// that.
    private func wheelSlot(idx: Int,
                           allValues: [NSNumber],
                           currentIdx: Int,
                           metrics: WheelMetrics,
                           isExpanded: Bool,
                           interactive: Bool) -> some View {
        let value = allValues[idx]
        let dx = idx - currentIdx
        let absDx = abs(dx)
        let valueStr = format(value)
        // Opacity falls off with distance from centre. When the chip
        // is collapsed only the centre slot is visible (everything
        // else is opacity 0); when expanded the immediate
        // neighbours show at 0.55, slots further out at 0.
        let opacity: Double
        if !isExpanded {
            opacity = (absDx == 0) ? 1.0 : 0.0
        } else {
            switch absDx {
            case 0: opacity = 1.0
            case 1: opacity = 0.55
            default: opacity = 0.0
            }
        }
        return Text(valueStr)
            .font(.callout.monospacedDigit().bold())
            .foregroundStyle(.primary)
            .frame(width: metrics.widths[idx], height: chipHeight)
        .opacity(opacity)
        // Absolute positioning within the ZStack — each slot
        // claims its own slice of the strip's x axis based on the
        // cumulative metrics. The parent's `.offset(...)` then
        // shifts the whole strip so the visible slots fill the
        // viewport.
        .position(x: metrics.centers[idx], y: chipHeight / 2)
        // `wheelClicked` handles the mouse; this is for VoiceOver.
        .accessibilityHidden(absDx > (isExpanded ? 1 : 0))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if absDx == 0 {
                currentValueClicked(value, isExpanded: isExpanded, interactive: interactive)
            } else {
                onSelect(value)
            }
        }
    }

    /// Compute the wheel's layout metrics. Each value's slot is
    /// sized to its natural rendered width (with a small visual
    /// padding); cumulative centres are derived from the running
    /// total. Viewport width is just the current value's text when
    /// collapsed, or the span from prev's text through next's
    /// text when expanded — so a long value in the middle of a
    /// list of short ones doesn't bloat every neighbouring slot.
    private func computeWheelMetrics(for values: [NSNumber],
                                     currentIdx: Int,
                                     isExpanded: Bool) -> WheelMetrics {
        let pointSize = NSFont.preferredFont(forTextStyle: .callout).pointSize
        let font = NSFont.monospacedDigitSystemFont(ofSize: pointSize, weight: .bold)
        let slotPadding: CGFloat = 4  // small inset around the text in a slot
        let spacing = Self.wheelSlotSpacing
        // Natural width per value, and its slot (easier to click).
        let textWidths: [CGFloat] = values.map { v in
            ceil((format(v) as NSString).size(withAttributes: [.font: font]).width)
        }
        let widths = textWidths.map { max(20, $0 + slotPadding) }
        // Cumulative centres: each slot sits adjacent to the
        // previous one with `spacing` between centres-of-edges.
        var centers: [CGFloat] = []
        var x: CGFloat = 0
        for (i, w) in widths.enumerated() {
            x += w / 2
            centers.append(x)
            x += w / 2 + spacing
            _ = i
        }
        // The viewport runs from the first visible text to the last one,
        // without the padding of their slots. That way the gap to the label
        // and the margin on the right are the same for every value.
        let first = isExpanded ? max(currentIdx - 1, 0) : currentIdx
        let last = isExpanded ? min(currentIdx + 1, values.count - 1) : currentIdx
        let viewportStart = centers[first] - textWidths[first] / 2
        let viewportWidth = centers[last] + textWidths[last] / 2 - viewportStart
        return WheelMetrics(widths: widths, centers: centers,
                            viewportWidth: viewportWidth, viewportStart: viewportStart)
    }

}

// MARK: - Tune chip (colour matrix / bar)

/// Pill chip for WB tune properties. Two layouts depending on
/// `TuneStyle`, both following the same collapsed/expanded pattern
/// as the regular `ChipPill`:
///
///   • Collapsed: a single colour swatch the size of the chip's
///     label row, showing the colour at the property's current
///     value. Same for both `.bar1D` and `.grid2D`.
///   • Expanded (`.bar1D`): inline 13-cell strip on the
///     green↔magenta axis, current cell highlighted, click any cell
///     to step the value.
///   • Expanded (`.grid2D`): SwiftUI popover with the full 13×13
///     colour matrix, click any cell to set the value.
///
/// Sharing the `expandedPropId` binding with `ChipPill` means at
/// most one chip (any kind) is open across the whole HUD; clicking
/// another chip collapses this one, and the hover-out debounce
/// timer also works the same way.
private struct TuneChip: View {
    let label: String
    let camera: ExtCamera
    let propId: UInt32
    let prop: ExtCameraProperty
    let style: TuneStyle
    @Binding var expandedPropId: UInt32?

    /// Debounced collapse-on-hover-leave (same timer pattern as
    /// `ChipPill`). 150 ms grace window so the cursor brushing the
    /// pill's rounded edge or briefly leaving during cell taps
    /// doesn't snap the chip shut mid-interaction.
    @State private var pendingCollapse: DispatchWorkItem?
    private let hoverOutCollapseDelay: TimeInterval = 0.15

    /// Match `ChipPill.chipHeight` so tune chips line up vertically
    /// with their neighbours in the same row.
    private let chipHeight: CGFloat = 18

    var body: some View {
        let isExpanded = (expandedPropId == propId)
        // 2D-matrix expansion completely replaces the chip's regular
        // [label][swatch] row with just the matrix — the user's
        // preference, since the matrix conveys the value visually
        // and the label / swatch would just be redundant noise above
        // it. 1D bar expansion keeps the [label][bar] row layout
        // because the bar is narrow enough that it fits next to the
        // label without crowding.
        let showMatrix: Bool = {
            if case .grid2D = style { return isExpanded }
            return false
        }()
        // Conditional swap — when expanded as a 2D matrix the row
        // HStack disappears entirely (no zero-sized leftover view in
        // the tree) and the matrix takes its place. Tried a ZStack
        // with both branches always present and toggled via opacity
        // + zero-frame; produced subtle hit-testing weirdness when
        // clicking the swatch in collapsed state, since the
        // off-screen matrix branch still wanted to participate in
        // layout queries. Plain `if` is cleaner.
        Group {
            if showMatrix, case .grid2D(let rMax) = style {
                TuneGridStrip(camera: camera, propId: propId, prop: prop,
                              rangeMax: rMax)
            } else {
                HStack(spacing: ChipLabel.gap) {
                    labelSegment(isExpanded: isExpanded)
                    content(isExpanded: isExpanded)
                }
                // Disable inner hit-testing while collapsed so the
                // label and the swatch can't grab clicks (SwiftUI
                // Buttons flash a press visual that the user reads
                // as a glitch). The chip's outer .onTapGesture
                // catches the click and expands. When the 1D bar
                // is expanded the bar cells need to be tappable to
                // set values, so re-enable then.
                .allowsHitTesting(isExpanded)
            }
        }
        // When the chip holds the 2D matrix it gets more generous
        // padding so the grid sits inside a balanced frame; when
        // it's just the row, keep the tighter chip-style padding so
        // it lines up with the other capsule chips next to it.
        .padding(.horizontal, showMatrix ? 8 : 6)
        .padding(.vertical, showMatrix ? 8 : 3)
        // Corner radius: chip's total height is `chipHeight + 2 ×
        // verticalPadding` = 18 + 6 = 24 pt for the row chip, so a
        // proper capsule needs radius = 12. Using `chipHeight / 2`
        // alone (= 9) ignored the padding and produced a too-sharp
        // rounded-rect end. Matrix variant uses the same 12 pt
        // since that ALSO works for the larger block (gentle
        // rounded-square; capsule rounding scaled with height
        // would look weirdly bulgy on a near-square chip).
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
        // The entire pill is a tap target. Without this, the
        // HStack's inter-child spacing (the gap between the label
        // and the swatch / bar) was outside any inner Button, so
        // clicks there passed through to the PreviewView's
        // mouseDown and toggled the HUD off — surprising, since
        // the chip looks like one continuous control. Inner
        // Buttons (label, swatch, bar cells) still take priority
        // because SwiftUI matches inner gestures first; this
        // gesture only fires on the gap / pill background.
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            // Only expand from a tap on the dead pill area; never
            // collapse via the same tap. Collapse stays the
            // hover-out behaviour, matching the regular ChipPill.
            if expandedPropId != propId {
                expandedPropId = propId
            }
        }
        .animation(.easeInOut(duration: 0.22), value: isExpanded)
        .onHover { hovering in
            pendingCollapse?.cancel()
            pendingCollapse = nil
            if hovering { return }
            guard expandedPropId == propId else { return }
            let task = DispatchWorkItem {
                if expandedPropId == propId { expandedPropId = nil }
            }
            pendingCollapse = task
            DispatchQueue.main.asyncAfter(deadline: .now() + hoverOutCollapseDelay,
                                          execute: task)
        }
    }

    private func labelSegment(isExpanded: Bool) -> some View {
        Button {
            expandedPropId = isExpanded ? nil : propId
        } label: {
            ChipLabel(text: label, height: chipHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func content(isExpanded: Bool) -> some View {
        // The top row of the chip (label + a single swatch or a
        // strip of cells). For .grid2D the full matrix lives in
        // the chip's outer VStack below this row when expanded —
        // see `body`.
        switch style {
        case .bar1D(let values):
            let axis = TuneBarAxis.forPropertyId(propId)
            if isExpanded {
                TuneBarStrip(camera: camera, propId: propId, prop: prop,
                             values: values,
                             axis: axis,
                             cellHeight: chipHeight)
            } else {
                collapsedSwatchBar1D(values: values,
                                     axis: axis,
                                     isExpanded: isExpanded)
            }
        case .grid2D(let rMax):
            collapsedSwatchGrid2D(rangeMax: rMax, isExpanded: isExpanded)
        }
    }

    /// Collapsed swatch for a 1D bar: a single cell coloured at the
    /// current value's position on the green↔magenta axis. Clicking
    /// expands the chip to the full 13-cell strip.
    private func collapsedSwatchBar1D(values: [Int],
                                      axis: TuneBarAxis,
                                      isExpanded: Bool) -> some View {
        let rangeMin = values.first ?? 0
        let rangeMax = values.last ?? 1
        let span = max(1, rangeMax - rangeMin)
        let t = max(0.0, min(1.0, Double(prop.value.intValue - rangeMin) / Double(span)))
        return Button {
            expandedPropId = isExpanded ? nil : propId
        } label: {
            // Softer corners than the in-bar cells so the swatch
            // matches the chip pill's overall rounded-pill curve
            // when collapsed. Picked ~30% of the swatch's side
            // length so the rounding reads at any chip size.
            TuneCellSwatch(
                color: axisColor(axis: axis, t: t),
                size: chipHeight - 2,
                isCurrent: true,
                cornerRadius: 5)
        }
        .buttonStyle(.plain)
    }

    /// Collapsed swatch for a 2D grid: a single cell coloured at the
    /// current value's position on the full blue↔orange × green↔magenta
    /// matrix. Clicking opens the popover with the full 13×13 grid.
    private func collapsedSwatchGrid2D(rangeMax: Int,
                                       isExpanded: Bool) -> some View {
        let (cx, cy) = decodeGrid2D(value: prop.value.intValue, rangeMax: rangeMax)
        return Button {
            expandedPropId = isExpanded ? nil : propId
        } label: {
            // Same softer rounding as the 1D collapsed swatch
            // (see `collapsedSwatchBar1D`) — visually consistent
            // across tune chips of either style.
            TuneCellSwatch(
                color: matrixColor(xt: gridFraction(cx),
                                   yt: gridFraction(cy)),
                size: chipHeight - 2,
                isCurrent: true,
                cornerRadius: 5)
        }
        .buttonStyle(.plain)
    }
}

/// Inline colour strip with one cell per selectable value the
/// camera advertised. Each `values[i]` is a real PTP value the body
/// accepts, so clicking writes that exact integer — no rounding to
/// a synthesised step. The colour gradient runs across the strip
/// width regardless of how many cells there are.
///   • Nikon per-mode tunes: 13 cells (0..12, neutral 6).
///   • Sony G-M / A-B: 13 cells synthesised from 0..255.
///   • Canon EOS WhiteBalanceAdjust*: 19 cells (-9..+9).
private struct TuneBarStrip: View {
    let camera: ExtCamera
    let propId: UInt32
    let prop: ExtCameraProperty
    let values: [Int]
    let axis: TuneBarAxis
    let cellHeight: CGFloat

    private let cellSpacing: CGFloat = 1

    var body: some View {
        let currentValue = prop.value.intValue
        let currentIdx = cellIndex(forValue: currentValue)
        let cellCount = max(2, values.count)
        let side = cellHeight - 4  // square cells, slightly inset
        HStack(spacing: cellSpacing) {
            ForEach(0..<cellCount, id: \.self) { idx in
                let t = Double(idx) / Double(cellCount - 1)
                Button {
                    camera.postSet(propertyId: propId,
                                   value: UInt32(bitPattern: Int32(values[idx])))
                } label: {
                    TuneCellSwatch(
                        color: axisColor(axis: axis, t: t),
                        size: side,
                        isCurrent: idx == currentIdx)
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
    }

    /// Find the cell whose value is closest to the property's
    /// current value. The cells are real PTP values from
    /// `values`, so this is just a nearest-neighbour search.
    private func cellIndex(forValue value: Int) -> Int {
        guard let nearest = values.indices.min(by: {
            abs(values[$0] - value) < abs(values[$1] - value)
        }) else { return 0 }
        return nearest
    }
}

/// Inline 13×13 colour matrix for `.grid2D` tunes. Rendered below
/// the chip's swatch row when the chip is expanded — same
/// in-place expansion model as the 1D bar. Click any cell to set
/// the value. Coloured exactly like the legacy `WbTuneGridView`
/// (NSColor blending of blue↔orange on X and green↔magenta on Y)
/// so the HUD's tune picker is visually continuous with the
/// menu's.
private struct TuneGridStrip: View {
    let camera: ExtCamera
    let propId: UInt32
    let prop: ExtCameraProperty
    let rangeMax: Int

    private let gridSize = 13
    private let cellSize: CGFloat = 16
    private let cellSpacing: CGFloat = 1

    var body: some View {
        let currentValue = prop.value.intValue
        VStack(spacing: cellSpacing) {
            // `dlY` follows the WbTuneGridView's draw-loop convention
            // (0 = visually top row), and `encodeGrid2D` uses the same
            // orientation — important so the cell the user clicks
            // matches the value the camera actually receives.
            ForEach(0..<gridSize, id: \.self) { dlY in
                HStack(spacing: cellSpacing) {
                    ForEach(0..<gridSize, id: \.self) { x in
                        let tX = gridFraction(x)
                        let tY = gridFraction(dlY)
                        // Direct value comparison: encode this
                        // cell's (x, dlY) into a PTP value and
                        // compare to the property's current value.
                        // Matches `WbTuneGridView.draw`'s
                        // `val == currentValue` check so the HUD's
                        // grid highlights bit-exactly the cell the
                        // menu would highlight for the same camera
                        // state.
                        let cellValue = encodeGrid2D(x: x, y: dlY, rangeMax: rangeMax)
                        let isCurrent = (cellValue == currentValue)
                        // Mark the neutral / no-tune cell at the
                        // matrix's geometric centre with a small
                        // dot so the user can find "no offset" at
                        // a glance — the centre cell renders as
                        // neutral gray, hard to distinguish from
                        // neighbouring near-gray cells otherwise.
                        let isCenter = (x == gridSize / 2 && dlY == gridSize / 2)
                        Button {
                            camera.postSet(propertyId: propId, value: UInt32(cellValue))
                        } label: {
                            TuneCellSwatch(
                                color: matrixColor(xt: tX, yt: tY),
                                size: cellSize,
                                isCurrent: isCurrent,
                                hasCenterDot: isCenter)
                        }
                        .buttonStyle(.plain)
                        // Suppress macOS keyboard-focus ring;
                        // otherwise the first interactive cell
                        // picks up a focus highlight on appearance
                        // that reads as a spurious "current cell"
                        // marker on the (0,0) corner.
                        .focusable(false)
                    }
                }
            }
        }
    }
}

/// One filled square with a white outline when it represents the
/// currently-selected value. Shared between the inline bar cells,
/// the matrix cells, and the collapsed chip swatch — the
/// `cornerRadius` argument lets the collapsed swatch pick a
/// softer rounding that matches the chip's outer corner curve,
/// while the matrix/bar cells stay tightly rounded so the grid
/// reads as a continuous colour field. `hasCenterDot` adds a
/// small dot at the cell's centre — used to mark the matrix's
/// neutral (no-tune) cell so the user can find it at a glance.
private struct TuneCellSwatch: View {
    let color: Color
    let size: CGFloat
    let isCurrent: Bool
    let cornerRadius: CGFloat
    let hasCenterDot: Bool

    init(color: Color, size: CGFloat, isCurrent: Bool,
         cornerRadius: CGFloat = 1.5, hasCenterDot: Bool = false) {
        self.color = color
        self.size = size
        self.isCurrent = isCurrent
        self.cornerRadius = cornerRadius
        self.hasCenterDot = hasCenterDot
    }

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(color)
            .frame(width: size, height: size)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(isCurrent ? Color.white : Color.clear,
                            lineWidth: 1.5))
            .overlay(
                Group {
                    if hasCenterDot {
                        Circle()
                            .fill(Color.black.opacity(0.55))
                            .frame(width: max(2, size * 0.22),
                                   height: max(2, size * 0.22))
                    }
                })
            .contentShape(Rectangle())
    }
}

// MARK: - Tune helpers (colour, encoding)

/// File-local aliases for the WB-tune grid encoding so the existing
/// call sites in this file keep their short names. The real
/// implementations live in `CameraModel.swift` and are shared
/// with the agent's NSView pickers.
private func decodeGrid2D(value: Int, rangeMax: Int) -> (x: Int, y: Int) {
    decodeWbTuneGrid(value: value, rangeMax: rangeMax)
}
private func encodeGrid2D(x: Int, y: Int, rangeMax: Int) -> Int {
    encodeWbTuneGrid(x: x, y: y, rangeMax: rangeMax)
}
private func gridFraction(_ idx: Int) -> Double { wbTuneGridFraction(idx) }

/// Colour used in the 2D grid swatches. Bilinear blend of four
/// corner colours sized so the matrix centre — which represents
/// "no fine-tune offset" — is exact neutral gray `(0.5, 0.5, 0.5)`:
///
///   • X axis: `blue (0,0,1)` ↔ `yellow (1,1,0)` — true RGB
///     complements, so they average to gray. Visually still reads
///     as the amber↔blue temperature axis cameras use (yellow at
///     the warm end, blue at the cool end).
///   • Y axis: `green (0,1,0)` ↔ `magenta (1,0,1)` — already
///     complements.
///
/// Corner colours after the per-axis 50/50 blends:
///
///   • TL `(xt=0, yt=0)`: blue+green   = (0.0, 0.5, 0.5)
///   • TR `(xt=1, yt=0)`: yellow+green = (0.5, 1.0, 0.0)
///   • BL `(xt=0, yt=1)`: blue+magenta = (0.5, 0.0, 1.0)
///   • BR `(xt=1, yt=1)`: yellow+magenta = (1.0, 0.5, 0.5)
///   • Centre = average = (0.5, 0.5, 0.5) ✓
///
/// Direct sRGB linear interpolation (rather than `NSColor.blended`)
/// because `NSColor.blended` blends in the source's colour space
/// and applies gamma correction along the way, which shifts the
/// nominal `(0.5, 0.5, 0.5)` blend off-gray when rendered.
/// Computing the interpolation here in straight RGB and handing
/// SwiftUI's `Color(red:green:blue:)` (sRGB by default) the
/// finished values keeps the centre cell perceptually neutral.
private func matrixColor(xt: Double, yt: Double) -> Color {
    let tl: (Double, Double, Double) = (0.0, 0.5, 0.5)
    let tr: (Double, Double, Double) = (0.5, 1.0, 0.0)
    let bl: (Double, Double, Double) = (0.5, 0.0, 1.0)
    let br: (Double, Double, Double) = (1.0, 0.5, 0.5)
    let top = lerpRGB(tl, tr, t: xt)
    let bot = lerpRGB(bl, br, t: xt)
    let mid = lerpRGB(top, bot, t: yt)
    return Color(red: mid.0, green: mid.1, blue: mid.2)
}

/// Cell colour for fraction `t` along a 1D tune bar's axis.
/// Delegates to `TuneBarAxis.color(t:)` (in CameraModel.swift) so
/// menu and HUD render the same gradient. Centre `t = 0.5` lands
/// on exact neutral gray for both axes because each picks RGB-
/// complementary endpoints.
private func axisColor(axis: TuneBarAxis, t: Double) -> Color {
    let rgb = axis.color(t: t)
    return Color(red: rgb.0, green: rgb.1, blue: rgb.2)
}

/// Component-wise linear interpolation between two RGB triplets.
/// Kept as a tuple-of-Double helper rather than wrapping in a
/// struct so the per-cell colour computation in the matrix bilinear
/// blend stays a one-liner.
private func lerpRGB(_ a: (Double, Double, Double),
                     _ b: (Double, Double, Double),
                     t: Double)
    -> (Double, Double, Double) {
    (a.0 + (b.0 - a.0) * t,
     a.1 + (b.1 - a.1) * t,
     a.2 + (b.2 - a.2) * t)
}

// MARK: - Color-temperature chip + Planckian-locus picker

/// Chip for Kelvin-valued properties (Nikon 0xD01E, Sony 0xD20F).
/// Collapsed: a label + the current temperature text (e.g.
/// "CT  5500K"). Expanded: a small CIE-style colour diagram with
/// the Planckian locus drawn through it; dragging along the locus
/// updates the camera's WB Kelvin to the matched point's
/// temperature. Same chip lifecycle (expand on outer tap,
/// collapse on hover-out) as the tune chips.
struct ColorTemperatureChip: View {
    let label: String
    let propId: UInt32
    let prop: ExtCameraProperty
    let onSelect: (Int) -> Void
    @Binding var expandedPropId: UInt32?

    @State private var pendingCollapse: DispatchWorkItem?
    private let hoverOutCollapseDelay: TimeInterval = 0.15
    private let chipHeight: CGFloat = 18

    var body: some View {
        let isExpanded = (expandedPropId == propId)
        Group {
            if isExpanded {
                // Default Kelvin range when the property descriptor
                // doesn't supply one — covers the common camera
                // span (tungsten 2500K → daylight-bluesky 10000K).
                // Real cameras typically report 2500..10000 with
                // 100K steps for 0xD01E and similar for 0xD20F.
                let rMin = prop.rangeMin?.intValue ?? 2500
                let rMax = prop.rangeMax?.intValue ?? 10000
                let step = max(1, prop.rangeStep?.intValue ?? 100)
                PlanckianLocusView(
                    rangeMin: rMin, rangeMax: rMax, step: step,
                    currentKelvin: prop.value.intValue,
                    onSelect: onSelect
                )
            } else {
                HStack(spacing: ChipLabel.gap) {
                    ChipLabel(text: label, height: chipHeight)
                    Text("\(prop.value.intValue)K")
                        .font(.callout.monospacedDigit().bold())
                        .foregroundStyle(.primary)
                        .frame(height: chipHeight)
                }
                .allowsHitTesting(false)
            }
        }
        .padding(.horizontal, isExpanded ? 8 : 6)
        .padding(.vertical, isExpanded ? 8 : 3)
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            if expandedPropId != propId {
                expandedPropId = propId
            }
        }
        .animation(.easeInOut(duration: 0.22), value: isExpanded)
        .onHover { hovering in
            pendingCollapse?.cancel()
            pendingCollapse = nil
            if hovering { return }
            guard expandedPropId == propId else { return }
            let task = DispatchWorkItem {
                if expandedPropId == propId { expandedPropId = nil }
            }
            pendingCollapse = task
            DispatchQueue.main.asyncAfter(
                deadline: .now() + hoverOutCollapseDelay, execute: task)
        }
    }
}

// MARK: - Planckian locus geometry + colour
//
// `planckianChromaticity(kelvin:)` and `chromaticityRGB(x:, y:)`
// have moved to the shared `CameraModel.swift` so the agent's
// NSView-based menu picker can use the same math. Tuple-returning
// pure functions, no SwiftUI dependency. See CameraModel for the
// implementations + rationale comments.

/// CIE-style picker for camera WB color temperature. Shows the
/// Planckian locus drawn through a chromaticity-coloured area;
/// dragging along the curve maps the cursor position to a Kelvin
/// value and posts it to the camera.
///
/// Implementation notes:
///   • The locus is sampled at every available step in the
///     property's range (`rangeMin … rangeMax` in `step`-K
///     increments) so the user can pick any value the camera
///     actually supports — no extra rounding needed.
///   • Each sample maps to a `(view-x, view-y)` position via the
///     fitted Planckian polynomial; we use the chromaticity
///     extents of the sampled range to fill the view.
///   • Drag location → nearest sample's CT. Dragging shows the
///     proposed CT live via `proposedKelvin`; on drag-end we
///     post the value to the camera (which round-trips back
///     through `prop.value` and the marker re-anchors).
private struct PlanckianLocusView: View {
    let rangeMin: Int
    let rangeMax: Int
    let step: Int
    let currentKelvin: Int
    let onSelect: (Int) -> Void

    /// Live CT during drag — what the marker shows while the
    /// user's finger is down. Held set on drag-end too, so the
    /// marker doesn't briefly snap back to `currentKelvin` (which
    /// is still the camera's *previous* value at that point —
    /// `postSet` round-trips through the extension and only
    /// reflects back over the next state publish). Cleared by
    /// `.onChange(of: currentKelvin)` once the camera echoes
    /// back the new value.
    @State private var proposedKelvin: Int? = nil

    /// Debounce timer used to fire `onSelect` while the user is
    /// still dragging. Without this the camera would only learn
    /// the new CT on drag-end; with it the value updates roughly
    /// 150 ms after the user pauses, so a slow drag through the
    /// locus continuously tracks the live preview instead of
    /// jumping at the end.
    @State private var dragPostTask: DispatchWorkItem? = nil
    private let dragPostDelay: TimeInterval = 0.15

    /// View dimensions. Wide enough that the locus has visible
    /// curvature, short enough that the chip doesn't dominate
    /// the preview.
    private let viewWidth: CGFloat = 220
    private let viewHeight: CGFloat = 110

    /// Inset around the chromaticity-fill area so the locus
    /// endpoints and marker have room from the chip's rounded
    /// corner / outline without clipping.
    private let inset: CGFloat = 14

    private var geometry: PlanckianLocusGeometry {
        PlanckianLocusGeometry(rangeMin: rangeMin, rangeMax: rangeMax, step: step)
    }

    /// Cached chromaticity-fill image. Computed once per geometry
    /// (range + step + view-size + inset) and re-used by SwiftUI's
    /// `Image(decorative:scale:)` — far cheaper than the per-frame
    /// Canvas pixel loop we used before.
    @State private var chromaticityImage: CGImage?

    /// Re-render the chromaticity-fill image when geometry inputs
    /// change. Sized to match the rendered view so the bitmap
    /// fills at 1:1 point density.
    private func ensureChromaticityImage() {
        if chromaticityImage != nil { return }
        chromaticityImage = renderChromaticityFillImage(
            geometry: geometry,
            width: Int(viewWidth), height: Int(viewHeight),
            inset: Int(inset))
    }

    private func viewPoint(for sample: PlanckianLocusGeometry.Sample,
                           geom: PlanckianLocusGeometry) -> CGPoint {
        geom.viewPoint(for: sample, viewWidth: viewWidth,
                       viewHeight: viewHeight, inset: inset)
    }

    /// Reset the debounce timer to fire `onSelect(kelvin)` after
    /// `dragPostDelay` of quiet. Replaces any in-flight task so a
    /// fast drag through several samples coalesces to one post
    /// per pause, rather than spamming the camera with a SET
    /// every drag-frame.
    private func scheduleDragPost(kelvin: Int) {
        dragPostTask?.cancel()
        let task = DispatchWorkItem { onSelect(kelvin) }
        dragPostTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + dragPostDelay,
                                      execute: task)
    }

    private var displayedKelvin: Int { proposedKelvin ?? currentKelvin }

    var body: some View {
        let geom = geometry
        ZStack {
            chromaticityBackground
            // Locus drawn as a single subtle white polyline. We
            // used to paint each segment with its own
            // chromaticity colour, but that made the cool / blue
            // end of the curve much dimmer than the warm end
            // (saturated blue has low perceived luminance) so it
            // read as a dark band — confusing next to the bright
            // chromaticity-fill background. Letting the
            // background carry the colour information and using
            // the stroke as a pure shape cue reads cleaner.
            locusPath(geom: geom)
            marker(geom: geom)
            readout
        }
        .frame(width: viewWidth, height: viewHeight)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onAppear { ensureChromaticityImage() }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if let nearest = geom.closestSample(
                        to: value.location, viewWidth: viewWidth,
                        viewHeight: viewHeight, inset: inset) {
                        proposedKelvin = nearest.kelvin
                        scheduleDragPost(kelvin: nearest.kelvin)
                    }
                }
                .onEnded { value in
                    if let nearest = geom.closestSample(
                        to: value.location, viewWidth: viewWidth,
                        viewHeight: viewHeight, inset: inset) {
                        // Cancel any pending debounced post and
                        // send the final value immediately so
                        // there's no 150 ms tail after the user
                        // lets go.
                        dragPostTask?.cancel()
                        dragPostTask = nil
                        onSelect(nearest.kelvin)
                        // Keep `proposedKelvin` set so the marker
                        // stays where the user dropped it even
                        // though `currentKelvin` (= prop.value)
                        // still holds the OLD value for the time
                        // it takes the camera to round-trip.
                        // `.onChange(of: currentKelvin)` below
                        // clears it once the new value reflects
                        // back.
                        proposedKelvin = nearest.kelvin
                    }
                }
        )
        .onChange(of: currentKelvin) { newValue in
            // Camera echoed back the value we proposed during the
            // last drag — release the local hold so subsequent
            // dial-turns on the camera body or menu-driven
            // changes track normally.
            if let proposed = proposedKelvin, proposed == newValue {
                proposedKelvin = nil
            }
        }
    }

    // MARK: Layers

    /// CIE-style chromaticity field around the Planckian locus.
    /// Renders a pre-computed CGImage produced once by the shared
    /// `renderChromaticityFillImage` helper in CameraModel.swift —
    /// far cheaper than the per-cell Canvas loop we used before,
    /// and bit-exact with the agent-menu picker that calls the
    /// same helper.
    @ViewBuilder
    private var chromaticityBackground: some View {
        if let cg = chromaticityImage {
            Image(decorative: cg, scale: 1.0)
                .resizable()
                .frame(width: viewWidth, height: viewHeight)
        } else {
            Color.black
                .frame(width: viewWidth, height: viewHeight)
        }
    }

    /// Subtle outline of the Planckian curve. White at low
    /// opacity reads against both bright (warm end) and dark
    /// (cool end) backgrounds without competing with the
    /// chromaticity colours.
    @ViewBuilder
    private func locusPath(geom: PlanckianLocusGeometry) -> some View {
        if geom.samples.count >= 2 {
            Path { p in
                p.move(to: viewPoint(for: geom.samples.first!, geom: geom))
                for s in geom.samples.dropFirst() {
                    p.addLine(to: viewPoint(for: s, geom: geom))
                }
            }
            .stroke(Color.white.opacity(0.7),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            // Subtle drop shadow so the curve lifts off the
            // chromaticity field on both bright (warm-end) and
            // saturated (cool-end) backgrounds, without needing
            // to crank the stroke opacity or thickness.
            .shadow(color: .black.opacity(0.45), radius: 1.5, y: 0.5)
        }
    }

    @ViewBuilder
    private func marker(geom: PlanckianLocusGeometry) -> some View {
        let target = displayedKelvin
        // Pick the sample whose Kelvin is closest to the displayed
        // value, in case the property's step doesn't divide
        // `displayedKelvin` evenly (rare, but possible if the
        // descriptor lies about its step).
        if let current = geom.samples.min(by: {
            abs($0.kelvin - target) < abs($1.kelvin - target)
        }) {
            Circle()
                .fill(Color.white)
                .frame(width: 10, height: 10)
                .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1))
                .shadow(color: .black.opacity(0.4), radius: 2)
                .position(viewPoint(for: current, geom: geom))
                .allowsHitTesting(false)
        }
    }

    private var readout: some View {
        // Anchored at the top so the readout sits where the
        // chip's label + value pair would be in the collapsed
        // state — a chip that expands to the diagram doesn't
        // appear to move its primary readout around.
        Text("\(displayedKelvin)K")
            .font(.caption.bold().monospacedDigit())
            .foregroundStyle(.primary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.ultraThinMaterial, in: Capsule())
            .position(x: viewWidth / 2, y: 12)
            .allowsHitTesting(false)
    }
}

// MARK: - Autofocus trigger chip

/// Press-and-hold chip that drives autofocus as if the user were
/// half-pressing the camera's shutter button. Press fires
/// `postAutofocusTrigger` (Canon: `AfCancel` → `DoAf`), release
/// fires `postAutofocusCancel` after a short settle delay so the
/// body has time to actually drive the AF motor before being told
/// to release the half-press. Without that release Canon R-bodies
/// leave the shutter latched, which blocks every subsequent
/// `SetPropValueEx` (returns `0x2019 DeviceBusy`) and prevents the
/// LV pipeline from cleanly restarting.
private struct AutofocusTriggerChip: View {
    let camera: ExtCamera

    /// True while the user has the chip pressed. Used both for
    /// the pressed-state highlight and to make the press → release
    /// gesture idempotent (so a re-entrant DragGesture.onChanged
    /// doesn't fire `postAutofocusTrigger` again).
    @State private var isPressed: Bool = false
    /// Time before the cancel is posted after the user releases.
    /// Long enough that the body has driven the AF motor to its
    /// new target — 250 ms covers a typical AF-S cycle. Tuned by
    /// hand on an EOS R7; values < 100 ms leave the focus
    /// half-completed on snappier lenses.
    private let releaseSettle: TimeInterval = 0.25

    /// Match `ChipPill.chipHeight` so the chip lines up
    /// vertically with the rest of the row.
    private let chipHeight: CGFloat = 18

    var body: some View {
        Image(systemName: "viewfinder")
            .font(.callout.bold())
            .foregroundStyle(.primary)
            .opacity(isPressed ? 0.5 : 1.0)
            .frame(height: chipHeight)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                isPressed
                    ? AnyShapeStyle(Color.white.opacity(0.25))
                    : AnyShapeStyle(.ultraThinMaterial),
                in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
            .animation(.easeOut(duration: 0.18), value: isPressed)
            // DragGesture(minimumDistance: 0) gives us press-down /
            // release events on a non-button view — SwiftUI's
            // regular `Button` only fires `action` on the up edge
            // and doesn't expose a press-down hook on macOS.
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !isPressed {
                            isPressed = true
                            camera.postAutofocusTrigger()
                        }
                    }
                    .onEnded { _ in
                        isPressed = false
                        // Settle delay so the body completes the
                        // AF cycle before we tell it to release.
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + releaseSettle) {
                            camera.postAutofocusCancel()
                        }
                    }
            )
    }
}
