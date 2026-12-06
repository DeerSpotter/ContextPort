from pathlib import Path
import subprocess
import tempfile
root = Path(__file__).resolve().parents[1]
checks = r'''
let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: folder) }
let url = folder.appendingPathComponent("library.json")
let package = ExtensionPackage.example
try package.validate()
let decoded = try ExtensionPackage.decode(package.encoded())
precondition(decoded == package)
let digest = try package.digest
precondition(digest.count == 64)
var library = ExtensionLibrary()
try library.replace(package)
library.state[package.id] = "persistent"
try library.save(to: url)
let restored = try ExtensionLibrary.load(from: url)
precondition(restored == library)
var updated = restored
try updated.replace(package)
precondition(updated.previous[package.id] == package)
precondition(updated.state[package.id] == "persistent")
var object = try JSONSerialization.jsonObject(with: package.encoded()) as! [String: Any]
object["id"] = "../escape"
do {
    _ = try ExtensionPackage.decode(JSONSerialization.data(withJSONObject: object))
    fatalError("accepted invalid package id")
} catch {}
object["id"] = package.id
object["dependencies"] = ["../escape": "x=1"]
do {
    _ = try ExtensionPackage.decode(JSONSerialization.data(withJSONObject: object))
    fatalError("accepted invalid dependency")
} catch {}
print("Extension schema, persistent state, rollback and path validation passed.")
'''
with tempfile.TemporaryDirectory() as folder:
    main = Path(folder) / "main.swift"
    main.write_text("import Foundation\n" + checks)
    binary = Path(folder) / "test"
    subprocess.run(["swiftc", str(root / "ChatGPTWebView/App/ExtensionPackage.swift"), str(main), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
