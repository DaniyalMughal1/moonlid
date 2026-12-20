import CoreGraphics

/// Where the one-hold Talk button sits on the stream: near the lower
/// trailing corner, inside the safe area, clear of the receiver's own
/// controls. Pure, so it can be tested without a screen.
///
/// The button stays mounted in every input state (View Only, requesting
/// Control, Control with its bottom rows and edge rail, the keyboard): the
/// search walks inward from the trailing edge and up from the bottom, so it
/// lands above a bottom toolbar and inset from an edge rail. When nothing is
/// clear it falls back to the slot that covers the least of a control. Only
/// "hard" areas (a fold, a sensor housing) are never covered.
enum ThumbMicPlacement {
    static let size: CGFloat = 52
    static let margin: CGFloat = 16
    /// Room kept around it so a thumb doesn't graze a neighbouring control.
    static let clearance: CGFloat = 8
    static let step: CGFloat = 8

    /// Where the button was last placed, for the same safe area.
    struct Slot: Equatable {
        var safe: CGRect
        var frame: CGRect
    }

    /// nil only when the safe area can't hold the button outside the hard areas.
    /// `keeping`: the button's current slot. It stays there while that's still
    /// clear, so Control's rows coming and going (or Exit Control) move it at
    /// most once instead of back and forth under the thumb.
    static func frame(safe: CGRect, avoiding: [CGRect], hard: [CGRect] = [], trailingIsRight: Bool = true,
                      keeping: Slot? = nil) -> CGRect? {
        if let kept = keeping, kept.safe == safe, kept.frame.size == CGSize(width: size, height: size),
           safe.insetBy(dx: margin, dy: margin).contains(kept.frame),
           isClear(kept.frame, avoiding.filter(isReal), padding: clearance),
           isClear(kept.frame, hard.filter(isReal), padding: 0) {
            return kept.frame
        }
        return slot(size: CGSize(width: size, height: size), safe: safe, avoiding: avoiding, hard: hard,
                    trailingIsRight: trailingIsRight)
    }

    /// The lowest, most trailing clear slot of `size`: first the lower half,
    /// walking inward from the trailing edge, then the upper half, then the
    /// leading side. Crowded: the slot overlapping the least soft area.
    static func slot(size: CGSize, safe: CGRect, avoiding: [CGRect], hard: [CGRect] = [],
                     trailingIsRight: Bool = true) -> CGRect? {
        // A tiny window: hidden rather than covering the picture.
        guard !safe.isNull, safe.width >= size.width + 2 * margin, safe.height >= size.height + 2 * margin else { return nil }
        let soft = avoiding.filter(isReal)
        let hard = hard.filter(isReal)
        let area = safe.insetBy(dx: margin, dy: margin)
        let xs = positions(from: trailingIsRight ? area.maxX - size.width : area.minX,
                           to: trailingIsRight ? area.minX : area.maxX - size.width)
        let ys = positions(from: area.maxY - size.height, to: area.minY)
        let trailingHalf = xs.filter { trailingIsRight ? $0 + size.width / 2 >= safe.midX : $0 + size.width / 2 <= safe.midX }
        let leadingHalf = xs.filter { !trailingHalf.contains($0) }
        let lower = ys.filter { $0 + size.height / 2 >= safe.midY }
        let upper = ys.filter { $0 + size.height / 2 < safe.midY }
        let order = [(trailingHalf, lower), (trailingHalf, upper), (leadingHalf, lower), (leadingHalf, upper)]
        var best: (rect: CGRect, cost: CGFloat)?
        for (columns, rows) in order {
            for x in columns {
                for y in rows {
                    let c = CGRect(x: x, y: y, width: size.width, height: size.height)
                    guard isClear(c, hard, padding: 0) else { continue }
                    if isClear(c, soft, padding: clearance) { return c }
                    // Crowded: the least overlap, nearest the corner on ties.
                    let cost = overlap(c, soft)
                    if best == nil || cost < best!.cost { best = (c, cost) }
                }
            }
        }
        return best?.rect
    }

    /// The mic's status line: beside the button towards the leading side when
    /// that's clear, otherwise above it, then below it, always inside the safe
    /// area and clear of prompts and controls when anything is.
    static func statusFrame(button: CGRect, size: CGSize, safe: CGRect, avoiding: [CGRect],
                            trailingIsRight: Bool = true) -> CGRect {
        let gap: CGFloat = 8
        let w = min(size.width, max(0, safe.width - 2 * gap)), h = size.height
        let alignedX = trailingIsRight ? button.maxX - w : button.minX
        let candidates = [
            CGRect(x: trailingIsRight ? button.minX - gap - w : button.maxX + gap, y: button.midY - h / 2, width: w, height: h),
            CGRect(x: alignedX, y: button.minY - gap - h, width: w, height: h),
            CGRect(x: alignedX, y: button.maxY + gap, width: w, height: h),
        ].map { clamp($0, into: safe) }
        let others = avoiding.filter(isReal) + [button]
        if let clear = candidates.first(where: { isClear($0, others, padding: 0) }) { return clear }
        return candidates.min { overlap($0, others) < overlap($1, others) } ?? candidates[0]
    }

    private static func positions(from start: CGFloat, to end: CGFloat) -> [CGFloat] {
        var out: [CGFloat] = []
        let down = end < start
        var v = start
        while down ? v > end : v < end {
            out.append(v)
            v += down ? -step : step
        }
        out.append(end)
        return out
    }

    private static func clamp(_ r: CGRect, into safe: CGRect) -> CGRect {
        var r = r
        r.origin.x = min(max(r.minX, safe.minX), max(safe.minX, safe.maxX - r.width))
        r.origin.y = min(max(r.minY, safe.minY), max(safe.minY, safe.maxY - r.height))
        return r
    }

    private static func overlap(_ r: CGRect, _ others: [CGRect]) -> CGFloat {
        others.reduce(0) { total, o in
            let i = o.intersection(r)
            return total + (i.isNull ? 0 : i.width * i.height)
        }
    }

    private static func isReal(_ r: CGRect) -> Bool { !r.isNull && !r.isEmpty && !r.isInfinite }

    private static func isClear(_ rect: CGRect, _ avoiding: [CGRect], padding: CGFloat) -> Bool {
        let padded = rect.insetBy(dx: -padding, dy: -padding)
        return !avoiding.contains { $0.intersects(padded) }
    }
}

/// The stream's Control chip, beside the controls: Exit Control while this
/// device has Control, and Request Control after the owner left it (the
/// Request Control prompt isn't offered unasked then), so going back and
/// forth never needs Settings. Pure, so it can be tested without a screen.
enum ControlChip {
    enum Kind: Equatable {
        case exit, request, requesting
    }

    static let size = CGSize(width: 156, height: 36)

    /// `promptShowing`: the on-surface Request Control prompt is up, so the
    /// chip doesn't offer the same thing twice. Nothing until the Mac's
    /// welcome (`macPV` is `assumedWhenAbsent` before it).
    static func kind(sessionLive: Bool, macPV: Int, macState: SessionInputWireState, macLocked: Bool,
                     userTurnedOff: Bool, promptShowing: Bool) -> Kind? {
        guard sessionLive, !macLocked, macPV >= WireProtocol.minSupportedPeer else { return nil }
        switch macState {
        case .allowed: return .exit
        case .requesting: return userTurnedOff && !promptShowing ? .requesting : nil
        case .off, .notAllowed: return userTurnedOff && !promptShowing ? .request : nil
        case .requestsDisabled: return nil
        }
    }
}
