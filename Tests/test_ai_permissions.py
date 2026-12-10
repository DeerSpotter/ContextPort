"""Compile the production permission decisions against an isolated defaults suite."""
from pathlib import Path
import subprocess
import tempfile

source = Path("ChatGPTWebView/App/DevicePermissions.swift").read_text()
policy = source[source.index("enum AIFilePermissions"):source.index("struct AIFilePermissionControls")]
checks = r'''
let suite = "ContextPortTests." + UUID().uuidString
let prefs = UserDefaults(suiteName: suite)!
defer { prefs.removePersistentDomain(forName: suite) }
func allowed(_ op: String) -> Bool { AIFilePermissions.allows(op, defaults: prefs) }
precondition(allowed("list_files") && allowed("read_file"))
precondition(allowed("request_folder"))
prefs.set(false, forKey: "device.ai.approvalPopup")
precondition(!allowed("request_folder"))
prefs.set(true, forKey: "device.ai.approvalPopup")
precondition(allowed("inspect_ui") && allowed("cloud_watch_status"))
prefs.set(false, forKey: "device.ai.cloudWatch")
precondition(!allowed("cloud_watch_status"))
prefs.set(true, forKey: "device.ai.cloudWatch")
prefs.set(false, forKey: "device.ai.inspectUI")
precondition(!allowed("inspect_ui"))
prefs.set(true, forKey: "device.ai.inspectUI")
precondition(!allowed("request_write") && !allowed("request_delete") && !allowed("shell"))
precondition(!allowed("request_tool") && !allowed("list_tools"))
prefs.set(true, forKey: "device.ai.custom")
precondition(AIFilePermissions.customOperations.allSatisfy(allowed))
prefs.set(false, forKey: "device.python")
precondition(!allowed("request_tool"))
prefs.set(true, forKey: "device.python")
precondition(allowed("tool_result"))
prefs.set(false, forKey: "device.ai.read")
precondition(!allowed("read_file") && allowed("list_files"))
prefs.set(true, forKey: "device.ai.write")
prefs.set(true, forKey: "device.ai.delete")
precondition(allowed("request_write") && allowed("request_delete"))
prefs.set(false, forKey: "device.delete")
precondition(!allowed("request_delete"))
prefs.set(false, forKey: "device.ai.enabled")
precondition(!AIFilePermissions.operations.contains(where: allowed))
precondition(!AIFilePermissions.customOperations.contains(where: allowed))
precondition(!AIFilePermissions.inspectionOperations.contains(where: allowed))
precondition(!AIFilePermissions.cloudOperations.contains(where: allowed))
precondition(allowed("diagnostics"))
'''
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "main.swift"
    path.write_text("import Foundation\n" + policy + checks)
    subprocess.run(["swift", str(path)], check=True)
