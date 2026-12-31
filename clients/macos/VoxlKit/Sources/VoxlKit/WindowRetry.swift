/// When a window comes into view, its tab tries a lost connection again. Not if a link brought
/// the window up, though: any web page can open one, and trying again sends the password.
@MainActor public final class WindowRetry {
    private let delay: Duration
    private var isVisible = false
    private var isLink = false
    private var pending: Task<Void, Never>?

    private let linkTime: Duration

    public init(delay: Duration = .milliseconds(300), linkTime: Duration = .seconds(2)) {
        self.delay = delay
        self.linkTime = linkTime
    }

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

    /// A link arrived, and is about to bring the window up or just did. Without `comesForward`,
    /// it's for another window. macOS may still bring this one up with it, but after `linkTime`
    /// it's the user who does.
    public func linkOpened(comesForward: Bool = true) {
        isLink = !isVisible
        pending?.cancel()
        guard isLink, !comesForward else { return }
        pending = Task { [linkTime] in
            try? await Task.sleep(for: linkTime)
            if !Task.isCancelled { isLink = false }
        }
    }
}
