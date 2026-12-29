import Foundation
import ReticleHostShared
import ReticleProtocol

/// Where the focus actually went after `act type` tapped its target field.
///
/// `type`'s contract is "give it a selector and the text lands in THAT field", and a
/// tap on the resolved rect is not enough for the commonest compound widget: an
/// outer container carries the unique test id and the real `EditText` is nested
/// inside it with a generic id. Tapping the container moves focus nowhere, so the
/// text goes to whatever held focus before. Measured on a physical device:
/// `chars=4 focusedVia=semantic:testId`, exit code 0, and the field stayed empty.
///
/// `keyboardVisible` cannot serve here — it was 0 in the WORKING case too, on a
/// device whose IME renders no window.
enum TypeFocus {
    enum Landing: String {
        /// The resolved node itself took focus.
        case itself = "self"
        /// A node inside it did — the compound widget worked as intended.
        case descendant
        /// A node ABOVE it holds focus. Not a failure: a WebView owns the platform
        /// focus while the caret is in a DOM input, and so does an
        /// `AndroidComposeView` for a `TextField`. Neither has a finer channel.
        case ancestor
        /// Some unrelated node holds focus — the text is about to land in it.
        case elsewhere
        /// The target's ref is not in the capture the focus was read from. A ref is
        /// a traversal INDEX and a relayout renumbers the tree, so this reading
        /// cannot say where focus went relative to it — which `elsewhere` would.
        case targetGone = "target_gone"
        /// Nothing in the tree holds focus — the text is about to land nowhere.
        case none
        /// No focus reading available. Reported, never enforced.
        case unknown

        /// Can the text be expected to reach the field the caller named?
        var isLanded: Bool {
            switch self {
            case .itself, .descendant, .ancestor, .unknown: true
            case .elsewhere, .targetGone, .none: false
            }
        }
    }

    /// Classify the focus against `targetRef` (nil for a raw `--point`, where only
    /// "someone has focus" or "nobody does" is knowable). Read across ALL windows: a
    /// dialog holds focus while the activity's base window does not.
    static func classify(_ snapshot: Snapshot, targetRef: String?) -> Landing {
        let focused = snapshot.nodes.values.filter(\.isFocused)
        if focused.isEmpty { return .none }
        guard let targetRef else { return .unknown }
        guard let target = snapshot.nodes[targetRef] else { return .targetGone }
        if focused.contains(where: { $0.ref == targetRef }) { return .itself }
        if focused.contains(where: { isDescendant(snapshot, $0, of: targetRef) }) { return .descendant }
        if focused.contains(where: { isDescendant(snapshot, target, of: $0.ref) }) { return .ancestor }
        return .elsewhere
    }

    /// The one focusable text input inside `targetRef`, when there is exactly one.
    /// With two, picking either would be a guess.
    static func soleFocusableInput(_ snapshot: Snapshot, in targetRef: String) -> Node? {
        let found = TypeField.outermost(snapshot, in: targetRef) {
            $0.isVisible && $0.isFocusable && $0.kind == .view && TypeField.isTextField($0)
        }
        return found.count == 1 ? found[0] : nil
    }

    static func isDescendant(_ snapshot: Snapshot, _ node: Node, of ancestorRef: String) -> Bool {
        var current = node.parentRef.flatMap { snapshot.nodes[$0] }
        var seen = Set<String>()
        while let node = current, seen.insert(node.ref).inserted {
            if node.ref == ancestorRef { return true }
            current = node.parentRef.flatMap { snapshot.nodes[$0] }
        }
        return false
    }

