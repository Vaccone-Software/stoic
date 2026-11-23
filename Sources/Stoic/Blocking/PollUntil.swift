/// Asks `condition` until it holds or `timeout` of real time has passed,
/// blocking the calling thread between asks.
///
/// For a thread that cannot await and must wait for something nothing will
/// announce: a socket's old listener to go, a process to exit, a field in
/// another app to settle. It asks at once, then every `interval`, and once
/// more at the end of `timeout`, so a condition that comes true in the last
/// interval is seen; it never pauses past the end.
///
///     // The old copy's socket: wait for it to stop answering, then take the path.
///     guard pollUntil(timeout: .seconds(2), every: .milliseconds(50), { !isListening(at: path) }) else {
///         return false
///     }
///
/// The condition runs on the calling thread and may do anything a loop body
/// would: try a lock, signal the holder it found. An error it throws ends the
/// wait and is thrown as it is.
///
/// Time is real, measured by `clock` (``BlockingClock/real`` unless a test
/// passes its own), never the ambient clock: a test clock does not advance
/// while the thread that would wait on it is blocked.
///
/// Inside a task it also stops when the task is cancelled, returning `false`
/// without asking again; but a task should not be here at all. It holds a
/// thread of the cooperative pool for the whole wait (reported as
/// `blocking.in_task`); await the condition instead.
///
/// - Returns: `true` as soon as `condition` holds; `false` if it did not by
///   the end of `timeout`, or the task running it was cancelled.
/// - Throws: What `condition` throws, untouched.
public func pollUntil<Failure: Error>(
    timeout: Duration,
    every interval: Duration,
    clock: BlockingClock = .real,
    fileID: String = #fileID,
    line: UInt = #line,
    _ condition: () throws(Failure) -> Bool
) throws(Failure) -> Bool {
    precondition(interval > .zero, "pollUntil: the interval must be positive")
    reportBlockingOnTask("pollUntil", label: nil, fileID: fileID, line: line)
    let end = clock.now() + max(.zero, timeout)
    while true {
        if try condition() { return true }
        if Task.isCancelled { return false }
        let left = end - clock.now()
        guard left > .zero else { return false }
        clock.pause(min(interval, left))
    }
}
