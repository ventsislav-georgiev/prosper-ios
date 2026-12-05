import XCTest
import UIKit
@testable import Prosper

/// The keycaps: what they say, and how they answer a finger.
final class ShortcutCapTests: XCTestCase {

    private func key(_ id: String) throws -> ShortcutKey {
        if id == oldPasteImg.id { return oldPasteImg }   // #1521: gone from the catalog, still in saved bars
        return try XCTUnwrap(Shortcuts.Bar.terminal.catalog.first { $0.id == id }, "no \(id) in the catalog")
    }

    // MARK: what the caps say

    /// esc and tab are words. `escape` and the indent arrows are guessed, not read.
    func testEscAndTabAreWordsNotGlyphs() throws {
        for id in ["esc", "tab", "stab"] {
            XCTAssertNil(try key(id).systemImage, "\(id) should render its label")
        }
        XCTAssertEqual(try key("esc").label, "esc")
        XCTAssertEqual(try key("tab").label, "tab")
    }

    /// The newline cap must not wear the keyboard's own return glyph — it sits inches from
    /// the real return key and does the opposite (newline, no submit).
    func testNoCapImpersonatesTheReturnKey() {
        for k in Shortcuts.catalog {
            XCTAssertNotEqual(k.systemImage, "arrow.turn.down.left",
                              "\(k.id) is wearing the keyboard's return glyph")
        }
        XCTAssertNil(Shortcuts.catalog.first { $0.id == "snl" }?.systemImage)
    }

    /// ctrl is one centred word. It used to be a big "^" over a tiny caption, which read as
    /// a cap with a hole in the middle.
    func testCtrlIsASingleWord() throws {
        let ctrl = try key("ctrl")
        XCTAssertEqual(ctrl.label, "ctrl")
        XCTAssertNil(ctrl.systemImage)
        XCTAssertEqual(ctrl.kind, .ctrl)
    }

    /// Every default resolves to a real catalog entry, and ids are unique — a typo here
    /// silently drops a key off the bar.
    func testDefaultsResolveAndIdsAreUnique() {
        XCTAssertEqual(Shortcuts.defaults.map(\.id), ["paste", "tab", "up", "down", "left", "right", "home", "menu",
                                                       "esc", "ctrl", "wordBack", "wordNext", "pgup", "pgdn", "end", "enter"])
        XCTAssertEqual(Set(Shortcuts.catalog.map(\.id)).count, Shortcuts.catalog.count)
    }

    /// #1521: one Paste key; paste img is offered nowhere, nor in either bar's default.
    func testNoPasteImageKeyOffered() {
        for bar in [Shortcuts.Bar.terminal, .toolbar] {
            XCTAssertFalse((bar.catalog + bar.defaults).contains { $0.id == "pasteImg" || $0.kind == .pasteImage }, "\(bar)")
        }
    }

    /// #1521: a saved bar's paste img, in place: Paste with no paste in the bar, else ← with no ←,
    /// else dropped. The old default, never customised, loads today's; so does the operator's bar
    /// (the old one with ⌘ in slot 8).
    func testSavedPasteImageMigrates() throws {
        defer { clearSavedShortcuts() }
        let cases: [([String], [String])] = [
            (["esc", "pasteImg", "enter"], ["esc", "paste", "enter"]),
            (["paste", "pasteImg", "up", "enter"], ["paste", "left", "up", "enter"]),
            (["pasteImg", "esc", "paste", "enter"], ["left", "esc", "paste", "enter"]),
            (["paste", "pasteImg", "left", "enter"], ["paste", "left", "enter"]),
            (["paste", "pasteImg", "up", "down", "tab", "right", "home", "menu",
              "esc", "ctrl", "wordBack", "wordNext", "pgup", "pgdn", "end", "enter"], Shortcuts.defaults.map(\.id)),
            (["paste", "pasteImg", "up", "down", "tab", "right", "home", "redraw",
              "esc", "ctrl", "wordBack", "wordNext", "pgup", "pgdn", "end", "enter"],
             ["paste", "left", "up", "down", "tab", "right", "home", "redraw",
              "esc", "ctrl", "wordBack", "wordNext", "pgup", "pgdn", "end", "enter"]),
            (["paste", "pasteImg", "up", "down", "tab", "right", "home", "insert",
              "esc", "ctrl", "wordBack", "wordNext", "pgup", "pgdn", "end", "enter"], Shortcuts.defaults.map(\.id)),
        ]
        for (saved, want) in cases {
            Shortcuts.save(try saved.map(key))
            XCTAssertEqual(Shortcuts.load().map(\.id), want, "\(saved)")
        }
    }

    /// VoiceOver reads the key's label, not the SF Symbol name of an icon cap.
    func testCapsReadTheirLabels() {
        clearSavedShortcuts()
        func caps(_ v: UIView) -> [KeyCapButton] { v.subviews.flatMap { ($0 as? KeyCapButton).map { [$0] } ?? caps($0) } }
        let bar = ShortcutBar()
        bar.layoutIfNeeded()   // the caps join the bar's rows on layout
        XCTAssertEqual(caps(bar).compactMap(\.accessibilityLabel).sorted(), Shortcuts.defaults.map(\.label).sorted())
    }

    // MARK: how the caps split across the bar's rows

    func testKeysThatFitStayInOneRow() {
        // 3·50 + 2·6 = 162 ≤ 162
        XCTAssertEqual(ShortcutBar.rowSplit(widths: [50, 50, 50], spacing: 6, available: 162), 3)
    }

    /// Overflow → the in-order split whose ALIGNED grid is narrowest.
    /// [100, 40, 40, 40, 100] at 6 spacing, 200 available (total 344), grid columns:
    /// k=1 → 100,40,40,100 = 298 · k=2 → 100,40,100 = 252 · k=3 → 100,100,40 = 252 ·
    /// k=4 → 100,40,40,40 = 238 — pairing the two wide caps in one column wins.
    func testOverflowSplitsForTheNarrowestAlignedGrid() {
        XCTAssertEqual(ShortcutBar.rowSplit(widths: [100, 40, 40, 40, 100], spacing: 6, available: 200), 4)
        // [120, 30, 30, 30] (total 228 > 200): k=1 → 120,30,30 = 192 · k=2 → 120,30 = 156 ·
        // k=3 → 120,30,30 = 192.
        XCTAssertEqual(ShortcutBar.rowSplit(widths: [120, 30, 30, 30], spacing: 6, available: 200), 2)
    }

