// Saves floating notes to Konuq.
//
// Konuq has no scripting. It does take handoffs: a folder with a manifest and its
// pictures in the app group it shares with Packd, then konuq://import?job=<folder>.
// Konuq makes the note and leaves a receipt with the note's id. The manifest is the
// one PackdJournalImportService reads (schemaVersion 1). Only its blocks are sent,
// because Konuq 1.1 and 2.0 both understand those.
//
// Notes go without Konuq coming to the front. An iPhone app asleep on a Mac refuses a link
// sent that way, so then they wait here until you open Konuq yourself (see NotesModel).
// Only show(_:), when you ask for it, brings Konuq forward.
// Once it's there a note is Konuq's, and Veylit doesn't send it again. Konuq would replace the
// whole text without looking, and undo what you changed there.

import AppKit

enum Konuq {
    static let bundleID = "com.deruloop.Konuq"
    enum Failure: Error { case missing, refused, silent, failed, older, asleep }

    /// A note Konuq has, for the side panel.
    /// With its text as it was sent, unless big pictures make that too much to keep.
    struct Sent: Codable, Equatable { var id: Int64, name: String, date: Date, html: String? = nil }

    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil }

    /// Tests put their own folder and their own Konuq here.
    /// Asking for the group's folder is also what makes macOS let Veylit in: the same path written by hand is refused.
    nonisolated(unsafe) static var handoff = (FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.deruloop.packdkonuq")
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Group Containers/group.com.deruloop.packdkonuq"))
        .appendingPathComponent("PackdHandoff", isDirectory: true)
    nonisolated(unsafe) static var open: @Sendable (URL, Bool) async throws -> Void = { url, front in
        let c = NSWorkspace.OpenConfiguration(); c.activates = front; c.addsToRecentItems = false
        // Starting Konuq would show it, so a note only goes to one that's already running.
        if !front, NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty { throw Failure.asleep }
        let app = try target()
        do { _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: c) } catch { throw front ? Failure.missing : Failure.asleep }
    }

    /// Konuq is the app you're looking at.
    nonisolated(unsafe) static var inFront: () -> Bool = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID }

    // MARK: which Konuq

    /// This Mac can have two: the one in Applications and a newer build run from Xcode. They share
    /// one database, and an older Konuq must never be started on one a newer version has upgraded.
    private static func target() throws -> URL {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).compactMap(\.bundleURL).map { ($0, version($0)) }
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { ($0, version($0)) }
        let (app, newest) = try pick(running: running, installed: installed, seen: P.defaults.string(forKey: "konuqVersion") ?? "0")
        P.set(newest, "konuqVersion")
        return app
    }

    static func pick(running: [(URL, String)], installed: (URL, String)?, seen: String) throws -> (URL, String) {
        func older(_ a: String, _ b: String) -> Bool { a.compare(b, options: .numeric) == .orderedAscending }
        guard let app = running.max(by: { older($0.1, $1.1) }) ?? installed else { throw Failure.missing }
        if older(app.1, seen) { throw Failure.older }
        return app
    }

    /// iPhone apps on a Mac keep their Info.plist at the top, inside a wrapper.
    private static func version(_ app: URL) -> String {
        for p in ["Info.plist", "WrappedBundle/Info.plist"] {
            if let v = NSDictionary(contentsOf: app.appendingPathComponent(p))?["CFBundleShortVersionString"] as? String { return v }
        }
        return "0"
    }

    // MARK: what is sent

    struct Job { var manifest = Data(), media: [String: Data] = [:] }

    static func job(_ lines: [NoteLine], id: String) -> Job {
        var job = Job(), blocks: [[String: Any]] = []
        func add(_ type: String, _ text: String, _ media: [String: Any]? = nil) {
            var b: [String: Any] = ["id": UUID().uuidString, "type": type, "markdown": text, "position": blocks.count]
            b["media"] = media
            blocks.append(b)
        }
        let used = lines.lastIndex { !NoteHTML.blank([$0]) }.map { lines[...$0] } ?? []
        for line in used {
            let type = [1: "TITLE", 2: "DESCRIPTION", 3: "HEADING3"][line.head] ?? "TEXT"
            var text = "", wrote = false
            for p in line.pieces {
                guard let d = p.image else { text += marked(p, plain: line.head > 0); continue }
                // A picture is a block of its own, so the words around it go before and after.
                if !text.allSatisfy(\.isWhitespace) { add(type, text) }
                text = ""; wrote = true
                let file = "media/\(UUID().uuidString).\(d.first == 0xFF ? "jpg" : "png")"
                job.media[file] = d
                add("IMAGE", "", ["file": file, "style": "MEDIUM"])
            }
            if !wrote || !text.allSatisfy(\.isWhitespace) { add(type, text) }
        }
        let manifest: [String: Any] = ["schemaVersion": 1, "jobId": id, "note": ["blocks": blocks]]
        job.manifest = (try? JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])) ?? Data()
        return job
    }

    /// Bold and italic as Konuq writes them. The marks must touch the words, so spaces stay
    /// outside. Konuq has no underline: the words are kept without it.
    private static func marked(_ p: NotePiece, plain: Bool) -> String {
        let mark = plain ? "" : (p.bold ? "**" : "") + (p.italic ? "*" : "")
        guard !mark.isEmpty, let a = p.text.firstIndex(where: { !$0.isWhitespace }), let b = p.text.lastIndex(where: { !$0.isWhitespace }) else { return p.text }
        return p.text[..<a] + mark + p.text[a...b] + mark + p.text[p.text.index(after: b)...]
    }

    // MARK: sending

    /// Hands the note over and waits for Konuq to say it has it. Returns the note's id there.
    static func send(_ lines: [NoteLine], wait: TimeInterval = 30) async throws -> Int64 {
        let id = "veylit-" + UUID().uuidString, dir = handoff.appendingPathComponent(id, isDirectory: true)
        let job = job(lines, id: id)
        // Never on the main thread: macOS may stop here to ask you about Konuq's folder.
        try await Task.detached(priority: .userInitiated) {
            try reach {
                try FileManager.default.createDirectory(at: dir.appendingPathComponent("media"), withIntermediateDirectories: true)
                for (name, d) in job.media { try d.write(to: dir.appendingPathComponent(name)) }
                try job.manifest.write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
            }
        }.value
        // Taking the folder away also means Konuq can't pick up later what Veylit will send again.
        defer { try? FileManager.default.removeItem(at: dir) }
        // Asked once: twice could make two notes.
        try await open(URL(string: "konuq://import?job=\(id)")!, false)
        let end = Date().addingTimeInterval(wait)
        repeat {
            if let r = receipt(dir) { return try r.get() }
            try await Task.sleep(for: .seconds(0.2))
        } while Date() < end
        throw Failure.silent
    }

    private static func receipt(_ dir: URL) -> Result<Int64, Failure>? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("receipt.json")),
              let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        guard r["status"] as? String == "imported", let id = (r["noteId"] as? String).flatMap(Int64.init) else { return .failure(.failed) }
        return .success(id)
    }

    /// Whether Veylit may use the shared folder. Leaves nothing behind and doesn't touch Konuq.
    static func check() async throws {
        try await Task.detached {
            try reach {
                try FileManager.default.createDirectory(at: handoff, withIntermediateDirectories: true)
                let probe = handoff.appendingPathComponent("veylit-check-" + UUID().uuidString)
                try Data().write(to: probe); try FileManager.default.removeItem(at: probe)
            }
        }.value
    }

    private static func reach(_ work: () throws -> Void) throws {
        do { try work() } catch let e as CocoaError where [.fileWriteNoPermission, .fileReadNoPermission].contains(e.code) { throw Failure.refused } catch { throw Failure.failed }
    }

    static func show(_ id: Int64) async throws { try await open(URL(string: "konuq://note/\(id)")!, true) }
}
