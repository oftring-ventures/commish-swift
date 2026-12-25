#if os(iOS)
import SwiftUI
import XCTest

@testable import CommishKit

/// The field as it is drawn and read out, in a window of its own.
@MainActor
final class CommishCodeFieldTests: XCTestCase {
    private lazy var app = FakeApp()

    override class func setUp() { Automation.start() }
    override class func tearDown() { Automation.stop() }

    /// Views in a window, with what VoiceOver and the screen would get.
    @MainActor
    private final class Screen {
        let window: UIWindow
        let host: UIHostingController<AnyView>

        init(_ view: some View, width: CGFloat = 390, height: CGFloat = 300) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: height))
            host = UIHostingController(rootView: AnyView(view))
            window.rootViewController = host
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
        }

        struct Element: Equatable {
            let label: String
            let value: String?
            let traits: UIAccessibilityTraits
            let frame: CGRect

            var isButton: Bool { traits.contains(.button) }
            var isOff: Bool { traits.contains(.notEnabled) }
        }

        var elements: [Element] {
            window.layoutIfNeeded()
            return Self.elements(in: host.view)
        }

        private static func elements(in object: NSObject) -> [Element] {
            // Without an app around the test, Apple's text field tells VoiceOver nothing.
            if let textField = object as? UITextField {
                return [
                    Element(
                        label: textField.placeholder ?? textField.attributedPlaceholder?.string ?? "",
                        value: textField.text, traits: textField.isEnabled ? [] : .notEnabled,
                        frame: textField.convert(textField.bounds, to: nil))
                ]
            }
            if object.isAccessibilityElement {
                return [
                    Element(
                        label: object.accessibilityLabel ?? "", value: object.accessibilityValue,
                        traits: object.accessibilityTraits, frame: object.accessibilityFrame)
                ]
            }
            if let inner = object.accessibilityElements as? [NSObject], !inner.isEmpty {
                return inner.flatMap(elements(in:))
            }
            return (object as? UIView)?.subviews.flatMap(elements(in:)) ?? []
        }

        func element(_ label: String) -> Element? { elements.first { $0.label == label } }

        var textFields: [UITextField] {
            func all(_ view: UIView) -> [UITextField] {
                (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(all)
            }
            window.layoutIfNeeded()
            return all(host.view)
        }

        /// How many of the drawn pixels are about this colour.
        func pixels(like color: UIColor) -> Int {
            window.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image {
                window.layer.render(in: $0.cgContext)
            }
            return CommishKitTests.pixels(in: image.cgImage!, like: color)
        }
    }

    /// Types as the keyboard does. Without an app around the test, a text field doesn't pass
    /// on by itself that its text changed.
    private func type(_ text: String, in textField: UITextField) {
        textField.insertText(text)
        for target in textField.allTargets {
            for action in textField.actions(forTarget: target, forControlEvent: .editingChanged) ?? [] {
                _ = (target.base as AnyObject).perform(Selector(action), with: textField)
            }
        }
    }

    private func field(_ entry: CodeEntry) -> some View { CommishCodeField(entry: entry).padding().tint(.purple) }

    private func save(_ entry: CodeEntry) async {
        entry.apply()
        await until("sent") { !app.answers.codes.isEmpty }
        app.answers.answer(.success(.saved))
        await until("saved") { entry.phase == .saved }
        // The change is animated.
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    func testVoiceOverReadsTheFieldItsButtonAndWhatHappened() async throws {
        let entry = app.field()
        let screen = Screen(field(entry))
        await until("the field and its button") { screen.elements.count == 2 }
        XCTAssertEqual(screen.elements.map(\.label), ["Partner code", "Apply"])
        XCTAssertEqual(screen.element("Apply").map { [$0.isButton, $0.isOff] }, [true, true])

        entry.type("MAYA")
        await until("a button that is on") { screen.element("Apply")?.isOff == false }
        XCTAssertEqual(screen.element("Partner code")?.value, "MAYA")

        entry.apply()
        await until("the wait") { screen.elements.map(\.label) == ["Partner code", "Saving", "Saving…"] }
        XCTAssertEqual(screen.element("Saving")?.isOff, true)

        await until("sent") { !app.answers.codes.isEmpty }
        app.answers.answer(.success(.saved))
        await until("the result") { screen.elements.map(\.label) == ["Partner code", "Saved", "Code saved"] }
        XCTAssertEqual(screen.element("Saved").map { [$0.isButton, $0.isOff] }, [false, false])
    }

    func testAnAppCanDisableTheField() async throws {
        let entry = app.field("MAYA")
        let on = Screen(field(entry))
        let off = Screen(field(entry).disabled(true))
        await until("both drawn") { on.element("Apply") != nil && off.element("Apply") != nil }
        XCTAssertEqual(on.element("Apply")?.isOff, false)
        XCTAssertEqual(off.element("Apply")?.isOff, true)
        XCTAssertEqual(off.textFields.map(\.isEnabled), [false])
        XCTAssertGreaterThan(on.pixels(like: .systemPurple), 1_000)
        XCTAssertEqual(off.pixels(like: .systemPurple), 0)
        // The typed text is black, and grey when it can't be changed.
        XCTAssertGreaterThan(on.pixels(like: .black), 50)
        XCTAssertEqual(off.pixels(like: .black), 0)

        await save(entry)
        let green = UIColor(Color.savedCode)
        XCTAssertGreaterThan(off.pixels(like: green), 100)
        XCTAssertEqual(Double(off.pixels(like: green)), Double(on.pixels(like: green)), accuracy: 20)
    }

    func testTwoFieldsShowTheSameCode() async throws {
        let first = app.field("MAYA")
        let screen = Screen(
            VStack {
                field(first)
                field(CodeEntry(codes: app.codes))
            })
        await until("two fields") { screen.textFields.count == 2 }
        XCTAssertEqual(screen.textFields.map(\.text), ["MAYA", ""])
        await save(first)
        await until("both show it") { screen.elements.filter { $0.label == "Code saved" }.count == 2 }
        XCTAssertEqual(screen.textFields.map(\.text), ["MAYA", "MAYA"])

        app.state.setCustomerID("customer_2")
        await until("neither says saved") { screen.elements.filter { $0.label == "Apply" }.count == 2 }
        XCTAssertNil(screen.element("Code saved"))
    }

    func testTheKeyboardStaysAndTypingWhileItIsSentIsUndone() async throws {
        let entry = app.field("MAYA")
        let screen = Screen(field(entry))
        await until("a field") { screen.textFields.first?.text == "MAYA" }
        let textField = try XCTUnwrap(screen.textFields.first)
        XCTAssertTrue(textField.becomeFirstResponder())
        await settle()

        entry.apply()
        await until("the wait") { screen.element("Saving") != nil }
        type("X", in: textField)
        await until("the text is back") { textField.text == "MAYA" }
        XCTAssertEqual(entry.text, "MAYA")
        XCTAssertTrue(textField.isFirstResponder)

        await until("sent") { !app.answers.codes.isEmpty }
        app.answers.answer(.success(.unknownCode))
        await until("the answer") { entry.phase == .unknown }
        await settle()
        XCTAssertTrue(textField.isFirstResponder)
        type("X", in: textField)
        await until("typing works again") { entry.text == "MAYAX" }
    }

    func testNothingIsCutOffAtTheLargestTextSize() async throws {
        let entry = app.field("MAYA")
        entry.apply()
        await until("sent") { !app.answers.codes.isEmpty }
        app.answers.fail()
        await until("not sent") { entry.phase == .notSent }
        for width in [320, 220] as [CGFloat] {
            let screen = Screen(
                CommishCodeField(entry: entry).environment(\.dynamicTypeSize, .accessibility5), width: width,
                height: 1_400)
            await until("all of it") { screen.elements.count == 3 }
            let elements = screen.elements
            guard elements.count == 3 else { return }
            for element in elements {
                XCTAssertGreaterThanOrEqual(element.frame.minX, 0, element.label)
                XCTAssertLessThanOrEqual(element.frame.maxX, width, element.label)
                XCTAssertGreaterThan(element.frame.height, 44, element.label)
                XCTAssertLessThanOrEqual(element.frame.maxY, 1_400, element.label)
            }
            // The button is under the field and the message under the button.
            XCTAssertLessThanOrEqual(elements[0].frame.maxY, elements[1].frame.minY)
            XCTAssertLessThanOrEqual(elements[1].frame.maxY, elements[2].frame.minY)
        }

        // In a narrow row "Try again" takes a second line.
        func height(_ phase: CodeEntry.Phase) -> CGFloat {
            UIHostingController(rootView: button(phase, .blue).environment(\.dynamicTypeSize, .accessibility5))
                .sizeThatFits(in: CGSize(width: 220, height: 2_000)).height
        }
        XCTAssertGreaterThan(height(.notSent), height(.typing) + 40)
    }

    private func button(_ phase: CodeEntry.Phase, _ accent: Color) -> some View {
        Button {} label: { EmptyView() }
            .buttonStyle(ApplyButton(phase: phase, isOn: true, isLarge: true)).tint(accent)
    }

    func testAnAccentLikeTheBackgroundGetsABorder() throws {
        guard #available(iOS 16, *) else { throw XCTSkip("Drawn with a renderer of iOS 16.") }
        func border(_ accent: Color, _ scheme: ColorScheme) throws -> Int {
            let renderer = ImageRenderer(
                content: button(.typing, accent).frame(width: 200).environment(\.colorScheme, scheme))
            renderer.scale = 3
            return pixels(in: try XCTUnwrap(renderer.cgImage), like: .systemGray)
        }
        XCTAssertGreaterThan(try border(.white, .light), 500)
        XCTAssertGreaterThan(try border(.black, .dark), 500)
        for scheme in [ColorScheme.light, .dark] {
            for accent in [Color.blue, .orange, .yellow, .green] {
                XCTAssertLessThan(try border(accent, scheme), 60, "\(accent) \(scheme)")
            }
        }
        XCTAssertLessThan(try border(.white, .dark), 60)
        XCTAssertLessThan(try border(.black, .light), 60)
    }

    func testAnAppThatIsActiveAgainIsWhatWakesACode() {
        XCTAssertEqual(AppliedCode.Tools().wake, UIApplication.didBecomeActiveNotification)
    }

    func testTheGreenIsDarkerUnderIncreaseContrast() {
        func hex(_ contrast: UIAccessibilityContrast) -> Int {
            var (red, green, blue) = (CGFloat(), CGFloat(), CGFloat())
            UIColor(Color.savedCode).resolvedColor(
                with: UITraitCollection {
                    $0.userInterfaceStyle = .light
                    $0.accessibilityContrast = contrast
                }
            ).getRed(&red, green: &green, blue: &blue, alpha: nil)
            return [red, green, blue].reduce(0) { $0 << 8 | Int(($1 * 255).rounded()) }
        }
        XCTAssertEqual(hex(.normal), CodeColor.saved.light)
        XCTAssertEqual(hex(.high), CodeColor.savedHighContrast.light)
    }
}

