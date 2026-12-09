import Foundation

/// Token-cheap summary: one line per interactive or labelled node. Mirrors
/// reticle-core's `CompactObservation`.
public struct CompactObservation: Codable, Sendable {
    public var capturedAtMillis: Int64
    public var screen: ScreenInfo
    public var items: [CompactItem]
    /// How many anonymous layers were folded into the named items above. Zero on a
    /// tree that had none; reported so a token-cheap projection never quietly
    /// claims to be the whole picture.
    public var collapsedWrappers: Int
    /// How many items past the projection cap were DROPPED, not just folded. Zero
    /// when everything fit. Like `collapsedWrappers`, this exists so the cap can
    /// never silently read as "that was the whole screen".
    public var truncatedItems: Int

    /// `CompactItem.occludedBy` value for the system keyboard (IME).
    public static let occluderKeyboard = "keyboard"

    // Hand-written coding, for the same reason `CompactItem` has it: reticle-core
    // omits a field equal to its default, so `collapsedWrappers` is absent from
    // every payload that folded nothing — and from every payload produced before
    // folding existed. Synthesised decoding would reject both.
    private enum CodingKeys: String, CodingKey {
        case capturedAtMillis, screen, items, collapsedWrappers, truncatedItems
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(capturedAtMillis, forKey: .capturedAtMillis)
        try c.encode(screen, forKey: .screen)
        try c.encode(items, forKey: .items)
        if collapsedWrappers != 0 { try c.encode(collapsedWrappers, forKey: .collapsedWrappers) }
        if truncatedItems != 0 { try c.encode(truncatedItems, forKey: .truncatedItems) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        capturedAtMillis = try c.decode(Int64.self, forKey: .capturedAtMillis)
        screen = try c.decode(ScreenInfo.self, forKey: .screen)
        items = try c.decode([CompactItem].self, forKey: .items)
        collapsedWrappers = try c.decodeIfPresent(Int.self, forKey: .collapsedWrappers) ?? 0
        truncatedItems = try c.decodeIfPresent(Int.self, forKey: .truncatedItems) ?? 0
    }

    public init(capturedAtMillis: Int64, screen: ScreenInfo, items: [CompactItem],
                collapsedWrappers: Int = 0, truncatedItems: Int = 0) {
        self.capturedAtMillis = capturedAtMillis
        self.screen = screen
        self.items = items
        self.collapsedWrappers = collapsedWrappers
        self.truncatedItems = truncatedItems
    }

