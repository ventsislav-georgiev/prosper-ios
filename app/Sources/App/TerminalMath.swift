import CoreGraphics
import Foundation
import SwiftTerm

/// Pure geometry for the terminal gestures — kept side-effect free so the unit
/// tests can pin the scroll/selection feel without UIKit.
enum TerminalMath {
    /// Ignore deflections this small a share of the travel — a resting thumb and a
    /// fingertip wobble must not scroll. Small, so the wheel answers soon (#736).
    static let jogDeadZone: CGFloat = 0.08
    /// Scroll rate just past the dead zone: one line at a time, slow enough to read
    /// each one go by — fine scrolling is what the wheel is mostly for (#736).
    static let jogMinLinesPerSecond: CGFloat = 4
    /// Scroll rate at full deflection. Was 600 ("cross a scrollback in a second"), which
    /// made every pull past the middle a blur; the wheel is for aiming, so the top speed
    /// is a brisk read, not a fling (#736).
    static let jogMaxLinesPerSecond: CGFloat = 120

    /// Where a tap goes while a mouse-reporting TUI is running: the keyboard, or a
    /// click forwarded to the app.
    ///
    /// The caret row IS the input line, and the rows under it are the empty space
    /// beneath the prompt — a tap there means "let me type", never "click that". Only
    /// content above the caret is worth a click. Matching the caret row exactly made
    /// the keyboard a one-row target (~14 pt), so tapping visibly ON the cursor often
    /// sent a click into the void instead of raising the keyboard.
    static func tapRaisesKeyboard(row: Int, caretRow: Int) -> Bool { row >= caretRow }

    /// Copy mode's text without the blank rows under the prompt. SwiftTerm's getText
    /// drops trailing rows that are truly empty, but a row holding erased spaces or a
    /// background colour counts as content and still comes back as an empty line —
    /// a wall of them at the bottom of the view. Cuts at the first newline after the
    /// last visible character; everything before it is left as is.
    static func trimTrailingBlankLines(_ s: String) -> String {
        guard let last = s.lastIndex(where: { !$0.isWhitespace }) else { return "" }
        let tail = s[s.index(after: last)...]
        return tail.firstIndex(where: \.isNewline).map { String(s[..<$0]) } ?? s
    }

    /// Copy mode's "One line": terminal-wrapped lines joined back into the one
    /// command they were. Claude Code hard-wraps at the width with a continuation
    /// indent, so a copied command keeps newlines and does not run. Blank lines go,
    /// each line is trimmed both sides (the copy indent, the continuation indent), and
    /// lines join with " ", a word-wrap break. Only a line that filled the row AND whose
    /// last token plus the next line's first one would not fit the wrap box joins with
    /// "": Ink word-wraps, and splits a token only when it is longer than the line —
    /// a URL, a path. A trailing " \" (shell continuation) drops the backslash and
    /// joins with " ".
    ///
    /// `widths`: every width the terminal had (#1016). A TUI's rows are hard newlines that
    /// keep the width they were drawn at, so rows drawn before a rotation fill that width,
    /// not cols. Ink never draws past its width, so only a width no row exceeds counts.
    ///
    /// `lead`: the first row's unselected start, when a selection begins mid-row (#1023).
    /// The row is measured whole (fill, indent, last token) but only the selection is output.
    /// `trail`: the last row's unselected rest, when a selection ends mid-row (#1053); its
    /// head token is measured whole against the row above.
    /// #2354: the columns Claude Code leaves free right of a wrapped "! cmd" echo, measured on a
    /// v2.1.332 capture at 107 columns (the Mac's XrayGridMarksView.wrapMargin): the widest echo
    /// row is 106, and a 98-column row wrapped before a word that would have ended at 107.
    static let claudeWrapMargin = 1

