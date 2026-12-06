from pathlib import Path
import subprocess
import tempfile
root = Path(__file__).resolve().parents[1]
checks = r'''
let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: dir) }
let url = dir.appendingPathComponent("receipts.json")
let ledger = CommandReceiptLedger(url: url)
let first = try ledger.claim("chat|one", operation: "list_files")
precondition(first)
let duplicate = try CommandReceiptLedger(url: url).claim("chat|one", operation: "list_files")
precondition(!duplicate)
try ledger.advance("chat|one", to: .drafted)
let drafted = try ledger.read()["chat|one"]?.phase
precondition(drafted == .drafted)
try ledger.advance("chat|one", to: .submitting)
try ledger.advance("chat|one", to: .delivered)
try ledger.advance("chat|one", to: .claimed)
let delivered = try ledger.read()["chat|one"]?.phase
precondition(delivered == .delivered)
precondition(CommandReceiptLedger.matchesReport("GF_COMPLETE\r\nid=one\r\nworkspace=contextport\r\nstate=succeeded", id: "one"))
precondition(!CommandReceiptLedger.matchesReport("GF_COMPLETE\nid=one-more\nworkspace=contextport", id: "one"))
precondition(!CommandReceiptLedger.matchesReport("prefix\nGF_COMPLETE\nid=one\nworkspace=contextport", id: "one"))
let watched = "chat|watched"
let report = "GF_COMPLETE\nid=watched\nworkspace=contextport\ncapability=local.request_tool\nstate=succeeded\npolling_required=false\nresult_json:\n{}"
let claimed = try ledger.claim(watched, operation: "request_tool", fingerprint: "fingerprint", scope: "scope")
precondition(claimed)
try ledger.advance(watched, to: .awaitingApproval)
try ledger.complete(watched, report: report, succeeded: true)
try ledger.complete(watched, report: report, succeeded: true)
let recovered = try CommandReceiptLedger(url: url).recoverable(watched, fingerprint: "fingerprint", scope: "scope")
precondition(recovered?.report == report)
let mismatch = try ledger.recoverable(watched, fingerprint: "fingerprint", scope: "other")
precondition(mismatch == nil)
try ledger.advance(watched, to: .submitting)
let uncertain = try ledger.recoverable(watched, fingerprint: "fingerprint", scope: "scope")
precondition(uncertain == nil)
try ledger.advance(watched, to: .delivered)
let cleared = try ledger.read()[watched]
precondition(cleared?.report == nil && cleared?.succeeded == true)
try Data("corrupted".utf8).write(to: url)
do {
    _ = try ledger.claim("chat|two", operation: "diagnostics")
    fatalError("Corrupt receipt ledger permitted replay")
} catch {}
print("Persistent receipt and report matching fixtures passed.")
'''
with tempfile.TemporaryDirectory() as folder:
    path = Path(folder) / "main.swift"
    path.write_text("import Foundation\n" + checks)
    binary = Path(folder) / "test"
    subprocess.run(["swiftc", str(root / "ChatGPTWebView/Web/CommandReceiptLedger.swift"), str(path), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
