/// When a window comes into view, its tab tries a lost connection again. Not if a link brought
/// the window up, though: any web page can open one, and trying again sends the password.
@MainActor public final class WindowRetry {
    private let delay: Duration
    private var isVisible = false
    private var isLink = false
    private var pending: Task<Void, Never>?

    public init(delay: Duration = .milliseconds(300)) { self.delay = delay }

    /// Takes in whether the window is visible now, and returns whether it just came into view.
    /// If no link is known to have done that, `retry` is called after a moment: macOS may show
    /// the window before it hands the link over. That's best effort: a link that takes longer
    /// comes too late to stop it.
    public func update(isVisible: Bool, retry: @escaping @MainActor () -> Void) -> Bool {
        guard self.isVisible != isVisible else { return false }
        self.isVisible = isVisible
        pending?.cancel()
        guard isVisible else { return false }
        if !isLink {
            pending = Task { [delay] in
                try? await Task.sleep(for: delay)
                if !Task.isCancelled { retry() }
            }
        }
        isLink = false
        return true
    }

    /// A link arrived, and is about to bring the window up or just did.
    public func linkOpened() {
        isLink = !isVisible
        pending?.cancel()
    }
}
