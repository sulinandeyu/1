#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
import Foundation
import UIKit

/// One serial owner of CI, Vision, recipe search and diagnostic replays.
/// No pixels, file names, GPS, face boxes or user identifiers in this journal.
enum ODDSessions {
    private final class Shared: @unchecked Sendable {
        let runLock = NSRecursiveLock()
        let lock = NSLock()
        let root: URL
        var current: Journal?
        var extras: [String: (UUID, Data)] = [:]
        var transfer: Journal?
        var cancelled = Set<UUID>()
        var pressureUntil: TimeInterval = 0

        init() {
            root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ODDSession", isDirectory: true)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            ODDSessions.recover(root)
            ODDSessions.recover(root, name: "transfer.json")
        }
    }
    private static let shared = Shared()
    static func recover(_ root: URL, name: String = "active.json") {
        let pending = root.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: pending),
              let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              doc["state"] as? String == "running" else { return }
        // Could be system termination, power loss or user exit. Keep the raw sample.
        do {
            try data.write(to: root.appendingPathComponent("interrupted.json"),
                           options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try FileManager.default.removeItem(at: pending)
        } catch { return }
    }

    private final class Journal: @unchecked Sendable {
        let id: UUID
        let source: String
        let path: URL
        var transferRecord: [String: Any]?
        let start = ProcessInfo.processInfo.systemUptime
        let lock = NSLock()
        var timer: DispatchSourceTimer?
        var state = "running"
        var stages: [[String: Any]] = []
        var peak: UInt64 = 0
        var lastWrite = 0.0
        var currentStage = ""
        var details = [String: String]()
        var base: UInt64 = 0
        var phasePeak: UInt64 = 0
        var last: UInt64 = 0
        var samples = 0
        init(_ id: UUID, _ source: String, _ path: URL) {
            self.id = id
            self.source = source
            self.path = path
        }
        func begin() {
            note("start")
            let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "xiaosu.odd.footprint", qos: .utility))
            t.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
            t.setEventHandler { [weak self] in self?.note(nil) }
            timer = t
            t.resume()
        }
        func finish(_ status: String) {
            timer?.cancel()
            timer = nil
            note("finished", state: status)
        }
        func note(_ stage: String?, _ fields: [String: String] = [:], state newState: String? = nil) {
            lock.lock()
            defer { lock.unlock() }
            guard state == "running" else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let bytes = PhotoProcessingPipeline.memoryFootprint() ?? 0
            let ms = Int((now-start)*1000)
            samples += 1
            peak = max(peak, bytes)
            phasePeak = max(phasePeak, bytes)
            if let stage {
                if !stages.isEmpty {
                    let i = stages.count-1
                    stages[i]["peak"] = phasePeak
                    stages[i]["endBytes"] = bytes
                    stages[i]["growth"] = Int64(bytes)-Int64(base)
                    stages[i]["endMS"] = ms
                }
                currentStage = stage
                base = bytes
                phasePeak = bytes
                stages.append(["stage": stage, "ms": ms, "bytes": bytes, "fields": fields])
                details.merge(fields) { _, value in value }
            }
            if let newState { state = newState }
            last = bytes
            guard stage != nil || now-lastWrite >= 0.5 else { return }
            lastWrite = now
            let b = Bundle.main
            var doc: [String: Any] = [
                "id": id.uuidString, "source": source, "state": state,
                "completed": state == "completed", "stage": currentStage, "details": details,
                "elapsedMS": ms, "footprintBytes": bytes, "peakBytes": peak,
                "phasePeakBytes": phasePeak, "samples": samples, "stages": stages,
                "version": b.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
                "build": b.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
                "sha": b.object(forInfoDictionaryKey: "XGitCommitSHA") as? String ?? "?",
                "thermal": ProcessInfo.processInfo.thermalState.rawValue
            ]
            doc["fileTransfer"] = transferRecord
            do {
                let data = try JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys])
                try data.write(to: path, options: [.atomic,.completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                // A full disk may prevent tracing. Never delete an original to make space.
                lastWrite = 0
            }
        }
    }

    private static func withState<T>(_ op: (Shared) -> T) -> T {
        shared.lock.lock()
        defer { shared.lock.unlock() }
        return op(shared)
    }
    static func lastReport() -> URL? {
        let url = shared.root.appendingPathComponent("interrupted.json")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    static func recent() -> Data? {
        try? Data(contentsOf: shared.root.appendingPathComponent("active.json"))
    }
    static func extraRecords(for id: UUID) -> [String: Data] {
        withState { state in state.extras.compactMapValues { $0.0 == id ? $0.1 : nil } }
    }
    static func currentZIP() -> Data? {
        guard let current = withState({ $0.current }), current.source == "odd_zip" else { return nil }
        current.note("zip_payload_complete")
        guard let bytes = recent(),
              let root = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              root["id"] as? String == current.id.uuidString, root["source"] as? String == "odd_zip"
        else { return nil }
        return bytes
    }

    static var constrained: Bool {
        withState { $0.pressureUntil > ProcessInfo.processInfo.systemUptime }
    }
    static var active: Bool { withState { $0.current != nil } }
    static func mark(_ stage: String, _ fields: [String:String] = [:]) {
        let current = withState { $0.current }
        current?.note(stage, fields)
    }
    static func pressure() {
        withState { $0.pressureUntil = ProcessInfo.processInfo.systemUptime + 30 }
        ODDEngine.clearCaches()
        mark("memory_pressure")
    }
    static func cancel(id: UUID) {
        withState { s in
            if s.current?.id == id { s.cancelled.insert(id) }
        }
    }
    static func check() throws {
        try Task.checkCancellation()
        if withState({ s in s.current.map { s.cancelled.contains($0.id) } ?? false }) {
            throw CancellationError()
        }
    }
    static func transferRecord() -> Data? {
        try? Data(contentsOf: shared.root.appendingPathComponent("transfer.json"))
    }
    static func transfer<T>(id: UUID, source: String, stage: String = "PhotosPicker.loadFile", _ body: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let t = Journal(id, source, shared.root.appendingPathComponent("transfer.json"))
        guard withState({ s in
            if s.transfer != nil { return false }
            s.transfer = t
            return true
        }) else {
            if stage == "Photos.addOnly" { return try await body() }
            throw CancellationError()
        }
        t.begin()
        t.note(stage, ["transferStage": stage])
        var state = "failed"
        defer {
            t.finish(state)
            withState { $0.transfer = nil }
        }
        do {
            let value = try await body()
            state = "completed"
            return value
        } catch is CancellationError {
            state = "cancelled"
            throw CancellationError()
        }
    }
    static func run<T>(id: UUID, source: String, _ body: () throws -> T) throws -> T {
        try Task.checkCancellation()
        shared.runLock.lock()
        defer { shared.runLock.unlock() }
        try Task.checkCancellation()
        if active { return try body() } // Recursive entry on the same worker only.
        let journal = Journal(id, source, shared.root.appendingPathComponent("active.json"))
        let path = shared.root.appendingPathComponent("transfer.json")
        if let bytes = try? Data(contentsOf: path),
           let t = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
           t["id"] as? String == id.uuidString, t["completed"] as? Bool == true,
           (t["details"] as? [String: String])?["transferStage"] == "PhotosPicker.loadFile" {
            journal.transferRecord = t
            try? FileManager.default.removeItem(at: path)
        }
        withState { $0.current = journal }
        journal.begin()
        var state = "failed"
        defer {
            ODDEngine.clearCaches()
            journal.finish(state)
            // At most one trace per secondary operation, bound to its own capture.
            if (source == "preview" || source == "history_compare"), let bytes = recent(),
               let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
               json["id"] as? String == id.uuidString, json["source"] as? String == source,
               let owner = (source == "preview"
                    ? UUID(uuidString: (json["details"] as? [String: String])?["captureID"] ?? "")
                    : Optional(id)) {
                withState { $0.extras["memory-" + source + ".json"] = (owner,bytes) }
            }
            withState { s in
                s.current = nil
                s.cancelled.remove(id)
            }
        }
        do {
            let result = try autoreleasepool(invoking: body)
            try check()
            state = "completed"
            return result
        } catch is CancellationError {
            state = "cancelled"
            throw CancellationError()
        }
    }
}
#endif
