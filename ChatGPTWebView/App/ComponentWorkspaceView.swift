import SwiftUI
import UIKit

// The registry is a native presentation layer. All destinations retain their
// existing permission checks and service ownership. No service is recreated here.
@MainActor
struct ComponentWorkspaceView: View {
    @ObservedObject private var companion = CompanionSession.shared
    @ObservedObject private var custom = CustomToolRegistry.shared
    @AppStorage("device.commandMonitorStatus") private var monitor = "Monitor not started."
    @State private var store: WorkspaceConfigurationStore?
    @State private var draft = WorkspaceConfiguration()
    @State private var source = ""
    @State private var status = ""
    @State private var editing = false
    @State private var replacing = false
    @State private var restoring = false
    @State private var recovering = false
    private let serverNavigation: AnyView?

    init(serverNavigation: AnyView? = nil) {
        self.serverNavigation = serverNavigation
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                serviceStatus
                NavigationLink {
                    NativeFishTerminalView()
                } label: {
                    Label("Native Terminal", systemImage: "terminal")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("workspace-native-terminal")
                if let store {
                    Text("Workspace revision \(store.revision)").font(.caption).foregroundStyle(.secondary)
                    componentGrid(store.active)
                    Button {
                        draft = store.active
                        editing = true
                    } label: {
                        Label("Customize workspace", systemImage: "slider.horizontal.3")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Text("Workspace configuration unavailable. Existing tools remain accessible from Settings and the server tools menu.")
                        .font(.footnote)
                    Button("Reload configuration") { reload() }
                    Button("Back up and restore bundled workspace", role: .destructive) { recovering = true }
                }
                if !status.isEmpty {
                    Text(verbatim: status).font(.footnote).textSelection(.enabled)
                }
                if let serverNavigation {
                    Divider()
                    serverNavigation
                } else {
                    NavigationLink("Extension Studio") { ExtensionStudioView() }
                }
            }
            .padding()
        }
        .navigationTitle(serverNavigation == nil ? "Component Workspace" : "ContextPort Workspace")
        .onAppear { reload() }
        .sheet(isPresented: $editing) { editor }
        .confirmationDialog("Back up the unreadable store and restore the bundled workspace?",
                            isPresented: $recovering, titleVisibility: .visible) {
            Button("Back up and restore", role: .destructive) {
                do {
                    let backup = try WorkspaceConfigurationStore.recoverBundled(at: WorkspaceConfigurationStore.location())
                    reload()
                    status = backup.map { "Recovered. Backup: " + $0.lastPathComponent } ?? "Bundled workspace restored."
                } catch { status = error.localizedDescription }
            }
        }
    }