    /// Build from a snapshot, keeping interactive or labelled *visible* nodes.
    public static func from(_ snapshot: Snapshot, maxItems: Int = 200) -> CompactObservation {
        // Occlusion is judged at the item's tap point (frame center — where
        // selector-resolved taps land) against everything stacked above it:
        // higher z-order in-app windows (application children are the window
        // roots in stacking order) and the keyboard. The keyboard is another
        // process's window — never a node — so it comes from ScreenInfo.keyboard.
        let windowRefs = (snapshot.nodes[snapshot.rootRef]?.children ?? [])
            .filter { snapshot.nodes[$0]?.kind == .window }
        let windowOrder = Dictionary(uniqueKeysWithValues: windowRefs.enumerated().map { ($1, $0) })
        let keyboardFrame = (snapshot.screen.keyboard?.visible == true) ? snapshot.screen.keyboard?.frame : nil

        /// A sibling drawn AFTER this node's branch, covering its tap point.
        ///
        /// Occlusion used to be window-level only, which misses the shape a hybrid
        /// app really has: a second screen pushed over a still-alive one *inside one
        /// window*. Measured on a fixture — two web containers in one `FrameLayout`,
        /// the second full-bleed — the covered page's button projected as an ordinary
        /// `tappable` node, a tap on it reported `settled=1`, and nothing happened.
        ///
        /// Sibling order is draw order, so this is the same relation the window loop
        /// uses, one level down; walking only the ancestor chain keeps it
        /// O(depth x siblings). The cover must CONSUME the touch — see
        /// `consumesTouch`, where native and DOM covers have opposite defaults. See
        /// the Kotlin twin.
        /// A screen-sized interactive container occludes a point only where it
        /// actually draws something there — the Kotlin twin carries the measurement
        /// (a login screen with a full-screen debug overlay marked EVERY item
        /// occluded while every one of them was tappable). A web view is exempt: the
        /// native view eats the touch wherever it lies, whatever its document holds.
        /// Whether a cover would actually EAT a touch aimed at what is under it.
        ///
        /// A native view consumes a touch only if it is interactive. A DOM element is
        /// the opposite: it consumes the click wherever its box lies unless the page
        /// opted out with `pointer-events: none` — no role, tabindex or handler has to
        /// be published, and a framework sheet's backdrop publishes none. See the
        /// Kotlin twin for the measurement.
        func consumesTouch(_ node: Node) -> Bool {
            node.kind == .domNode ? !node.domPointerEventsNone() : node.isInteractive
        }

        let screenArea = snapshot.screen.size.width * snapshot.screen.size.height
        func drawsAt(_ node: Node, _ cx: Double, _ cy: Double) -> Bool {
            guard let frame = node.frame else { return false }
            if frame.width * frame.height <= screenArea * ScreenCoverage.containerAreaFraction {
                return true
            }
            if node.role == "webView" || node.typeName.contains("WebView") { return true }
            // A full-screen DOM layer that is out of flow AND paints its own box is a
            // dialog backdrop: it eats every touch across the screen, including where
            // its own subtree is empty (the sheet's content is a SIBLING of it).
            if node.kind == .domNode, node.domOutOfFlow(), node.domPaintsBackground() { return true }
            var seen = Set<String>()
            func descendantAt(_ ref: String) -> Bool {
                guard seen.insert(ref).inserted, let child = snapshot.nodes[ref] else { return false }
                if child.ref != node.ref, child.isVisible, child.frame?.contains(cx, cy) == true {
                    return true
                }
                return child.children.contains(where: descendantAt)
            }
            return node.children.contains(where: descendantAt)
        }

        // The keyboard's own host window and input view stay in the hierarchy AFTER
        // the keyboard is dismissed, still geometrically over whatever the keys
        // covered — measured on the login screen: the submit button read
        // `occluded-by:<that window>` with `keyboard: hidden` on the line above.
        // Keyboard coverage has its own channel (`occluded-by:keyboard`), computed
        // from the reported keyboard frame, and that one clears on dismissal.
        func insideKeyboardHost(_ ref: String) -> Bool {
            var current = snapshot.nodes[ref]
            var walked = Set<String>()
            while let node = current, walked.insert(node.ref).inserted {
                if case .bool(true)? = node.custom["keyboardHost"] { return true }
                current = node.parentRef.flatMap { snapshot.nodes[$0] }
            }
            return false
        }

        func laterSiblingCovering(_ node: Node, _ cx: Double, _ cy: Double) -> String? {
            var current = node
            var parent = current.parentRef.flatMap { snapshot.nodes[$0] }
            var seen = Set<String>()
            while let p = parent, seen.insert(p.ref).inserted {
                if let position = p.children.firstIndex(of: current.ref) {
                    for i in stride(from: p.children.count - 1, to: position, by: -1) {
                        guard let above = snapshot.nodes[p.children[i]],
                              above.isVisible, consumesTouch(above) else { continue }
                        guard !insideKeyboardHost(above.ref) else { continue }
                        guard drawsAt(above, cx, cy) else { continue }
                        // The element's own backing view, not a cover — see `ScreenCoverage.holdsBackingView`.
                        if ScreenCoverage.holdsBackingView(snapshot, of: node, in: above) { continue }
                        if above.frame?.contains(cx, cy) == true { return above.ref }
                    }
                }
                current = p
                parent = current.parentRef.flatMap { snapshot.nodes[$0] }
            }
            return nil
        }

        func occluderOf(_ node: Node, windowRef: String?) -> String? {
            guard let frame = node.frame else { return nil }
            let cx = frame.centerX
            let cy = frame.centerY
            // The keyboard layer sits above every app window, so it wins when
            // both it and a dialog cover the point.
            if keyboardFrame?.contains(cx, cy) == true { return occluderKeyboard }
            guard let windowRef, let index = windowOrder[windowRef] else { return nil }
            for i in (index + 1)..<windowRefs.count {
                guard let above = snapshot.nodes[windowRefs[i]], above.isVisible else { continue }
                if insideKeyboardHost(above.ref) { continue }
                if above.frame?.contains(cx, cy) == true { return above.ref }
            }
            return laterSiblingCovering(node, cx, cy)
        }

        /// How much of a wheel column is readable, or nil when this is not one.
        /// `selection-only` when the current value survives as a child node (an
        /// Android `NumberPicker`), `opaque` when the control publishes nothing at
        /// all. Either way its unselected values are pixels and the control must be
        /// driven with `swipe`. Kept identical to the Kotlin twin.
        func wheelMarker(_ node: Node) -> String? {
            guard node.suspectedWheel else { return nil }
            // A wheel that publishes its own state — see the Kotlin twin. The pitch is
            // the number a caller used to measure off a screenshot before calibrating
            // a swipe by trial.
            if let value = node.wheelValue(), let index = node.wheelIndex(),
               let min = node.wheelMin(), let max = node.wheelMax() {
                var out = "value=\"\(value)\" \(index - min + 1)/\(max - min + 1)"
                if let pitch = node.wheelRowHeightPx() {
                    out += " pitch=\(pitch)px"
                    // `height / 3` is the platform default, not a reading.
                    if node.wheelRowHeightEstimated() { out += "~" }
                }
                if !node.wheelItems().isEmpty { out += " items" }
                return out
            }
            var seen = Set<String>()
            func hasTextInside(_ ref: String) -> Bool {
                guard let child = snapshot.nodes[ref], seen.insert(ref).inserted else { return false }
                // Blank counts as NO text, like the Kotlin twin's isNullOrBlank:
                // a cleared NumberPicker input holds " ", and `selection-only`
                // would send the agent to read a value that is whitespace.
                if ref != node.ref,
                   !(child.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return true
                }
                return child.children.contains(where: hasTextInside)
            }
            return hasTextInside(node.ref) ? "selection-only" : "opaque"
        }

        var items: [CompactItem] = []
        // Seen-set, matching the document-order contract used everywhere else
        // (`refsInDocumentOrder`, `SemanticTree.firstNode`): a children cycle in
        // a malformed snapshot must not recurse forever, and a ref reachable
        // under two parents is one item, not two.
        var seenRefs = Set<String>()
        func visit(_ ref: String, _ windowRef: String?) {
            guard seenRefs.insert(ref).inserted, let node = snapshot.nodes[ref] else { return }
            let currentWindow = node.kind == .window ? node.ref : windowRef
            // Same targeting-signal test as the semantic tree, plus a visibility
            // filter: the compact view is for acting now, so a hidden-but-labelled
            // node is intentionally omitted here even though the semantic tree keeps it.
            if node.hasTargetingSignal() && node.isVisible {
                items.append(
                    CompactItem(
                        ref: node.ref,
                        role: node.role ?? node.typeName,
                        testId: node.testId,
                        resourceId: node.resourceId,
                        // A control's VALUE owns the label slot and its NAME gets its
                        // own whenever the node carries both — see the Kotlin twin,
                        // where the component-library selects that forced this beyond
                        // text fields are written down. On a VALUE-BEARING node (a text
                        // field) the quoted slot means "what it holds", so an accessible
                        // name must not sit there: an empty field would read exactly
                        // like a filled one. It goes to `name:` instead, and the absent
                        // quoted value is the reading "empty".
                        label: (node.text?.isEmpty == false ? node.text : nil)
                            ?? (valueBearing(node) ? nil : node.contentDescription),
                        frame: node.frame,
                        isEnabled: node.isEnabled,
                        isInteractive: node.isInteractive,
                        windowRef: currentWindow,
                        isFocused: node.isFocused,
                        checked: node.checked,
                        expanded: node.expanded,
                        hasPopup: node.domHasPopup(),
                        placeholder: node.placeholder(),
                        name: (!(node.text ?? "").isEmpty && node.contentDescription != node.text)
                            || valueBearing(node) ? node.contentDescription : nil,
                        invalid: node.domInvalidMessage(),
                        occludedBy: occluderOf(node, windowRef: currentWindow),
                        scroll: node.scroll,
                        wheel: wheelMarker(node),
                        domUnavailable: node.domUnavailable(),
                        domCappedAt: node.domCappedAt(),
                        crossOriginFrame: node.domCrossOriginFrame(),
                        frameOpaque: node.domFrameOpaque(),
                        frameProbe: node.domFrameProbe(),
                        geometryApprox: node.domGeometryApprox(),
                        domKernelUnsupported: node.domKernelUnsupported(),
                        pixelsUnavailable: node.pixelsUnavailable(),
                        screencapBlank: node.screencapBlank()
                    )
                )
            }
            for c in node.children { visit(c, currentWindow) }
        }
        visit(snapshot.rootRef, nil)
        let folded = collapseWrappers(snapshot, items)
        let kept = keepMostActionable(folded.items, maxItems: maxItems)
        return CompactObservation(
            capturedAtMillis: snapshot.capturedAtMillis,
            screen: snapshot.screen,
            items: kept,
            collapsedWrappers: folded.collapsed,
            truncatedItems: folded.items.count - kept.count
        )
    }
}

/// The item list after folding, and how many anonymous layers went into it.
private struct Folded {
    let items: [CompactItem]
    let collapsed: Int
}

/// How much bigger than the node it wraps a layer may be and still be a wrapper.
private let wrapperAreaRatio = 2.0

/// Fold anonymous layers into the named node they sit on — the Swift twin of
/// reticle-core's `collapseWrappers`, which carries the full rationale.
///
/// Measured here: a `UIPickerView` row is three compact lines (the cell, the
/// label, the cell's content view), two of them anonymous rectangles at the same
/// place — 86 lines for a two-column wheel, 46 carrying nothing actionable. A
/// layer folds only when it has no identity of its own, a named item's tap point
/// falls inside it, it HUGS that item (at least as large, at most
/// `wrapperAreaRatio`x its area), the two are related, and it is neither a
/// window/application node nor the focused one. The survivor inherits
/// `isInteractive`, and nothing leaves the snapshot.
private func collapseWrappers(_ snapshot: Snapshot, _ items: [CompactItem]) -> Folded {
    func node(_ item: CompactItem) -> Node? { snapshot.nodes[item.ref] }
    func identified(_ item: CompactItem) -> Bool {
        guard let n = node(item) else { return true } // unknown node: never fold what we can't inspect
        // `name` counts as much as `label`: a value-bearing node's accessible name
        // travels in that slot, and folding such a field into a neighbouring row
        // would drop the only thing that says which field it is.
        return item.testId != nil || item.resourceId != nil || item.label != nil || item.name != nil
            || item.scroll != nil || item.wheel != nil
            || !n.regions.isEmpty || n.charGrid != nil || n.suspectedMultiRegion
            || n.custom["domCssSelector"] != nil
    }
    func area(_ item: CompactItem) -> Double {
        guard let f = item.frame else { return 0 }
        return f.width * f.height
    }
    // Ancestor sets are memoized per ref: `related` runs once per
    // (anonymous, named) pair, and this function is on the wait poll's hot
    // path — walking the parent chain with a fresh Set per PAIR made a long
    // list cost millions of allocations per poll. One walk per ref, O(1)
    // membership per pair, same cycle guard. Kept identical to the Kotlin twin.
    var ancestorSets: [String: Set<String>] = [:]
    func ancestorsOf(_ node: Node) -> Set<String> {
        if let cached = ancestorSets[node.ref] { return cached }
        var out = Set<String>()
        var current = node.parentRef.flatMap { snapshot.nodes[$0] }
        while let c = current, out.insert(c.ref).inserted {
            current = c.parentRef.flatMap { snapshot.nodes[$0] }
        }
        ancestorSets[node.ref] = out
        return out
    }
    func related(_ na: Node, _ nb: Node) -> Bool {
        if let pa = na.parentRef, pa == nb.parentRef { return true }
        return ancestorsOf(na).contains(nb.ref) || ancestorsOf(nb).contains(na.ref)
    }

    // Named candidates with node, frame and area resolved ONCE — the anchor
    // scan re-derived all three per pair. Entries whose node is missing from
    // the snapshot are excluded up front: `related` could never hold for them
    // (order among the rest is preserved, so anchor choice is unchanged).
    struct NamedEntry {
        let item: CompactItem
        let node: Node
        let frame: Rect
        let area: Double
    }
    let named: [NamedEntry] = items.compactMap { item in
        guard identified(item), let frame = item.frame else { return nil }
        let a = area(item)
        guard a > 0, let n = node(item) else { return nil }
        return NamedEntry(item: item, node: n, frame: frame, area: a)
    }
    if named.isEmpty { return Folded(items: items, collapsed: 0) }
    var absorbedInteractive = Set<String>()
    var dropped = Set<String>()
    for item in items {
        guard let n = node(item) else { continue }
        if n.kind == .window || n.kind == .application { continue }
        if n.isFocused || identified(item) { continue }
        guard let frame = item.frame else { continue }
        let selfArea = area(item)
        if selfArea <= 0 { continue }
        let anchor = named.first { other in
            frame.contains(other.frame.centerX, other.frame.centerY)
                && other.area <= selfArea && selfArea <= wrapperAreaRatio * other.area
                && related(n, other.node)
        }
        guard let anchor else { continue }
        dropped.insert(item.ref)
        if item.isInteractive { absorbedInteractive.insert(anchor.item.ref) }
    }
    if dropped.isEmpty { return Folded(items: items, collapsed: 0) }
    let kept = items.filter { !dropped.contains($0.ref) }.map { item -> CompactItem in
        guard absorbedInteractive.contains(item.ref), !item.isInteractive else { return item }
        var copy = item
        copy.isInteractive = true
        return copy
    }
    return Folded(items: kept, collapsed: dropped.count)
}

public struct CompactItem: Codable, Sendable {
    public var ref: String
    public var role: String
    public var testId: String?
    public var resourceId: String?
    public var label: String?
    public var frame: Rect?
    public var isEnabled: Bool
    public var isInteractive: Bool
    /// The in-app window this item belongs to, when it is inside one. A flat list
    /// from a stacked screen interleaves two windows by geometry; `occludedBy`
    /// carries this only indirectly and is overloaded with the keyboard and
    /// same-window popup cases.
    public var windowRef: String?
    /// True when this node holds input focus — where typed text will go. At most
    /// one item in an observation carries it.
    public var isFocused: Bool
    /// Toggle state when this item is a checkable control, nil when it is not one.
    /// Rendered as ` checked` / ` unchecked` / ` checked:mixed`. Nil and `.off`
    /// are different answers and stay different: a consent row used to render
    /// identically before and after a tap ticked it. See the Kotlin twin.
    public var checked: CheckedState?
    /// Disclosure state when this item declares one, nil otherwise. Rendered as
    /// ` expanded` / ` collapsed`. The only evidence a tap on a div-built dropdown
    /// did anything, since its options do not exist until it opens.
    public var expanded: Bool?
    /// What kind of popup this item declares it opens (`aria-haspopup`), rendered
    /// as ` popup:<kind>`. The cue that an empty subtree is expected, not a
    /// capture failure.
    public var hasPopup: String?
    /// A DOM input's `placeholder`. Never merged into `label` — a placeholder is
    /// what a field ASKS for, `label` is what it HOLDS, and folding the two made
    /// an empty field and a filled one project identically.
    public var placeholder: String?
    /// A text field's accessible NAME. Rendered as ` name:"…"` and never merged
    /// into `label` for the same reason `placeholder` is not: the name is what the
    /// field is FOR, `label` is what it HOLDS, and one slot cannot carry both.
    public var name: String?
    /// Set when the field declares itself invalid (`aria-invalid`), carrying its
    /// `aria-describedby` message (empty when it names none). Without it a
    /// validation error is a sibling node belonging to nothing.
    public var invalid: String?
    /// What sits on top of this node's tap point, when anything does: the ref
    /// of a higher z-order window (a dialog/popup covering a background page),
    /// or `CompactObservation.occluderKeyboard` for the system keyboard. A tap
    /// dispatched at this item would land on the occluder instead.
    public var occludedBy: String?
    /// Scroll capability when this item is a scrollable container — how an agent
    /// tells "this selector doesn't exist" from "it isn't bound yet".
    public var scroll: ScrollInfo?
    /// `"opaque"` / `"selection-only"` when this item is a wheel column, else nil.
    /// Rendered as `wheel:<value>` — the honest-boundary marker for a control whose
    /// candidate values exist only as pixels. See `Node.suspectedWheel`.
    public var wheel: String?
    /// True when this node hosts a web view whose DOM could not be read at capture
    /// time (a JS modal blocking the page's thread, JS off, or a read that outran
    /// its budget). Without it, "no DOM nodes" and "this web view is empty" are the
    /// same observation.
    public var domUnavailable: Bool
    /// Set when this web view's DOM walk stopped at the traversal's node cap,
    /// carrying how many nodes it did capture. Rendered as ` dom:capped(N)`. The
    /// nodes past it were never captured, so no `ui tree` can reach them.
    public var domCappedAt: Int64?
    /// True when this is a frame whose document is unreadable by browser policy.
    /// Rendered as ` iframe:cross-origin`. The absence it explains is
    /// indistinguishable from a frame still loading, so without it the honest
    /// answer reads as "try again". See the Kotlin twin.
    public var crossOriginFrame: Bool
    /// Why this frame's subtree is empty when the reason is NOT origin policy:
    /// `"sandboxed"` (the page's own `sandbox` withheld same-origin access, on a
    /// frame that may well be same-site) or `"not-loaded"` (a pending `src`, the one
    /// case where retrying IS right). Rendered as ` iframe:<reason>`;
    /// `"cross-origin"` keeps `crossOriginFrame` above, so exactly one marker
    /// appears. See the Kotlin twin.
    public var frameOpaque: String?
    /// Why a walled frame was not read in its own context either, when the platform can
    /// do that at all: `"needs-reload"`, `"budget"`, `"depth-budget"`, `"no-handle"`,
    /// `"failed"`. Rendered as ` iframe:probe-<reason>`, BESIDE the wall marker rather
    /// than instead of it — the wall says what the page allows, this says whether the one
    /// mechanism that can cross it got a turn. See the Kotlin twin.
    public var frameProbe: String?
    /// True when a frame in this item's chain is rotated or skewed: `frame` is the
    /// axis-aligned hull of the real box, so its centre may sit outside the element.
    /// Rendered as ` geometry:approx`. See the Kotlin twin.
    public var geometryApprox: Bool
    /// True when this node is a suspected third-party WebView kernel (X5/UC): no
    /// DOM bridge exists for it at all — a structural boundary, not a degrade.
    public var domKernelUnsupported: Bool
    /// True when this node's pixels are missing from an IN-PROCESS screenshot (an
    /// iOS keyboard host window, an Android `SurfaceView`). The picture is not a
    /// second opinion for these — it silently omits them.
    public var pixelsUnavailable: Bool
    /// True when this window's DEVICE-level capture is blanked (Android
    /// `FLAG_SECURE`) while the in-process one is not. The complement of
    /// `pixelsUnavailable`.
    public var screencapBlank: Bool

