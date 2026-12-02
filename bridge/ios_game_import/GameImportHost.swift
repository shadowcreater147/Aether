import Foundation
import UIKit

@_silgen_name("aether_game_zip_extract")
private func aether_game_zip_extract(_ source: UnsafePointer<CChar>?,
                                     _ destination: UnsafePointer<CChar>?,
                                     _ error: UnsafeMutablePointer<CChar>?,
                                     _ errorSize: Int) -> Int32

@objc(AetherGameImportHost)
final class GameImportHost: NSObject, @unchecked Sendable {
    @objc static let shared = GameImportHost()
    private let worker = DispatchQueue(label: "org.aether.game-import", qos: .userInitiated)
    private let lock = NSLock()
    private var events: [[String: Any]] = []
    private var draining = false
    private var cleaned = false
    private var activeURLs = Set<String>()

    private var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private var games: URL { documents.appendingPathComponent("Games", isDirectory: true) }
    private var localIncoming: URL {
        // Migration only: new imports never write here.
        documents.appendingPathComponent("Import Recovery", isDirectory: true)
    }

    private func emit(_ status: String, name: String = "", bytes: Int64 = 0, path: String = "", error: String = "") {
        lock.lock()
        defer { lock.unlock() }
        let event: [String: Any] = ["status": status, "name": name, "bytes": bytes, "path": path, "error": error]
        if status == "progress", events.last?["status"] as? String == status {
            events[events.count - 1] = event
        } else {
            events.append(event)
        }
    }

