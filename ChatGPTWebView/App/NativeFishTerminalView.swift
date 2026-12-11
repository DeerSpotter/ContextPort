import Foundation
import SwiftUI
import UIKit
import Darwin
import SwiftTerm
import UniformTypeIdentifiers

@MainActor
final class NativeFishSession: NSObject, ObservableObject, TerminalViewDelegate {
    @Published private(set) var running = false
    @Published private(set) var status = "Select a shell and start when ready."
    let terminal = TerminalView(frame: CGRect(x: 0, y: 0, width: 340, height: 480), font: .monospacedSystemFont(ofSize: 13, weight: .regular))
    private var fd: Int32 = -1
    private var pid: pid_t = -1
    private var reader: DispatchSourceRead?
    private var reaper: DispatchSourceTimer?
    private var stopDeadline: Date?
    private var pendingInput = Data()
    private var writer: DispatchSourceWrite?

    override init() {
        super.init()
        terminal.terminalDelegate = self
    }
    private var shellName = "Fish"
    func start(zsh: Bool = false) {
        guard !running else { return }
        do {
            let geometry = terminal.getTerminal()
            let cols = Int32(clamping: geometry.cols), rows = Int32(clamping: geometry.rows)
            let result: [String: Any]
            shellName = zsh ? "ZSH" : "Fish"
            if zsh {
                result = CPStartRootlessZshTerminal(cols, rows)
            } else {
                let root = try NativeFishRuntime.verifiedLocation()
                let home = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true)
                result = CPStartFishTerminal(root.path, home.path, cols, rows)
            }
            if let error = result["error"] as? String { throw NativeFileError(error) }
            guard let descriptor = result["fd"] as? NSNumber, let child = result["pid"] as? NSNumber else {
                throw NativeFileError("Native PTY returned no process descriptor.")
            }
            fd = descriptor.int32Value
            pid = child.int32Value
            running = true
            status = "\(shellName) launcher started (PID \(pid)); shell readiness not yet verified."
            terminal.feed(text: "\r\n[ContextPort: \(shellName) launcher started; wait for shell prompt]\r\n")
            let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            readSource.setEventHandler { [weak self] in self?.drain() }
            let owned = fd
            readSource.setCancelHandler { Darwin.close(owned) }
            reader = readSource
            readSource.resume()
            // One owned child only. All waitpid/kill operations are serialized
            // on the main queue; no signal is sent after the child is reaped.
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: .milliseconds(200))
            timer.setEventHandler { self.checkChild() }
            reaper = timer
            timer.resume()
        } catch {
            status = error.localizedDescription
            terminal.feed(text: "\r\n[Launch failed: " + status + "]\r\n")
        }
    }
    private func drain() {
        guard fd >= 0 else { return }
        var bytes = [UInt8](repeating: 0, count: 8192)
        for _ in 0..<8 {
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 { terminal.feed(byteArray: bytes[..<count]); continue }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EIO {
                status = "PTY read failed: " + String(cString: strerror(errno))
            }
            if count == 0 || (count < 0 && errno == EIO) {
                // EOF is terminal: cancel both sources so no further input is
                // accepted and the read source cannot spin on a closed slave.
                writer?.cancel(); writer = nil
                pendingInput.removeAll()
                fd = -1
                reader?.cancel(); reader = nil
            }
            break
        }
    }
    private func checkChild() {
        guard pid > 0 else { return }
        var state: Int32 = 0
        let result = waitpid(pid, &state, WNOHANG)
        if result == 0 {
            if let deadline = stopDeadline, Date() >= deadline {
                if Darwin.kill(pid, SIGKILL) != 0 && errno != ESRCH { status = "Stop failed: " + String(cString: strerror(errno)) }
                stopDeadline = nil
            }
            return
        }
        if result < 0 && errno == EINTR { return }
        let detail: String
        if result == pid {
            let signal = state & 0x7f
            detail = signal == 0 ? "\(shellName) exited with status \((state >> 8) & 0xff)." : "\(shellName) terminated by signal \(signal)."
        } else {
            detail = "waitpid failed: " + String(cString: strerror(errno))
        }
        drain()
        pid = -1
        fd = -1
        writer?.cancel(); writer = nil
        pendingInput.removeAll()
        reader?.cancel(); reader = nil
        reaper?.cancel(); reaper = nil
        stopDeadline = nil
        running = false
        status = detail
        terminal.feed(text: "\r\n[" + detail + "]\r\n")
    }
    func stop() {
        guard running, pid > 0, stopDeadline == nil else { return }
        if Darwin.kill(pid, SIGTERM) != 0 && errno != ESRCH {
            status = "Stop failed: " + String(cString: strerror(errno))
        } else { status = "Stopping \(shellName)…" }
        stopDeadline = Date().addingTimeInterval(2)
    }
    private func flushInput() {
        guard fd >= 0, running else { return }
        while !pendingInput.isEmpty {
            let count = pendingInput.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if count > 0 { pendingInput.removeFirst(count); continue }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                if writer == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: .main)
                    source.setEventHandler { [weak self] in self?.flushInput() }
                    writer = source; source.resume()
                }
                return
            }
            status = "PTY input failed: " + String(cString: strerror(errno))
            pendingInput.removeAll()
            break
        }
        writer?.cancel(); writer = nil
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard running else { return }
        guard pendingInput.count + data.count <= 65536 else { status = "PTY input queue full; input rejected."; return }
        pendingInput.append(contentsOf: data)
        flushInput()
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard fd >= 0 else { return }
        let error = CPResizeFishTerminal(fd, Int32(clamping: newCols), Int32(clamping: newRows))
        if error != 0 { status = "PTY resize failed: " + String(cString: strerror(error)) }
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    // Deliberately do not let shell output open links, change the system
    // clipboard or invoke host actions. Manual SwiftTerm copy/paste remains.
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