    public init(
        ref: String,
        role: String,
        testId: String? = nil,
        resourceId: String? = nil,
        label: String? = nil,
        frame: Rect? = nil,
        isEnabled: Bool = true,
        isInteractive: Bool = false,
        windowRef: String? = nil,
        isFocused: Bool = false,
        checked: CheckedState? = nil,
        expanded: Bool? = nil,
        hasPopup: String? = nil,
        placeholder: String? = nil,
        name: String? = nil,
        invalid: String? = nil,
        occludedBy: String? = nil,
        scroll: ScrollInfo? = nil,
        wheel: String? = nil,
        domUnavailable: Bool = false,
        domCappedAt: Int64? = nil,
        crossOriginFrame: Bool = false,
        frameOpaque: String? = nil,
        frameProbe: String? = nil,
        geometryApprox: Bool = false,
        domKernelUnsupported: Bool = false,
        pixelsUnavailable: Bool = false,
        screencapBlank: Bool = false
    ) {
        self.ref = ref
        self.role = role
        self.testId = testId
        self.resourceId = resourceId
        self.label = label
        self.frame = frame
        self.isEnabled = isEnabled
        self.isInteractive = isInteractive
        self.windowRef = windowRef
        self.isFocused = isFocused
        self.checked = checked
        self.expanded = expanded
        self.hasPopup = hasPopup
        self.placeholder = placeholder
        self.name = name
        self.invalid = invalid
        self.occludedBy = occludedBy
        self.scroll = scroll
        self.wheel = wheel
        self.domUnavailable = domUnavailable
        self.domCappedAt = domCappedAt
        self.crossOriginFrame = crossOriginFrame
        self.frameOpaque = frameOpaque
        self.frameProbe = frameProbe
        self.geometryApprox = geometryApprox
        self.domKernelUnsupported = domKernelUnsupported
        self.pixelsUnavailable = pixelsUnavailable
        self.screencapBlank = screencapBlank
    }

