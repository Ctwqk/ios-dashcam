import Foundation

/// Delivers asynchronous results in submission order and supports barriers after prior work.
///
/// An operation that takes too long can be let expire, so that it does not keep back everything after it. Its result is
/// not lost: if there ever is one, it is delivered then.
/// All methods and callbacks must run on the same serial queue. No queue is blocked while waiting.
public final class OrderedCompletionQueue<Value> {
    private enum Entry {
        case result(UUID, (Value) -> Void)
        case barrier(() -> Void)
    }

    private var entries: [Entry] = []
    private var pending: Set<UUID> = []
    private var results: [UUID: Value] = [:]
    private var expired: Set<UUID> = []
    /// What to do with the results of operations that nothing waits for any more.
    private var late: [UUID: (Value) -> Void] = [:]
    private var isDraining = false

    public init() {}

    /// Reserves a place before starting an asynchronous operation.
    public func enqueue(_ completion: @escaping (Value) -> Void) -> UUID {
        let ticket = UUID()
        pending.insert(ticket)
        entries.append(.result(ticket, completion))
        return ticket
    }

    public func complete(_ ticket: UUID, with value: Value) {
        if let completion = late.removeValue(forKey: ticket) {
            completion(value)
            return
        }
        guard pending.remove(ticket) != nil else { return }
        expired.remove(ticket)
        results[ticket] = value
        drain()
    }

    /// Stops waiting for a result, if there is none yet.
    public func expire(_ ticket: UUID) {
        guard pending.contains(ticket) else { return }
        expired.insert(ticket)
        drain()
    }

    /// Runs after all work submitted so far is delivered, without waiting for later work.
    public func barrier(_ completion: @escaping () -> Void) {
        entries.append(.barrier(completion))
        drain()
    }

    private func drain() {
        guard !isDraining else { return }
        isDraining = true
        defer { isDraining = false }

        while let entry = entries.first {
            switch entry {
            case .result(let ticket, let completion):
                if let value = results.removeValue(forKey: ticket) {
                    entries.removeFirst()
                    completion(value)
                } else if expired.remove(ticket) != nil {
                    entries.removeFirst()
                    pending.remove(ticket)
                    late[ticket] = completion
                } else {
                    return
                }
            case .barrier(let completion):
                entries.removeFirst()
                completion()
            }
        }
    }
}