    /// Ties go to the fuller top row: [50, 50, 50] → k=1 and k=2 both give a 106 grid.
    func testAlignedSplitTieGoesToTheFullerTopRow() {
        XCTAssertEqual(ShortcutBar.rowSplit(widths: [50, 50, 50], spacing: 6, available: 150), 2)
    }

    /// Column i = the wider of its two caps; the longer row's tail keeps its own width.
    func testColumnWidths() {
        XCTAssertEqual(ShortcutBar.columnWidths(top: [40, 90, 30], bottom: [60, 50, 30]), [60, 90, 30])
        XCTAssertEqual(ShortcutBar.columnWidths(top: [40, 90, 30, 70], bottom: [60, 50]), [60, 90, 30, 70])
        XCTAssertEqual(ShortcutBar.columnWidths(top: [40], bottom: [60, 25]), [60, 25])
        XCTAssertEqual(ShortcutBar.columnWidths(top: [], bottom: []), [])
    }

    /// The default set at iPhone 17 width (402 pt; narrower phones squeeze, see
    /// testDefaultBarFitsTheNarrowPhones): every column's two caps share an edge and a
    /// width, and a one-row set keeps natural widths.
    @MainActor
    func testTwoRowBarColumnsLineUp() throws {
        let saved = Shortcuts.shared().string(forKey: Shortcuts.storageKey)
        let old = UserDefaults.standard.string(forKey: Shortcuts.storageKey)   // shared() migrates it into an empty group
        defer {
            if let saved { Shortcuts.shared().set(saved, forKey: Shortcuts.storageKey) }
            else { Shortcuts.shared().removeObject(forKey: Shortcuts.storageKey) }
            UserDefaults.standard.set(old, forKey: Shortcuts.storageKey)
        }
        let ids = Shortcuts.defaults.map(\.id)
        Shortcuts.save(try ids.map(key))

        let bar = ShortcutBar()
        bar.frame = CGRect(x: 0, y: 0, width: 402, height: 86)
        bar.layoutIfNeeded()
        XCTAssertEqual(bar.rowCount, 2)
        func rows(_ v: UIView) -> [UIStackView] {
            v.subviews.flatMap { s -> [UIStackView] in
                if let st = s as? UIStackView, st.axis == .horizontal { return [st] }
                return rows(s)
            }
        }
        let r = rows(bar)
        XCTAssertEqual(r.count, 2)
        let top = r[0].arrangedSubviews.map { $0.convert($0.bounds, to: bar) }
        let bottom = r[1].arrangedSubviews.map { $0.convert($0.bounds, to: bar) }
        XCTAssertEqual(top.count + bottom.count, ids.count)
        print("141-grid top=\(top.map(\.width)) bottom=\(bottom.map(\.width))",
              "natural=\(r.flatMap(\.arrangedSubviews).compactMap { ($0 as? KeyCapButton)?.naturalWidth })")
        func scrollView(_ v: UIView) -> UIScrollView? {
            v.superview.flatMap { $0 as? UIScrollView ?? scrollView($0) }
        }
        func fillsRow(_ row: UIStackView) throws {
            let sv = try XCTUnwrap(scrollView(row))
            let last = try XCTUnwrap(row.arrangedSubviews.last)
            let maxX = last.convert(last.bounds, to: sv).maxX
            XCTAssertEqual(maxX, sv.bounds.width - ShortcutBar.glowRoom, accuracy: 1, "row fills the bar")   // less its glow room (#642)
            XCTAssertLessThanOrEqual(sv.contentSize.width, sv.bounds.width + 0.01, "not scrollable")
        }
        try fillsRow(r[0])
        for i in 0..<min(top.count, bottom.count) {
            XCTAssertEqual(top[i].minX, bottom[i].minX, accuracy: 0.5, "column \(i) left edge")
            XCTAssertEqual(top[i].width, bottom[i].width, accuracy: 0.5, "column \(i) width")
        }
        for cap in r.flatMap(\.arrangedSubviews) {
            let c = try XCTUnwrap(cap as? KeyCapButton)
            XCTAssertGreaterThanOrEqual(c.frame.width + 0.5, c.naturalWidth)
            XCTAssertGreaterThanOrEqual(c.frame.width, 36, "a cap is never narrower than it is tall")
            // Glyph stays centered in a widened cap.
            if c.frame.width > c.naturalWidth + 1 {
                let glyph = try XCTUnwrap(c.titleLabel?.superview != nil && !(c.titleLabel?.text ?? "").isEmpty
                                          ? c.titleLabel : c.imageView)
                XCTAssertEqual(glyph.convert(glyph.bounds, to: c).midX, c.bounds.midX, accuracy: 1,
                               "\(c.titleLabel?.text ?? "image") glyph off-center")
            }
        }

        // Few keys → one row, stretched to fill after a rebuild.
        Shortcuts.save(try ["esc", "tab"].map(key))
        bar.reload()
        bar.layoutIfNeeded()
        XCTAssertEqual(bar.rowCount, 1)
        try fillsRow(rows(bar)[0])
    }

    func testFilledScalesOnlyWhenItFits() {
        let w: [CGFloat] = [40, 60, 100]
        let f = ShortcutBar.filled(w, spacing: 6, available: 300)
        XCTAssertEqual(f.reduce(0, +) + 12, 300, accuracy: 0.5)
        XCTAssertLessThanOrEqual(f.reduce(0, +) + 12, 300)
        XCTAssertEqual(f[2] / f[0], 2.5, accuracy: 0.05)
        XCTAssertEqual(ShortcutBar.filled(w, spacing: 6, available: 150), w)
        XCTAssertEqual(ShortcutBar.filled([], spacing: 6, available: 150), [])
    }

    /// One key never splits, even when it alone is wider than the bar; no keys → nothing on top.
    func testOneKeyAndNoKeys() {
        XCTAssertEqual(ShortcutBar.rowSplit(widths: [500], spacing: 6, available: 200), 1)
        XCTAssertEqual(ShortcutBar.rowSplit(widths: [], spacing: 6, available: 200), 0)
    }

