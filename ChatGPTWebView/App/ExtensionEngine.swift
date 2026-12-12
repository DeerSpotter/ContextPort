import Foundation
import SwiftUI

// This is a trusted-code executor, not a sandbox. Package fixtures run only
// after explicit local approval. The finite native workflow is an allowlist.
@MainActor
final class ExtensionEngine: ObservableObject {
    static let shared = ExtensionEngine()
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var queuedCount = 0
    private struct WaitingJob {
        let id: UUID
        let title: String
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waiting: [WaitingJob] = []
    private let queue = DispatchQueue(label: "ContextPort.ExtensionJobs", qos: .utility)

    private func acquire(_ title: String) async throws {
        guard ExtensionSafety.permitsPython, !Task.isCancelled else { throw ExtensionFailure("Extension execution disabled or cancelled.") }
        if !busy {
            busy = true
            status = title
            return
        }
        guard waiting.count < 16 else { throw ExtensionFailure("The extension job queue is full (16 waiting jobs).") }
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                waiting.append(WaitingJob(id: id, title: title, continuation: continuation))
                queuedCount = waiting.count
            }
        }, onCancel: {
            Task { @MainActor in self.cancelWaiting(id) }
        })
        // Ownership has passed to this caller. If cancellation won the race,
        // relinquish ownership rather than leave the queue wedged.
        if Task.isCancelled || !ExtensionSafety.permitsPython {
            release()
            throw ExtensionFailure("Queued job cancelled or disabled before execution.")
        }
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        let job = waiting.remove(at: index)
        queuedCount = waiting.count
        job.continuation.resume(throwing: CancellationError())
    }

    func cancelQueued() {
        let jobs = waiting
        waiting.removeAll()
        queuedCount = 0
        for job in jobs { job.continuation.resume(throwing: CancellationError()) }
    }

    private func release() {
        if !ExtensionSafety.permitsPython { cancelQueued() }
        if waiting.isEmpty {
            busy = false
        } else {
            let next = waiting.removeFirst()
            queuedCount = waiting.count
            status = next.title
            next.continuation.resume()
        }
    }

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
        guard ExtensionSafety.permitsPython, !Task.isCancelled else { throw ExtensionFailure("Permission changed before Python execution.") }
        let result: [String: String] = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: CPInvoke(source, mode, input, args)) }
        }
        if let failure = result["error"] { throw ExtensionFailure(failure) }
        guard let value = result["ok"] else { throw ExtensionFailure("Runtime returned no result.") }
        return value
    }
    // Existing single-file tools use the job queue too; keep companion
    // mounting and HTTP service control on their original owner queue.
    func runLegacy(_ source: String, input: String, requestID: String = "",
                   beforeRun: (() throws -> Void)? = nil) async throws -> String {
        try await acquire("Running trusted Python")
        defer { release() }
        try beforeRun?()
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
                         requestID: String, origin: String? = nil,
                         beforeRun: (() throws -> Void)? = nil) async throws -> String {
        var value = try package.checkedInput(input)
        for (index, step) in package.workflow.enumerated() {
            guard ExtensionSafety.permitsPython, !Task.isCancelled else { throw ExtensionFailure("Extension execution interrupted.") }
            status = step.detail
            switch step {
            case .python: value = try await runPython(package, value: value, requestID: requestID)
            case .trim: value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            case .uppercase: value = value.uppercased()
            case .runtimeInfo:
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
                let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
                value = "ContextPort " + version + " (" + build + "), extension API 2"
            case .loadState: value = state
            case .saveState: state = value
            case .agentRequest:
                try beforeRun?()
                guard let origin, !requestID.isEmpty else {
                    throw ExtensionFailure("Native agent requests require a reviewed chat-bound package invocation.")
                }
                value = try ExtensionAgentAPI.invoke(value, origin: origin, requestID: requestID + ".agent." + String(index))
            }
            guard ExtensionPackage.bounded(value, 65536) else { throw ExtensionFailure("Workflow output exceeds 64 KiB.") }
        }
        try package.validateOutput(value)
        return value
    }

    func run(_ package: ExtensionPackage, input: String, requestID: String = "", fixtureMode: Bool = false,
             origin: String? = nil, beforeRun: (() throws -> Void)? = nil) async throws -> String {
        try await acquire("Running " + package.title)
        defer { release() }
        try beforeRun?()
        try await validate(package)
        try beforeRun?()
        var library = try ExtensionLibrary.load()
        let digest = try package.digest
        if !fixtureMode {
            guard try library.active[package.id]?.digest == digest else { throw ExtensionFailure("Installed package version changed.") }
        }
        var state = fixtureMode ? "" : (library.state[package.id] ?? "")
        let value = try await execute(package, input: input, state: &state, requestID: requestID,
            origin: fixtureMode ? nil : origin, beforeRun: beforeRun)
        guard ExtensionSafety.permitsPython, !Task.isCancelled else { throw ExtensionFailure("Extension permission changed or job cancelled.") }
        try beforeRun?()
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
        try await acquire("Testing " + package.title)
        defer { release() }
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
