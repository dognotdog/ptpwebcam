import Combine
import SwiftUI

/// One row of preview chips for a UVC camera, styled like the PTP chips in `PreviewHud`.
///
/// As with PTP cameras, the chips cover exposure, focus and white balance. The
/// agent's menu has the remaining image settings.
struct UvcChipRow: View {
    @ObservedObject var camera: UvcCamera
    let edge: VerticalEdge
    let visible: Bool
    @Binding var expandedPropId: UInt32?

    private static let top: [UvcControl] = [.focusAuto, .focus, .whiteBalanceAuto, .whiteBalanceTemperature]
    private static let bottom: [UvcControl] = [.exposureTime, .aperture, .gain, .brightness, .exposureMode]

    var body: some View {
        let controls = (edge == .top ? Self.top : Self.bottom).filter { camera.states[$0] != nil }
        // Chips that open into a taller view grow away from the window's edge.
        HStack(alignment: edge == .top ? .top : .bottom, spacing: 6) {
            ForEach(Array(controls.enumerated()), id: \.element) { index, control in
                chip(for: control)
                    .modifier(ChipSlideIn(visible: visible,
                                          index: index,
                                          edge: edge,
                                          distance: PreviewHud.chipSlideDistance,
                                          stagger: PreviewHud.chipSlideStagger,
                                          duration: PreviewHud.chipSlideDuration))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: expandedPropId)
    }

    @ViewBuilder
    private func chip(for control: UvcControl) -> some View {
        if let state = camera.states[control] {
            let id = Self.chipId(control)
            let values = camera.listedValues(of: control)
            let isAdjustable = camera.isAdjustable(control)
            let property = ExtCameraProperty(
                propertyId: id, dataType: 0, writable: isAdjustable,
                value: NSNumber(value: state.value),
                enumValues: values?.map { NSNumber(value: $0) },
                rangeMin: state.range.map { NSNumber(value: $0.lowerBound) },
                rangeMax: state.range.map { NSNumber(value: $0.upperBound) },
                // One kelvin steps would only make the picker's curve slow to draw.
                rangeStep: NSNumber(value: control == .whiteBalanceTemperature ? max(state.step, 50) : state.step))

            if control == .whiteBalanceTemperature, isAdjustable, state.range != nil {
                ColorTemperatureChip(label: Self.label(control), propId: id, prop: property,
                                     onSelect: { camera.set(control, to: $0) },
                                     expandedPropId: $expandedPropId)
            } else if values == nil, isAdjustable, state.range != nil {
                UvcSliderChip(camera: camera, control: control, label: Self.label(control),
                              edge: edge, propId: id, expandedPropId: $expandedPropId)
            } else {
                ChipPill(label: Self.label(control), propId: id, prop: property,
                         format: { Self.format($0.intValue, control, camera) },
                         onSelect: { camera.set(control, to: $0.intValue) },
                         expandedPropId: $expandedPropId)
            }
        }
    }

    /// Tells the chips apart. Not a PTP property ID.
    private static func chipId(_ control: UvcControl) -> UInt32 {
        UInt32(UvcControl.allCases.firstIndex(of: control)!)
    }

    /// Short labels, matching those of the PTP chips where there is an equivalent.
    private static func label(_ control: UvcControl) -> String {
        switch control {
        case .focusAuto:               return "AF"
        case .whiteBalanceAuto:        return "WB"
        case .whiteBalanceTemperature: return "CT"
        case .exposureTime:            return "S"
        case .aperture:                return "A"
        case .exposureMode:            return "M"
        default:                       return control.spec.name
        }
    }

    private static func format(_ value: Int, _ control: UvcControl, _ camera: UvcCamera) -> String {
        switch control {
        case .focusAuto, .whiteBalanceAuto: return value == 0 ? "Manual" : "Auto"
        case .whiteBalanceTemperature:      return "\(value.formatted())K"  // as in ColorTemperatureChip
        default:                            return camera.format(value, for: control)
        }
    }
}

/// A chip for a numeric control. It opens to show a slider next to its value row,
/// on the side facing the picture: in the top row that keeps the slider out of the
/// title bar, where a drag would move the window.
private struct UvcSliderChip: View {
    @ObservedObject var camera: UvcCamera
    let control: UvcControl
    let label: String
    let edge: VerticalEdge
    let propId: UInt32
    @Binding var expandedPropId: UInt32?

    /// The slider position while the user is changing it, until the camera's reply arrives.
    @State private var draggedPosition: Double?
    @State private var isDragging = false
    @State private var isHovering = false
    @State private var pendingCommit: DispatchWorkItem?
    @State private var pendingCollapse: DispatchWorkItem?

    private let chipHeight: CGFloat = 18
    private let hoverOutCollapseDelay: TimeInterval = 0.15
    private let commitDelay: TimeInterval = 0.15

    var body: some View {
        let isExpanded = expandedPropId == propId
        VStack(spacing: 4) {
            if isExpanded, edge == .bottom { slider }
            HStack(spacing: 3) {
                Text(label)
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(.primary)
                    .opacity(0.6)
                Text(camera.format(displayedValue, for: control))
                    .font(.callout.monospacedDigit().bold())
                    .foregroundStyle(.primary)
            }
            .fixedSize()
            .frame(height: chipHeight)
            if isExpanded, edge == .top { slider }
        }
        .padding(.horizontal, isExpanded ? 10 : 6)
        .padding(.vertical, isExpanded ? 6 : 3)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.30), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { expandedPropId = propId }
        .animation(.easeInOut(duration: 0.22), value: isExpanded)
        .onHover { hovering in
            isHovering = hovering
            collapseIfLeft()
        }
        .onReceive(camera.$states.dropFirst()) { _ in
            if !isDragging, pendingCommit == nil { draggedPosition = nil }
        }
    }

    private var slider: some View {
        Slider(value: Binding(get: { position }, set: move), in: 0...1) { editing in
            isDragging = editing
            collapseIfLeft()
        }
        .controlSize(.small)
        .frame(width: 180)
        .accessibilityLabel(control.spec.name)
        .accessibilityValue(camera.format(displayedValue, for: control))
    }

    private var currentValue: Int { camera.states[control]?.value ?? 0 }

    private var position: Double {
        draggedPosition ?? camera.sliderPosition(of: currentValue, for: control) ?? 0
    }

    private var displayedValue: Int {
        draggedPosition.flatMap { camera.value(atSliderPosition: $0, for: control) } ?? currentValue
    }

    /// Shows the new value at once and sends it when the slider rests.
    private func move(to position: Double) {
        draggedPosition = position
        pendingCommit?.cancel()
        let commit = DispatchWorkItem {
            pendingCommit = nil
            if let value = camera.value(atSliderPosition: position, for: control) {
                camera.set(control, to: value)
            }
        }
        pendingCommit = commit
        DispatchQueue.main.asyncAfter(deadline: .now() + commitDelay, execute: commit)
    }

    /// Closes the chip once the pointer has left it, but not in the middle of a drag.
    private func collapseIfLeft() {
        pendingCollapse?.cancel()
        pendingCollapse = nil
        guard !isHovering, !isDragging, expandedPropId == propId else { return }
        let collapse = DispatchWorkItem {
            if expandedPropId == propId { expandedPropId = nil }
        }
        pendingCollapse = collapse
        DispatchQueue.main.asyncAfter(deadline: .now() + hoverOutCollapseDelay, execute: collapse)
    }
}