    static func oneLine(_ text: String, cols: Int, widths: Set<Int> = [], lead: String = "", trail: String = "") -> String {
        var out = ""
        var glue = ""
        // The previous line filled its row: its last token's length and the wrap box
        // (the width it filled less its indent). The glue is decided once the next line's
        // head is seen.
        var full: (tail: Int, box: Int)?
        // Display width counts the indent: the row is full, indent and all.
        let trim = { (s: Substring) in String(s.reversed().drop(while: \.isWhitespace).reversed()) }
        let split = text.split(whereSeparator: \.isNewline)
        var rows = split.map(trim)
        // #1023: a selection starting at a newline has no first-row piece; the lead is a row it left out.
        let cut = text.first?.isNewline == false && !rows.isEmpty ? lead.count : 0
        if cut > 0 { rows[0] = lead + rows[0] }
        // #1053: likewise at the end: the last row whole, for its head and the widest row.
        let whole = text.last?.isNewline == false && !trail.isEmpty
            ? split.last.map { trim(Substring((rows.count == 1 && cut > 0 ? lead : "") + $0 + trail)) } : nil
        let widest = max(rows.map(\.count).max() ?? 0, whole?.count ?? 0)
        let drawn = widths.filter { $0 >= widest }
        for (i, right) in rows.enumerated() {
            let line = right.dropFirst(i == 0 ? cut : 0).drop(while: \.isWhitespace)
            guard !line.isEmpty else { continue }
            if let f = full {
                let head = (i == rows.count - 1 ? whole?.drop(while: \.isWhitespace) ?? line : line).prefix(while: { !$0.isWhitespace }).count
                glue = f.tail + head > f.box ? "" : " "
            }
            out += glue + line
            full = nil
            glue = " "
            if right.hasSuffix(" \\") {
                out.removeLast()
                while out.last?.isWhitespace == true { out.removeLast() }
                continue
            }
            // ponytail: "full" is width % cols == 0 — callers join SwiftTerm's soft-wrapped
            // (isWrapped) rows before this sees them (copy mode's getText, copyLine's row
            // merge), so such a line is k*cols wide, and a hard wrap at cols is one row. Two
            // separate tokens, the first ending exactly at the last column, whose combined
            // length exceeds the box get glued — rare, it takes a token nearly a row long.
            // Wide CJK/emoji count as one column (SwiftTerm's UnicodeUtil.columnWidth is
            // internal); use cell widths if that bites.
            // ponytail (#1016): rows drawn at cols that all fit an earlier width, one filling
            // it exactly, read as drawn there (its smaller box glues two long tokens); a width
            // the terminal never had (another client's, Claude Code's maxProseWidth) is
            // unknown, and a token split there gets a space.
            // #2354: Claude Code wraps a "! cmd" echo in cols - 1 (claudeWrapMargin), so a row
            // that wide is full too; a word-wrapped row ending there with two tokens too long
            // for the box glues, the same ceiling as above. Only the current cols, not `widths`.
            let box = cols - claudeWrapMargin
            let fill = max(cols > 0 && right.count % cols == 0 ? cols : 0, box > 0 && right.count == box ? box : 0,
                           drawn.contains(right.count) ? right.count : 0)
            if fill > 0 {
                let tail = right.reversed().prefix(while: { !$0.isWhitespace }).count
                full = (tail, fill - (right.count - right.drop(while: \.isWhitespace).count))
            }
        }
        return out
    }

    /// Claude Code's marks in front of a block's text, never part of it.
    static let headMarkers = "⏺●⎿│"

    /// #2833: a colour that can mark code. Prose is drawn in the default colour or an
    /// explicit white or grey, so those never do.
    static func isHue(_ c: Attribute.Color) -> Bool {
        switch c {
        case .defaultColor, .defaultInvertedColor: return false
        case .trueColor(let r, let g, let b): return max(r, g, b) - min(r, g, b) >= 32   // an off-white is tinted a little
        case .ansi256(let n):
            if n < 16 { return ![0, 7, 8, 15].contains(n) }
            return n < 232 && (n - 16) % 43 != 0   // every 43rd step of the 6×6×6 cube is a grey
        }
    }

    private static func indent(_ s: Substring) -> Int { s.prefix(while: \.isWhitespace).count }
    /// The columns the row fills.
    private static func right(_ s: String) -> Int { s.reversed().drop(while: \.isWhitespace).count }

    /// The width `rows` were drawn at, as in `oneLine`. A line longer than every width is one
    /// the terminal soft-wrapped: its last screen row counts.
    private static func wrapBox(_ rows: ArraySlice<String>, cols: Int, widths: Set<Int>) -> Int {
        let widest = rows.map(right).max() ?? 0
        return widths.union([cols]).filter { $0 >= widest }.min() ?? cols
    }

    /// Whether `upper` wrapped onto `lower` in `box` columns: it ends in " \", or the first token
    /// of `lower`, indented `inset` or more, would not have fit after it.
    private static func wraps(_ upper: String, onto lower: String, box: Int, inset: Int = 0) -> Bool {
        let filled = right(upper), start = indent(lower[...])
        if upper.prefix(filled).hasSuffix(" \\") { return true }
        guard start >= inset else { return false }
        let token = lower.dropFirst(start).prefix(while: { !$0.isWhitespace }).count
        return (filled - 1) % box + 1 + 1 + token > box - claudeWrapMargin
    }

