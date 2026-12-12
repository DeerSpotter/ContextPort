from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
checks = r'''
let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: folder) }
let url = folder.appendingPathComponent("workspace.json")
var store = try WorkspaceConfigurationStore.load(from: url)
let original = store.active
var layout = original
layout.components.reverse()
layout.minimumCardWidth = 220
layout.density = .compact
let roundTrip = try WorkspaceConfiguration.decode(layout.encoded())
precondition(roundTrip == layout)
try store.replace(layout, at: url)
precondition(store.revision == 1 && store.previous == original)
let loaded = try WorkspaceConfigurationStore.load(from: url)
precondition(loaded == store)
var invalid = layout
invalid.components.removeLast()
do {
    try store.replace(invalid, at: url)
    fatalError("accepted missing component")
} catch {}
invalid = layout
invalid.components[0] = invalid.components[1]
do {
    try invalid.validate()
    fatalError("accepted duplicate component")
} catch {}
invalid = layout
invalid.schemaVersion = 2
do {
    try invalid.validate()
    fatalError("accepted unknown schema version")
} catch {}
invalid = layout
invalid.minimumCardWidth = 500
do {
    try invalid.validate()
    fatalError("accepted invalid width")
} catch {}
let intact = try WorkspaceConfigurationStore.load(from: url)
precondition(intact == loaded)
try store.replace(original, at: url)
precondition(store.revision == 2 && store.previous == layout)
var stale = loaded
do {
    try stale.replace(layout, at: url)
    fatalError("accepted stale revision")
} catch {}
let corrupt = Data("not JSON".utf8)
try corrupt.write(to: url)
do {
    _ = try WorkspaceConfigurationStore.load(from: url)
    fatalError("accepted corrupt store")
} catch {}
let backup = try WorkspaceConfigurationStore.recoverBundled(at: url)
precondition(backup != nil)
let preserved = try Data(contentsOf: backup!)
precondition(preserved == corrupt)
let recovered = try WorkspaceConfigurationStore.load(from: url)
precondition(recovered.active == original && recovered.revision == 0)
print("Workspace configuration validation, replacement, rollback and recovery passed.")
'''
with tempfile.TemporaryDirectory() as folder:
    source = Path(folder) / "main.swift"
    source.write_text("import Foundation\n" + checks)
    binary = Path(folder) / "workspace-test"
    subprocess.run(["swiftc", str(root / "ChatGPTWebView/App/WorkspaceConfiguration.swift"), str(source), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
