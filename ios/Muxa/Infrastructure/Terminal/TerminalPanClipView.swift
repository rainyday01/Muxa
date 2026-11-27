import UIKit

/// Cursor row in the visible grid, the grid's row count and the cell height in points.
struct TerminalCursorRow: Equatable {
    let row: Int
    let rows: Int
    let cellHeight: CGFloat
}

/// Holds the terminal view and, for an inline pane, pans it instead of
/// resizing it when the space gets shorter (keyboard, compose row).
///
/// agy and shells run inline in tmux. A resize sends WINCH, and agy answers
/// by clearing the screen and scrollback and reprinting the whole
/// conversation, which shows as the text scrolling from its first line on
/// every keyboard toggle. Keeping the rows means no WINCH and no reprint; the
/// view shows the bottom rows, or keeps the cursor row as the last visible one
/// (a shell after `clear`). Matches Android 0.3.23 (`TerminalView.panRows`).
///
/// The frame is set here, in the parent's layout pass, so SwiftTerm never
/// sees the shorter size and never resizes the grid. Full-screen (alt-screen)
/// apps such as Claude Code still resize as before.
@MainActor
final class TerminalPanClipView: UIView {
    let terminalView: UIView

    /// True when the attached pane is known to be inline (tmux `alternate_on` 0).
    var shouldPan: () -> Bool = { false }
    var cursorRow: () -> TerminalCursorRow? = { nil }
    var onPanChange: ((Bool) -> Void)?

    private(set) var isPanning = false
    private var frozenHeight: CGFloat = 0
    private var frozenWidth: CGFloat = 0
    private var lastHeight: CGFloat = 0
    private var lastWidth: CGFloat = 0
    private var panOffset: CGFloat = 0
    private var panVisibleHeight: CGFloat = 0
    private var settleTask: Task<Void, Never>?

    init(terminalView: UIView) {
        self.terminalView = terminalView
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = .black
        terminalView.translatesAutoresizingMaskIntoConstraints = true
        addSubview(terminalView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else {
            terminalView.frame = bounds
            return
        }
        if isPanning {
            let grew = size.height >= frozenHeight - 0.5
            let widthChanged = abs(size.width - frozenWidth) > 0.5
            if grew || widthChanged || !shouldPan() {
                setPanning(false)
            }
        } else if shouldStartPanning(size) {
            frozenHeight = lastHeight
            frozenWidth = size.width
            panVisibleHeight = size.height
            panOffset = targetOffset(visibleHeight: size.height)
            setPanning(true)
        }

        if isPanning {
            if abs(size.height - panVisibleHeight) > 0.5 {
                panVisibleHeight = size.height
                panOffset = targetOffset(visibleHeight: size.height)
            }
            panOffset = min(max(0, panOffset), frozenHeight - size.height)
            terminalView.frame = CGRect(x: 0, y: -panOffset, width: size.width, height: frozenHeight)
        } else {
            terminalView.frame = CGRect(origin: .zero, size: size)
            lastHeight = size.height
            lastWidth = size.width
        }
    }

    private func shouldStartPanning(_ size: CGSize) -> Bool {
        let shrank = lastHeight > 0 && size.height < lastHeight - 0.5
        return shrank && abs(size.width - lastWidth) <= 0.5 && shouldPan()
    }

    /// Output arrived. The pan follows the cursor once output pauses, so a
    /// mid-paint cursor jump (tmux hides it while redrawing) does not move it.
    func noteOutput() {
        guard isPanning else { return }
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled, isPanning else { return }
            let next = targetOffset(visibleHeight: bounds.height)
            guard abs(next - panOffset) > 0.5 else { return }
            panOffset = next
            setNeedsLayout()
        }
    }

    /// Re-check after the inline/alt hint changes.
    func hintChanged() {
        setNeedsLayout()
    }

    private func setPanning(_ panning: Bool) {
        guard panning != isPanning else { return }
        isPanning = panning
        if !panning {
            settleTask?.cancel()
            panOffset = 0
            panVisibleHeight = 0
        }
        onPanChange?(panning)
    }

    /// Bottom rows by default; when the cursor would be above them, the cursor
    /// row becomes the last visible row.
    private func targetOffset(visibleHeight: CGFloat) -> CGFloat {
        let hidden = max(0, frozenHeight - visibleHeight)
        guard let cursor = cursorRow(), cursor.rows > 0 else { return hidden }
        let cellHeight = cursor.cellHeight > 0 ? cursor.cellHeight : frozenHeight / CGFloat(cursor.rows)
        let cursorTop = CGFloat(cursor.row) * cellHeight
        if cursorTop >= hidden {
            return hidden
        }
        let cursorBottom = CGFloat(cursor.row + 1) * cellHeight
        return min(hidden, max(0, cursorBottom - visibleHeight))
    }
}