    /// #2833: the rows in `block` of the "! " or "$ " command `row` is in, nil when it is in
    /// none: its head row and the real wraps under it, as the Mac's Run and Copy read them
    /// (XrayGridMarksView.commandBlock, #2347). A row wrapped when it ends in " \", or the
    /// next row's first token would not have fit after it. `cols` 0: unknown, so none.
    static func commandRows(_ rows: [String], at row: Int, in block: ClosedRange<Int>, cols: Int, widths: Set<Int>) -> ClosedRange<Int>? {
        /// The column of the row's "!" or "$", past a head marker.
        func head(_ i: Int) -> Int? {
            var col = indent(rows[i][...])
            if let m = rows[i].dropFirst(col).first, headMarkers.contains(m) { col += 1 + indent(rows[i].dropFirst(col + 1)) }
            let text = rows[i].dropFirst(col)
            return text.hasPrefix("! ") || text.hasPrefix("$ ") ? col : nil
        }
        guard cols > claudeWrapMargin, let top = (block.lowerBound...row).last(where: { head($0) != nil }), let col = head(top) else { return nil }
        let box = wrapBox(rows[block], cols: cols, widths: widths)
        // A "$ " at column 0 is a shell's own: what follows is its output (the Mac's #2401).
        let inset = rows[top].hasPrefix("$") ? Int.max : max(col, 2)
        var bottom = top
        while bottom < block.upperBound, head(bottom + 1) == nil, wraps(rows[bottom], onto: rows[bottom + 1], box: box, inset: inset) { bottom += 1 }
        return row <= bottom ? top...bottom : nil
    }

    /// The rows a long-press copies (#458): the maximal run of non-blank rows around
    /// `row`, empty when `row` itself is blank. A Claude Code marker row (⏺, or ● off
    /// macOS; ⎿ │ ╭ ╰ first) above is the block's head and ends it; one below starts the
    /// next block and stays out. The head's ⏺/●/⎿/│ and its space turn into spaces rather
    /// than vanish: `oneLine` trims them anyway, and the row keeps its width, so a full
    /// head row still counts as full there. A block never takes a row in `stops` (#977: a
    /// shell's prompt rows) unless it is that row.
    ///
    /// #2833: with no blank rows around it, a command is told from prose by its colour. A held
    /// row drawn whole in one hue keeps only its neighbours drawn whole in it too. `colours`
    /// gives a row's text colours in order, repeats collapsed. If the row above ends in that
    /// hue or the one below starts in it, and the text did wrap there, it is a link or inline
    /// code wrapping through prose, not a command. Where colour does not tell, `commandRows`
    /// does; else the block stays.
    static func commandBlock(_ rows: [String], at row: Int, stops: Set<Int> = [], cols: Int = 0, widths: Set<Int> = [],
                             colours: (Int) -> [Attribute.Color] = { _ in [] }) -> [String] {
        func blank(_ i: Int) -> Bool { rows[i].allSatisfy(\.isWhitespace) }
        func marker(_ i: Int) -> Bool { rows[i].first { !$0.isWhitespace }.map { "⏺●⎿│╭╰".contains($0) } ?? false }
        guard rows.indices.contains(row), !blank(row) else { return [] }
        var top = row, bottom = row
        while !marker(top), !stops.contains(top), top > 0, !blank(top - 1), !stops.contains(top - 1) { top -= 1 }
        while !stops.contains(bottom), bottom + 1 < rows.count, !blank(bottom + 1), !marker(bottom + 1), !stops.contains(bottom + 1) { bottom += 1 }
        func hue(_ i: Int) -> Attribute.Color? { let c = colours(i); return c.count == 1 && isHue(c[0]) ? c[0] : nil }
        let held = hue(row)
        var first = row, last = row
        if held != nil {
            while first > top, hue(first - 1) == held { first -= 1 }
            while last < bottom, hue(last + 1) == held { last += 1 }
        }
        // Commands on rows right under each other, all in the hue: each is its own, as on the Mac.
        func bang(_ i: Int) -> Bool { let s = rows[i].drop(while: \.isWhitespace); return s.hasPrefix("! ") || s.hasPrefix("$ ") }
        // #2868: the hue runs on only where the row did wrap; with no width to tell by, wherever it touches.
        let box = cols > claudeWrapMargin ? wrapBox(rows[top...bottom], cols: cols, widths: widths) : nil
        func wrapped(_ i: Int) -> Bool { box.map { wraps(rows[i], onto: rows[i + 1], box: $0) } ?? true }
        let runsOn = (first > top && colours(first - 1).last == held && wrapped(first - 1))
            || (last < bottom && colours(last + 1).first == held && wrapped(last))
        if held != nil, !runsOn {
            top = (first...row).last(where: bang) ?? first
            bottom = (row..<last).first { bang($0 + 1) } ?? last
        } else if let r = commandRows(rows, at: row, in: top...bottom, cols: cols, widths: widths),
                  hue(r.lowerBound) == nil || hue(r.lowerBound) == held {   // prose under a coloured command is not its wrap
            (top, bottom) = (r.lowerBound, r.upperBound)
        }
        var block = Array(rows[top...bottom])
        let head = block[0]
        if let i = head.firstIndex(where: { !$0.isWhitespace }), headMarkers.contains(head[i]) {
            let next = head.index(after: i)
            let end = next < head.endIndex && head[next] == " " ? head.index(after: next) : next
            block[0].replaceSubrange(i..<end, with: String(repeating: " ", count: head.distance(from: i, to: end)))
        }
        return block
    }