    // MARK: how the caps answer a finger

    @MainActor
    func testPressLiftsTheFillAndSinksTheCap() {
        var cfg = UIButton.Configuration.plain()
        cfg.background.backgroundColor = .black
        let cap = KeyCapButton(configuration: cfg)
        cap.idleFill = .black
        cap.pressedFill = .blue
        cap.idleGlow = 0.5

        XCTAssertEqual(cap.configuration?.background.backgroundColor, .black)
        XCTAssertEqual(cap.transform, .identity)

        cap.isHighlighted = true
        XCTAssertEqual(cap.configuration?.background.backgroundColor, .blue, "fill lifts under the finger")
        XCTAssertEqual(cap.layer.shadowOpacity, 1, "and the halo flares")
        XCTAssertLessThan(cap.transform.a, 1, "and the cap sinks")

        cap.isHighlighted = false
        XCTAssertEqual(cap.configuration?.background.backgroundColor, .black)
        XCTAssertEqual(cap.layer.shadowOpacity, 0.5, "back to its resting glow")
    }

    /// The ctrl cap flips armed/idle by reassigning `idleFill`, which has to take effect
    /// even when nothing is being pressed.
    @MainActor
    func testChangingTheRestingFillAppliesImmediately() {
        let cap = KeyCapButton(configuration: .plain())
        cap.idleFill = .red
        XCTAssertEqual(cap.configuration?.background.backgroundColor, .red)
        cap.idleGlow = 0.9
        XCTAssertEqual(cap.layer.shadowOpacity, 0.9)
    }

    func testEnterSendsCRAndIsADefault() {
        let enter = Shortcuts.catalog.first { $0.id == "enter" }
        XCTAssertEqual(enter?.bytes, [0x0d])
        XCTAssertTrue(Shortcuts.defaults.contains { $0.id == "enter" })
    }

    // MARK: sticky modifiers, the send key, the default bar (#450)

    private static func caps(_ v: UIView) -> [KeyCapButton] {
        v.subviews.flatMap { ($0 as? KeyCapButton).map { [$0] } ?? caps($0) }
    }
    /// A bar holding `ids`, laid out at `width`; the stored bar is restored afterwards.
    @MainActor
    private func makeBar(_ ids: [String], width: CGFloat = 402) throws -> ShortcutBar {
        let saved = Shortcuts.shared().string(forKey: Shortcuts.storageKey)
        let old = UserDefaults.standard.string(forKey: Shortcuts.storageKey)   // shared() migrates it into an empty group
        addTeardownBlock {
            if let saved { Shortcuts.shared().set(saved, forKey: Shortcuts.storageKey) }
            else { Shortcuts.shared().removeObject(forKey: Shortcuts.storageKey) }
            UserDefaults.standard.set(old, forKey: Shortcuts.storageKey)
        }
        Shortcuts.save(try ids.map(key))
        let bar = ShortcutBar()
        bar.frame = CGRect(x: 0, y: 0, width: width, height: 86)
        bar.layoutIfNeeded()
        return bar
    }

    func testAltAndShiftAreModifiersBesideCtrl() throws {
        XCTAssertEqual(try key("alt").kind, .alt)
        XCTAssertEqual(try key("alt").label, "alt")
        XCTAssertEqual(try key("shift").kind, .shift)
        XCTAssertEqual(try key("shift").label, "shift")
        XCTAssertEqual(ShortcutKey.Kind(rawValue: "ctrl"), .ctrl, "saved bars encode ctrl as \"ctrl\"")
    }

    /// once = the accent's fill, read as "on"; locked = the same fill plus a bar under the
    /// label, read as "locked"; off = no fill, no bar, no value.
    @MainActor
    func testLockedModifierShowsItsLight() throws {
        let bar = try makeBar(["ctrl", "alt", "shift"])
        let byLabel = Dictionary(uniqueKeysWithValues: Self.caps(bar).map { ($0.accessibilityLabel ?? "", $0) })
        let ctrl = try XCTUnwrap(byLabel["ctrl"]), alt = try XCTUnwrap(byLabel["alt"]), shift = try XCTUnwrap(byLabel["shift"])
        let idleFill = ctrl.configuration?.background.backgroundColor

        bar.modes = [.ctrl: .once, .alt: .locked]
        bar.layoutIfNeeded()

        let ctrlLED = try XCTUnwrap(ctrl.led), altLED = try XCTUnwrap(alt.led), shiftLED = try XCTUnwrap(shift.led)
        XCTAssertTrue(ctrlLED.isHidden, "once shows no light")
        XCTAssertTrue(shiftLED.isHidden, "off shows no light")
        XCTAssertFalse(altLED.isHidden, "locked shows the light")
        XCTAssertEqual(ctrl.accessibilityValue, "on")
        XCTAssertEqual(alt.accessibilityValue, "locked")
        XCTAssertNil(shift.accessibilityValue)
        XCTAssertNotEqual(ctrl.configuration?.background.backgroundColor, idleFill, "once fills the cap")
        XCTAssertEqual(ctrl.configuration?.background.backgroundColor, TerminalKeyboard.Style.accent, "with the accent (#626)")
        XCTAssertEqual(alt.configuration?.background.backgroundColor, ctrl.configuration?.background.backgroundColor,
                       "locked fills the cap like once")
        XCTAssertEqual(shift.configuration?.background.backgroundColor, idleFill, "off keeps the dark card")
        XCTAssertEqual(altLED.backgroundColor, ctrl.configuration?.baseForegroundColor, "the bar is the lit glyph's colour")
        XCTAssertEqual(alt.configuration?.baseForegroundColor, ctrl.configuration?.baseForegroundColor, "locked glyph is the once glyph")
        // #955: a cue past the bar's size — locked rings the cap in the bar's ink; once keeps the hairline.
        XCTAssertEqual(alt.configuration?.background.strokeColor, altLED.backgroundColor, "locked rings the cap in the bar's ink")
        XCTAssertEqual(alt.configuration?.background.strokeWidth, 1.5)
        XCTAssertNotEqual(ctrl.configuration?.background.strokeColor, alt.configuration?.background.strokeColor, "once has no ring")
        XCTAssertEqual(ctrl.configuration?.background.strokeColor, shift.configuration?.background.strokeColor, "once keeps the hairline")
        XCTAssertEqual(ctrl.configuration?.background.strokeWidth, 1)
        XCTAssertEqual(alt.configuration?.background.strokeOutset, -2.5, "inset over the fill, off the backdrop's edge")
        XCTAssertEqual(ctrl.configuration?.background.strokeOutset, 0)

        // The bar: short, centered under the label, inside the cap.
        let led = altLED.frame
        XCTAssertEqual(led.width, 16, accuracy: 1)
        XCTAssertEqual(led.height, 2, accuracy: 0.34)   // one pixel at 3x
        XCTAssertEqual(led.midX, alt.bounds.midX, accuracy: 0.5)
        XCTAssertTrue(alt.bounds.contains(led), "the light sits inside the cap")
        let title = try XCTUnwrap(alt.titleLabel)
        let baseline = title.convert(CGPoint(x: 0, y: title.bounds.midY + title.font.lineHeight / 2 + title.font.descender), to: alt).y
        XCTAssertGreaterThanOrEqual(led.minY - baseline, 4, "the bar sits just under the label")
        XCTAssertLessThanOrEqual(led.minY - baseline, 7, "the bar hugs the label, not the cap's edge")

        bar.modes = [:]
        XCTAssertTrue(altLED.isHidden, "off again hides the light")
        XCTAssertNil(alt.accessibilityValue)
        XCTAssertEqual(alt.configuration?.background.strokeColor, shift.configuration?.background.strokeColor, "off again drops the ring")
        bar.modes = [.alt: .locked]
        bar.layoutIfNeeded()
        XCTAssertEqual(altLED.frame, led, "the bar keeps its place through mode changes")
    }

