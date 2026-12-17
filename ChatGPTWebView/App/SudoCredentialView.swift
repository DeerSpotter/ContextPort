import Foundation
import Security
import SwiftUI

// Local-only credential vault. Only the reviewed native sudo validation path can use it.
private enum SudoCredentialVault {
    private static let service = "com.deerspotter.ContextPort.sudo.v1"
    private static let account = "local-sudo"
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    struct Failure: LocalizedError {
        let operation: String
        let status: OSStatus
        var errorDescription: String? {
            "\(operation) failed (Keychain OSStatus \(status)): " +
            (SecCopyErrorMessageString(status, nil) as String? ?? "Unknown error.")
        }
    }

    static func save(_ password: String) throws {
        guard !password.isEmpty, password.utf8.count <= 1024,
              !password.utf8.contains(0), !password.contains("\n"), !password.contains("\r") else {
            throw Failure(operation: "Invalid password", status: errSecParam)
        }
        guard let control = SecAccessControlCreateWithFlags(nil,
            kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .devicePasscode, nil) else {
            throw Failure(operation: "Create device-passcode access control", status: errSecParam)
        }
        let data = Data(password.utf8)
        var item = query
        item[kSecAttrAccessControl as String] = control
        item[kSecValueData as String] = data
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecDuplicateItem {
            let status = SecItemUpdate(query as CFDictionary,
                [kSecValueData as String: data] as CFDictionary)
            guard status == errSecSuccess else {
                throw Failure(operation: "Replace credential", status: status)
            }
        } else if added != errSecSuccess {
            throw Failure(operation: "Save credential", status: added)
        }
    }

    static func read() throws -> String {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        request[kSecUseOperationPrompt as String] = "Unlock your locally saved sudo password."
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess else {
            throw Failure(operation: "Unlock credential", status: status)
        }
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
            throw Failure(operation: "Decode credential", status: errSecDecode)
        }
        return password
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure(operation: "Remove credential", status: status)
        }
    }
}

// Returns validation status only; the password never crosses into the chat bridge.
enum ReviewedSudoAuthentication {
    static func validate() throws -> (Data, Bool) {
        let password = try SudoCredentialVault.read()
        let result = CPSudoValidate(password)
        let success = result["error"] == nil && (result["exit_code"] as? Int) == 0 &&
            (result["timed_out"] as? Bool) != true
        return (try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), success)
    }
}

struct SudoCredentialView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var password = ""
    @State private var confirmation = ""
    @State private var revealed = ""
    @State private var status = ""
    @State private var busy = false
    @State private var visible = false
    @State private var generation = UUID()
    @State private var deleteConfirmation = false

    var body: some View {
        Form {
            Section("Local sudo credential") {
                SecureField("Sudo password", text: $password)
                    .textContentType(nil).autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                SecureField("Confirm password", text: $confirmation)
                    .textContentType(nil).autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Save or replace password") { save() }
                    .disabled(busy || password.isEmpty || password != confirmation)
                Text("Stored in the device-only Keychain, protected by your iPhone passcode. Never sent to chat, copied automatically, or stored in UserDefaults or shared files.")
                    .font(.caption)
            }
            Section("Manage saved credential") {
                Button("Unlock and view locally") { unlock() }.disabled(busy)
                if !revealed.isEmpty {
                    Text(verbatim: revealed).privacySensitive()
                    Button("Lock now") { clearSecrets() }
                }
                Button("Delete saved credential", role: .destructive) { deleteConfirmation = true }
                    .disabled(busy)
                Text("Viewing requires device authentication. The password clears after 15 seconds, when you leave this screen, or when the app backgrounds.")
                    .font(.caption)
            }
            Section("Execution and security") {
                Text("Optional reviewed sudo commands use this password only for local OS authentication after exact-command approval. A device-passcode prompt is required. The password is never returned to chat or passed to the command itself. This does not change sudoers or bypass iOS launch permissions. Jailbroken devices have a weaker security boundary; only use trusted extensions and packages.")
                    .font(.caption)
                if busy { ProgressView() }
                if !status.isEmpty { Text(verbatim: status).font(.footnote) }
            }
        }
        .disabled(busy)
        .navigationTitle("Sudo Credentials")
        .onAppear { visible = true }
        .onDisappear { visible = false; clearSecrets() }
        .onChange(of: scenePhase) { phase in
            if phase == .background { clearSecrets() }
        }
        .confirmationDialog("Delete saved sudo password?", isPresented: $deleteConfirmation, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { remove() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func clearSecrets() {
        generation = UUID()
        password = ""
        confirmation = ""
        revealed = ""
    }

    private func save() {
        let value = password
        clearSecrets()
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await Task.detached { try SudoCredentialVault.save(value) }.value
                status = "Credential saved on this device."
            } catch { status = error.localizedDescription }
        }
    }

    private func unlock() {
        clearSecrets()
        let ticket = generation
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                let value = try await Task.detached { try SudoCredentialVault.read() }.value
                guard visible, generation == ticket, scenePhase != .background else { return }
                revealed = value
                status = "Unlocked locally for 15 seconds."
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    if generation == ticket { clearSecrets(); status = "Credential locked." }
                }
            } catch { status = error.localizedDescription }
        }
    }

    private func remove() {
        clearSecrets()
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await Task.detached { try SudoCredentialVault.remove() }.value
                status = "Saved credential removed."
            } catch { status = error.localizedDescription }
        }
    }
}
