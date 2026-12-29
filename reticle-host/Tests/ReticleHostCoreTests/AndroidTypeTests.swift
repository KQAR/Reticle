import Foundation
import ReticleProtocol
import Testing
@testable import ReticleHostCore
@testable import ReticleHostShared

/// `act type` through `AndroidBackend`, over a simulated form: a wrapper with the only
/// unique id around an `EditText` whose resource id is generic. Every capture
/// renumbers the refs, as a relayout does.
struct AndroidTypeTests {
    private final class Form: HelperCalling, @unchecked Sendable {
        var text = ""
        var focused = false
        /// What the field makes of a burst of keys; a paste always lands whole.
        var keys: (String) -> String = { $0 }
        var focusable = true
        var maxLength: Int?
        var clipboardFails = false
        var alive = true
        private var clipboard = ""
        private var captures = 0
        /// `kind` of each input, `setClipboard` and `editorAction`, in order.
        private(set) var log: [String] = []
        private(set) var inputs: [[String: Any]] = []

        func call(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
            switch method {
            case "snapshot":
                guard alive else { throw HelperError("no Reticle runtime for 'p'") }
                return ["snapshot": try JSONSerialization.jsonObject(with: ReticleJSON.encodeWire(capture()))]
            case "setClipboard":
                log.append(method)
                if clipboardFails { throw HelperError("agent unreachable") }
                clipboard = params["text"] as? String ?? ""
                return [:]
            case "editorAction":
                log.append(method)
                return ["via": "agent editorAction", "action": "done", "keyboardVisible": false]
            case "input":
                let kind = params["kind"] as? String ?? "?"
                log.append(kind)
                inputs.append(params)
                switch kind {
                case "tap": focused = focusable && (60..<80).contains(params["y"] as? Int ?? 0)
                case "text": insert(keys(params["text"] as? String ?? ""))
                case "paste": insert(clipboard)
                default:
                    let deletes = (params["keys"] as? [String] ?? []).filter { $0 == "KEYCODE_DEL" }.count
                    text = String(text.dropLast(deletes))
                }
                return ["ok": true]
            default: return [:]
            }
        }

        private func insert(_ value: String) { if focused { text += value } }

        private func capture() -> Snapshot {
            captures += 1
            let wrap = "w\(captures)", input = "i\(captures)"
            return Snapshot(
                capturedAtMillis: 0, platform: "android",
                screen: ScreenInfo(size: Size(width: 100, height: 200), density: 1,
                                   keyboard: KeyboardInfo(visible: focused)),
                rootRef: "app",
                nodes: [
                    "app": Node(ref: "app", kind: .application, typeName: "App", children: [wrap]),
                    wrap: Node(ref: wrap, parentRef: "app", kind: .view, typeName: "LinearLayout", testId: "form.name",
                               frame: Rect(x: 0, y: 0, width: 100, height: 100), isInteractive: true, children: [input]),
                    input: Node(ref: input, parentRef: wrap, kind: .view, typeName: "android.widget.EditText",
                                role: "textField", resourceId: "etContent", text: text,
                                frame: Rect(x: 0, y: 60, width: 100, height: 20),
                                isInteractive: true, isFocusable: true, isFocused: focused,
                                custom: maxLength.map { ["maxLength": .integer(Int64($0))] } ?? [:]),
                ])
        }
    }

    private func type(
        _ text: String, into form: Form, _ selector: HostSelector = .init(resourceId: "etContent"),
        configure: (inout ActRequest) -> Void = { _ in }
    ) async throws -> [String: Any] {
        var request = ActRequest(gesture: "type", package: "p", selector: selector)
        request.text = text
        request.noToastProbe = true
        configure(&request)
        return try await AndroidBackend(form).act(request).raw
    }

    private func failure(_ body: () async throws -> [String: Any]) async -> String {
        do { return "no error: \(try await body())" } catch { return "\(error)" }
    }

    @Test func focusesTypesAndReadsTheFieldBack() async throws {
        let form = Form()
        let out = try await type("10000", into: form)
        #expect(form.text == "10000")
        #expect(form.log == ["tap", "text"])
        #expect(out["textLanded"] as? String == "exact" && out["text"] as? String == "10000")
        #expect(out["focusLanded"] as? String == "self", "the ref was re-resolved in the later capture")
        #expect(out["focusedVia"] as? String == "semantic:resourceId" && out["via"] as? String == "input text")
        // Printed as `keyboardVisible=1`, the form callers grep for.
        #expect("\(out["chars"]!) \(out["keyboardVisible"]!)" == "5 1")
    }