/// SwiftUI tells what VoiceOver would read only while something listens. This switches on what
/// UI tests use, and puts it back. Apple has no public way, and it is used in tests alone.
private enum Automation {
    nonisolated(unsafe) private static var wasOn: Int32?

    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        guard let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW) else { return nil }
        return dlsym(library, name).map { unsafeBitCast($0, to: type) }
    }

    private static func set(_ isOn: Int32) {
        function("_AXSSetAutomationEnabled", as: (@convention(c) (Int32) -> Void).self)?(isOn)
    }

    static func start() {
        wasOn = function("_AXSAutomationEnabled", as: (@convention(c) () -> Int32).self)?()
        set(1)
    }

    static func stop() { if let wasOn { set(wasOn) } }
}

/// How many pixels are about this colour, in its light look.
@MainActor
private func pixels(in image: CGImage, like color: UIColor) -> Int {
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let context = CGContext(
        data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    var (red, green, blue) = (CGFloat(), CGFloat(), CGFloat())
    color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        .getRed(&red, green: &green, blue: &blue, alpha: nil)
    let wanted = [red, green, blue].map { Int(($0 * 255).rounded()) }
    // A plain loop: a debug build takes seconds for the same with closures.
    return bytes.withUnsafeBufferPointer { bytes in
        var count = 0
        var pixel = 0
        while pixel < bytes.count {
            if bytes[pixel + 3] > 250, abs(Int(bytes[pixel]) - wanted[0]) < 12,
                abs(Int(bytes[pixel + 1]) - wanted[1]) < 12, abs(Int(bytes[pixel + 2]) - wanted[2]) < 12
            {
                count += 1
            }
            pixel += 4
        }
        return count
    }
}
#endif
