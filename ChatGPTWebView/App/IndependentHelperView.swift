import Foundation
import CryptoKit
import Security
import SwiftUI
import UniformTypeIdentifiers

private struct HelperFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private enum Pairing {
    static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.contextport.device-helper",
        kSecAttrAccount as String: "loopback"
    ]

    static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw HelperFailure(message: "Keychain error \(status)") }
    }

    static func read() throws -> String {
        var q = query
        q[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        if status == errSecItemNotFound { return "" }
        try check(status)
        guard let data = value as? Data else { throw HelperFailure(message: "Invalid stored key") }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ key: String) throws {
        if key.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        let values: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            try check(SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil))
        } else { try check(status) }
    }
}

private struct HelperListing: Decodable {
    struct Item: Decodable {
        let name: String
        let directory: Bool
    }
    let uid: Int
    let items: [Item]
}

@MainActor
final class DeviceReaderStatus: ObservableObject {
    static let shared = DeviceReaderStatus()
    @Published private(set) var message = "Bundled reader has not been checked."

    func verify() async {
        do {
            let result = try await HelperAPI.list([], key: nil)
            guard result.uid == 0 else { throw HelperFailure(message: "Reader did not start as root") }
            message = "Bundled reader verified UID 0 and listed /."
        } catch {
            message = "Bundled reader check failed. " + error.localizedDescription
        }
    }
}

struct BundledDeviceLink: View {
    @ObservedObject private var status = DeviceReaderStatus.shared
    var body: some View {
        NavigationLink("Choose shared folder") { BundledFolderPicker() }
        NavigationLink("Protected reader (/)") { HelperDirectory(path: [], key: nil) }
        Text("Optional protected reader: " + status.message).font(.footnote)
        Button("Check bundled reader again") { Task { await status.verify() } }
        Text("The native browser and shared-folder MCP/WebDAV service do not depend on this helper.").font(.caption)
    }
}

private enum HelperAPI {
    static func native(_ path: [String], listing: Bool) async throws -> URL {
        try await Task.detached {
            let absolute = "/" + path.joined(separator: "/")
            let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            guard FileManager.default.createFile(atPath: output.path, contents: nil,
                attributes: [.posixPermissions: 0o600]) else {
                throw HelperFailure(message: "Cannot create temporary reader output")
            }
            do {
                let handle = try FileHandle(forWritingTo: output)
                let code = CPDeviceRead(absolute, listing, handle.fileDescriptor)
                try handle.close()
                guard code == 0 else {
                    throw HelperFailure(message: "ContextPortReader (\(CPReaderStage())) returned \(code) for \(absolute). " +
                        NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription)
                }
                return output
            } catch {
                try FileManager.default.removeItem(at: output)
                throw error
            }
        }.value
    }

    static func fetch(_ path: [String], key: String?, listing: Bool) async throws -> URL {
        guard let key else { return try await native(path, listing: listing) }
        var url = URL(string: "http://127.0.0.1:8092/")!
        for name in path {
            guard !name.isEmpty, ![".", ".."].contains(name), !name.contains("/") else {
                throw HelperFailure(message: "Invalid helper path")
            }
            url.appendPathComponent(name, isDirectory: false)
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = listing ? "PROPFIND" : "GET"
        let stamp = String(Int(Date().timeIntervalSince1970))
        let nonce = UUID().uuidString
        let message = [request.httpMethod!, url.path(percentEncoded: true), stamp, nonce].joined(separator: "\n")
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(key.utf8)))
        let signature = mac.map { String(format: "%02x", $0) }.joined()
        request.setValue("ContextPort " + [stamp, nonce, signature].joined(separator: "."), forHTTPHeaderField: "Authorization")
        if listing {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("1", forHTTPHeaderField: "Depth")
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let detail = String(decoding: try Data(contentsOf: file).prefix(512), as: UTF8.self)
            throw HelperFailure(message: "Helper HTTP \(code) \(detail)")
        }
        return file
    }

    static func list(_ path: [String], key: String?) async throws -> HelperListing {
        let file = try await fetch(path, key: key, listing: true)
        let data = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        return try JSONDecoder().decode(HelperListing.self, from: data)
    }
}