    @Test func aWrapperIsRetargetedToTheOneInputInsideIt() async throws {
        let form = Form()
        let out = try await type("hi", into: form, .init(testId: "form.name"))
        #expect(form.log == ["tap", "tap", "text"] && form.text == "hi")
        #expect(out["focusLanded"] as? String == "descendant" && out["retargetedTo"] != nil)
    }

    @Test func textIsNeverSentWhenNothingTookFocus() async {
        let form = Form()
        form.focusable = false
        let why = await failure { try await type("hi", into: form, .init(testId: "form.name")) }
        #expect(why.contains("nothing in the app holds input focus") && why.contains("--resource-id etContent"))
        #expect(!form.log.contains("text"))
    }

    @Test func aBurstThatLostCharactersIsResentOverTheClipboard() async throws {
        let form = Form()
        form.keys = { String($0.prefix(3)) }
        let out = try await type("10000", into: form)
        #expect(form.text == "10000")
        #expect(form.log == ["tap", "text", "setClipboard", "keyevent", "keyevent", "paste"])
        #expect(out["textLanded"] as? String == "exact")
        #expect(out["recovery"] as? String == "partial on the key path (3/5 chars); re-sent over the clipboard")
        #expect(out["via"] as? String == "clipboard paste (after input text partial)")
    }

    @Test func aClipboardThatCannotBeStagedLeavesTheFieldAlone() async throws {
        let form = Form()
        form.keys = { String($0.prefix(3)) }
        form.clipboardFails = true
        let out = try await type("10000", into: form)
        #expect(form.text == "100" && !form.log.contains("keyevent"))
        #expect(out["textLanded"] as? String == "partial" && "\(out["landedChars"]!)" == "3")
        #expect((out["recovery"] as? String)?.hasPrefix("not attempted") == true)
    }

    @Test func lossIntoAPrefilledPacedOrFullFieldIsReportedNotRetried() async throws {
        let prefilled = Form()
        prefilled.text = "ab"
        prefilled.keys = { String($0.prefix(1)) }
        #expect(try await type("xyz", into: prefilled)["textLanded"] as? String == "partial")
        #expect(prefilled.text == "abx" && !prefilled.log.contains("paste"))

        let paced = Form()
        paced.keys = { String($0.prefix(1)) }
        let out = try await type("xyz", into: paced) { $0.typeDelayMs = 20 }
        #expect(out["via"] as? String == "input text (paced 20ms/char)" && !paced.log.contains("paste"))
        #expect(paced.inputs.last?["perCharDelayMs"] as? Int == 20)

        let full = Form()
        full.text = "123"; full.maxLength = 3
        full.keys = { _ in "" }
        let refused = try await type("4", into: full)
        #expect(refused["textLanded"] as? String == "none" && refused["textLandedReason"] as? String == "at-maxLength(3)")
    }

    @Test func clearEmptiesTheFieldFirstAndSaysSo() async throws {
        let form = Form()
        form.text = "test1"
        let out = try await type("test2", into: form) { $0.clear = true }
        #expect(form.text == "test2")
        #expect(out["cleared"] as? String == "emptied(5ch)" && out["textLanded"] as? String == "exact")
        #expect((out["clearDetail"] as? [String: Any])?["before"] as? String == "test1")
        #expect(try await type("x", into: Form()) { $0.clear = true }["cleared"] as? String == "already-empty")
    }

    @Test func aFieldTooLongToClearIsRefusedBeforeAnyKey() async {
        let form = Form()
        form.text = String(repeating: "a", count: 65)
        let why = await failure { try await type("x", into: form) { $0.clear = true } }
        #expect(why.contains("--clear did not empty the field") && why.contains("field-too-long"))
        #expect(form.log == ["tap"])
    }

    @Test func nonAsciiGoesOverTheClipboard() async throws {
        let form = Form()
        let out = try await type("用户协议", into: form)
        #expect(form.text == "用户协议" && form.log == ["tap", "setClipboard", "paste"])
        #expect(out["via"] as? String == "clipboard paste" && out["textLanded"] as? String == "exact")
    }

    @Test func submitRunsAfterTheReadBackAndBringsTheKeyboardStateWithIt() async throws {
        let form = Form()
        let out = try await type("123456", into: form) { $0.submit = true }
        #expect(form.log == ["tap", "text", "editorAction"])
        #expect((out["submit"] as? [String: Any])?["action"] as? String == "done")
        #expect((out["submit"] as? [String: Any])?["keyboardVisible"] == nil)
        #expect("\(out["keyboardVisible"]!)" == "0" || out["keyboardVisible"] as? Bool == false)
    }

    @Test func withNoTargetItTypesIntoTheCurrentFocus() async throws {
        let form = Form()
        form.focused = true
        let out = try await type("hi", into: form, .init())
        #expect(form.log == ["text"] && out["textLanded"] as? String == "exact" && out["focusedVia"] == nil)
    }

