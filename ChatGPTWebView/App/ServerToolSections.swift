import SwiftUI

// Shared native views, moved from Settings to the existing server icon.
// Original connection checks, permissions, and calibration remain available.
struct ServerToolSections: View {
    var body: some View {
        Section("Orchestration & permissions") {
            NavigationLink("Agent Orchestrator") { AgentOrchestrationView() }
            NavigationLink("Device Permissions") { DevicePermissions() }
            NavigationLink("Performance Profiler") { PerformanceProfilerView() }
            NavigationLink("Storage Analyzer") { NativeStorageAnalyzerView() }
            NavigationLink("Process Explorer") { NativeProcessExplorerView() }
            NavigationLink("Terminal") { NativeFishTerminalView() }
            NavigationLink("Sudo Credentials") { SudoCredentialView() }
            NavigationLink("Browse device filesystem") { DeviceDirectory(url: URL(fileURLWithPath: "/", isDirectory: true)) }
            NavigationLink("Cloud Watches") { CloudWatchView() }
            NavigationLink("Folder permissions and MCP settings") { DeviceMCPView() }
            NavigationLink("Pending file change") { PendingWriteView() }
            NavigationLink("Custom tool review") { CustomToolReviewView() }
            NavigationLink("Command receipts and recovery") { CommandReceiptRecoveryView() }
        }
        Section("Tools & extensions") {
            NavigationLink("Component Workspace") { ComponentWorkspaceView() }
            NavigationLink("Extension Studio") { ExtensionStudioView() }
            NavigationLink("Local Updates & Tools") { LocalToolsView() }
            NavigationLink("Independent Extension Recovery") { ExtensionRecoveryView() }
            NavigationLink("Recovery & Device Tests") { DeviceRecoveryCenter() }
            NavigationLink("Tools and IPA Builds") { ContextPortToolsView() }
        }
        Section("Device MCP packages") {
            if let rootless = Bundle.main.url(forResource: "ContextPort-Device-MCP-Rootless", withExtension: "deb"),
               let rootful = Bundle.main.url(forResource: "ContextPort-Device-MCP-Rootful", withExtension: "deb") {
                ShareLink(item: rootless) { Label("Export Rootless Package", systemImage: "square.and.arrow.up") }
                ShareLink(item: rootful) { Label("Export Rootful Package", systemImage: "square.and.arrow.up") }
                Text("Save the package to Files for separate installation. The companion requires Python 3.").font(.footnote)
            } else {
                Text("Device packages are unavailable in this build.").foregroundStyle(.secondary)
            }
        }
    }
}
