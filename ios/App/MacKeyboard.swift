import SwiftUI
import UIKit

struct MacKey {
    enum Action: Equatable {
        case key(UInt16)
        case modifier(MacModifier)
        case symbols
    }

    let label: String
    let shifted: String?
    let action: Action
    var width: CGFloat = 1

    init(_ label: String, _ code: UInt16, shift: String? = nil, width: CGFloat = 1) {
        self.label = label
        shifted = shift
        action = .key(code)
        self.width = width
    }

    init(_ modifier: MacModifier, width: CGFloat) {
        label = modifier.symbol
        shifted = nil
        action = .modifier(modifier)
        self.width = width
    }

    private init(symbolsWidth: CGFloat) {
        label = "#+="
        shifted = nil
        action = .symbols
        width = symbolsWidth
    }

    var repeats: Bool {
        guard case .key(let code) = action else { return false }
        return ![53, 48, 36].contains(code)  // not esc, tab or return
    }

    // US layout key codes.
    private static func letters(_ row: String) -> [MacKey] {
        row.map { MacKey(String($0), letterCodes[$0]!, shift: String($0).uppercased()) }
    }

    private static let letterCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    ]
    private static let digits = [
        MacKey("1", 18, shift: "!"), MacKey("2", 19, shift: "@"), MacKey("3", 20, shift: "#"), MacKey("4", 21, shift: "$"),
        MacKey("5", 23, shift: "%"), MacKey("6", 22, shift: "^"), MacKey("7", 26, shift: "&"), MacKey("8", 28, shift: "*"),
        MacKey("9", 25, shift: "("), MacKey("0", 29, shift: ")"),
    ]
    private static let grave = MacKey("`", 50, shift: "~"), minus = MacKey("-", 27, shift: "_"), equal = MacKey("=", 24, shift: "+")
    private static let open = MacKey("[", 33, shift: "{"), close = MacKey("]", 30, shift: "}"), backslash = MacKey("\\", 42, shift: "|")
    private static let semicolon = MacKey(";", 41, shift: ":"), quote = MacKey("'", 39, shift: "\"")
    private static let punctuation = [MacKey(",", 43, shift: "<"), MacKey(".", 47, shift: ">"), MacKey("/", 44, shift: "?")]
    private static let arrows = [MacKey("←", 123), MacKey("↓", 125), MacKey("↑", 126), MacKey("→", 124)]

    /// The full layout, for the wide lower half of an iPhone Duo and for landscape.
    static let wide: [[MacKey]] = [
        [MacKey("esc", 53, width: 1.2), grave] + digits + [minus, equal, MacKey("⌫", 51, width: 1.4)],
        [MacKey("tab", 48, width: 1.5)] + letters("qwertyuiop") + [open, close, backslash],
        [MacKey(.control, width: 1.8)] + letters("asdfghjkl") + [semicolon, quote, MacKey("return", 36, width: 1.9)],
        [MacKey(.shift, width: 2.2)] + letters("zxcvbnm") + punctuation + [MacKey(.shift, width: 1.5), arrows[2]],
        [MacKey(.control, width: 1.2), MacKey(.option, width: 1.2), MacKey(.command, width: 1.5), MacKey("space", 49, width: 5.4),
         MacKey(.command, width: 1.4), arrows[0], arrows[1], arrows[3]],
    ]

    /// Fewer, larger keys for a narrow iPhone. The #+= key swaps the number row for the rest.
    static func compact(symbols: Bool) -> [[MacKey]] {
        [
            symbols ? [grave, minus, equal, open, close, backslash, semicolon, quote, MacKey("home", 115), MacKey("end", 119)] : digits,
            letters("qwertyuiop"),
            letters("asdfghjkl") + [MacKey("⌫", 51, width: 1.2)],
            [MacKey(.shift, width: 1.3)] + letters("zxcvbnm") + [punctuation[0], punctuation[1], MacKey("⏎", 36, width: 1.3)],
            [MacKey(symbolsWidth: 1.3), MacKey(.control, width: 1), MacKey(.option, width: 1), MacKey(.command, width: 1.2),
             MacKey("space", 49, width: 3), punctuation[2]] + arrows,
        ]
    }

    /// The key that types `text` without Shift, so iPhone-keyboard letters can be part of a shortcut.
    static func code(for text: String) -> UInt16? {
        let text = text.lowercased()
        for key in wide.joined() where key.label == text {
            if case .key(let code) = key.action { return code }
        }
        return text == " " ? 49 : nil
    }
}

