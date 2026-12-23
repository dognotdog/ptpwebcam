import Cocoa

/// The status-menu entry of one UVC camera: its name, with a submenu of its controls.
///
/// The items are built once and updated in place, so new values can be shown
/// while the menu is open.
final class UvcCameraMenu: NSObject, NSMenuDelegate {
    let camera: UvcCamera
    let item: NSMenuItem

    /// Numeric controls with at most this many values are a list; others get a slider.
    private static let maxListedValues = 16

    private let controls: [UvcControl]
    private var controlItems: [UvcControl: NSMenuItem] = [:]
    private var sliders: [UvcControl: NSSlider] = [:]
    private var pendingSliderCommits: [UvcControl: Timer] = [:]

    init(camera: UvcCamera, title: String) {
        self.camera = camera
        item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        controls = UvcControl.allCases.filter { camera.states[$0] != nil }
        super.init()

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        let previewItem = NSMenuItem(title: "Preview Video Stream…", action: #selector(showPreview(_:)), keyEquivalent: "")
        previewItem.target = self
        menu.addItem(previewItem)
        menu.addItem(.separator())
        for (index, control) in controls.enumerated() {
            let controlItem = NSMenuItem(title: control.spec.name, action: nil, keyEquivalent: "")
            controlItem.submenu = makeSubmenu(for: control, tag: index)
            controlItems[control] = controlItem
            menu.addItem(controlItem)
        }
        item.submenu = menu
        updateItems()
        camera.onUpdate = { [weak self] in self?.updateItems() }
    }

    // MARK: NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        camera.refresh()
    }

    // MARK: Building

    private func makeSubmenu(for control: UvcControl, tag: Int) -> NSMenu? {
        guard let state = camera.states[control], state.isWritable else { return nil }
        let menu = NSMenu()

        if let values = listedValues(of: control, state) {
            for value in values {
                let valueItem = NSMenuItem(title: Self.format(value, control, camera),
                                           action: #selector(valueChosen(_:)), keyEquivalent: "")
                valueItem.target = self
                valueItem.tag = tag
                valueItem.representedObject = value
                menu.addItem(valueItem)
            }
        } else if state.range != nil {
            let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: self, action: #selector(sliderMoved(_:)))
            slider.frame = NSRect(x: 14, y: 4, width: 200, height: 20)
            slider.isContinuous = true
            slider.tag = tag
            slider.setAccessibilityLabel(control.spec.name)
            sliders[control] = slider

            let view = NSView(frame: NSRect(x: 0, y: 0, width: 228, height: 28))
            view.addSubview(slider)
            let sliderItem = NSMenuItem()
            sliderItem.view = view
            menu.addItem(sliderItem)
        }
        return menu.items.isEmpty ? nil : menu
    }

    /// The values to offer as a list, or nil if the control should be a slider.
    private func listedValues(of control: UvcControl, _ state: UvcControlState) -> [Int]? {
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

    // MARK: Updating

    private func updateItems() {
        for control in controls {
            guard let item = controlItems[control], let state = camera.states[control] else { continue }
            // Leave a slider alone while its new value is still to be sent.
            if pendingSliderCommits[control] == nil {
                item.title = Self.title(control, state.value, camera)
                if let slider = sliders[control], let range = state.range {
                    slider.doubleValue = Self.sliderPosition(of: state.value, in: range, control)
                }
            }
            item.isEnabled = camera.isAdjustable(control) && item.submenu != nil
            for valueItem in item.submenu?.items ?? [] {
                if let value = valueItem.representedObject as? Int {
                    valueItem.state = value == state.value ? .on : .off
                }
            }
        }
    }

    private static func title(_ control: UvcControl, _ value: Int, _ camera: UvcCamera) -> String {
        "\(control.spec.name): \(format(value, control, camera))"
    }

    static func format(_ value: Int, _ control: UvcControl, _ camera: UvcCamera) -> String {
        switch control {
        case .exposureMode where value == 8 && camera.states[.aperture] == nil:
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

    // MARK: Actions

    /// Asks the host app, which has camera access, to open its preview window.
    @objc private func showPreview(_ sender: NSMenuItem) {
        var url = URLComponents()
        url.scheme = "ptpwebcam"
        url.host = "preview"
        url.queryItems = [URLQueryItem(name: "name", value: camera.name),
                          URLQueryItem(name: "uvc", value: String(camera.captureId, radix: 16))]
        if let url = url.url { NSWorkspace.shared.open(url) }
    }

    @objc private func valueChosen(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Int else { return }
        camera.set(controls[sender.tag], to: value)
    }

    @objc private func sliderMoved(_ sender: NSSlider) {
        let control = controls[sender.tag]
        guard let state = camera.states[control], let range = state.range else { return }
        let value = Self.value(at: sender.doubleValue, in: range, step: state.step, control)
        controlItems[control]?.title = Self.title(control, value, camera)

        // Send the value once the slider rests. `.common` lets the timer fire while the menu is open.
        pendingSliderCommits[control]?.invalidate()
        let timer = Timer(timeInterval: 0.15, repeats: false) { [weak self] _ in
            self?.pendingSliderCommits[control] = nil
            self?.camera.set(control, to: value)
        }
        RunLoop.main.add(timer, forMode: .common)
        pendingSliderCommits[control] = timer
    }

    // MARK: Slider scale

    /// Exposure times span several orders of magnitude, so their slider is logarithmic.
    private static func isLogarithmic(_ control: UvcControl, _ range: ClosedRange<Int>) -> Bool {
        control == .exposureTime && range.lowerBound > 0
    }

    static func sliderPosition(of value: Int, in range: ClosedRange<Int>, _ control: UvcControl) -> Double {
        let value = Double(min(max(value, range.lowerBound), range.upperBound))
        let low = Double(range.lowerBound), high = Double(range.upperBound)
        return isLogarithmic(control, range) ? log(value / low) / log(high / low) : (value - low) / (high - low)
    }

    static func value(at position: Double, in range: ClosedRange<Int>, step: Int, _ control: UvcControl) -> Int {
        let low = Double(range.lowerBound), high = Double(range.upperBound)
        let exact = isLogarithmic(control, range) ? low * pow(high / low, position) : low + position * (high - low)
        let steps = Int(((exact - low) / Double(step)).rounded())
        return min(range.lowerBound + steps * step, range.upperBound)
    }
}
