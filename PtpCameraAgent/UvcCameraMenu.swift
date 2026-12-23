import Cocoa
import Combine

/// The status-menu entry of one UVC camera: its name, with a submenu of its controls.
///
/// The items are built once and updated in place, so new values can be shown
/// while the menu is open.
final class UvcCameraMenu: NSObject, NSMenuDelegate {
    let camera: UvcCamera
    let item: NSMenuItem

    private let controls: [UvcControl]
    private var controlItems: [UvcControl: NSMenuItem] = [:]
    private var sliders: [UvcControl: NSSlider] = [:]
    private var pendingSliderCommits: [UvcControl: Timer] = [:]
    private var statesSubscription: AnyCancellable?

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
        // `$states` fires before the property changes, so take the next turn of the main queue.
        statesSubscription = camera.$states.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateItems() }
    }

    // MARK: NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        camera.refresh()
    }

    // MARK: Building

    private func makeSubmenu(for control: UvcControl, tag: Int) -> NSMenu? {
        guard let state = camera.states[control], state.isWritable else { return nil }
        let menu = NSMenu()

        if let values = camera.listedValues(of: control) {
            for value in values {
                let valueItem = NSMenuItem(title: camera.format(value, for: control),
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

    // MARK: Updating

    private func updateItems() {
        for control in controls {
            guard let item = controlItems[control], let state = camera.states[control] else { continue }
            // Leave a slider alone while its new value is still to be sent.
            if pendingSliderCommits[control] == nil {
                item.title = title(control, state.value)
                if let slider = sliders[control], let position = camera.sliderPosition(of: state.value, for: control) {
                    slider.doubleValue = position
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

    private func title(_ control: UvcControl, _ value: Int) -> String {
        "\(control.spec.name): \(camera.format(value, for: control))"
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
        guard let value = camera.value(atSliderPosition: sender.doubleValue, for: control) else { return }
        controlItems[control]?.title = title(control, value)

        // Send the value once the slider rests. `.common` lets the timer fire while the menu is open.
        pendingSliderCommits[control]?.invalidate()
        let timer = Timer(timeInterval: 0.15, repeats: false) { [weak self] _ in
            self?.pendingSliderCommits[control] = nil
            self?.camera.set(control, to: value)
        }
        RunLoop.main.add(timer, forMode: .common)
        pendingSliderCommits[control] = timer
    }
}