    /// One-line rendering for agent-facing text output. Matches reticle-core's `line()`.
    public func line() -> String {
        let selector: String
        if let testId { selector = "#\(testId)" }
        else if let resourceId { selector = "@\(resourceId)" }
        else { selector = ref }
        let labelPart = label.map { " \"\($0.clipCodePoints(40))\"" } ?? ""
        let framePart = frame.map { " [\($0.intDescription)]" } ?? ""
        var state = ""
        if !isEnabled { state += " disabled" }
        if isInteractive { state += " tappable" }
        if isFocused { state += " focused" }
        switch checked {
        case .on: state += " checked"
        case .off: state += " unchecked"
        case .mixed: state += " checked:mixed"
        case nil: break
        }
        switch expanded {
        case .some(true): state += " expanded"
        case .some(false): state += " collapsed"
        case nil: break
        }
        if let hasPopup { state += " popup:\(hasPopup)" }
        if let name { state += " name:\"\(name.clipCodePoints(40))\"" }
        if let placeholder { state += " placeholder:\"\(placeholder.clipCodePoints(40))\"" }
        if let invalid {
            state += invalid.isEmpty ? " invalid" : " invalid:\"\(invalid.clipCodePoints(40))\""
        }
        if let occludedBy { state += " occluded-by:\(occludedBy)" }
        if let scroll, !scroll.describe().isEmpty { state += " " + scroll.describe() }
        if let wheel { state += " wheel:\(wheel)" }
        if domUnavailable { state += " dom:unavailable" }
        if let domCappedAt { state += " dom:capped(\(domCappedAt))" }
        if crossOriginFrame { state += " iframe:cross-origin" }
        else if let frameOpaque, !frameOpaque.isEmpty { state += " iframe:\(frameOpaque)" }
        if let frameProbe, !frameProbe.isEmpty { state += " iframe:probe-\(frameProbe)" }
        if geometryApprox { state += " geometry:approx" }
        if domKernelUnsupported { state += " dom:unsupported-kernel" }
        if pixelsUnavailable { state += " pixels:unavailable" }
        if screencapBlank { state += " screencap:blank" }
        return "\(selector) \(role)\(labelPart)\(framePart)\(state)"
    }

