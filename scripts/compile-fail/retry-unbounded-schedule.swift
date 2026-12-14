// expect-error: retry needs a bounded schedule
import Stoic

func retryForever() async throws {
    try await retry(.fixed(.seconds(1))) { _ in }
}
