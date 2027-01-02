import SwiftUI

// Shared, explicit stream setup. Settings are in memory for the view lifetime.
struct DiagnosticStreamOptionEditor: View {
    @Binding var options: DiagnosticStreamOptions
    @Binding var pidText: String

    var body: some View {
        Picker("Log source", selection: $options.scope) {
            ForEach(DiagnosticStreamOptions.Scope.allCases) { scope in
                Text(scope.title).tag(scope)
            }
        }
        if options.scope == .pid {
            TextField("Process ID", text: $pidText).keyboardType(.numberPad)
        }
        if options.scope == .device {
            Text("Device-wide viewing may include logs from other apps. Logs stay in the local console unless you explicitly review and share them. OS access and redaction still apply.")
                .font(.caption).foregroundStyle(.secondary)
        }
        DisclosureGroup("Independent capture filters") {
            rule("Message", $options.message)
            rule("Process name", $options.process)
            rule("Subsystem", $options.subsystem)
            rule("Category", $options.category)
            ForEach(DiagnosticStreamOptions.allLevels, id: \.self) { level in
                Toggle(level.capitalized, isOn: Binding(
                    get: { options.levels.contains(level) },
                    set: { selected in
                        if selected && !options.levels.contains(level) { options.levels.append(level) }
                        else if !selected { options.levels.removeAll { $0 == level } }
                    }))
            }
        }
        DisclosureGroup("Stream options") {
            Toggle("Include earlier retained logs", isOn: $options.historical)
            Toggle("Include debug messages", isOn: $options.includeDebug)
            Toggle("Include info messages", isOn: $options.includeInfo)
            Text("Precise event timestamps and thread/trace IDs are included when the OS supplies them. Private-data collection stays off.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func rule(_ title: String, _ binding: Binding<DiagnosticStreamOptions.Rule>) -> some View {
        VStack(alignment: .leading) {
            TextField(title, text: binding.value).textInputAutocapitalization(.never).autocorrectionDisabled()
            Picker(title + " match", selection: binding.match) {
                ForEach(DiagnosticStreamOptions.Match.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
        }
    }
}