/// A Mac keyboard that sends keys the moment they're touched, repeats held keys, and lets
/// modifiers be held with one finger or tapped to stick.
final class MacKeyboardView: UIView {
    var onKey: ((UInt16, [MacModifier]) -> Void)?
    var onModifier: ((MacModifier) -> Void)?
    var latched: [MacModifier: RemoteDesktopModel.Latch] = [:] { didSet { if latched != oldValue { setNeedsDisplay() } } }

    private var rows: [[MacKey]] = []
    private var keys: [(key: MacKey, frame: CGRect)] = []
    private var showsSymbols = false
    private var pressed: [UITouch: Int] = [:]
    private var usedAsChord: Set<UITouch> = []
    private var repeatTimer: Timer?
    private var repeatTouch: UITouch?
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutKeys()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { stopRepeating() }
    }

    private func layoutKeys() {
        rows = bounds.width >= 560 ? MacKey.wide : MacKey.compact(symbols: showsSymbols)
        keys = []
        let height = bounds.height / CGFloat(rows.count)
        for (index, row) in rows.enumerated() {
            let unit = bounds.width / row.reduce(0) { $0 + $1.width }
            var x: CGFloat = 0
            for key in row {
                keys.append((key, CGRect(x: x, y: CGFloat(index) * height, width: key.width * unit, height: height)))
                x += key.width * unit
            }
        }
        accessibilityElements = keys.enumerated().map { index, item in
            let element = KeyElement(accessibilityContainer: self)
            element.accessibilityLabel = item.key.spokenLabel
            element.accessibilityTraits = .keyboardKey
            element.accessibilityFrameInContainerSpace = item.frame
            element.activate = { [weak self] in self?.send(item.key, chord: []) }
            return element
        }
        setNeedsDisplay()
    }

    private final class KeyElement: UIAccessibilityElement {
        var activate: (() -> Void)?
        override func accessibilityActivate() -> Bool {
            activate?()
            return true
        }
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let point = touch.location(in: self)
            guard let index = keys.firstIndex(where: { $0.frame.contains(point) }) else { continue }
            pressed[touch] = index
            haptic.impactOccurred(intensity: 0.6)
            let key = keys[index].key
            guard case .key = key.action else { continue }
            let holding = pressed.filter { if case .modifier = keys[$0.value].key.action { true } else { false } }
            usedAsChord.formUnion(holding.keys)
            let chord = holding.values.compactMap { index -> MacModifier? in
                if case .modifier(let modifier) = keys[index].key.action { modifier } else { nil }
            }
            send(key, chord: chord)
            if key.repeats { startRepeating(key, chord: chord, touch: touch) }
        }
        setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches, cancelled: false) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches, cancelled: true) }

    private func lift(_ touches: Set<UITouch>, cancelled: Bool) {
        for touch in touches {
            if touch == repeatTouch { stopRepeating() }
            let wasChord = usedAsChord.remove(touch) != nil
            guard let index = pressed.removeValue(forKey: touch), keys.indices.contains(index), !cancelled, !wasChord else { continue }
            switch keys[index].key.action {
            case .modifier(let modifier):
                onModifier?(modifier)
            case .symbols:
                showsSymbols.toggle()
                pressed = [:]
                layoutKeys()
            case .key:
                break
            }
        }
        setNeedsDisplay()
    }

    private func send(_ key: MacKey, chord: [MacModifier]) {
        switch key.action {
        case .key(let code): onKey?(code, chord)
        case .modifier(let modifier): onModifier?(modifier)
        case .symbols:
            showsSymbols.toggle()
            layoutKeys()
        }
    }

    private func startRepeating(_ key: MacKey, chord: [MacModifier], touch: UITouch) {
        stopRepeating()
        repeatTouch = touch
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.send(key, chord: chord) }
                }
            }
        }
    }

    private func stopRepeating() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        repeatTouch = nil
    }

    // MARK: Drawing

    override func draw(_ rect: CGRect) {
        let down = Set(pressed.values)
        let shifting = latched[.shift] != nil || down.contains { keys.indices.contains($0) && keys[$0].key.action == .modifier(.shift) }
        for (index, item) in keys.enumerated() {
            let frame = item.frame.insetBy(dx: 2, dy: 2.5)
            var latch: RemoteDesktopModel.Latch?
            if case .modifier(let modifier) = item.key.action { latch = latched[modifier] }
            let isDown = down.contains(index) || (item.key.action == .symbols && showsSymbols)
            let fill: UIColor = latch != nil ? .systemBlue : isDown ? UIColor(white: 0.45, alpha: 1) : UIColor(white: 0.17, alpha: 1)
            fill.setFill()
            UIBezierPath(roundedRect: frame, cornerRadius: 6).fill()

            let label = shifting ? item.key.shifted ?? item.key.label : item.key.label
            let size: CGFloat = label.count > 1 ? 11 : min(18, frame.height * 0.45)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: UIColor.white,
            ]
            let text = (label == "space" ? "" : label) as NSString
            let textSize = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: frame.midX - textSize.width / 2, y: frame.midY - textSize.height / 2), withAttributes: attributes)
            if latch == .locked {
                UIColor.white.setFill()
                UIBezierPath(roundedRect: CGRect(x: frame.midX - 7, y: frame.maxY - 5, width: 14, height: 2), cornerRadius: 1).fill()
            }
        }
    }
}