    /// #955: the locked ring is drawn inside the fill, so it reads on every accent: the cap's outer
    /// edge stays the fill, a few points in is the ink. Rendered, not read off the configuration.
    @MainActor
    func testLockedRingIsInsetOverTheFill() throws {
        let saved = TerminalKeyboard.Style.bar
        addTeardownBlock { TerminalKeyboard.Style.bar = saved }
        let lits: [(String, KeyboardSettings.Theme, KeyboardSettings.Accent)] =
            [("violet", .dark, .violet), ("green", .dark, .green), ("pink", .dark, .pink), ("none", .dark, .none), ("neon", .neon, .violet)]
        for (name, theme, lit) in lits {
            let p = TerminalKeyboard.Style.Palette(theme, accent: lit)
            TerminalKeyboard.Style.bar = p
            let bar = try makeBar(["esc", "ctrl", "alt", "shift", "enter"])
            bar.frame.size.height = bar.intrinsicContentSize.height
            let window = UIWindow(frame: bar.frame)
            window.overrideUserInterfaceStyle = p.style
            window.backgroundColor = p.backdrop
            window.addSubview(bar)
            window.isHidden = false
            bar.modes = [.ctrl: .once, .alt: .locked]
            bar.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))   // past the configuration's transition
            let alt = try XCTUnwrap(Self.caps(bar).first { $0.accessibilityLabel == "alt" })
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            format.preferredRange = .standard
            let image = UIGraphicsImageRenderer(bounds: alt.bounds, format: format).image {
                alt.layer.render(in: $0.cgContext)
            }
            if let dir = ProcessInfo.processInfo.environment["RENDER_955"] {
                let shot = UIGraphicsImageRenderer(bounds: bar.bounds, format: format).image {
                    bar.layer.render(in: $0.cgContext)
                }
                try shot.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("locked-\(name).png"))
            }
            // Redrawn as RGBA bytes: the renderer's own layout is BGRA.
            let src = try XCTUnwrap(image.cgImage)
            var data = [UInt8](repeating: 0, count: src.width * src.height * 4)
            let ctx = try XCTUnwrap(CGContext(data: &data, width: src.width, height: src.height, bitsPerComponent: 8,
                                              bytesPerRow: src.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(src, in: CGRect(x: 0, y: 0, width: src.width, height: src.height))
            let y = src.height / 2
            let px = { (x: CGFloat) -> [CGFloat] in (0..<3).map { CGFloat(data[y * src.width * 4 + Int(x * 3) * 4 + $0]) / 255 } }
            let rgb = { (c: UIColor) -> [CGFloat] in
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                c.resolvedColor(with: UITraitCollection(userInterfaceStyle: p.style)).getRed(&r, green: &g, blue: &b, alpha: &a)
                return [r, g, b]
            }
            let near = { (a: [CGFloat], b: [CGFloat]) in zip(a, b).allSatisfy { abs($0 - $1) < 0.12 } }
            XCTAssertFalse(near(px(0.5), rgb(p.onAccent)), "\(name): no ink on the cap's outer edge")
            XCTAssertTrue(near(px(0.5), rgb(p.accent)) || near(px(0.5), rgb(p.accentEnd)) || near(px(0.5), rgb(p.border)),
                          "\(name): the outer edge is the fill or the hairline, got \(px(0.5))")
            XCTAssertTrue([2.0, 2.4, 2.7, 3.0, 3.4].contains { near(px($0), rgb(p.onAccent)) },
                          "\(name): the ring, a few points in")
            withExtendedLifetime(window) {}
        }
    }

    /// The send key: Slack's paper plane, labelled "send", filled with the accent (#626).
    @MainActor
    func testSendCapIsAPaperPlaneInTheAccent() throws {
        let send = try key("enter")
        XCTAssertEqual(send.label, "send")
        XCTAssertEqual(send.systemImage, "paperplane.fill")
        XCTAssertNotNil(UIImage(systemName: "paperplane.fill"))

        let bar = try makeBar(["esc", "enter"])
        let caps = Self.caps(bar)
        let cap = try XCTUnwrap(caps.first { $0.accessibilityLabel == "send" })
        let esc = try XCTUnwrap(caps.first { $0.accessibilityLabel == "esc" })
        XCTAssertNotNil(cap.configuration?.image, "the send cap shows the paper plane")
        XCTAssertEqual(cap.configuration?.background.backgroundColor, TerminalKeyboard.Style.accent)
        XCTAssertNotNil(cap.configuration?.background.image, "its gradient")
        XCTAssertEqual(cap.configuration?.baseForegroundColor, TerminalKeyboard.Style.onAccent)
        XCTAssertEqual(esc.configuration?.background.backgroundColor, TerminalKeyboard.Style.surface)
        XCTAssertNil(esc.configuration?.background.image)
    }

    /// The default bar on an iPhone 17 (402 pt): 8 over 8, columns paired as in the
    /// operator's screenshot — paste/esc … insert/send.
    @MainActor
    func testDefaultBarSplitsEightByEightOnIPhone17() throws {
        let bar = try makeBar(Shortcuts.defaults.map(\.id), width: 402)
        let caps = Self.caps(bar)
        XCTAssertEqual(caps.count, 16)
        let widths = caps.map(\.naturalWidth)
        print("450-split natural=\(widths)")
        XCTAssertEqual(ShortcutBar.rowSplit(widths: widths, spacing: 6, available: 402 - 16), 8)
        XCTAssertEqual(bar.rowCount, 2)
        let top = caps.filter { $0.superview === caps[0].superview }
        XCTAssertEqual(top.compactMap(\.accessibilityLabel), Shortcuts.defaults.prefix(8).map(\.label))
    }

    /// A grid at most 8% too wide squeezes to fit instead of scrolling; wider still scrolls.
    func testFilledSqueezesASmallOverflow() {
        let w: [CGFloat] = [40, 60, 100]                 // span 212
        let f = ShortcutBar.filled(w, spacing: 6, available: 200)
        XCTAssertLessThanOrEqual(f.reduce(0, +) + 12, 200)
        XCTAssertEqual(f.reduce(0, +) + 12, 200, accuracy: 0.5)
        XCTAssertEqual(f[2] / f[0], 2.5, accuracy: 0.05)
        let edge = 200 * ShortcutBar.minFillScale + 12  // exactly the narrowest squeeze
        XCTAssertNotEqual(ShortcutBar.filled(w, spacing: 6, available: edge), w)
        XCTAssertEqual(ShortcutBar.filled(w, spacing: 6, available: edge - 1), w)
    }

    /// QA #277: the default bar on the narrower phones (SE/mini 375, 390, 393) squeezes
    /// instead of clipping the send key; 402+ is untouched. Nothing scrolls, the send cap
    /// sits wholly inside the bar, and no cap's label truncates.
    @MainActor
    func testDefaultBarFitsTheNarrowPhones() throws {
        for width: CGFloat in [375, 390, 393, 402, 440] {
            let bar = try makeBar(Shortcuts.defaults.map(\.id), width: width)
            XCTAssertEqual(bar.rowCount, 2, "\(width)")
            let caps = Self.caps(bar)
            let sv = try XCTUnwrap(caps[0].superview?.superview?.superview as? UIScrollView)
            XCTAssertLessThanOrEqual(sv.contentSize.width, sv.bounds.width + 0.01, "\(width): scrolls")
            let send = try XCTUnwrap(caps.first { $0.accessibilityLabel == "send" })
            XCTAssertTrue(bar.bounds.contains(send.convert(send.bounds, to: bar)), "\(width): send clipped")
            for c in caps {
                if let t = c.titleLabel, !(t.text ?? "").isEmpty {
                    XCTAssertLessThanOrEqual(t.intrinsicContentSize.width, t.bounds.width + 0.5,
                                             "\(width): \(t.text ?? "") truncates")
                }
            }
            print("454-widths \(width): \(caps.map { "\($0.accessibilityLabel ?? "?")=\($0.frame.width)/\($0.naturalWidth)" })")
        }
    }

    /// #953: a 320 pt screen (Display Zoom on a small phone) squeezes the default grid to
    /// the bar instead of scrolling it, with no label or glyph cut; 402 keeps its fit.
    @MainActor
    func testDefaultBarFitsA320ptScreen() throws {
        for width: CGFloat in [320, 402] {
            let bar = try makeBar(Shortcuts.defaults.map(\.id), width: width)
            XCTAssertEqual(bar.rowCount, 2, "\(width)")
            let caps = Self.caps(bar)
            let sv = try XCTUnwrap(caps[0].superview?.superview?.superview as? UIScrollView)
            XCTAssertLessThanOrEqual(sv.contentSize.width, sv.bounds.width + 0.01, "\(width): scrolls")
            for c in caps {
                if let t = c.titleLabel, !(t.text ?? "").isEmpty {
                    XCTAssertLessThanOrEqual(t.intrinsicContentSize.width, t.bounds.width + 0.5, "\(width): \(t.text ?? "") truncates")
                }
                if let v = c.imageView, let img = v.image {
                    XCTAssertLessThanOrEqual(img.size.width, v.bounds.width + 0.5, "\(width): \(c.accessibilityLabel ?? "") glyph clipped")
                }
            }
            print("953-widths \(width): \(caps.map { "\($0.accessibilityLabel ?? "?")=\($0.frame.width)/\($0.naturalWidth)" })")
        }
    }

    /// #2431: a key added to the full default bar (a 17th, then an 18th) squeezes into the grid on
    /// every phone, so it's on screen beside paste and esc with no swipe, and nothing truncates.
    @MainActor
    func testAKeyPastTheDefaultSixteenFitsBesidePaste() throws {
        for extra in [["camera"], ["camera", "slash"]] {
            for width: CGFloat in [375, 393, 402, 440] {
                let bar = try makeBar(Shortcuts.defaults.map(\.id) + extra, width: width)
                XCTAssertEqual(bar.rowCount, 2, "\(width)")
                let caps = Self.caps(bar)
                let sv = try XCTUnwrap(caps[0].superview?.superview?.superview as? UIScrollView)
                XCTAssertLessThanOrEqual(sv.contentSize.width, sv.bounds.width + 0.01, "\(extra) \(width): scrolls")
                for label in try ["paste", "esc"] + extra.map({ try key($0).label }) {
                    let cap = try XCTUnwrap(caps.first { $0.accessibilityLabel == label }, label)
                    XCTAssertTrue(bar.bounds.contains(cap.convert(cap.bounds, to: bar)), "\(extra) \(width): \(label) off screen")
                }
                for c in caps {
                    if let t = c.titleLabel, !(t.text ?? "").isEmpty {
                        XCTAssertLessThanOrEqual(t.intrinsicContentSize.width, t.bounds.width + 0.5,
                                                 "\(extra) \(width): \(t.text ?? "") truncates")
                    }
                    if let v = c.imageView, let img = v.image {
                        XCTAssertLessThanOrEqual(img.size.width, v.bounds.width + 0.5, "\(extra) \(width): glyph clipped")
                    }
                }
            }
        }
    }

    /// #2432: past 16 keys, esc stays in row 2 under paste.
    @MainActor
    func testEscStaysUnderPastePastSixteenKeys() throws {
        for extra in [["camera"], ["camera", "wordEnd"]] {
            let bar = try makeBar(Shortcuts.defaults.map(\.id) + extra, width: 402)
            let caps = Self.caps(bar)
            let paste = try XCTUnwrap(caps.first { $0.accessibilityLabel == "paste" }).convert(CGRect.zero, to: bar)
            let esc = try XCTUnwrap(caps.first { $0.accessibilityLabel == "esc" }).convert(CGRect.zero, to: bar)
            XCTAssertEqual(esc.minX, paste.minX, accuracy: 1, "\(extra)")
            XCTAssertGreaterThan(esc.minY, paste.minY, "\(extra): esc not in row 2")
        }
        // Wide enough for one row (iPad, landscape): 17 keys stay one row, in their order.
        let wide = try makeBar(Shortcuts.defaults.map(\.id) + ["camera"], width: 1366)
        let ys = Set(Self.caps(wide).map { $0.convert(CGRect.zero, to: wide).minY.rounded() })
        XCTAssertEqual(ys.count, 1, "17 keys at 1366 pt should be one row")
    }

    /// QA #279: one bar re-laid out across squeezed widths (Split View, Stage Manager)
    /// keeps every cap's natural width — the squeeze's shrunken insets never feed back.
    @MainActor
    func testSqueezedBarReLaidOutAcrossWidthsIsStable() throws {
        let bar = try makeBar(Shortcuts.defaults.map(\.id), width: 375)
        var first: [CGFloat]?
        for width: CGFloat in [375, 393, 375, 390, 380, 375] {
            bar.frame.size.width = width
            bar.layoutIfNeeded()
            let caps = Self.caps(bar)
            let sv = try XCTUnwrap(caps[0].superview?.superview?.superview as? UIScrollView)
            XCTAssertLessThanOrEqual(sv.contentSize.width, sv.bounds.width + 0.01, "\(width): scrolls")
            for c in caps {
                if let t = c.titleLabel, !(t.text ?? "").isEmpty {
                    XCTAssertLessThanOrEqual(t.intrinsicContentSize.width, t.bounds.width + 0.5,
                                             "\(width): \(t.text ?? "") truncates")
                }
            }
            let natural = caps.map(\.naturalWidth)
            if let first {
                for (a, b) in zip(natural, first) { XCTAssertEqual(a, b, accuracy: 0.01, "\(width): drift") }
            } else { first = natural }
        }
    }

    /// A saved bar that is exactly the old default was never customized: it loads as the
    /// new default. Any other keeps its set and order and gains the send key if missing.
    func testOldDefaultBarMigratesAndSendIsAlwaysThere() throws {
        let saved = Shortcuts.shared().string(forKey: Shortcuts.storageKey)
        let old = UserDefaults.standard.string(forKey: Shortcuts.storageKey)   // shared() migrates it into an empty group
        defer {
            if let saved { Shortcuts.shared().set(saved, forKey: Shortcuts.storageKey) }
            else { Shortcuts.shared().removeObject(forKey: Shortcuts.storageKey) }
            UserDefaults.standard.set(old, forKey: Shortcuts.storageKey)
        }
        Shortcuts.save(try ["paste", "pasteImg", "up", "down", "stab", "snl", "enter",
                            "esc", "ctlc", "left", "right", "pgup", "pgdn", "insert"].map(key))
        XCTAssertEqual(Shortcuts.load().map(\.id), Shortcuts.defaults.map(\.id))

        Shortcuts.save(try ["paste", "stab", "snl", "esc", "ctlc"].map(key))
        XCTAssertEqual(Shortcuts.load().map(\.id), ["paste", "stab", "snl", "esc", "ctlc", "enter"])

        Shortcuts.save(try ["enter", "esc"].map(key))
        XCTAssertEqual(Shortcuts.load().map(\.id), ["enter", "esc"], "a bar with send keeps its order")

        clearSavedShortcuts()
        XCTAssertEqual(Shortcuts.load().map(\.id), Shortcuts.defaults.map(\.id))
    }

    /// `keys` as the system keyboard's toolbar: `SuggestionBar` places it right of the
    /// toggle, from x 43 to the edge of a `width` phone.
    @MainActor
    private func makeToolbar(_ keys: [ShortcutKey], width: CGFloat) throws -> (bar: ShortcutBar, row: UIStackView, scroll: UIScrollView) {
        let bar = ShortcutBar(keys: { keys }, oneRow: true)
        bar.frame = CGRect(x: 0, y: 0, width: width - 43, height: 44)
        bar.layoutIfNeeded()
        let row = try XCTUnwrap(Self.caps(bar).first?.superview as? UIStackView)
        return (bar, row, try XCTUnwrap(row.superview?.superview as? UIScrollView))
    }

    /// #561: the default toolbar (#690, eight keys), and the one before it with Paste, fit
    /// portrait phones (and 320 pt Display Zoom, #953) at Large text: the end cap sits inside the strip, nothing scrolls or
    /// truncates, Paste stays 44, and a row that already fits keeps its natural widths.
    @MainActor
    func testDefaultToolbarFitsPortraitPhones() throws {
        XCTAssertEqual(Shortcuts.Bar.toolbar.defaults.count, ProcessInfo().isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 0, patchVersion: 0)) ? 8 : 7)
        for paste in [true, false] {
            let keys = paste ? Shortcuts.Bar.arrowsToolbar : Shortcuts.Bar.toolbar.defaults
            XCTAssertEqual(keys.first?.id == "paste", paste)
            for width: CGFloat in [320, 375, 393, 402, 440] {   // 320: Display Zoom (#953)
                let (bar, row, sv) = try makeToolbar(keys, width: width)
                let caps = Self.caps(bar)
                XCTAssertEqual(row.arrangedSubviews.count, keys.count)
                let last = try XCTUnwrap(row.arrangedSubviews.last)
                XCTAssertLessThanOrEqual(last.convert(last.bounds, to: sv).maxX, sv.bounds.width - ShortcutBar.glowRoom + 0.01, "\(width) paste \(paste): end clipped")
                XCTAssertLessThanOrEqual(sv.contentSize.width, sv.bounds.width + 0.01, "\(width) paste \(paste): scrolls")
                if paste { XCTAssertEqual(row.arrangedSubviews[0].frame.width, 44, "\(width): Paste") }
                for c in caps {
                    if let t = c.titleLabel, !(t.text ?? "").isEmpty {
                        XCTAssertLessThanOrEqual(t.intrinsicContentSize.width, t.bounds.width + 0.5, "\(width): \(t.text ?? "") truncates")
                    }
                    if let v = c.imageView, v.image != nil {
                        XCTAssertLessThanOrEqual(v.image!.size.width, v.bounds.width + 0.5, "\(width): \(c.accessibilityLabel ?? "") glyph clipped")
                    }
                }
                let natural = caps.map(\.naturalWidth).reduce(0, +), placed = caps.map(\.frame.width).reduce(0, +)
                let span = natural + (paste ? 44 : 0) + 6 * CGFloat(keys.count - 1)
                if span <= sv.bounds.width - 2 * ShortcutBar.glowRoom {
                    for c in caps { XCTAssertEqual(c.frame.width, c.naturalWidth, accuracy: 0.01, "\(width): widened") }
                } else {
                    XCTAssertLessThan(placed, natural, "\(width): not squeezed")
                }
            }
        }
    }

    /// A short toolbar is not stretched to the strip: natural widths, left-aligned.
    @MainActor
    func testShortToolbarKeepsNaturalWidths() throws {
        let (bar, row, sv) = try makeToolbar(try ["up", "tab"].map(key), width: 402)
        for c in Self.caps(bar) { XCTAssertEqual(c.frame.width, c.naturalWidth, accuracy: 0.01) }
        XCTAssertEqual(row.arrangedSubviews[0].convert(row.arrangedSubviews[0].bounds, to: sv).minX, ShortcutBar.glowRoom, accuracy: 0.01)
        XCTAssertLessThan(try XCTUnwrap(row.arrangedSubviews.last).convert(row.arrangedSubviews.last!.bounds, to: sv).maxX,
                          sv.bounds.width / 2)
    }

    /// #562: a row with a fraction of a point to spare keeps natural widths;
    /// a fraction over, it squeezes to the strip.
    @MainActor
    func testToolbarFitBoundary() throws {
        let keys = try ["up", "down", "tab", "esc"].map(key)
        let probe = try makeToolbar(keys, width: 402)
        let span = Self.caps(probe.bar).map(\.naturalWidth).reduce(0, +) + 6 * CGFloat(keys.count - 1)
        let fits = try makeToolbar(keys, width: span + 43 + 16 + 0.4)
        for c in Self.caps(fits.bar) { XCTAssertEqual(c.frame.width, c.naturalWidth, accuracy: 0.01, "widened or squeezed") }
        let over = try makeToolbar(keys, width: span + 43 + 16 - 0.4)
        let caps = Self.caps(over.bar), last = try XCTUnwrap(over.row.arrangedSubviews.last)
        XCTAssertLessThan(caps.map(\.frame.width).reduce(0, +), caps.map(\.naturalWidth).reduce(0, +), "not squeezed")
        XCTAssertLessThanOrEqual(last.convert(last.bounds, to: over.scroll).maxX, over.scroll.bounds.width - ShortcutBar.glowRoom + 0.01, "end clipped")
    }

    /// #562: a toolbar of the default's count past `minRowScale` keeps natural widths and scrolls.
    /// #2431: one past it (the default plus camera needs about 0.82 at 402) squeezes as far as
    /// `paddingFloor` instead, so the added key is on screen with no swipe, nothing truncated.
    @MainActor
    func testToolbarPastTheDefaultCountSqueezesToTheFloor() throws {
        let camera = try XCTUnwrap(Shortcuts.Bar.toolbar.catalog.first { $0.id == "camera" })
        for width: CGFloat in [375, 402] {
            let (bar, row, sv) = try makeToolbar(Shortcuts.Bar.toolbar.defaults + [camera], width: width)
            XCTAssertLessThanOrEqual(sv.contentSize.width, sv.bounds.width + 0.01, "\(width): scrolls")
            let last = try XCTUnwrap(row.arrangedSubviews.last)
            XCTAssertEqual(last.accessibilityLabel, "camera")
            XCTAssertLessThanOrEqual(last.convert(last.bounds, to: sv).maxX, sv.bounds.width - ShortcutBar.glowRoom + 0.01, "\(width): camera clipped")
            for c in Self.caps(bar) {
                if let v = c.imageView, let img = v.image {
                    XCTAssertLessThanOrEqual(img.size.width, v.bounds.width + 0.5, "\(width): \(c.accessibilityLabel ?? "") glyph clipped")
                }
            }
        }
        // The default's count, its widest keys at 375 (about 0.81): unchanged, it scrolls.
        let all = Shortcuts.Bar.toolbar.catalog.filter { $0.id != "paste" }
        let widest = zip(all, Self.caps(try makeToolbar(all, width: 402).bar))
            .sorted { $0.1.naturalWidth > $1.1.naturalWidth }.prefix(Shortcuts.Bar.toolbar.defaults.count).map(\.0)
        let (bar, _, sv) = try makeToolbar(widest, width: 375)
        XCTAssertGreaterThan(sv.contentSize.width, sv.bounds.width)
        for c in Self.caps(bar) { XCTAssertEqual(c.frame.width, c.naturalWidth, accuracy: 0.01, "squeezed past the floor") }
    }

    /// Past `minRowScale` the toolbar keeps natural widths and scrolls, and it squeezes again
    /// after `reload()` and a width change once the row is back within reach.
    @MainActor
    func testToolbarPastTheFloorScrolls() throws {
        var keys = Shortcuts.Bar.toolbar.catalog
        let long = ShortcutBar(keys: { keys }, oneRow: true)
        long.frame = CGRect(x: 0, y: 0, width: 375 - 43, height: 44)
        long.layoutIfNeeded()
        let sv = try XCTUnwrap(Self.caps(long)[0].superview?.superview?.superview as? UIScrollView)
        XCTAssertGreaterThan(sv.contentSize.width - 2 * ShortcutBar.glowRoom, (sv.bounds.width - 2 * ShortcutBar.glowRoom) / ShortcutBar.minRowScale, "past the floor")
        for c in Self.caps(long) { XCTAssertEqual(c.frame.width, c.naturalWidth, accuracy: 0.01, "squeezed past the floor") }

        keys = Shortcuts.Bar.toolbar.defaults
        long.reload()
        long.layoutIfNeeded()
        let caps = Self.caps(long)
        XCTAssertLessThan(caps.map(\.frame.width).reduce(0, +), caps.map(\.naturalWidth).reduce(0, +), "reload re-fits")
        long.frame.size.width = 440 - 43
        long.layoutIfNeeded()
        for c in Self.caps(long) { XCTAssertEqual(c.frame.width, c.naturalWidth, accuracy: 0.01, "width change re-fits") }
    }

    /// #962: a two-row toolbar or terminal bar is one grid: every seam between two caps (a cap's
    /// left edge, and the row's right end) lines up with one in the other row, within a pixel,
    /// and both rows end at one edge, whichever item (Paste too) ends the shorter row.
    /// The toolbar's rows were filled each on its own, their seams apart. 320 pt still fits (#953).
    @MainActor
    func testTwoRowSeamsLineUp() throws {
        let bars: [(String, [ShortcutKey], Bool)] = [("toolbar", Shortcuts.Bar.toolbar.defaults, true),
                                                    ("toolbar+paste", Shortcuts.Bar.arrowsToolbar, true), ("toolbar 7", Array(Shortcuts.Bar.toolbar.defaults.prefix(7)), true),
                                                    ("toolbar paste last", Shortcuts.Bar.toolbar.defaults + Shortcuts.Bar.toolbar.catalog.filter { $0.id == "paste" }, true),
                                                    ("terminal", Shortcuts.defaults, false)]
        for (name, keys, toolbar) in bars {
            for width: CGFloat in [320, 375, 402] {
                let label = "\(name) \(width)"
                let bar = ShortcutBar(keys: { keys }, oneRow: toolbar)
                bar.frame = CGRect(x: 0, y: 0, width: toolbar ? width - 43 : width, height: 86)   // right of the toggle
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 200))
                window.addSubview(bar)
                window.isHidden = false
                defer { window.isHidden = true }
                if toolbar { bar.twoRows = true }
                bar.layoutIfNeeded()
                let pixel = 1 / max(1, bar.traitCollection.displayScale)
                let rows = Set(Self.caps(bar).compactMap { $0.superview as? UIStackView }).sorted { $0.frame.minY < $1.frame.minY }
                XCTAssertEqual(rows.count, 2, label)
                guard rows.count == 2 else { continue }
                let frames = rows.map { $0.arrangedSubviews.map { $0.convert($0.bounds, to: bar) } }
                func seams(_ f: [CGRect]) -> [CGFloat] { f.dropFirst().map(\.minX) + [f.last?.maxX ?? 0] }
                let (top, bottom) = (seams(frames[0]), seams(frames[1]))
                let line = "\(label): top \(frames[0].map { "\($0.minX)+\($0.width)" }) bottom \(frames[1].map { "\($0.minX)+\($0.width)" })"
                print("962-seams", line)
                let (short, long) = top.count <= bottom.count ? (top, bottom) : (bottom, top)
                for (i, x) in short.enumerated() {
                    if top.count == bottom.count { XCTAssertEqual(x, long[i], accuracy: pixel + 0.001, "seam \(i), \(line)") }
                    XCTAssertTrue(long.contains { abs($0 - x) <= pixel + 0.001 }, "seam \(i) has no partner, \(line)")
                }
                XCTAssertEqual(frames[0].last?.maxX ?? 0, frames[1].last?.maxX ?? 0, accuracy: pixel + 0.001, "both rows end at one edge, \(line)")   // #962: Paste last
                if toolbar {   // #962: Paste a column like the rest, never under 44; no cap under 44 above 320 (#953 squeezes there)
                    for (v, f) in zip(rows.flatMap(\.arrangedSubviews), frames.joined()) where width > 320 || !(v is KeyCapButton) {
                        XCTAssertGreaterThanOrEqual(f.width, 44 - 0.001, "under 44, \(line)")
                    }
                    for (r, row) in rows.enumerated() {
                        if let p = row.arrangedSubviews.firstIndex(where: { !($0 is KeyCapButton) }), p < frames[1 - r].count, width == 402 {
                            XCTAssertGreaterThan(frames[1 - r][p].width, 44 + 1, "the Paste column grows, \(line)")
                        }
                    }
                }
                let sv = try XCTUnwrap(rows[0].superview?.superview as? UIScrollView)
                XCTAssertLessThanOrEqual(sv.contentSize.width, sv.bounds.width + 0.01, "\(label): scrolls")
                for c in Self.caps(bar) {
                    if let t = c.titleLabel, !(t.text ?? "").isEmpty {
                        XCTAssertLessThanOrEqual(t.intrinsicContentSize.width, t.bounds.width + 0.5, "\(label): \(t.text ?? "") truncates")
                    }
                }
                if let dir = ProcessInfo.processInfo.environment["RENDER_962"], width == 375 {
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 3
                    let shot = UIGraphicsImageRenderer(bounds: bar.bounds, format: format).image { bar.layer.render(in: $0.cgContext) }
                    try shot.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("seams-\(name)-375.png"))
                }
            }
        }
    }

}

/// The paste img key as an older build saved it (#1521).
let oldPasteImg = ShortcutKey(id: "pasteImg", label: "paste img", kind: .pasteImage, bytes: [0x16],
                              systemImage: "person.crop.artframe")

/// Back to the default bar: clears the group AND `.standard`, since `Shortcuts.shared()`
/// copies an older `.standard` bar into a group that has none.
func clearSavedShortcuts() {
    Shortcuts.shared().removeObject(forKey: Shortcuts.storageKey)
    UserDefaults.standard.removeObject(forKey: Shortcuts.storageKey)
}