    private var serviceStatus: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(companion.sampleVerified ? "Local service verified" : "Local service not verified",
                  systemImage: companion.sampleVerified ? "checkmark.circle" : "exclamationmark.circle")
                .font(.headline)
            Text(verbatim: companion.status).font(.footnote).textSelection(.enabled)
            Text(verbatim: monitor).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                .accessibilityIdentifier("commandMonitorState")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private func componentGrid(_ config: WorkspaceConfiguration) -> some View {
        // Adaptive columns respond to this container's available width,
        // not to global screen size. All components remain accessible.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: CGFloat(config.minimumCardWidth)),
                                     spacing: config.density == .compact ? 8 : 12)],
                  spacing: config.density == .compact ? 8 : 12) {
            ForEach(config.components) { component in
                NavigationLink {
                    destination(component)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(component.title, systemImage: component.symbol)
                            .font(.headline)
                        Text(component.detail)
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if component == .customReview, custom.pending != nil {
                            Text(custom.busy ? "Running approved tool" : "Request awaiting review or release")
                                .font(.caption).foregroundStyle(.primary)
                        }
                        if component == .services {
                            Text(companion.sampleVerified ? "Verified" : "Check required")
                                .font(.caption).foregroundStyle(.primary)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: config.density == .compact ? 70 : 100, alignment: .topLeading)
                    .padding(config.density == .compact ? 8 : 12)
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("workspace-\(component.rawValue)")
            }
        }
    }

    @ViewBuilder private func destination(_ component: WorkspaceComponent) -> some View {
        switch component {
        case .files: DeviceDirectory(url: URL(fileURLWithPath: "/", isDirectory: true))
        case .approvals: PendingWriteView()
        case .customReview: CustomToolReviewView()
        case .tools: LocalToolsView()
        case .permissions: DevicePermissions()
        case .services: DeviceMCPView()
        case .recovery: DeviceRecoveryCenter()
        case .receipts: CommandReceiptRecoveryView()
        case .providerRules: ProviderRulesView()
        }
    }

    private var editor: some View {
        NavigationStack {
            Form {
                Section("Layout") {
                    Picker("Density", selection: $draft.density) {
                        ForEach(WorkspaceDensity.allCases) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    Stepper("Minimum card width: \(draft.minimumCardWidth) pt",
                            value: $draft.minimumCardWidth, in: 140...340, step: 10)
                    Text("Card widths adapt to the available workspace. Changes affect layout only, never authorization or execution.")
                        .font(.footnote)
                }
                Section("Component order") {
                    ForEach(Array(draft.components.enumerated()), id: \.element.id) { entry in
                        HStack {
                            Label(entry.element.title, systemImage: entry.element.symbol)
                            Spacer()
                            Button { draft.components.swapAt(entry.offset, entry.offset - 1) } label: {
                                Image(systemName: "arrow.up")
                            }
                            .buttonStyle(.borderless)
                            .disabled(entry.offset == 0)
                            .accessibilityLabel("Move \(entry.element.title) earlier")
                            Button { draft.components.swapAt(entry.offset, entry.offset + 1) } label: {
                                Image(systemName: "arrow.down")
                            }
                            .buttonStyle(.borderless)
                            .disabled(entry.offset + 1 == draft.components.count)
                            .accessibilityLabel("Move \(entry.element.title) later")
                        }
                    }
                }
                Section("Configuration JSON") {
                    Button("Export draft to editor") {
                        do { source = String(decoding: try draft.encoded(), as: UTF8.self) }
                        catch { status = error.localizedDescription }
                    }
                    TextEditor(text: $source)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 130)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("Validate JSON into draft") {
                        do {
                            draft = try WorkspaceConfiguration.decode(Data(source.utf8))
                            status = "Valid draft. Review the layout and apply."
                        } catch { status = error.localizedDescription }
                    }
                    Button("Copy active configuration") {
                        do {
                            guard let store else { throw WorkspaceConfigError("No active configuration.") }
                            UIPasteboard.general.string = String(decoding: try store.active.encoded(), as: UTF8.self)
                            status = "Active configuration copied."
                        } catch { status = error.localizedDescription }
                    }
                }
                Section("Apply or recover") {
                    Button("Validate and replace layout") { replacing = true }
                    Button("Restore previous configuration") { restoring = true }
                        .disabled(store?.previous == nil)
                    Button("Load bundled layout into draft") { draft = WorkspaceConfiguration() }
                    if !status.isEmpty {
                        Text(verbatim: status).font(.footnote).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Customize Workspace")
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { editing = false } } }
            .confirmationDialog("Replace the active workspace layout?", isPresented: $replacing, titleVisibility: .visible) {
                Button("Validate and replace") { apply(draft) }
            }
            .confirmationDialog("Restore previous workspace layout?", isPresented: $restoring, titleVisibility: .visible) {
                Button("Restore previous") {
                    if let prior = store?.previous { apply(prior) }
                }
            }
        }
    }

    private func reload() {
        do {
            store = try WorkspaceConfigurationStore.load()
            status = ""
        } catch {
            store = nil
            status = "Configuration load failed: " + error.localizedDescription
        }
    }

    private func apply(_ config: WorkspaceConfiguration) {
        do {
            guard var current = store else { throw WorkspaceConfigError("Reload the workspace first.") }
            try current.replace(config)
            store = current
            draft = current.active
            status = "Workspace revision \(current.revision) saved. No restart or IPA rebuild needed."
            editing = false
        } catch { status = error.localizedDescription }
    }
}
