import SwiftUI
import Foundation
import CryptoKit

// The original upstream archive is a shareable data resource, not an executable
// of ContextPort. No package installation or bootstrap modification occurs.
struct PerlRecoveryPackageView: View {
    @State private var verifiedPackage: URL?
    @State private var status = "Checking bundled package…"
    @State private var metadata: String = ""
    var body: some View {
        Form {
            Section("Offline recovery package") {
                Text("Perl 5.32.1 — iphoneos-arm64")
                Text("For rootless /var/jb package layouts. Requires libiosexec1 (>= 1.2.2). Compatibility with your existing bootstrap must be checked independently.")
                Text(status).textSelection(.enabled)
                if !metadata.isEmpty { Text(metadata).font(.caption.monospaced()).textSelection(.enabled) }
                if let url = verifiedPackage {
                    ShareLink(item: url) {
                        Label("Export original Perl DEB", systemImage: "square.and.arrow.up")
                    }
                }
                Button("Verify bundled package") { verify() }
            }
            Section("Important") {
                Text("This exports an unchanged package using the iOS share sheet. It does not install Perl, change SystemFiles, execute package scripts or repair package-manager state. If package removal fails, save the full package-manager error before proceeding.")
                Link("Upstream package directory", destination: URL(string: "https://apt.procurs.us/pool/main/iphoneos-arm64-rootless/1900/perl/")!)
                Link("Perl source and licenses", destination: URL(string: "https://www.cpan.org/src/5.0/")!)
                Link("Procursus build recipes", destination: URL(string: "https://github.com/ProcursusTeam/Procursus")!)
            }
        }
        .navigationTitle("Perl Recovery")
        .onAppear { verify() }
    }

    private func verify() {
        verifiedPackage = nil
        metadata = ""
        do {
            let root = Bundle.main.bundleURL.appendingPathComponent("PerlRecovery", isDirectory: true)
            let url = root.appendingPathComponent("perl_5.32.1_iphoneos-arm64.deb")
            let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: root.appendingPathComponent("manifest.json")))
            let data = try Data(contentsOf: url)
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard manifest.package == "perl", manifest.version == "5.32.1",
                  manifest.architecture == "iphoneos-arm64", data.count == 8340854,
                  manifest.size == data.count, hash == manifest.sha256 else {
                status = "Bundled package integrity check failed."
                return
            }
            verifiedPackage = url
            metadata = "SHA-256: " + hash
            status = "Bundled archive verified. Ready to export."
        } catch { status = "Perl recovery package unavailable: " + error.localizedDescription }
    }

    private struct Manifest: Decodable {
        let package: String
        let version: String
        let architecture: String
        let size: Int
        let sha256: String
    }
}
