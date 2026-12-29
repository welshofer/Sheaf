import Foundation
import Synchronization

/// Bridges callback providers without trusting them to complete once, promptly,
/// or before cancellation. Provider-owned URLs must be consumed inside `receive`.
final class ProviderOperation<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Error>?
        var result: Result<Value, Error>?
        var callbackClaimed = false
        var progress: Progress?
        var deadline: Task<Void, Never>?
    }
    private let state = Mutex(State())
    private let cleanup: @Sendable () -> Void

    init(cleanup: @escaping @Sendable () -> Void = {}) { self.cleanup = cleanup }

    @MainActor
    func value(timeout: Duration = .seconds(120), start: (ProviderOperation) -> Progress?) async throws -> Value {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let completed = state.withLock { state -> Result<Value, Error>? in
                    if let result = state.result { return result }
                    state.continuation = continuation
                    return nil
                }
                if let completed { continuation.resume(with: completed); return }
                let deadline = Task.detached { [self] in
                    do { try await Task.sleep(for: timeout) }
                    catch { return }
                    finish(.failure(ProviderError.timedOut))
                }
                let keepDeadline = state.withLock { state in
                    guard state.result == nil else { return false }
                    state.deadline = deadline
                    return true
                }
                guard keepDeadline else { deadline.cancel(); return }
                let progress = start(self)
                let cancelProgress = state.withLock { state in
                    if case .failure = state.result { return true }
                    if state.result == nil { state.progress = progress }
                    return false
                }
                if cancelProgress { progress?.cancel() }
            }
        } onCancel: {
            self.finish(.failure(CancellationError()))
        }
    }

    func checkActive() throws {
        try state.withLock { state in
            if case .failure(let error) = state.result { throw error }
        }
    }

    func receive(_ body: () throws -> Value) {
        let claimed = state.withLock { state in
            guard state.result == nil, !state.callbackClaimed else { return false }
            state.callbackClaimed = true
            return true
        }
        guard claimed else { return }
        do { try checkActive(); finish(.success(try body())) }
        catch { finish(.failure(error)) }
        // A timeout may have returned while an already-running writer unwound.
        // Run cleanup again after that callback, when no more writes can occur.
        if state.withLock({ if case .failure = $0.result { true } else { false } }) { cleanup() }
    }

    private func finish(_ result: Result<Value, Error>) {
        let pending = state.withLock { state -> (CheckedContinuation<Value, Error>?, Progress?, Task<Void, Never>?)? in
            guard state.result == nil else { return nil }
            state.result = result
            let pending = (state.continuation, state.progress, state.deadline)
            state.continuation = nil; state.progress = nil; state.deadline = nil
            return pending
        }
        guard let pending else { return }
        pending.2?.cancel()
        if case .failure = result { pending.1?.cancel(); cleanup() }
        pending.0?.resume(with: result)
    }

    enum ProviderError: LocalizedError {
        case timedOut
        var errorDescription: String? { "The source app did not finish sharing this attachment in time. Try again from the source app." }
    }
}