    /// The refusal for text that would land in the wrong place. Names the retarget
    /// candidate when there is one: "the container is not the field" is only half of
    /// what the caller needs.
    static func refusal(_ landing: Landing, source: String, ref: String?, candidate: Node?) -> String {
        let (what, whereTo) = switch landing {
        case .none:
            ("(nothing in the app holds input focus)", "nowhere")
        case .targetGone:
            ("(that ref is not in the tree read back after the tap — a relayout, or in a WebView a "
                + "re-render, renumbered it, so where focus went cannot be judged against it)",
             "somewhere this cannot confirm")
        default:
            ("(focus is on an unrelated node)", "into whatever holds focus")
        }
        var out = "resolved '\(source)' -> \(ref ?? "point") but the tap did not focus a text field \(what). "
            + "Typing now would send the text \(whereTo) while reporting success, so it is refused.\n"
        if landing == .targetGone {
            out += "  Address the field by a handle that survives a re-render — `--css` for a DOM node, "
                + "`--test-id` / `--resource-id` for a native one — rather than by `--ref`.\n"
        }
        if let candidate {
            let handle = candidate.testId.map { "--test-id \($0)" }
                ?? candidate.resourceId.map { "--resource-id \($0)" } ?? "--ref \(candidate.ref)"
            out += "  Reticle re-aimed at the one focusable input inside it (\(handle)) and focus still did not land.\n"
        }
        return out + "  A wrapper carrying the test id with the real input nested inside is the usual cause; "
            + "target the input itself (`ui node --ref \(ref ?? "…")` shows its children), or use --point on the field."
    }
}

/// Which node holds the typed text, and what it holds. The comparison itself is
/// `TypeReadback.classify`, shared with iOS.
enum TypeField {
    /// Why a read-back could not be made. An absent check is reported as absent —
    /// the one thing it must never do is look like a pass.
    enum Unavailable {
        static let noRuntime = "runtime-unreachable"
        static let noField = "no-text-field-node"
        static let noTextChannel = "field-exposes-no-text"
        static let gone = "field-not-in-tree-after-typing"
        /// A Compose node with no `EditableText`: not a field, or a Compose version
        /// too old for the property the bridge reads.
        static let composeValue = "compose-field-value-not-captured"
        /// A DOM element that is not a text input (a button, a wrapper `<div>`).
        static let domNotInput = "dom-node-is-not-a-text-input"
    }

    /// The field the characters go to. Focus first, because focus is where `input
    /// text` delivers whatever the caller named; then the resolved target, or the one
    /// input inside it, for a Compose or DOM field whose HOST view holds the focus.
    ///
    /// Scoped to the window on top: a capture holds every live window, and a covered
    /// screen's field keeps `isFocused`. Measured with several instances of one
    /// Activity stacked — eight focused fields, seven on dead screens, and the
    /// read-back took a dead one as its baseline.
    static func find(_ snapshot: Snapshot, targetRef: String?) -> Node? {
        if let focused = topWindowFirst(
            snapshot, snapshot.documentOrder().filter { $0.isFocused && isTextField($0) }).first {
            return focused
        }
        guard let targetRef, let target = snapshot.nodes[targetRef] else { return nil }
        if isTextField(target) { return target }
        if let native = TypeFocus.soleFocusableInput(snapshot, in: targetRef) { return native }
        // The caller resolved a wrapper `<div>` instead of the `<input>` in it. A
        // focused one settles which; otherwise exactly one, or it would be a guess.
        let inputs = outermost(snapshot, in: targetRef) { $0.kind == .domNode && isTextField($0) }
        return inputs.first(where: \.isFocused) ?? (inputs.count == 1 ? inputs[0] : nil)
    }