    @objc func takeEventJSON() -> String? {
        lock.lock()
        let event = events.isEmpty ? nil : events.removeFirst()
        lock.unlock()
        guard let event, let data = try? JSONSerialization.data(withJSONObject: event) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func claim(_ url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeURLs.insert(url.standardizedFileURL.path).inserted
    }

    private static func isGameArchive(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "zip" || ext == "ipa"
    }

    private static func waitForStableSource(_ source: URL) throws {
        var previous = Int64(-1)
        NSLog("AETHER_IMPORT_ZIP waiting for source to stabilize: %@", source.lastPathComponent)
        for _ in 0..<120 {
            let size = Int64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1)
            if size > 0 && size == previous { return }
            previous = size
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw GameImportStore.failure("AETHER_IMPORT_ZIP: the source is still being copied")
    }

    private static func extractZIP(_ source: URL, _ destination: URL) throws {
        try waitForStableSource(source)
        var error = [CChar](repeating: 0, count: 1024)
        let result = source.path.withCString { sourcePath in
            destination.path.withCString { destinationPath in
                error.withUnsafeMutableBufferPointer { buffer in
                    aether_game_zip_extract(sourcePath, destinationPath, buffer.baseAddress, buffer.count)
                }
            }
        }
        guard result == 0 else {
            let message = error.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            throw GameImportStore.failure("AETHER_IMPORT_ZIP: \(message)")
        }
    }

    private func moveToImported(_ source: URL) throws {
        let fm = FileManager.default
        let imported = documents.appendingPathComponent("Imported", isDirectory: true)
        try fm.createDirectory(at: imported, withIntermediateDirectories: true)
        let stem = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension
        var number = 1
        while true {
            let name = number == 1 ? source.lastPathComponent : "\(stem) (\(number)).\(ext)"
            let destination = imported.appendingPathComponent(name)
            if fm.fileExists(atPath: destination.path) { number += 1; continue }
            do {
                try fm.moveItem(at: source, to: destination)
                return
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                number += 1
            }
        }
    }

    private func processClaimed(_ url: URL, background: GameImportBackgroundTask) {
        let key = url.standardizedFileURL.path
        defer {
            lock.lock()
            activeURLs.remove(key)
            lock.unlock()
        }
        let isZIP = GameImportHost.isGameArchive(url)
        if isZIP { NSLog("AETHER_IMPORT_ZIP begin: %@", url.lastPathComponent) }
        do {
            guard !GameImportStore.isInside(games, url) else {
                throw GameImportStore.failure("The Games directory or its parent cannot be imported into itself.")
            }
            try cleanInterrupted()
            let destination = try GameImportStore.importDirect(url, into: games, extractZip: GameImportHost.extractZIP, cancelled: { background.isCancelled }, progress: { bytes in
                self.emit("progress", name: url.lastPathComponent, bytes: bytes)
            })
            let gameImports = documents.appendingPathComponent("GameImports", isDirectory: true)
            let fromGameImports = GameImportStore.isInside(url, gameImports) && url.standardizedFileURL != gameImports.standardizedFileURL
            if isZIP && fromGameImports {
                do { try moveToImported(url) }
                catch {
                    NSLog("AETHER_IMPORT_ZIP archive move failed: %@", error.localizedDescription)
                    emit("error", name: url.lastPathComponent, error: "AETHER_IMPORT_ZIP archive move: \(error.localizedDescription)")
                }
            }
            emit("complete", name: destination.lastPathComponent, path: destination.path)
            if isZIP { NSLog("AETHER_IMPORT_ZIP complete: %@", destination.lastPathComponent) }
            // Only managed GameImports files are moved or removed; system Inbox stays read-only.
            if !isZIP && fromGameImports { try? FileManager.default.removeItem(at: url) }
        } catch {
            if isZIP { NSLog("AETHER_IMPORT_ZIP error: %@", error.localizedDescription) }
            let message = isZIP ? "AETHER_IMPORT_ZIP: \(error.localizedDescription)" : error.localizedDescription
            emit("error", name: url.lastPathComponent, error: message)
        }
    }

    @objc func acceptURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        guard claim(url) else { return true }
        // Retain the security scope before returning to the OS's open-URL
        // callback; extraction and copying run off the rendering/UI thread.
        let scoped = url.startAccessingSecurityScopedResource()
        emit("progress", name: url.lastPathComponent)
        worker.async {
            let background = GameImportBackgroundTask()
            defer {
                background.finish()
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            self.processClaimed(url, background: background)
        }
        return true
    }

    private func cleanInterrupted() throws {
        guard !cleaned else { return }
        try GameImportStore.cleanInterrupted(in: games)
        let old = documents.appendingPathComponent(".AetherIncoming", isDirectory: true)
        let fm = FileManager.default
        if fm.fileExists(atPath: old.path) {
            try fm.createDirectory(at: localIncoming, withIntermediateDirectories: true)
            for item in try fm.contentsOfDirectory(at: old, includingPropertiesForKeys: nil) {
                let target = localIncoming.appendingPathComponent(item.lastPathComponent)
                let destination = fm.fileExists(atPath: target.path) ? localIncoming.appendingPathComponent("Recovered-" + UUID().uuidString) : target
                try fm.moveItem(at: item, to: destination)
            }
            if try fm.contentsOfDirectory(atPath: old.path).isEmpty { try fm.removeItem(at: old) }
        }
        cleaned = true
    }

    private func consumeGameImports(background: GameImportBackgroundTask) {
        let gameImports = documents.appendingPathComponent("GameImports", isDirectory: true)
        let systemInbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: gameImports, withIntermediateDirectories: true)
            var entries = try fm.contentsOfDirectory(at: gameImports, includingPropertiesForKeys: nil)
            // The system owns Documents/Inbox. Never create, move or remove anything there.
            // It may be absent or inaccessible; a read failure is intentionally silent.
            if let inboxEntries = try? fm.contentsOfDirectory(at: systemInbox, includingPropertiesForKeys: nil) {
                entries.append(contentsOf: inboxEntries)
            }
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if background.isCancelled { break }
                do {
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true,
                          values.isHidden != true, !url.lastPathComponent.hasPrefix("."),
                          GameImportHost.isGameArchive(url) else { continue }
                    guard claim(url) else { continue }
                    processClaimed(url, background: background)
                } catch {
                    emit("error", name: url.lastPathComponent, error: "AETHER_IMPORT_ZIP: \(error.localizedDescription)")
                }
            }
        } catch {
            emit("error", error: "AETHER_IMPORT_ZIP GameImports: \(error.localizedDescription)")
        }
    }

    @objc func consumePending() {
        lock.lock()
        guard !draining else { lock.unlock(); return }
        draining = true
        lock.unlock()
        worker.async {
            let background = GameImportBackgroundTask()
            defer {
                background.finish()
                self.lock.lock()
                self.draining = false
                self.lock.unlock()
            }
            do { try self.cleanInterrupted() } catch { self.emit("error", error: error.localizedDescription) }
            var roots = [self.localIncoming]
            if let shared = try? GameImportStore.sharedRoot() { roots.append(shared) }
            for root in roots {
                do {
                    try GameImportStore.cleanLegacyPartials(in: root)
                    for job in try GameImportStore.pending(in: root) {
                        if background.isCancelled { break }
                        do {
                            self.emit("progress")
                            let destination = try GameImportStore.promote(job, into: self.games, extractZip: GameImportHost.extractZIP, cancelled: { background.isCancelled }, progress: { bytes in self.emit("progress", bytes: bytes) })
                            self.emit("complete", name: destination.lastPathComponent, path: destination.path)
                        } catch {
                            self.emit("error", error: error.localizedDescription)
                        }
                    }
                } catch {
                    self.emit("error", error: error.localizedDescription)
                }
            }
            self.consumeGameImports(background: background)
            do { try GameImportStore.revealLegacyWork(in: self.games) }
            catch { self.emit("error", error: error.localizedDescription) }
        }
    }
}

private final class GameImportBackgroundTask: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    init() {
        DispatchQueue.main.async {
            self.identifier = UIApplication.shared.beginBackgroundTask(withName: "Import game") {
                self.lock.lock(); self.cancelled = true; self.lock.unlock()
                self.finish()
            }
        }
    }
    func finish() {
        DispatchQueue.main.async {
            if self.identifier != .invalid {
                UIApplication.shared.endBackgroundTask(self.identifier)
                self.identifier = .invalid
            }
        }
    }
}
