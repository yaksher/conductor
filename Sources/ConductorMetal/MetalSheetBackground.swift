import AppKit

/// Keep the sheet's fixed chrome in the same coordinate space as the controls.
/// Only the document inside the middle viewport scrolls.
@MainActor final class MetalSheetBackground: NSView, MetalChromeDrawing {
    override var isFlipped: Bool { true }
    var footerHeight: CGFloat = 0

    func paintChrome(_ canvas: Canvas, in rect: CGRect) {
        let header = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 66)
        let footer = CGRect(x: rect.minX, y: rect.maxY - footerHeight, width: rect.width, height: footerHeight)
        canvas.box(header, .panel)
        canvas.box(CGRect(x: header.minX, y: header.maxY - 1, width: header.width, height: 1), line)
        canvas.box(CGRect(x: header.minX + 24, y: header.minY + 16, width: 34, height: 34), .brandSurface, 9)
        canvas.box(footer, .panel)
        canvas.box(CGRect(x: footer.minX, y: footer.minY, width: footer.width, height: 1), line)
    }
}

/// AppKit owns locale-specific component editing, selection and validation.
/// Route the Metal stepper through the same selected-component arrow handling.
@MainActor final class MetalSheetDateRow: NSView, MetalChromeDrawing {
    let input = NSDatePicker()
    private let stepper = MetalStepper()

    init(width: CGFloat, value: Date) {
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 30))
        input.datePickerStyle = .textField
        input.datePickerElements = [.yearMonthDay, .hourMinute]
        input.dateValue = value
        input.isBezeled = false
        input.isBordered = false
        input.drawsBackground = false
        input.textColor = ink.native
        input.sizeToFit()
        input.frame = CGRect(x: 9, y: floor((bounds.height - input.frame.height) / 2),
                             width: width - 46, height: input.frame.height)
        addSubview(input)
        stepper.minValue = -1
        stepper.maxValue = 1
        stepper.integerValue = 0
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(step)
        stepper.frame = CGRect(x: width - 24, y: 2, width: 24, height: 26)
        stepper.setAccessibilityLabel("Adjust selected date or time")
        addSubview(stepper)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func step() {
        let up = stepper.integerValue > 0
        stepper.integerValue = 0
        let arrow = up ? "\u{f700}" : "\u{f701}"
        guard let window, window.makeFirstResponder(input),
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: arrow, charactersIgnoringModifiers: arrow,
                                           isARepeat: false, keyCode: up ? 126 : 125) else { return }
        input.keyDown(with: event)
    }

    func paintChrome(_ canvas: Canvas, in rect: CGRect) {
        let field = CGRect(x: rect.minX, y: rect.minY, width: rect.width - 30, height: rect.height)
        canvas.box(field, window?.firstResponder === input ? accent : .border, 7)
        canvas.box(field.insetBy(dx: 1, dy: 1), .background, 6)
    }
}
