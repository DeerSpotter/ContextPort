import Foundation
import SwiftUI
import UIKit
import Darwin

// The manual console and reviewed chat proposals use the same native shell runner.
struct DeviceTerminalView: View {
    @State private var input = ""
    @State private var directory = "/"
    @State private var output = ""
    @State private var mode = "fish"
    @State private var busy = false
    @State private var confirm = false
    @State private var reviewedInput = ""
    @State private var reviewedDirectory = ""
    @State private var reviewedMode = ""
    @AppStorage("device.localTerminal") private var enabled = false
    @AppStorage("device.ai.terminal") private var chatProposals = false

    var body: some View {
        Form {
            Section("Local terminal") {
                Toggle("Enable local terminal", isOn: $enabled).disabled(busy)
                Toggle("Allow chat-proposed shell commands", isOn: $chatProposals).disabled(busy)
                Text("Chat proposals appear in the native approval popup. You approve the exact command and its output returning to that chat.").font(.caption)
                Text("Shells run through ContextPort’s signed terminal helper as UID \(geteuid()); this does not silently become root. The helper reports whether it or the shell was denied. Python uses the bundled interpreter. Commands can change files; only use input you trust.").font(.caption)
                Picker("Interpreter", selection: $mode) {
                    Text("Fish").tag("fish")
                    Text("sh").tag("sh")
                    Text("zsh").tag("zsh")
                    Text("Python").tag("Python")
                }.pickerStyle(.segmented).disabled(busy)
                if mode != "Python" {
                    TextField("Working directory", text: $directory).autocorrectionDisabled().textInputAutocapitalization(.never).disabled(busy)
                    Text("Non-interactive command runner; stdin is closed. Up to 20 seconds per shell command.").font(.caption)
                } else {
                    Text("Python statements and expressions run in a fresh namespace. Only local print output and final expression are captured. Long-running Python can require restarting the app.").font(.caption)
                }
                TextEditor(text: $input)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .frame(minHeight: 90)
                    .disabled(busy)
                Button("Paste command for review") {
                    guard let text = UIPasteboard.general.string, !text.utf8.contains(0), text.utf8.count <= 32768 else { append("Clipboard has no valid command within 32 KiB."); return }
                    input = text
                }.disabled(busy)
                Button("Review and run") {
                    reviewedInput = input
                    reviewedDirectory = directory
                    reviewedMode = mode
                    confirm = true
                }.disabled(!enabled || busy || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || input.utf8.count > 32768 || input.utf8.contains(0))
                if busy { ProgressView() }
            }
            Section("Terminal output") {
                Text(output.isEmpty ? "No command output yet." : output)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                Button("Copy output") { UIPasteboard.general.string = output }.disabled(output.isEmpty)
                Button("Clear output") { output = "" }.disabled(busy)
                Button("App diagnostics") { output = DeviceMCPLauncher.diagnostics() }.disabled(busy)
                NavigationLink("Develop and install extensions") { ExtensionStudioView() }
            }
        }
        .navigationTitle("Terminal")
        .confirmationDialog("Run locally entered command?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Run command") { run() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: reviewedMode + "\n" + (reviewedMode == "Python" ? "" : reviewedDirectory + "\n") + reviewedInput)
        }
    }

    private func run() {
        guard enabled, !busy, reviewedInput == input, reviewedMode == mode,
              reviewedDirectory == directory, !reviewedInput.utf8.contains(0) else { return }
        let command = reviewedInput, cwd = reviewedDirectory, interpreter = reviewedMode
        guard interpreter == "Python" || (cwd.hasPrefix("/") && !cwd.utf8.contains(0)) else {
            append("Invalid absolute working directory."); return
        }
        if interpreter == "Python" && !ExtensionSafety.permitsPython { append("Python is disabled or extension safe mode is active."); return }
        busy = true
        append("> " + command)
        Task { @MainActor in
            defer { busy = false }
            if interpreter != "Python" {
                let result = await Task.detached { () -> String in
                    let value: [String: Any]
                    do {
                        let runtime = interpreter == "fish" ? try NativeFishRuntime.verifiedLocation().path : ""
                        value = CPLocalShell(command, cwd, interpreter, runtime)
                    } catch { return error.localizedDescription }
                    var lines = [value["output"] as? String ?? ""]
                    if let path = value["executable"] as? String { lines.insert(path, at: 0) }
                    if let attempts = value["launch_errors"] as? [String] { lines.append(contentsOf: attempts) }
                    if let err = value["error"] as? String { lines.append(err) }
                    if let status = value["exit_code"] { lines.append("Exit status: " + String(describing: status)) }
                    if let signal = value["signal"] { lines.append("Signal: " + String(describing: signal)) }
                    if value["timed_out"] as? Bool == true { lines.append("Command timed out after 20 seconds.") }
                    if value["truncated"] as? Bool == true { lines.append("Output capped at 64 KiB.") }
                    return lines.joined(separator: "\n")
                }.value
                append(result)
            } else {
                do { append(try await ExtensionEngine.shared.runLegacy(Self.pythonTool, input: command)) }
                catch { append(error.localizedDescription) }
            }
        }
    }

    private func append(_ text: String) {
        output += (output.isEmpty ? "" : "\n") + text
        if output.count > 131072 { output = "[Earlier terminal output truncated]\n" + String(output.suffix(131072)) }
    }

    private static let pythonTool = #"""
    def main(text):
        import ast, traceback, io
        output = io.StringIO()
        truncated = False
        def capture(*args, sep=" ", end="\n", file=None, flush=False):
            nonlocal truncated
            if file is not None:
                return print(*args, sep=sep, end=end, file=file, flush=flush)
            value = sep.join(str(a) for a in args) + end
            remaining = max(0, 60000 - output.tell())
            output.write(value[:remaining])
            if len(value) > remaining:
                truncated = True
        scope = {"__name__": "__contextport_terminal__", "print": capture}
        try:
            tree = ast.parse(text, filename="<local terminal>", mode="exec")
            if tree.body and isinstance(tree.body[-1], ast.Expr):
                last = ast.Expression(tree.body.pop().value)
                exec(compile(tree, "<local terminal>", "exec"), scope)
                value = eval(compile(last, "<local terminal>", "eval"), scope)
                if value is not None:
                    capture(repr(value))
            else:
                exec(compile(tree, "<local terminal>", "exec"), scope)
            capture("Finished.")
        except BaseException:
            capture(traceback.format_exc())
        result = output.getvalue().replace(chr(0), "\\0")
        encoded = result.encode("utf-8")
        if truncated or len(encoded) > 60000:
            return encoded[:60000].decode("utf-8", "ignore") + "\n[Output truncated]"
        return result
    """#
}
