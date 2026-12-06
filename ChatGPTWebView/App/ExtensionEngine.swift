import Foundation
import SwiftUI

// This is a trusted-code executor, not a sandbox. Package fixtures run only
// after explicit local approval. The finite native workflow is an allowlist.
@MainActor
final class ExtensionEngine: ObservableObject {
    static let shared = ExtensionEngine()
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    private let queue = DispatchQueue(label: "ContextPort.ExtensionJobs", qos: .utility)

    private func python(_ source: String, _ mode: String, _ input: String, _ args: String) async throws -> String {
        guard ExtensionSafety.permitsPython else { throw ExtensionFailure("Extensions disabled or safe mode active.") }
        // Initialize the shared CPython callable on the existing owner queue
        // before invoking it on the independent serial job queue.
        let ready: [String: String] = await withCheckedContinuation { continuation in
            DeviceMCPLauncher.queue.async {
                continuation.resume(returning: CPInvoke("def main(text):\n    return text", "check_tool", "", ""))
            }
        }
        if let failure = ready["error"] { throw ExtensionFailure(failure) }
        let result: [String: String] = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: CPInvoke(source, mode, input, args)) }
        }
        if let failure = result["error"] { throw ExtensionFailure(failure) }
        guard let value = result["ok"] else { throw ExtensionFailure("Runtime returned no result.") }
        return value
    }
    // Existing single-file tools use the job queue too; keep companion
    // mounting and HTTP service control on their original owner queue.
    func runLegacy(_ source: String, input: String, requestID: String = "") async throws -> String {
        guard !busy, ExtensionSafety.permitsPython else { throw ExtensionFailure("Extension job already running or disabled.") }
        busy = true
        status = "Running trusted Python"
        defer { busy = false }
        let result = try await python(source, requestID.isEmpty ? "run" : "run_watched", input, requestID)
        status = "Completed"
        return result
    }

    func validateLegacy(_ source: String, service: Bool = false) async throws {
        _ = try await python(source, service ? "check_service" : "check_tool", "", "")
    }

    func validate(_ package: ExtensionPackage) async throws {
        try package.validate()
        if package.workflow.contains(.python) { _ = try await python(package.source, "check_tool", "", "") }
        for (name, code) in package.dependencies.sorted(by: { $0.key < $1.key }) {
            do { _ = try await python(code, "check_module", "", "") }
            catch { throw ExtensionFailure(name + ": " + error.localizedDescription) }
        }
    }

    // A job owns a transient package namespace. Relative imports use normal
    // Python package loading; no sys.path modifications or API monkey patching.
    private func runPython(_ package: ExtensionPackage, value: String, requestID: String) async throws -> String {
        let args = try JSONSerialization.data(withJSONObject: ["modules": package.dependencies, "request_id": requestID])
        return try await python(package.source, "run_package", value, String(decoding: args, as: UTF8.self))
    }

    private func execute(_ package: ExtensionPackage, input: String, state: inout String,
                         requestID: String) async throws -> String {
        var value = try package.checkedInput(input)
        for step in package.workflow {
            guard ExtensionSafety.permitsPython, !Task.isCancelled else { throw ExtensionFailure("Extension execution interrupted.") }
            status = step.detail
            switch step {
            case .python: value = try await runPython(package, value: value, requestID: requestID)
            case .trim: value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            case .uppercase: value = value.uppercased()
            case .runtimeInfo:
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
                let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
                value = "ContextPort " + version + " (" + build + "), extension API 1"
            case .loadState: value = state
            case .saveState: state = value
            }
            guard ExtensionPackage.bounded(value, 65536) else { throw ExtensionFailure("Workflow output exceeds 64 KiB.") }
        }
        try package.validateOutput(value)
        return value
    }

    func run(_ package: ExtensionPackage, input: String, requestID: String = "", fixtureMode: Bool = false) async throws -> String {
        guard !busy, ExtensionSafety.permitsPython else { throw ExtensionFailure("An extension job is running, or extensions are disabled.") }
        busy = true
        defer { busy = false }
        try await validate(package)
        var library = try ExtensionLibrary.load()
        let digest = try package.digest
        if !fixtureMode {
            guard try library.active[package.id]?.digest == digest else { throw ExtensionFailure("Installed package version changed.") }
        }
        var state = fixtureMode ? "" : (library.state[package.id] ?? "")
        let value = try await execute(package, input: input, state: &state, requestID: requestID)
        guard ExtensionSafety.permitsPython else { throw ExtensionFailure("Extension permission changed.") }
        if !fixtureMode, package.workflow.contains(.saveState) {
            library = try ExtensionLibrary.load()
            guard try library.active[package.id]?.digest == digest else { throw ExtensionFailure("Installed package changed before state commit.") }
            library.state[package.id] = state
            try library.save()
        }
        status = "Completed"
        return value
    }

    func test(_ package: ExtensionPackage) async throws -> String {
        guard !busy, ExtensionSafety.permitsPython else { throw ExtensionFailure("Extension runtime unavailable or busy.") }
        busy = true
        defer { busy = false }
        try await validate(package)
        guard !package.tests.isEmpty else { return "Syntax and manifest validated; no functional fixtures supplied." }
        for (index, fixture) in package.tests.enumerated() {
            var scratch = ""
            let actual = try await execute(package, input: fixture.input, state: &scratch, requestID: "")
            guard actual == fixture.expected else {
                throw ExtensionFailure("Fixture \(index + 1) failed. Expected: \(fixture.expected.prefix(400)); actual: \(actual.prefix(400))")
            }
        }
        return "\(package.tests.count) fixtures passed; native workflow state was disposable."
    }
}
