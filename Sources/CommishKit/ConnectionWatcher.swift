import Foundation
import Network

/// Says whether the device has a connection. Tests put their own in its place.
protocol ConnectionWatcher: Sendable {
    /// How it is now, and then every change, for as long as somebody listens.
    func changes() -> AsyncStream<Bool>
}

/// The watcher an app uses: Apple's own.
struct PathWatcher: ConnectionWatcher {
    func changes() -> AsyncStream<Bool> {
        AsyncStream { listener in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { listener.yield($0.status == .satisfied) }
            listener.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "sh.commish.CommishKit.connection"))
        }
    }
}