    /// #976: the command on a shell's prompt row: `prompt` (its left prompt, when known) off its
    /// start, and with `atEdge` (the row reaches the right edge; zsh leaves the last column
    /// free) the right prompt off its end, the last run after 2+ blanks. Blanks trimmed.
    static func promptCommand(_ row: String, prompt: String?, atEdge: Bool) -> String {
        var s = Substring(row)
        if atEdge, let gap = s.range(of: "  ", options: .backwards) { s = s[..<gap.lowerBound] }
        if let prompt, s.hasPrefix(prompt) { s = s.dropFirst(prompt.count) }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// C1 control scalars, U+0080..U+009F: 8-bit forms of ESC sequences (U+009B is CSI).
    static let c1Controls: ClosedRange<UInt32> = 0x80...0x9F

    /// Text for the pty as ONE bracketed paste (ESC[200~ … ESC[201~) — what `dch --send`
    /// does on the Mac: readline, Claude Code and vim insert it verbatim instead of
    /// running each line at its newline. Wrapped only when `bracketed` (the host turned
    /// DECSET 2004 on): a host that never did (bash 3.2) shows the marks as `00~…01~`.
    /// The mode is trustworthy after a reconnect: dch re-arms every set DEC mode,
    /// 2004 included, ahead of the screen replay on each attach (dch master.c:2017).
    /// `thenEnter` puts CR after the end marker, so the TUI submits the whole text
    /// instead of seeing a newline inside the paste.
    ///
    /// Every paste goes through here (shortcut bar, Insert & Send, and SwiftTerm's
    /// `paste:` via `DchTerminalView.onPaste`), and the clipboard is untrusted: text
    /// copied from a web page or a chat can carry ESC[201~, end the paste early and have
    /// the host RUN whatever follows (#262). So the text keeps only TAB, LF, CR and
    /// non-control bytes: every ESC goes (no closer, no other escape sequence can be
    /// spelled), and so does every other C0 control (^C/^Z/^\ would signal through the
    /// pty's ISIG even inside a paste) — xterm's default for pastes (allowPasteControls
    /// off). C1 controls go too: nvim takes U+009B (CSI) and U+0080 like ESC and runs
    /// what follows as commands (#293). DEL (0x7F) is kept: inside a bracketed paste the
    /// host takes it as a literal byte, not as an erase key.
    static func pasteBytes(_ s: String, thenEnter: Bool = false, bracketed: Bool = true) -> [UInt8] {
        let text = Array(pasteText(s).utf8)
        guard bracketed else { return text + (thenEnter ? [0x0d] : []) }
        return Array("\u{1b}[200~".utf8) + text + Array("\u{1b}[201~".utf8) + (thenEnter ? [0x0d] : [])
    }

    /// The text a paste of `s` delivers: controls dropped but tab, LF and CR.
    static func pasteText(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter {
            ($0.value >= 0x20 && !c1Controls.contains($0.value)) || $0 == "\t" || $0 == "\n" || $0 == "\r"
        }))
    }

    /// The shortcut bar's sticky modifiers that are lit (once or locked). The raw value is
    /// xterm's modifier bits, so a CSI key's parameter is `1 + rawValue`.
    struct Modifiers: OptionSet {
        let rawValue: UInt8
        static let shift = Modifiers(rawValue: 1)
        static let alt   = Modifiers(rawValue: 2)
        static let ctrl  = Modifiers(rawValue: 4)
    }

    /// Map a byte to its control-char form (a–z/A–Z → ^A–^Z, others via `& 0x1f`).
    /// #1047: xterm digits and `?`: 2 → NUL, 3–7 → ESC…US, 8 and ? → DEL.
    static func controlByte(_ b: UInt8) -> UInt8 {
        if b == 0x38 || b == 0x3f { return 0x7f }
        if b >= 0x32 && b <= 0x37 { return b == 0x32 ? 0x00 : b - 0x18 }
        let upper = (b >= 0x61 && b <= 0x7a) ? b - 0x20 : b
        return upper & 0x1f
    }

    /// `bytes` with the lit modifiers applied, or nil when the frame doesn't take them —
    /// the caller then sends it as it is and every modifier stays lit.
    ///
    /// Only a single ASCII byte below DEL takes modifiers, typed or from the bar: ESC-led
    /// frames (terminal replies, arrows, the keyboard's ESC CR), multi-byte text and a
    /// lone DEL are not chords (#315, #320, #326). shift uppercases a letter, turns TAB
    /// into back-tab and CR into the meta-enter newline; ctrl is `controlByte`; alt puts
    /// ESC in front (meta). A bar key (`fromBar`) also takes them on a CSI cursor/edit key,
    /// xterm style: ESC [ A → ESC [ 1 ; m A, ESC [ 5 ~ → ESC [ 5 ; m ~. Any other
    /// multi-byte bar key (back-tab, the newline key) goes out unchanged. A kitty key report
    /// takes them in its modifier field (`kittyModified`, #321).
    static func modified(_ bytes: [UInt8], by mods: Modifiers, fromBar: Bool = false) -> [UInt8]? {
        guard !mods.isEmpty else { return nil }
        if SessionConnection.isKittyKey(bytes) { return kittyModified(bytes, by: mods) }
        if bytes.count == 1, let b = bytes.first, b < 0x7f {
            var out: [UInt8]
            switch b {
            case 0x09 where mods.contains(.shift): out = [0x1b, 0x5b, 0x5a]
            // #952: already meta-enter, so alt adds no second ESC (xterm's alt+Return is ESC CR).
            case 0x0d where mods.contains(.shift): return TerminalKeyboard.newlineBytes
            default:
                var c = mods.contains(.shift) && b >= 0x61 && b <= 0x7a ? b - 0x20 : b
                if mods.contains(.ctrl) { c = controlByte(c) }
                out = [c]
            }
            return mods.contains(.alt) ? [0x1b] + out : out
        }
        guard fromBar, bytes.count >= 3, bytes[0] == 0x1b, bytes[1] == 0x5b else { return nil }
        let m = Array(String(1 + Int(mods.rawValue)).utf8)
        switch Array(bytes[2...]) {
        case [0x41], [0x42], [0x43], [0x44], [0x48], [0x46]:     // A B C D H F
            return [0x1b, 0x5b, 0x31, 0x3b] + m + [bytes[2]]
        case [0x35, 0x7e], [0x36, 0x7e]:                         // 5~ 6~
            return [0x1b, 0x5b, bytes[2], 0x3b] + m + [0x7e]
        default:
            return nil
        }
    }

    /// #321: a kitty keyboard protocol key report, ESC [ key[:alternates] ; mods[:type] ; text u
    /// (every key under flag 8; Esc and chords under flag 1), takes the lit modifiers in its
    /// modifier field, whose bits are xterm's: ESC[97u → ESC[97;5u with ctrl. A release or
    /// repeat, or a modifier key's own report (57441-57454), is not the chord's key: nil.
    /// SwiftTerm sends software-keyboard text as key 0 (ESC[0;;97u under flags 8+16), so one
    /// character of text becomes the key, lowercased as SwiftTerm's own ctrl does. ctrl or alt
    /// drop the text, as SwiftTerm's encoder does; shift upper-cases it.
    static func kittyModified(_ bytes: [UInt8], by mods: Modifiers) -> [UInt8]? {
        let fields = String(decoding: bytes.dropFirst(2).dropLast(), as: UTF8.self)
            .split(separator: ";", omittingEmptySubsequences: false)
        var key = fields[0].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let mod = fields.count > 1 ? fields[1].split(separator: ":", omittingEmptySubsequences: false).map { Int($0) } : []
        guard let code = Int(key[0]), !(57441...57454).contains(code), mod.count < 2 || mod[1] == 1 else { return nil }
        var text = fields.count > 2 ? fields[2].split(separator: ":").compactMap { UInt32($0).flatMap(Unicode.Scalar.init) } : []
        if code == 0, text.count == 1, let c = String(text[0]).lowercased().unicodeScalars.first { key = [String(c.value)] }
        let m = ((mod.first ?? nil) ?? 1) - 1 | Int(mods.rawValue)
        if m & 6 != 0 { text = [] } else if mods.contains(.shift) { text = Array(String(String.UnicodeScalarView(text)).uppercased().unicodeScalars) }
        let tail = text.isEmpty ? "" : ";" + text.map { String($0.value) }.joined(separator: ":")
        return Array("\u{1b}[\(key.joined(separator: ":"));\(m + 1)\(tail)u".utf8)
    }

    /// Jog-wheel scrolling: how many whole lines to scroll during `elapsed` seconds
    /// with the pill held `offset` points off center (`travel` = points available in
    /// each direction). Negative = up. The fractional part carries in `remainder`, so
    /// a gentle hold still creeps line by line instead of truncating to nothing.
    ///
    /// Rate grows with the CUBE of the deflection past the dead zone, from
    /// `jogMinLinesPerSecond` to `jogMaxLinesPerSecond`: most of the travel is slow
    /// (about 4 lines/s near the middle, 15 at half, 49 at three quarters) and only
    /// the far end is fast (#736).
    static func jogLines(offset: CGFloat, travel: CGFloat, elapsed: CGFloat,
                         remainder: inout CGFloat) -> Int {
        guard travel > 0, elapsed > 0 else { return 0 }
        let deflection = min(max(offset / travel, -1), 1)
        let magnitude = abs(deflection)
        guard magnitude > jogDeadZone else { remainder = 0; return 0 }
        let past = (magnitude - jogDeadZone) / (1 - jogDeadZone)
        let rate = jogMinLinesPerSecond + (jogMaxLinesPerSecond - jogMinLinesPerSecond) * past * past * past
        let lines = rate * elapsed * (deflection < 0 ? -1 : 1)
        let total = lines + remainder
        let whole = Int(total)          // truncates toward zero — right in both directions
        remainder = total - CGFloat(whole)
        return whole
    }

    /// How long scroll meant for the REMOTE (a full-screen TUI, or a mouse-reporting
    /// app) is allowed to accumulate before it goes out.
    ///
    /// Local scrollback scrolls itself, but on the alternate screen every line is an
    /// arrow key the remote answers with a WHOLE repainted screen. One key per display
    /// frame is ~60 repaints a second: more than the link and the parser can absorb, so
    /// they queue, arrive late and get drawn half-applied — the hiccups and tearing.
    /// Three lines in one key burst costs ONE repaint, and 20 coherent repaints a second
    /// look smoother than 60 torn ones.
    static let remoteScrollBatch: CFTimeInterval = 0.05

    /// Accumulate scroll for the remote and report how much to send NOW (0 = keep
    /// holding). `force` flushes whatever is pending — the drag ended, and the last few
    /// lines must not sit in the buffer.
    static func batchRemoteScroll(pending: inout Int, add: Int,
                                  sinceLastSend: CFTimeInterval, force: Bool) -> Int {
        pending += add
        guard pending != 0 else { return 0 }
        guard force || sinceLastSend >= remoteScrollBatch else { return 0 }
        let out = pending
        pending = 0
        return out
    }

    /// Bytes that paint dch's mirror over the current screen: home, erase, then the
    /// mirror's lines (its bare LFs each need a CR to land in column 0). `[0m` before
    /// the erase keeps ED2 from clearing in whatever color happened to be current.
    ///
    /// The caret is the subtle part, in two ways.
    ///
    /// The mirror is a full screen of lines and ends with a newline. Written out as-is,
    /// that last newline on the last row SCROLLS the screen: the content shifts up a
    /// row while the caret's absolute position doesn't, which is why the caret drew one
    /// row below the input box. So the trailing newlines go.
    ///
    /// The mirror also carries no caret of its own. When the server knows where it is
    /// (dch ≥ 1.5 `--read --cursor`) it appends a CUP — that IS the caret, so let it
    /// stand. Otherwise save (DECSC) / restore (DECRC) around the paint: the live byte
    /// stream already put the cursor where the remote program wanted it.
    static func snapshotPaint(_ screen: ArraySlice<UInt8>) -> [UInt8] {
        let cup = cupTail(screen)
        var content = screen[screen.startIndex..<(cup ?? screen.endIndex)]
        while let last = content.last, last == 0x0a || last == 0x0d {
            content = content.dropLast()
        }
        var out = Array(((cup == nil ? "\u{1b}7" : "") + "\u{1b}[0m\u{1b}[H\u{1b}[2J").utf8)
        out.reserveCapacity(out.count + screen.count + 8)
        for b in content {
            if b == 0x0a { out.append(0x0d) }   // the mirror's bare LFs need a CR
            out.append(b)
        }
        if let cup {
            out.append(contentsOf: screen[cup...])
        } else {
            out.append(contentsOf: Array("\u{1b}8".utf8))
        }
        return out
    }

    /// True when `bytes` ends with `CSI row;col H` — the caret position dch's mirror
    /// reports, appended by the server.
    static func endsWithCUP(_ bytes: ArraySlice<UInt8>) -> Bool { cupTail(bytes) != nil }

    /// Index of the ESC starting a trailing `CSI row;col H`, if there is one. Scans
    /// backwards, so it costs a handful of bytes on a screen-sized payload.
    static func cupTail(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8>.Index? {
        guard bytes.last == 0x48 else { return nil }            // 'H'
        var i = bytes.index(before: bytes.endIndex)
        var digits = 0, semis = 0
        while i > bytes.startIndex {
            i = bytes.index(before: i)
            switch bytes[i] {
            case 0x30...0x39: digits += 1
            case 0x3b: semis += 1                               // ';'
            case 0x5b:                                          // '['
                guard i > bytes.startIndex else { return nil }
                let esc = bytes.index(before: i)
                guard bytes[esc] == 0x1b, digits > 0, semis == 1 else { return nil }
                return esc
            default: return nil
            }
        }
        return nil
    }

    /// Grid cell under a point, clamped to the grid — off-view touches select
    /// the nearest edge cell instead of crashing or vanishing.
    static func gridCell(point: CGPoint, size: CGSize, rows: Int, cols: Int) -> (row: Int, col: Int) {
        let cellH = max(1, size.height / CGFloat(max(rows, 1)))
        let cellW = max(1, size.width / CGFloat(max(cols, 1)))
        return (min(max(0, Int(point.y / cellH)), max(rows - 1, 0)),
                min(max(0, Int(point.x / cellW)), max(cols - 1, 0)))
    }

    /// The cells a double tap selects: the run of word cells around `col` in one row,
    /// one entry per cell, nil for the second half of a wide (CJK) char, which goes with
    /// its first half. Word cells are SwiftTerm's — letters, digits, `.`, `_`, `-` — plus
    /// `/` and `~`, so a path comes whole, `~/` included (without it `~/a` copies as the
    /// absolute `/a`). Anything else, whitespace and the never-written cells past a line's
    /// end included, selects nothing.
    static func wordRange(_ cells: [Character?], at col: Int) -> Range<Int>? {
        func word(_ i: Int) -> Bool {
            guard let c = cells[i] ?? (i > 0 ? cells[i - 1] : nil) else { return false }
            return c.isLetter || c.isNumber || "._-/~".contains(c)
        }
        guard cells.indices.contains(col), word(col) else { return nil }
        var lo = col, hi = col + 1
        while lo > 0, word(lo - 1) { lo -= 1 }
        while hi < cells.count, word(hi) { hi += 1 }
        return lo..<hi
    }

    /// The cell boundary a selection handle dragged to `point` lands on: the line under
    /// it, clamped to `lines`, and the nearest gap between columns, 0...cols. `point`
    /// is in content space, where buffer line i spans i × cell height.
    static func handleCell(point: CGPoint, cell: CGSize, lines: ClosedRange<Int>, cols: Int)
        -> (row: Int, col: Int) {
        let row = Int((point.y / max(1, cell.height)).rounded(.down))
        let col = Int((point.x / max(1, cell.width)).rounded())
        return (min(max(row, lines.lowerBound), lines.upperBound), min(max(col, 0), cols))
    }

    /// Move one end of a selection (`end` exclusive, both (row, col)) to `to`. Dragged
    /// past the other end, the two swap and the finger carries on as the other handle.
    /// Onto the other end it stays put: a selection never shrinks to nothing.
    static func dragSelection(start: (row: Int, col: Int), end: (row: Int, col: Int),
                              movingStart: Bool, to p: (row: Int, col: Int))
        -> (start: (row: Int, col: Int), end: (row: Int, col: Int), movingStart: Bool) {
        let fixed = movingStart ? end : start
        if p.row == fixed.row && p.col == fixed.col { return (start, end, movingStart) }
        if (p.row, p.col) < (fixed.row, fixed.col) { return (start: p, end: fixed, movingStart: true) }
        return (start: fixed, end: p, movingStart: false)
    }

    /// The plain-text http(s) URL through cell `col` of row `row`, if any. `line(i)` is row
    /// i's cells (nil for a wide char's second half) and whether it soft-wraps from row
    /// i − 1; nil past the buffer. A soft wrap always joins. A row break (Claude Code breaks
    /// a long URL with a real newline, under the same indent) joins on evidence the URL goes
    /// on, weighed in `joins`; the indent is dropped. Claude Code word-wraps prose too, so a
    /// URL ending a line often lands at the edge with "Next step" below it. SwiftTerm's own
    /// guess joins from cols − cols/5, gluing the prose under a URL onto it (#510).
    static func webLink(row: Int, col: Int, cols: Int,
                        line: (Int) -> (cells: [Character?], wrapped: Bool)?) -> String? {
        webLinkSpan(row: row, col: col, cols: cols, line: line)?.url
    }

    /// `webLink` with the cells it covers, `end` exclusive — what a double tap selects.
    static func webLinkSpan(row: Int, col: Int, cols: Int,
                            line: (Int) -> (cells: [Character?], wrapped: Bool)?)
        -> (url: String, start: (row: Int, col: Int), end: (row: Int, col: Int))? {
        func ink(_ c: Character?) -> Bool { c.map { $0 != " " && $0 != "\0" } ?? false }
        // #1079: the evidence a row break is inside a URL. The upper row ends at the edge
        // (last two columns) or near it (up to 4 short: a program wrapping a little narrow);
        // t is the lower row's first run past its indent. Joins when:
        //   - the upper row ends where a URL can't: ? = & # % - _ (cut mid-token);
        //   - at the edge, t carries / ? = & # % (strong), - _ or a "." with two word chars
        //     after it (not "e.g."), or is all the row's ink (a trailing "." only after a
        //     digit, "2."), unless it is a capitalised word ("Thanks");
        //   - near the edge, only a strong t that is all the row's ink or starts with / ? = & # %.
        // Never a t without a letter or digit ("- item") or starting with a non-URL character
        // ("⏺", "│"); a row outdented from the one above (a new block) takes a strong t only.
        // ponytail: undecidable from the screen alone (the table in LinkTapTests): a URL ending
        // at the edge over a URL-like word ("src/a.swift", "/login") still joins; a URL's last
        // piece with none of the above and prose after it ("2 for details") doesn't.
        func joins(_ lower: Int) -> Bool {
            guard let lo = line(lower), let up = line(lower - 1) else { return false }
            if lo.wrapped { return true }
            guard let e = up.cells.lastIndex(where: ink), e >= cols - 5,
                  let a = lo.cells.firstIndex(where: ink) else { return false }
            let b = lo.cells[a...].firstIndex(where: { $0 == " " || $0 == "\0" }) ?? lo.cells.count
            let t = lo.cells[a..<b].compactMap { $0 }
            let body = String(t.last.map { ".,".contains($0) } == true ? t.dropLast() : t[...])
            guard let f = t.first, f.isLetter || f.isNumber || "/?=&#%-_.~".contains(f),
                  body.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
            let strong = body.contains(where: "/?=&#%".contains)
            if a < up.cells.firstIndex(where: ink) ?? 0 { return strong && e >= cols - 2 }
            if let c = up.cells[e], "?=&#%-_".contains(c) { return true }
            let lone = !lo.cells[b...].contains(where: ink) && (body.count == t.count || body.contains(where: \.isNumber))
            guard e >= cols - 2 else { return strong && (lone || "/?=&#%".contains(f)) }
            return strong || body.contains(where: "-_".contains)
                || body.range(of: #"\.\w\w"#, options: .regularExpression) != nil
                || (lone && body.range(of: "^[A-Z][a-z]+$", options: .regularExpression) == nil)
        }
        var top = row, bottom = row
        while joins(top) { top -= 1 }
        while joins(bottom + 1) { bottom += 1 }
        var s = "", tap: Int?   // tap: the tapped cell's UTF-16 offset in s
        var at: [(row: Int, col: Int)] = []   // the cell of each UTF-16 unit of s
        for r in top...bottom {
            guard let l = line(r) else { return nil }
            let lo = r > top && !l.wrapped ? l.cells.firstIndex(where: ink) ?? l.cells.count : 0
            // A soft-wrapped row runs to its last cell but drops trailing never-written
            // cells: a wide char that didn't fit leaves one there, and it is no space.
            let hi = r < bottom && line(r + 1)?.wrapped == true
                ? (l.cells.lastIndex(where: { $0 != "\0" }) ?? -1) + 1
                : (l.cells.lastIndex(where: ink) ?? -1) + 1
            for c in lo..<max(lo, hi) {
                if r == row && c == col { tap = s.utf16.count - (l.cells[c] == nil ? 1 : 0) }
                guard let ch = l.cells[c].map({ $0 == "\0" ? " " : $0 }) else { continue }
                s.append(ch)
                at += repeatElement((row: r, col: c), count: ch.utf16.count)
            }
        }
        guard let tap, let m = webURLPattern.matches(in: s, range: NSRange(location: 0, length: s.utf16.count))
            .first(where: { NSLocationInRange(tap, $0.range) }) else { return nil }
        let last = at[NSMaxRange(m.range) - 1]
        // A wide last char ends after its second half, so the selection covers the glyph.
        let wide = line(last.row).map { $0.cells.indices.contains(last.col + 1) && $0.cells[last.col + 1] == nil } == true
        return ((s as NSString).substring(with: m.range), at[m.range.location], (last.row, last.col + (wide ? 2 : 1)))
    }

    /// SwiftTerm's URL characters, "(…)" only as a whole word, no trailing "." or ","
    /// (Terminal.swift ghosttyImplicitLinkRegex), and a URL ends where another begins.
    private static let webURLPattern = try! NSRegularExpression(
        pattern: #"https?://(?:(?!https?://)(?:[\w\-.~:/?#@!$&*+,;=%]|[(\[]\w*[)\]]))+(?<![,.])"#,
        options: .caseInsensitive)
}
