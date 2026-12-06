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
