// Saving notes to Konuq: what is handed over, when, and that nothing is lost when it fails.
// Uses a stand-in for Konuq and a temporary folder. Never reaches the real app.

import AppKit
import Foundation

setvbuf(stdout, nil, _IONBF, 0)
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "  ok  \(what)" : "FAIL  \(what)"); if !ok { failures += 1 } }

// As in Konuq's PackdJournalImportService.
struct Manifest: Decodable {
    let schemaVersion: Int, jobId: String?, target: Target?, note: Note
    struct Target: Decodable { let existingNoteUuid: String?, existingNoteId: Int64?, tags: [String]? }
    struct Note: Decodable { let markdown: String?, blocks: [Block] }
    struct Block: Decodable { let id: String?, type: String, markdown: String?, position: Int64?, media: Media?
        struct Media: Decodable { let file: String, style: String? } }
}

final class StandIn: @unchecked Sendable {
    enum Mood { case fine, fails, silent, asleep }
    var mood = Mood.fine, next: Int64 = 41, got: [Manifest] = [], shown: [String] = [], fronts: [Bool] = [], pictures = 0
    func open(_ url: URL, _ front: Bool) throws {
        fronts.append(front)
        guard url.host == "import", let job = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "job" })?.value else { shown.append(url.absoluteString); return }
        if mood == .asleep { throw Konuq.Failure.asleep }
        guard mood != .silent else { return }
        let dir = Konuq.handoff.appendingPathComponent(job)
        let m = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
        got.append(m)
        pictures = m.note.blocks.filter { $0.media.map { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.file).path) } ?? false }.count
        var receipt: [String: Any] = ["status": mood == .fine ? "imported" : "failed", "importedAtMs": 1]
        if mood == .fine { if m.target?.existingNoteId == nil { next += 1 }; receipt["noteId"] = String(m.target?.existingNoteId ?? next) }
        try JSONSerialization.data(withJSONObject: receipt).write(to: dir.appendingPathComponent("receipt.json"), options: .atomic)
    }
}