    /// Re-find `field` in a LATER snapshot, by its own stable handles. Refs are
    /// traversal indices, and the re-layout that eats characters is the one that
    /// renumbers them; position is a late resort, since a re-layout moves rects too.
    static func refind(_ snapshot: Snapshot, _ field: Node) -> Node? {
        // Window-scoped for a sharper reason than `find`: every lookup below insists
        // on ONE match, so a stacked screen's duplicate makes a good handle ambiguous.
        let nodes = topWindowFirst(snapshot, snapshot.documentOrder())
        func sole(_ match: (Node) -> Bool) -> Node? {
            let hits = nodes.filter(match)
            return hits.count == 1 ? hits[0] : nil
        }
        if let id = field.testId, let hit = sole({ $0.testId == id }) { return hit }
        if let id = field.resourceId, let hit = sole({ $0.resourceId == id }) { return hit }
        if let css = field.domCssSelector(), let hit = (try? CssSelectorMatch.find(snapshot, css)) ?? nil { return hit }
        // The accessible name: a framework form's inputs carry no id, and their css
        // path runs through `:nth-of-type(n)` wrappers a validation row renumbers.
        if let name = field.contentDescription, !name.isEmpty,
           let hit = sole({ isTextField($0) && $0.contentDescription == name }) { return hit }
        if let frame = field.frame, let hit = nodes.first(where: {
            isTextField($0) && $0.frame?.x == frame.x && $0.frame?.y == frame.y && $0.frame?.width == frame.width
        }) { return hit }
        // The ref is only evidence when typeName distinguishes something. Every DOM
        // node's is `DOMElement`, so a renumbered ref would read a STRANGER's text
        // (measured: `--clear` refused three times over an empty field).
        if field.kind == .domNode { return nil }
        return snapshot.nodes[field.ref].flatMap { $0.typeName == field.typeName ? $0 : nil }
    }

    /// The text the field holds: its VALUE, which on Compose is not `Node.text`.
    /// "" (holds nothing) and nil (no text channel) are different claims; an empty
    /// DOM input carries no `text` at all and is the first.
    static func value(_ node: Node) -> String? {
        if case .text(let value)? = node.custom[editableText] { return value }
        return node.text ?? (node.kind == .domNode && node.role == "textField" ? "" : nil)
    }

    /// Why `find` found nothing to read, naming the node that was looked at.
    static func whyUnreadable(_ snapshot: Snapshot?, targetRef: String?) -> String {
        guard let snapshot else { return Unavailable.noRuntime }
        guard let target = targetRef.flatMap({ snapshot.nodes[$0] }) else { return Unavailable.noField }
        switch target.kind {
        case .composeSemantics: return Unavailable.composeValue
        case .domNode:
            if let caret = snapshot.documentOrder().first(where: { $0.isFocused && isTextField($0) }) {
                return "\(Unavailable.domNotInput) (\(target.ref)); the caret is in \(caret.ref), "
                    + "which was not the node this read looked at"
            }
            let inputs = snapshot.nodes.values.filter {
                $0.kind == .domNode && isTextField($0) && TypeFocus.isDescendant(snapshot, $0, of: target.ref)
            }.count
            guard inputs > 1 else { return Unavailable.domNotInput }
            return "\(Unavailable.domNotInput) (\(target.ref) is a wrapper around \(inputs) text inputs, "
                + "and none of them holds the caret — aim at one of them)"
        default: return Unavailable.noField
        }
    }

    /// Does this node hold typed text as its own value?
    static func isTextField(_ node: Node) -> Bool {
        switch node.kind {
        case .view: node.role == "textField" || node.typeName.hasSuffix("EditText")
        case .composeSemantics: node.custom[editableText] != nil
        case .domNode: node.role == "textField"
        default: false
        }
    }

    /// Matches under `ref` (itself excluded), not descending into a match: a nested
    /// input would make one field read as two.
    static func outermost(_ snapshot: Snapshot, in ref: String, where match: (Node) -> Bool) -> [Node] {
        var found: [Node] = [], seen: Set<String> = [ref]
        func visit(_ node: Node) {
            guard seen.insert(node.ref).inserted else { return }
            if match(node) { found.append(node) } else { snapshot.children(of: node.ref).forEach(visit) }
        }
        snapshot.children(of: ref).forEach(visit)
        return found
    }

    /// `candidates` narrowed to the topmost window when any of them is in it, so this
    /// only ever drops a node that has a same-named sibling on the screen in front.
    private static func topWindowFirst(_ snapshot: Snapshot, _ candidates: [Node]) -> [Node] {
        guard candidates.count > 1, let top = snapshot.topWindowRef() else { return candidates }
        let inTop = candidates.filter { snapshot.windowRefOf($0.ref) == top }
        return inTop.isEmpty ? candidates : inTop
    }

    /// Compose keeps a field's value here, apart from the label `Text` holds.
    private static let editableText = "editableText"
}
