import Foundation

/// Watches a directory (or file) with a kqueue-backed DispatchSource and fires
/// `onChange` on the main queue when it changes. Zero CPU while idle — replaces
/// polling timers. If the path doesn't exist yet, call `refresh()` to retry;
/// if the watched node is deleted or renamed it reattaches automatically.
public final class DirWatcher {
    private let path: String
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?

    public init(path: String, onChange: @escaping () -> Void) {
        self.path = path
        self.onChange = onChange
        start()
    }

    deinit { stop() }

    public var isWatching: Bool { source != nil }

    public func stop() {
        source?.cancel()
        source = nil
    }

    /// Reattach if not currently watching (e.g. the path didn't exist yet).
    public func refresh() {
        if source == nil { start() }
    }

    private func start() {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete],
            queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = self.source?.data ?? []
            if flags.contains(.delete) || flags.contains(.rename) {
                // The node we hold an fd to is gone — reattach to its successor.
                self.stop()
                self.start()
            }
            self.onChange()
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }
}