    @Test func aCoordinateStillTypesWhenTheTreeCannotBeRead() async throws {
        let form = Form()
        form.alive = false
        let out = try await type("hi", into: form, .init(point: "50,70"))
        #expect(form.text == "hi")
        #expect(out["textLanded"] as? String == "unreadable" && out["focusLanded"] as? String == "unknown")
        #expect(out["textReadback"] as? String == "unavailable:runtime-unreachable" && out["keyboardVisible"] == nil)
        // A selector needs the tree, and nothing is sent without one.
        let other = Form()
        other.alive = false
        #expect(await failure { try await type("hi", into: other) }.contains("no Reticle runtime"))
        #expect(other.log.isEmpty)
    }

    @Test func onlyPrintableAsciiTakesTheKeyPath() {
        for text in ["hello world 123", "a-b_c (d) & e \"f\" 'g'", ""] { #expect(AndroidTypeText.isAsciiTypeable(text)) }
        for text in ["用户协议", "Política", "nice 👍", "line1\nline2", "a\tb"] { #expect(!AndroidTypeText.isAsciiTypeable(text)) }
    }
}

/// Which node the text goes to, and which one is read back.
struct AndroidTypeFieldTests {
    private func snapshot(_ nodes: [Node]) -> Snapshot {
        var byRef = Dictionary(uniqueKeysWithValues: nodes.map { ($0.ref, $0) })
        for node in nodes { if let parent = node.parentRef { byRef[parent]?.children.append(node.ref) } }
        return Snapshot(capturedAtMillis: 0, platform: "android",
                        screen: ScreenInfo(size: Size(width: 1080, height: 2400), density: 3), rootRef: "app", nodes: byRef)
    }

    private let app = Node(ref: "app", kind: .application, typeName: "Application")

    private func input(
        _ ref: String, in parent: String, kind: NodeKind = .view, testId: String? = nil, name: String? = nil,
        text: String? = nil, y: Double = 400, focused: Bool = false, custom: [String: MetadataValue] = [:]
    ) -> Node {
        Node(ref: ref, parentRef: parent, kind: kind, typeName: kind == .domNode ? "DOMElement" : "android.widget.EditText",
             role: "textField", contentDescription: name, text: text, testId: testId,
             frame: Rect(x: 20, y: y, width: 900, height: 90), isFocusable: kind == .view, isFocused: focused, custom: custom)
    }

    /// A wrapper around `inputs`, beside an unrelated field.
    private func form(_ inputs: [Node], wrapFocused: Bool = false, otherFocused: Bool = false) -> Snapshot {
        snapshot([app, Node(ref: "wrap", parentRef: "app", kind: .view, typeName: "LinearLayout", isFocused: wrapFocused)]
            + inputs + [input("other", in: "app", testId: "email", y: 900, focused: otherFocused)])
    }

    /// The WebView holds the platform focus while the caret is in the DOM.
    private func page(_ dom: [Node], wrapRole: String = "div") -> Snapshot {
        snapshot([app, Node(ref: "web", parentRef: "app", kind: .view, typeName: "android.webkit.WebView", isFocusable: true, isFocused: true),
                  Node(ref: "div", parentRef: "web", kind: .domNode, typeName: "DOMElement", role: wrapRole)] + dom)
    }

    @Test func focusIsClassifiedRelativeToTheTarget() {
        let plain = form([input("in", in: "wrap")])
        #expect(TypeFocus.classify(form([], otherFocused: true), targetRef: "other") == .itself)
        #expect(TypeFocus.classify(form([input("in", in: "wrap", focused: true)]), targetRef: "wrap") == .descendant)
        #expect(TypeFocus.classify(form([input("in", in: "wrap")], wrapFocused: true), targetRef: "in") == .ancestor)
        #expect(TypeFocus.classify(form([input("in", in: "wrap")], otherFocused: true), targetRef: "wrap") == .elsewhere)
        #expect(TypeFocus.classify(plain, targetRef: "wrap") == .none)
        #expect(TypeFocus.classify(plain, targetRef: nil) == .none)
        #expect(TypeFocus.classify(form([], otherFocused: true), targetRef: nil) == .unknown)
        // A renumbered ref is not a claim that an unrelated node has the caret.
        #expect(TypeFocus.classify(form([], otherFocused: true), targetRef: "r9999") == .targetGone)
        let landed: [TypeFocus.Landing] = [.itself, .descendant, .ancestor, .unknown]
        #expect(landed.allSatisfy { $0.isLanded })
        let missed: [TypeFocus.Landing] = [.elsewhere, .targetGone, .none]
        #expect(!missed.contains { $0.isLanded })
        // Wire spellings.
        #expect(TypeFocus.Landing.itself.rawValue == "self" && TypeFocus.Landing.targetGone.rawValue == "target_gone")
    }

    @Test func aRetargetIsOnlyMadeWhenItIsNotAGuess() {
        #expect(TypeFocus.soleFocusableInput(form([input("in", in: "wrap")]), in: "wrap")?.ref == "in")
        #expect(TypeFocus.soleFocusableInput(form([input("a", in: "wrap"), input("b", in: "wrap")]), in: "wrap") == nil)
    }

    @Test func aTargetGoneRefusalPointsAtADurableHandle() {
        let why = TypeFocus.refusal(.targetGone, source: "dom:css", ref: "r9999", candidate: nil)
        #expect(why.contains("renumbered") && why.contains("--css") && !why.contains("unrelated node"))
    }

    @Test func theFieldIsTheFocusedOneThenTheTargetThenTheOneInsideIt() {
        #expect(TypeField.find(form([input("in", in: "wrap", focused: true)]), targetRef: "other")?.ref == "in")
        #expect(TypeField.find(form([input("in", in: "wrap")]), targetRef: "wrap")?.ref == "in")
        #expect(TypeField.find(snapshot([app]), targetRef: "app") == nil)
        #expect(TypeField.find(page([input("dom", in: "div", kind: .domNode)]), targetRef: "dom")?.ref == "dom")
        #expect(TypeField.find(page([input("dom", in: "div", kind: .domNode)]), targetRef: "div")?.ref == "dom")
        let three = (0..<3).map { input("in\($0)", in: "div", kind: .domNode, focused: $0 == 1) }
        #expect(TypeField.find(page(three), targetRef: "div")?.ref == "in1")
    }

    @Test func anUnreadableTargetSaysWhichNodeWasLookedAt() {
        let three = page((0..<3).map { input("in\($0)", in: "div", kind: .domNode) })
        #expect(TypeField.find(three, targetRef: "div") == nil)
        #expect(TypeField.whyUnreadable(three, targetRef: "div").contains("div is a wrapper around 3 text inputs"))
        #expect(TypeField.whyUnreadable(page([], wrapRole: "button"), targetRef: "div") == "dom-node-is-not-a-text-input")
        let caret = page([input("in", in: "web", kind: .domNode, focused: true)], wrapRole: "button")
        #expect(TypeField.whyUnreadable(caret, targetRef: "div").contains("(div); the caret is in in"))
        #expect(TypeField.whyUnreadable(nil, targetRef: nil) == "runtime-unreachable")
    }

    @Test func emptyAndUnreadableAreDifferentClaims() {
        #expect(TypeField.value(input("d", in: "x", kind: .domNode)) == "")
        #expect(TypeField.value(input("v", in: "x")) == nil)
        // Compose: the value, not the label.
        #expect(TypeField.value(input("c", in: "x", kind: .composeSemantics, text: "Name",
                                      custom: ["editableText": .text("Ada")])) == "Ada")
    }

    @Test func aFieldIsRefoundByItsHandlesAndNeverSubstituted() {
        let native = input("r7", in: "wrap", testId: "amount")
        #expect(TypeField.refind(form([input("r31", in: "wrap", testId: "amount", text: "100", y: 690)]), native)?.ref == "r31")
        #expect(TypeField.refind(snapshot([app]), native) == nil)
        // By accessible name, when the page moved it and renumbered everything.
        let dom = input("d1", in: "div", kind: .domNode, name: "Postcode")
        #expect(TypeField.refind(page([input("d9", in: "div", kind: .domNode, name: "Postcode", y: 700)]), dom)?.ref == "d9")
        // A DOM ref that now names a stranger is not evidence.
        #expect(TypeField.refind(page([input("d1", in: "div", kind: .domNode, name: "City", y: 700)]), dom) == nil)
    }

    /// Several live windows, each with a focused field carrying the same handle:
    /// measured with one Activity stacked eight deep.
    @Test func theFieldComesFromTheWindowOnTop() throws {
        let stacked = snapshot([
            app,
            Node(ref: "dead", parentRef: "app", kind: .window, typeName: "DecorView"),
            Node(ref: "live", parentRef: "app", kind: .window, typeName: "DecorView"),
            input("dead.in", in: "dead", testId: "amount", text: "1111", focused: true),
            input("live.in", in: "live", testId: "amount", text: "2222", focused: true),
        ])
        #expect(TypeField.find(stacked, targetRef: nil)?.ref == "live.in")
        #expect(TypeField.refind(stacked, try #require(stacked.nodes["live.in"]))?.ref == "live.in")
        // No window nodes at all: nothing is filtered.
        #expect(TypeField.find(snapshot([app, input("only", in: "app", focused: true)]), targetRef: nil)?.ref == "only")
    }
}