@MainActor func run() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("veylit-konuq-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    NotesModel.testFolder = folder
    for k in ["quickNote", "notesMine", "notesConnected", "notesAsked", "notesPlace"] { UserDefaults.standard.removeObject(forKey: k) }
    let konuq = StandIn()
    Konuq.handoff = folder.appendingPathComponent("handoff")
    Konuq.open = { try konuq.open($0, $1) }
    func leftovers() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: Konuq.handoff.path)) ?? []).count }
    func settle(_ done: @MainActor () -> Bool) async { for _ in 0..<100 where !done() { try? await Task.sleep(for: .seconds(0.05)) } }
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let png = rep.representation(using: .png, properties: [:])!

    print("What Konuq is given")
    let id = try await Konuq.send([
        NoteLine(head: 1, pieces: [.init(text: "Trip & <plan> #travel")]),
        NoteLine(pieces: [.init(text: "Pack "), .init(text: "warm ", bold: true), .init(text: "and"), .init(text: " light", italic: true, underline: true), .init(text: " both", bold: true, italic: true)]),
        NoteLine(), NoteLine(pieces: [.init(text: "before"), .init(image: png), .init(text: "after")]), NoteLine(pieces: [.init(image: png)]), NoteLine(), NoteLine(),
    ])
    let b = konuq.got[0].note.blocks
    check(id == 42 && konuq.got[0].schemaVersion == 1 && konuq.got[0].target?.existingNoteId == nil, "a new note, and its id comes back")
    check(b.map(\.type) == ["TITLE", "TEXT", "TEXT", "TEXT", "IMAGE", "TEXT", "IMAGE"], "title, lines and pictures in order, no empty tail")
    check(b[0].markdown == "Trip & <plan> #travel", "words and tags are untouched")
    check(b[1].markdown == "Pack **warm** and *light* ***both***", "bold and italic touch their words")
    check(b.compactMap(\.position) == Array(0..<7), "positions follow the note")
    check(konuq.pictures == 2 && b[4].media?.style == "MEDIUM", "the pictures are there to pick up")
    check(konuq.fronts == [false] && leftovers() == 0, "Konuq is asked once, stays where it is, and nothing is left behind")

    print("When it doesn't work")
    konuq.mood = .fails
    do { _ = try await Konuq.send([NoteLine(pieces: [.init(text: "x")])]); check(false, "a refusal is an error") } catch { check((error as? Konuq.Failure) == .failed, "a refusal is an error") }
    konuq.mood = .silent
    do { _ = try await Konuq.send([NoteLine(pieces: [.init(text: "x")])], wait: 0.5); check(false, "no answer is an error") } catch { check((error as? Konuq.Failure) == .silent && leftovers() == 0, "no answer is an error, and the note can't arrive twice") }
    let real = Konuq.handoff
    let shut = folder.appendingPathComponent("shut"); try FileManager.default.createDirectory(at: shut, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
    Konuq.handoff = shut.appendingPathComponent("in")
    do { try await Konuq.check(); check(false, "a closed folder means refused") } catch { check((error as? Konuq.Failure) == .refused, "a closed folder means refused") }
    Konuq.handoff = real
    konuq.mood = .fine; konuq.got = []

    print("Which Konuq")
    let old = URL(fileURLWithPath: "/Applications/Konuq.app"), new = URL(fileURLWithPath: "/x/Konuq.app")
    func pick(_ r: [(URL, String)], _ i: (URL, String)?, _ seen: String) -> String { do { let p = try Konuq.pick(running: r, installed: i, seen: seen); return "\(p.0.path) \(p.1)" } catch { return "\(error)" } }
    check(pick([(new, "2.0.0")], (old, "1.1.1"), "0") == "/x/Konuq.app 2.0.0", "the running one, not the one in Applications")
    check(pick([], (old, "1.1.1"), "2.0.0") == "older" && pick([(old, "1.1.1")], (old, "1.1.1"), "2.0.0") == "older", "an older one is never given notes after a newer one")
    check(pick([], (old, "1.1.1"), "0") == "/Applications/Konuq.app 1.1.1" && pick([], (old, "2.0.10"), "2.0.9") == "/Applications/Konuq.app 2.0.10", "otherwise the installed one")
    check(pick([], nil, "0") == "missing", "none at all is an error")

    print("From the note window")
    let m = NotesModel.shared, t = NoteWindow.shared.text
    check(m.place == .mac, "tests start with notes on this Mac only")
    var open = true, front = false
    m.writing = { open }; Konuq.inFront = { front }; m.show = { t.load($0, viewOnly: $1) }; m.take = { t.lines }
    func write(_ words: String) { open = true; m.new(); t.insert(plain: words); m.commit() }
    func close() async { open = false; m.finish(); try? await Task.sleep(for: .seconds(0.3)) }
    /// You open Konuq, look, and leave.
    func openKonuq() async { if konuq.mood == .asleep { konuq.mood = .fine }; front = true; await m.konuqOpened(); front = false; konuq.mood = konuq.mood == .fine ? .asleep : konuq.mood }
    konuq.mood = .asleep; konuq.fronts = []
    m.choose(.konuq)
    write("First\nbody"); await close()
    check(!konuq.fronts.contains(true) && m.current.dirty && m.state == .idle, "with Konuq asleep a closed note waits, without a fuss")
    write("Second"); await close(); write("Third"); await close()
    check(!konuq.fronts.contains(true) && Set(m.docs.map(\.title)) == ["First", "Second", "Third"], "so do the next ones, and all are kept")
    m.open(local: m.local.first { $0.title == "First" }!.id)
    check(m.current.title == "First" && t.isEditable, "one that's waiting opens with one click, and can still be changed")
    t.setSelectedRange(NSRange(location: t.string.utf16.count, length: 0)); t.insert(plain: " more"); m.commit(); await close()

    print("When you open Konuq")
    open = true; await openKonuq()
    check(konuq.got.count == 2 && m.current.title == "First" && m.current.dirty, "the waiting notes go, the one you're writing doesn't")
    open = false; await openKonuq()
    check(konuq.got.count == 3 && konuq.got.last?.note.blocks.last?.markdown == "body more" && m.isThere && !m.current.dirty, "then that one too, as you left it")
    await openKonuq(); check(konuq.got.count == 3 && konuq.got.allSatisfy { $0.target?.existingNoteId == nil }, "each goes once")
    let first = m.current.konuqID
    m.settle(); check(m.current.viewOnly && !t.isEditable, "from then on it's edited in Konuq")
    m.showThere(); await settle { !konuq.shown.isEmpty }
    check(konuq.shown == ["konuq://note/\(first ?? -1)"], "with a way there")

    print("Reading a sent note")
    write("Unfinished"); konuq.fronts = []; konuq.shown = []
    let row = m.rows.first { $0.name == "Second" }!
    await m.open(row); open = false; try await Task.sleep(for: .seconds(0.3))
    check(m.current.title == "Second" && m.current.viewOnly && konuq.shown.isEmpty && !konuq.fronts.contains(true), "one click shows it in Veylit, and Konuq stays where it is")
    m.showThere(); await settle { !konuq.shown.isEmpty }
    check(konuq.shown == ["konuq://note/\(row.id)"], "the button opens that one in Konuq")
    let sofar = konuq.got.count; await openKonuq()
    check(konuq.got.count == sofar + 1 && konuq.got.last?.note.blocks.first?.markdown == "Unfinished", "the waiting one goes, the one you read isn't sent again")

    print("Konuq awake behind other apps")
    konuq.mood = .fine; konuq.fronts = []; front = false
    write("Quiet"); await close()
    check(konuq.got.last?.note.blocks.first?.markdown == "Quiet" && konuq.fronts == [false] && m.isThere, "a closed note goes at once, and Konuq doesn't come up")
    konuq.fronts = []; write("Again"); await close(); write("And again"); await close()
    check(!konuq.fronts.contains(true) && m.rows.prefix(2).map(\.name) == ["And again", "Again"], "nor for the next ones")
    let slow = try JSONDecoder().decode(Konuq.Sent.self, from: Data(#"{"id":7,"name":"Old","date":0}"#.utf8))
    check(slow.html == nil && slow.id == 7, "the list from before still opens")

    print("Nothing lost")
    konuq.mood = .fails; write("Keep me"); await close(); await openKonuq()
    let disk = try JSONDecoder().decode([NoteDoc].self, from: Data(contentsOf: folder.appendingPathComponent("notes.json")))
    check(m.state == .failed && disk.first?.title == "Keep me" && disk.first?.dirty == true, "a failed note stays on this Mac")
    open = true; m.new(); check(m.local.map(\.title) == ["Keep me"], "and in the side panel")
    konuq.mood = .fine; await openKonuq()
    check(m.local.isEmpty && konuq.got.last?.note.blocks.first?.markdown == "Keep me", "and goes the next time")
    check(m.rows.first?.name == "Keep me" && m.rows.allSatisfy { Int64($0.id) != nil }, "the side panel lists what you sent")
    let before = try JSONDecoder().decode([NoteDoc].self, from: Data(#"[{"id":"8F1C1A52-0B7C-4B52-9B0C-0E3B5C7B1A11","html":"<div>x</div>","edited":0,"dirty":true,"viewOnly":false}]"#.utf8))
    check(before[0].konuqID == nil && !before[0].kept, "notes from before still open")
    m.choose(.mac); let n = konuq.got.count
    write("Private"); await close(); await openKonuq()
    check(konuq.got.count == n, "set to this Mac only, nothing is sent")
}

Task { @MainActor in
    do { try await run() } catch { check(false, "stopped: \(error)") }
    print(failures == 0 ? "All Konuq tests passed" : "\(failures) failed"); exit(failures == 0 ? 0 : 1)
}
RunLoop.main.run()
