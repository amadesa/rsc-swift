#if DEBUG && os(iOS)
import Foundation
import Network
import UIKit

/// Development builds only: a log of what the game prints (connecting,
/// logging in, the relay), with timestamps, and of the network changing
/// under it (Wi-Fi, cellular, VPNs such as Tailscale) and the app going to
/// the background, for tracking down logins that fail the first time.
///
/// Written to Application Support/connection-log.txt (the previous one kept
/// as connection-log.1.txt), which stays on the device until copied off:
///
///     xcrun devicectl device copy from --device <id> \
///         --domain-type appDataContainer --domain-identifier <bundle id> \
///         --source "Library/Application Support/connection-log.txt" \
///         --destination connection-log.txt
final class ConnectionLog {
    static let shared = ConnectionLog()

    private static let maxSize: UInt64 = 2 * 1024 * 1024

    private let queue = DispatchQueue(label: "connection-log")
    private let url: URL
    private var handle: FileHandle?
    private var pending = Data()
    private var console: Int32 = -1
    private var pathMonitor: AnyObject?
    private var heartbeat: DispatchSourceTimer?
    private var started = false

    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private init() {
        url = AppDirectories.applicationSupport
            .appendingPathComponent("connection-log.txt")
    }

    func start() {
        guard !started else { return }
        started = true

        openFile()

        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        write("app: started, version \(version) (\(build)), iOS \(UIDevice.current.systemVersion)")

        captureOutput()
        watchNetwork()
        watchApp()
    }

    /// A line from the app itself.
    func write(_ line: String) {
        queue.async {
            self.append(line)
        }
    }

    // MARK: - The file

    private func openFile() {
        let manager = FileManager.default
        try? manager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)

        if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? UInt64,
           size > Self.maxSize {
            let previous = url.deletingLastPathComponent()
                .appendingPathComponent("connection-log.1.txt")
            try? manager.removeItem(at: previous)
            try? manager.moveItem(at: url, to: previous)
        }

        if !manager.fileExists(atPath: url.path) {
            manager.createFile(atPath: url.path, contents: nil)
        }

        handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
    }

    /// On the queue.
    private func append(_ line: String) {
        let stamped = "\(formatter.string(from: Date())) \(line)\n"
        guard let data = stamped.data(using: .utf8) else { return }

        handle?.write(data)
    }

    // MARK: - What the game prints

    /// Sends stdout and stderr through a pipe, so each line gets a
    /// timestamp, and still on to Xcode's console.
    private func captureOutput() {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return }

        console = dup(STDERR_FILENO)

        setvbuf(stdout, nil, _IOLBF, 0)
        setvbuf(stderr, nil, _IONBF, 0)

        dup2(fds[1], STDOUT_FILENO)
        dup2(fds[1], STDERR_FILENO)
        close(fds[1])

        let reader = fds[0]
        let thread = Thread { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 4096)

            while true {
                let count = read(reader, &buffer, buffer.count)
                if count <= 0 { break }

                self?.received(Data(buffer[0..<count]))
            }
        }
        thread.name = "connection-log"
        thread.start()
    }

    /// On the reader thread.
    private func received(_ data: Data) {
        if console >= 0 {
            data.withUnsafeBytes { bytes in
                _ = Darwin.write(console, bytes.baseAddress, bytes.count)
            }
        }

        queue.async {
            self.pending.append(data)

            while let newline = self.pending.firstIndex(of: 0x0A) {
                let line = self.pending[self.pending.startIndex..<newline]
                self.pending.removeSubrange(self.pending.startIndex...newline)

                self.append(String(decoding: line, as: UTF8.self))
            }
        }
    }

    // MARK: - The network

    private func watchNetwork() {
        guard #available(iOS 12.0, *) else { return }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.write("network: \(Self.describe(path))")
        }
        monitor.start(queue: DispatchQueue(label: "connection-log-network"))
        pathMonitor = monitor
    }

    @available(iOS 12.0, *)
    private static func describe(_ path: NWPath) -> String {
        let status: String
        switch path.status {
        case .satisfied: status = "online"
        case .unsatisfied: status = "offline"
        case .requiresConnection: status = "needs a connection"
        @unknown default: status = "unknown"
        }

        // the interfaces in the order iOS prefers them; a VPN such as
        // Tailscale shows as "other" (utun)
        let interfaces = path.availableInterfaces.map { interface -> String in
            let type: String
            switch interface.type {
            case .wifi: type = "wifi"
            case .cellular: type = "cellular"
            case .wiredEthernet: type = "ethernet"
            case .loopback: type = "loopback"
            case .other: type = "other"
            @unknown default: type = "unknown"
            }
            return "\(type) \(interface.name)"
        }

        var notes: [String] = []
        if path.isExpensive { notes.append("expensive") }
        if #available(iOS 13.0, *), path.isConstrained { notes.append("low data") }
        if path.supportsIPv4 { notes.append("IPv4") }
        if path.supportsIPv6 { notes.append("IPv6") }
        if path.supportsDNS { notes.append("DNS") }

        return "\(status) via [\(interfaces.joined(separator: ", "))] \(notes.joined(separator: " "))"
    }

    // MARK: - The app

    private func watchApp() {
        let center = NotificationCenter.default
        let events: [(Notification.Name, String)] = [
            (UIApplication.didEnterBackgroundNotification, "app: in the background"),
            (UIApplication.willEnterForegroundNotification, "app: back in the foreground"),
            (UIApplication.didBecomeActiveNotification, "app: active"),
            (UIApplication.willResignActiveNotification, "app: inactive"),
            (UIApplication.willTerminateNotification, "app: quitting"),
        ]

        for (name, line) in events {
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.write(line)
            }
        }

        center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.startHeartbeat()
        }
        center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.stopHeartbeat()
        }
    }

    /// A line every 10 seconds in the background, so a gap shows when iOS
    /// suspended the app.
    private func startHeartbeat() {
        queue.async {
            self.heartbeat?.cancel()

            let started = Date()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 10, repeating: 10)
            timer.setEventHandler { [weak self] in
                self?.append("app: still running in the background (\(Int(-started.timeIntervalSinceNow)) s)")
            }
            timer.resume()
            self.heartbeat = timer
        }
    }

    private func stopHeartbeat() {
        queue.async {
            self.heartbeat?.cancel()
            self.heartbeat = nil
        }
    }
}
#endif
