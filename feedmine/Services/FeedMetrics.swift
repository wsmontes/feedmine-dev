import Foundation
import os
import QuartzCore

#if canImport(Darwin)
import Darwin
#endif

/// Removable performance instrumentation for the legacy backend and the
/// FeedEngine migration.
enum FeedMetrics {
    #if DEBUG || INSTRUMENTATION
    private static let signposter = OSSignposter(
        subsystem: "com.feedmine.app",
        category: "FeedEngine"
    )

    static func beginInterval(_ name: StaticString) -> () -> Void {
        let state = signposter.beginInterval(name)
        return { signposter.endInterval(name, state) }
    }

    static func event(_ name: StaticString) {
        signposter.emitEvent(name, id: signposter.makeSignpostID())
    }

    static func event(_ name: StaticString, _ message: String) {
        signposter.emitEvent(name, id: signposter.makeSignpostID(), "\(message)")
    }

    static func memory(_ milestone: StaticString) {
        guard let megabytes = physicalFootprintMegabytes() else { return }
        signposter.emitEvent(
            "Memory.physFootprint",
            id: signposter.makeSignpostID(),
            "milestone=\(String(describing: milestone)) mb=\(megabytes)"
        )
    }

    /// How long the reader waits, written down by the app itself: a launch with `-stopwatch` leaves one line per
    /// moment in `Caches/stopwatch.txt`, in milliseconds since the device started.
    static func stopwatch(_ moment: String) { Stopwatch.shared?.write(moment) }

    private final class Stopwatch: @unchecked Sendable {
        static let shared = ProcessInfo.processInfo.arguments.contains("-stopwatch") ? Stopwatch() : nil
        private let queue = DispatchQueue(label: "stopwatch")
        private let file: FileHandle?
        private var lastFrame = 0.0

        private init() {
            let url = URL.cachesDirectory.appending(path: "stopwatch.txt")
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            file = try? FileHandle(forWritingTo: url)
            _ = try? file?.seekToEnd()
            DispatchQueue.main.async { [self] in
                let link = CADisplayLink(target: self, selector: #selector(frame))
                link.add(to: .main, forMode: .common)
            }
        }

        func write(_ moment: String) {
            let line = "\(Int(ProcessInfo.processInfo.systemUptime * 1000)) \(moment)\n"
            queue.async { try? self.file?.write(contentsOf: Data(line.utf8)) }
        }

        /// The main thread busy for longer than three frames is a stutter the reader can see.
        @objc private func frame(_ link: CADisplayLink) {
            defer { lastFrame = link.timestamp }
            let gap = (link.timestamp - lastFrame) * 1000
            if lastFrame > 0, gap > 50 { write("frozen \(Int(gap))") }
        }
    }
    #else
    static func stopwatch(_ moment: String) {}
    static func beginInterval(_ name: StaticString) -> () -> Void { {} }
    static func event(_ name: StaticString) {}
    static func event(_ name: StaticString, _ message: String) {}
    static func memory(_ milestone: StaticString) {}
    #endif

    static func physicalFootprintMegabytes() -> UInt64? {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.phys_footprint) / (1024 * 1024)
        #else
        return nil
        #endif
    }
}