struct IndependentHelperView: View {
    @State private var key = ""
    @State private var paired = false
    @State private var errorText = ""
    @State private var busy = false

    var body: some View {
        Form {
            Section("Optional persistent WebDAV service") {
                Text("ContextPort’s in-app Device MCP, native folder access, protected reader, and terminal launcher are bundled in this app. The separately packaged helper is only for an optional persistent WebDAV service on port 8092. Terminal does not use this helper. Pairing applies only to that independent service.")
                ForEach(["Rootless", "Rootful"], id: \.self) { kind in
                    if let file = Bundle.main.url(forResource: "ContextPort-Device-MCP-" + kind, withExtension: "deb") {
                        ShareLink("Export " + kind + " package", item: file)
                    } else { Text(kind + " package missing from this build") }
                }
                if let file = Bundle.main.url(forResource: "HELPER", withExtension: "md", subdirectory: "helpers") {
                    Text((try? String(contentsOf: file, encoding: .utf8)) ?? "Cannot read setup instructions").textSelection(.enabled)
                }
            }
            Section("Device pairing") {
                SecureField("Pairing key", text: Binding(get: { key }, set: { key = $0; paired = false }))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()

                Button("Verify and save") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            let result = try await HelperAPI.list([], key: key)
                            try Pairing.save(key)
                            paired = true
                            errorText = "Connected with effective UID \(result.uid)"
                        } catch { paired = false; errorText = error.localizedDescription }
                    }
                }.disabled(key.isEmpty)
                Button("Forget local key", role: .destructive) {
                    do { try Pairing.save(""); key = ""; paired = false; errorText = "" }
                    catch { errorText = error.localizedDescription }
                }
                if !errorText.isEmpty { Text(errorText) }
                if paired {
                    NavigationLink("Browse helper filesystem (/)") { HelperDirectory(path: [], key: key) }
                }
            }.disabled(busy)
        }
        .navigationTitle("Device helper")
        .onAppear {
            do {
                let saved = try Pairing.read()
                if key != saved { key = saved }
                paired = !saved.isEmpty
            } catch { errorText = error.localizedDescription }
        }
    }
}

// Standard Files selection does not require a child process or the protected
// reader. Keep explicit helper browsing separate and show its real status.
struct BundledFolderPicker: View {
    @AppStorage("device.healthThread") private var thread = ""
    @AppStorage("device.nativeFileGrant") private var grant = Data()
    @ObservedObject private var companion = CompanionSession.shared
    @ObservedObject private var reader = DeviceReaderStatus.shared
    @State private var picking = false
    @State private var requestedThread = ""
    @State private var selected: URL?
    @State private var confirmShare = false
    @State private var feedback = ""

    var body: some View {
        Form {
            Section("Current shared folder") {
                Text(ContextPortFileGrant.load(grant)?.name ?? "Documents/AI Files")
                    .accessibilityIdentifier("sharedFolderName")
                Text(companion.status).font(.footnote)
                if thread.isEmpty {
                    Text("Authorize a saved chat before changing the shared folder.")
                }
                Button("Choose folder in Files") {
                    requestedThread = thread
                    picking = true
                }
                .accessibilityIdentifier("chooseNativeSharedFolder")
                .disabled(thread.isEmpty)
                Button("Use Documents/AI Files") {
                    grant = Data()
                    feedback = "Default folder selected. Check live mount status above."
                }
                .disabled(grant.isEmpty)
                if !feedback.isEmpty {
                    Text(verbatim: feedback).textSelection(.enabled)
                }
            }
            Section("Local filesystem") {
                NavigationLink("Browse with app permissions") {
                    DeviceDirectory(url: URL(fileURLWithPath: "/", isDirectory: true))
                }
                Text("Browse with the app's actual permissions and share a specific accessible folder directly, or choose a folder in Files. Only the selected folder is shared; file changes still require review.")
            }
            Section("Protected reader diagnostics") {
                Text(verbatim: reader.message).font(.footnote).textSelection(.enabled)
                Button("Check protected reader") { Task { await reader.verify() } }
                Text("A failed protected reader does not prevent sharing a folder granted through Files. Protected access is unavailable when the OS rejects the helper.")
            }
        }
        .navigationTitle("Choose Shared Folder")
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            do {
                let url = try result.get()
                guard !requestedThread.isEmpty, requestedThread == thread else {
                    throw NativeFileError("Conversation authorization changed. Select the folder again.")
                }
                selected = url
                confirmShare = true
            } catch {
                feedback = error.localizedDescription
            }
        }
        .confirmationDialog("Share the selected folder?", isPresented: $confirmShare, titleVisibility: .visible) {
            Button("Share selected folder") {
                do {
                    guard let selected, !thread.isEmpty, thread == requestedThread else {
                        throw NativeFileError("Conversation authorization changed. Select the folder again.")
                    }
                    grant = try ContextPortFileGrant.select(selected, conversation: thread)
                    feedback = "Folder permission saved. Check live mount status above."
                } catch { feedback = error.localizedDescription }
                selected = nil
            }
            Button("Cancel", role: .cancel) { selected = nil }
        } message: {
            Text("The authorized chat and local service clients can read accessible files in this folder. Select only files intended for sharing. Writes and deletions require local approval.")
        }
    }
}