@MainActor
struct NativeFishTerminalView: View {
    @StateObject private var session = NativeFishSession()
    @AppStorage("device.localTerminal") private var enabled = false
    @State private var zsh = false
    @State private var confirmStart = false
    @State private var importing = false
    @State private var busy = false
    @State private var installed = false
    @State private var importStatus = ""
    @State private var runtimeSource = "Runtime not installed."
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Enable local terminal", isOn: $enabled).disabled(session.running || busy)
            Picker("Shell", selection: $zsh) {
                Text("Bundled Fish").tag(false)
                Text("Device ZSH").tag(true)
            }.pickerStyle(.segmented).disabled(session.running || busy || confirmStart)
            HStack {
                Button(installed ? "Fish 3.5.1 ready" : "Import Filza IPA") { importing = true }
                    .disabled(busy || session.running || installed)
                Spacer()
                if busy { ProgressView() }
                Button(session.running ? "Stop" : (zsh ? "Start ZSH" : "Start Fish")) {
                    if session.running { session.stop() } else { confirmStart = true }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!session.running && (!enabled || (!zsh && !installed) || busy))
            }
            Text((zsh ? "/var/jb/usr/bin/zsh" : runtimeSource) + " · App UID " + String(geteuid()) + " · GID " + String(getegid()))
                .font(.caption).textSelection(.enabled)
            Text(importStatus.isEmpty ? session.status : importStatus)
                .font(.caption).textSelection(.enabled)
            NativeFishTerminalSurface(view: session.terminal)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .border(Color.secondary.opacity(0.3))
            HStack {
                Button("Ctrl-C") { session.send(source: session.terminal, data: [UInt8(3)][...]) }
                    .disabled(!session.running)
                Button("Tab") { session.send(source: session.terminal, data: [UInt8(9)][...]) }
                    .disabled(!session.running)
                Spacer()
                NavigationLink("Command runner & Python") { DeviceTerminalView() }
                    .disabled(session.running)
            }.font(.footnote)
            if zsh {
                Text("After a shell prompt appears, enter sudo su yourself and authenticate in the terminal. Run id to verify your identity; exit returns to the previous shell. The app UID above is not the shell UID.")
                    .font(.caption2)
            }
            Text("Local interactive shell; output stays on this device. iOS may deny PTY or executable launch. No root access is implied.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding()
        .navigationTitle("Native Terminal")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Start a local interactive shell?", isPresented: $confirmStart, titleVisibility: .visible) {
            Button("Start") { if enabled && !session.running { session.start(zsh: zsh) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Commands run locally with the permissions allowed by iOS. Authentication is handled by the shell and sudo, not the chat.")
        }
        .onAppear { refreshRuntime() }
        .onDisappear { session.stop() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            switch result {
            case .failure(let error): importStatus = error.localizedDescription
            case .success(let url):
                busy = true
                importStatus = "Verifying and importing your IPA…"
                Task {
                    defer { busy = false }
                    do {
                        _ = try await Task.detached(priority: .utility) { try NativeFishRuntime.install(from: url) }.value
                        refreshRuntime()
                        importStatus = ""
                    } catch { importStatus = error.localizedDescription }
                }
            }
        }
    }
    private func refreshRuntime() {
        do {
            runtimeSource = try NativeFishRuntime.sourceDescription()
            installed = true
        } catch {
            runtimeSource = error.localizedDescription
            installed = false
        }
    }
}
private struct NativeFishTerminalSurface: UIViewRepresentable {
    let view: TerminalView
    func makeUIView(context: Context) -> TerminalView { view }
    func updateUIView(_ uiView: TerminalView, context: Context) {}
}