    private enum CodingKeys: String, CodingKey {
        case ref, role, testId, resourceId, label, frame, isEnabled, isInteractive
        case isFocused, checked, expanded, hasPopup, placeholder, name, invalid, windowRef, occludedBy, scroll, wheel
        case domUnavailable, domCappedAt, crossOriginFrame, frameOpaque, frameProbe, geometryApprox
        case domKernelUnsupported, pixelsUnavailable, screencapBlank
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ref, forKey: .ref)
        try c.encode(role, forKey: .role)
        try c.encodeIfPresent(testId, forKey: .testId)
        try c.encodeIfPresent(resourceId, forKey: .resourceId)
        try c.encodeIfPresent(label, forKey: .label)
        try c.encodeIfPresent(frame, forKey: .frame)
        if !isEnabled { try c.encode(isEnabled, forKey: .isEnabled) }
        if isInteractive { try c.encode(isInteractive, forKey: .isInteractive) }
        try c.encodeIfPresent(windowRef, forKey: .windowRef)
        if isFocused { try c.encode(isFocused, forKey: .isFocused) }
        try c.encodeIfPresent(checked, forKey: .checked)
        try c.encodeIfPresent(expanded, forKey: .expanded)
        try c.encodeIfPresent(hasPopup, forKey: .hasPopup)
        try c.encodeIfPresent(placeholder, forKey: .placeholder)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(invalid, forKey: .invalid)
        try c.encodeIfPresent(occludedBy, forKey: .occludedBy)
        try c.encodeIfPresent(scroll, forKey: .scroll)
        try c.encodeIfPresent(wheel, forKey: .wheel)
        if domUnavailable { try c.encode(domUnavailable, forKey: .domUnavailable) }
        try c.encodeIfPresent(domCappedAt, forKey: .domCappedAt)
        if crossOriginFrame { try c.encode(crossOriginFrame, forKey: .crossOriginFrame) }
        try c.encodeIfPresent(frameOpaque, forKey: .frameOpaque)
        try c.encodeIfPresent(frameProbe, forKey: .frameProbe)
        if geometryApprox { try c.encode(geometryApprox, forKey: .geometryApprox) }
        if domKernelUnsupported { try c.encode(domKernelUnsupported, forKey: .domKernelUnsupported) }
        if pixelsUnavailable { try c.encode(pixelsUnavailable, forKey: .pixelsUnavailable) }
        if screencapBlank { try c.encode(screencapBlank, forKey: .screencapBlank) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ref = try c.decode(String.self, forKey: .ref)
        role = try c.decode(String.self, forKey: .role)
        testId = try c.decodeIfPresent(String.self, forKey: .testId)
        resourceId = try c.decodeIfPresent(String.self, forKey: .resourceId)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        frame = try c.decodeIfPresent(Rect.self, forKey: .frame)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        isInteractive = try c.decodeIfPresent(Bool.self, forKey: .isInteractive) ?? false
        windowRef = try c.decodeIfPresent(String.self, forKey: .windowRef)
        isFocused = try c.decodeIfPresent(Bool.self, forKey: .isFocused) ?? false
        checked = try c.decodeIfPresent(CheckedState.self, forKey: .checked)
        expanded = try c.decodeIfPresent(Bool.self, forKey: .expanded)
        hasPopup = try c.decodeIfPresent(String.self, forKey: .hasPopup)
        placeholder = try c.decodeIfPresent(String.self, forKey: .placeholder)
        invalid = try c.decodeIfPresent(String.self, forKey: .invalid)
        occludedBy = try c.decodeIfPresent(String.self, forKey: .occludedBy)
        scroll = try c.decodeIfPresent(ScrollInfo.self, forKey: .scroll)
        wheel = try c.decodeIfPresent(String.self, forKey: .wheel)
        domUnavailable = try c.decodeIfPresent(Bool.self, forKey: .domUnavailable) ?? false
        domCappedAt = try c.decodeIfPresent(Int64.self, forKey: .domCappedAt)
        crossOriginFrame = try c.decodeIfPresent(Bool.self, forKey: .crossOriginFrame) ?? false
        frameOpaque = try c.decodeIfPresent(String.self, forKey: .frameOpaque)
        frameProbe = try c.decodeIfPresent(String.self, forKey: .frameProbe)
        geometryApprox = try c.decodeIfPresent(Bool.self, forKey: .geometryApprox) ?? false
        domKernelUnsupported = try c.decodeIfPresent(Bool.self, forKey: .domKernelUnsupported) ?? false
        pixelsUnavailable = try c.decodeIfPresent(Bool.self, forKey: .pixelsUnavailable) ?? false
        screencapBlank = try c.decodeIfPresent(Bool.self, forKey: .screencapBlank) ?? false
    }
}

/// Which items survive the cap when the screen has more than fits.
///
/// Twin of the Kotlin `keepMostActionable`, where the measurement is written down:
/// a hybrid form led with a decorative digit-roller whose 27 hidden list items ate
/// the whole budget, so the projection showed a screen of odometer digits and not
/// one of the form's inputs, labels or its submit button.
///
/// Rank 2 is a control, rank 1 is nameable content, rank 0 is scenery. Ranks fill
/// in order and each keeps DOCUMENT order inside itself, so what survives still
/// reads top-to-bottom as it appears on screen.
private func keepMostActionable(_ items: [CompactItem], maxItems: Int) -> [CompactItem] {
    if items.count <= maxItems { return items }
    let ranked = items.enumerated().sorted { a, b in
        let ra = rank(of: a.element), rb = rank(of: b.element)
        if ra != rb { return ra > rb }
        return a.offset < b.offset
    }
    return ranked.prefix(maxItems).sorted { $0.offset < $1.offset }.map(\.element)
}

/// Does the quoted slot on this node's line mean "what it HOLDS"? See the Kotlin
/// twin, which carries the measurement.
private func valueBearing(_ node: Node) -> Bool { node.role == "textField" }

/// How much of the cap this item deserves — see `keepMostActionable`.
private func rank(of item: CompactItem) -> Int {
    if item.isInteractive || controlRoles.contains(item.role) { return 2 }
    if item.testId != nil || item.resourceId != nil { return 1 }
    let label = item.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return label.isEmpty && name.isEmpty ? 0 : 1
}

/// Roles that are a control even when the platform did not mark them interactive —
/// a disabled input is still what the caller is looking for, and a DOM checkbox
/// whose handler lives in JS is not flagged tappable at all.
private let controlRoles: Set<String> = [
    "button", "textField", "checkbox", "radio", "switch", "slider", "link", "menuItem", "tab",
]