private struct HelperDirectory: View {
    let path: [String]
    let key: String?
    @State private var listing: HelperListing?
    @State private var failure = ""
    @State private var exported: URL?
    @AppStorage("device.healthThread") private var thread = ""
    @AppStorage("device.nativeFileGrant") private var grant = Data()
    @State private var managedFile: ManagedFile?
    private struct ManagedFile: Identifiable { let id: String }
    @State private var confirmShare = false
    @State private var shareStatus = ""

    var body: some View {
        List {
            Text("/" + path.joined(separator: "/")).textSelection(.enabled)
            if !failure.isEmpty { Text(failure).foregroundColor(.red) }
            if key == nil {
                Button("Share this folder with WebDAV and authorized chat") { confirmShare = true }
                    .disabled(thread.isEmpty || listing == nil)
                    .confirmationDialog("Share /" + path.joined(separator: "/") + "?", isPresented: $confirmShare, titleVisibility: .visible) {
                        Button("Allow reads and reviewed writes", role: .destructive) {
                            do {
                                let url = URL(fileURLWithPath: "/" + path.joined(separator: "/"), isDirectory: true)
                                grant = try ContextPortFileGrant.device(url, conversation: thread)
                                shareStatus = "Selection saved. Check Device MCP for live mount status."
                            } catch { shareStatus = error.localizedDescription }
                        }
                    } message: {
                        Text("The authorized chat and local token holders can read accessible files below this folder, including private data. Choosing / grants root-level reads across the device, including sensitive app data. Each change requires local approval. Protected changes also require the switch in Device Permissions.")
                    }
                if thread.isEmpty { Text("Authorize a saved chat in Device MCP before sharing.") }
                if !shareStatus.isEmpty { Text(shareStatus) }
            }
            if let exported { ShareLink("Share " + exported.lastPathComponent, item: exported) }
            if let listing {
                Text("Helper effective UID \(listing.uid)")
                if key == nil { Text("Hold a file to edit or delete it locally.").font(.footnote) }
                ForEach(listing.items, id: \.name) { item in
                    if item.directory {
                        NavigationLink {
                            AnyView(HelperDirectory(path: path + [item.name], key: key))
                        } label: { Label(item.name, systemImage: "folder") }
                    } else {
                        Button(item.name) {
                            Task {
                                do {
                                    let file = try await HelperAPI.fetch(path + [item.name], key: key, listing: false)
                                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                                    let target = folder.appendingPathComponent(item.name)
                                    try FileManager.default.moveItem(at: file, to: target)
                                    exported = target
                                    failure = ""
                                } catch { failure = error.localizedDescription }
                            }
                        }
                        .contextMenu {
                            if key == nil {
                                Button("Edit or delete locally") {
                                    managedFile = ManagedFile(id: "/" + (path + [item.name]).joined(separator: "/"))
                                }
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $managedFile, onDismiss: { Task { await reload() } }) { file in
            NavigationStack {
                LocalFileEditor(path: file.id)
                    .toolbar { Button("Done") { managedFile = nil } }
            }
        }
        .navigationTitle(path.last ?? "/")
        .task { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        do { listing = try await HelperAPI.list(path, key: key); failure = "" }
        catch { listing = nil; failure = error.localizedDescription }
    }
}