private extension MacKey {
    var spokenLabel: String {
        switch action {
        case .modifier(let modifier): return modifier.rawValue
        case .symbols: return "symbols"
        case .key: break
        }
        return ["⌫": "delete", "⏎": "return", "esc": "escape", "←": "left arrow", "→": "right arrow",
                "↑": "up arrow", "↓": "down arrow"][label] ?? label
    }
}

struct MacKeyboard: UIViewRepresentable {
    @ObservedObject var model: RemoteDesktopModel

    func makeUIView(context: Context) -> MacKeyboardView {
        let view = MacKeyboardView()
        view.onKey = { [weak model] in model?.key($0, modifiers: $1) }
        view.onModifier = { [weak model] in model?.tapModifier($0) }
        return view
    }

    func updateUIView(_ view: MacKeyboardView, context: Context) { view.latched = model.latched }
}

/// Brings up the iPhone's own keyboard (any language) and passes what's typed to the Mac.
struct SystemKeyboard: UIViewRepresentable {
    @Binding var isActive: Bool
    let onText: (String) -> Void
    let onDelete: () -> Void

    func makeUIView(context: Context) -> InputView { InputView() }

    func updateUIView(_ view: InputView, context: Context) {
        view.onText = onText
        view.onDelete = onDelete
        view.onResign = { isActive = false }
        DispatchQueue.main.async {
            if isActive, !view.isFirstResponder { view.becomeFirstResponder() }
            if !isActive, view.isFirstResponder { view.resignFirstResponder() }
        }
    }

    final class InputView: UIView, UIKeyInput {
        var onText: ((String) -> Void)?
        var onDelete: (() -> Void)?
        var onResign: (() -> Void)?
        var autocorrectionType = UITextAutocorrectionType.no
        var autocapitalizationType = UITextAutocapitalizationType.none
        var smartQuotesType = UITextSmartQuotesType.no
        var smartDashesType = UITextSmartDashesType.no
        var keyboardAppearance = UIKeyboardAppearance.dark

        override var canBecomeFirstResponder: Bool { true }
        var hasText: Bool { true }
        func insertText(_ text: String) { onText?(text) }
        func deleteBackward() { onDelete?() }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { DispatchQueue.main.async { self.onResign?() } }
            return resigned
        }
    }
}
