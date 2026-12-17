from pathlib import Path
import subprocess
import tempfile
root = Path(__file__).resolve().parents[1]
checks = r'''
let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: url) }
var store = try ProviderRuleStore.load(from: url)
let replacement = ProviderSendRules(sendTestID: "new-send", minimumSize: 24, waitSeconds: 20)
try store.replace(replacement, at: url)
let loaded = try ProviderRuleStore.load(from: url)
precondition(loaded.active == replacement)
precondition(loaded.previous == ProviderSendRules())
do {
    try store.replace(ProviderSendRules(sendTestID: "a", sendButtonID: "b"), at: url)
    fatalError("accepted conflicting selectors")
} catch {}
do {
    try store.replace(ProviderSendRules(sendTestID: "a;bad"), at: url)
    fatalError("accepted arbitrary selector")
} catch {}
let legacy = Data(#"{"sendTestID":"","sendButtonID":"","minimumSize":12,"waitSeconds":12}"#.utf8)
let decoded = try JSONDecoder().decode(ProviderSendRules.self, from: legacy)
precondition(decoded == ProviderSendRules())
do {
    try ProviderSendRules(allowNearbySend: true).validate()
    fatalError("accepted nearby matching without identity")
} catch {}
let label = ProviderSendRules(sendAriaLabel: "Send prompt", allowNearbySend: true)
try label.validate()
try ProviderSendRules(editorID: "actual-editor", composerContainer: "body").validate()
do {
    try ProviderSendRules(editorID: "x", editorTestID: "y").validate()
    fatalError("accepted conflicting input identities")
} catch {}
do {
    try ProviderSendRules(composerContainer: "document").validate()
    fatalError("accepted arbitrary container")
} catch {}
var custom = ProviderSendRules(conversationMode: "custom", conversationMarkers: ConversationMarkers())
try custom.validate()
custom.conversationMarkers?.assistant = "body, [data-x]"
do {
    try custom.validate()
    fatalError("accepted arbitrary selector")
} catch {}
do {
    try ProviderSendRules(conversationMode: "custom").validate()
    fatalError("accepted custom mode with no markers")
} catch {}
let after = try ProviderRuleStore.load(from: url)
precondition(after.active == replacement)
try store.replace(loaded.previous!, at: url)
let restored = try ProviderRuleStore.load(from: url)
precondition(restored.active == ProviderSendRules())
print("Provider rule validation, atomic replacement and rollback passed.")
'''
with tempfile.TemporaryDirectory() as folder:
    path = Path(folder) / "main.swift"
    path.write_text("import Foundation\n" + checks)
    binary = Path(folder) / "test"
    subprocess.run(["swiftc", str(root / "ChatGPTWebView/App/ProviderSendRules.swift"), str(path), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
