extension Task where Failure == Never {
    @discardableResult
    package static func stoic(
        @_inheritActorContext _ operation: sending @escaping @isolated(any) () async -> Success
    ) -> Task {
        #if DEBUG
        if !HeldPermits.current.isEmpty {
            return start { await HeldPermits.$current.withValue([]) { await operation() } }
        }
        #endif
        return start(operation)
    }

    private static func start(_ operation: sending @escaping @isolated(any) () async -> Success) -> Task {
        if let executor = Ambient.current.taskExecutor {
            return Task(executorPreference: executor, operation: operation)
        }
        return Task(operation: operation)
    }
}

extension Task where Failure == any Error {
    @discardableResult
    package static func stoic(
        @_inheritActorContext _ operation: sending @escaping @isolated(any) () async throws -> Success
    ) -> Task {
        #if DEBUG
        if !HeldPermits.current.isEmpty {
            return start { try await HeldPermits.$current.withValue([]) { try await operation() } }
        }
        #endif
        return start(operation)
    }

    private static func start(_ operation: sending @escaping @isolated(any) () async throws -> Success) -> Task {
        if let executor = Ambient.current.taskExecutor {
            return Task(executorPreference: executor, operation: operation)
        }
        return Task(operation: operation)
    }
}

extension Task where Success == Void, Failure == Never {
    @discardableResult
    package static func owned(in ambient: Ambient, _ operation: sending @escaping () async -> Void) -> Task {
        // stoic:allow(task-detached): inheriting nothing is the point; the ambient context is bound again inside, and the executor preference passed.
        Task.detached(executorPreference: ambient.taskExecutor, priority: Task<Never, Never>.currentPriority) {
            await withAmbient({ $0 = ambient }, operation: operation)
        }
    }
}
