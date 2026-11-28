import Foundation
import VoxScriptaFFI

/// Calls a synchronous C entry point from an ordinary OS thread, the way a real
/// caller calls it, suspending rather than blocking until it returns.
///
/// Why this exists, and why no test here may call a blocking entry point
/// directly.
///
/// Several `vs_*` functions bridge the actor-based engine to a synchronous C
/// signature through `Synchronously.run`: a detached task does the async work
/// and the calling thread waits on a `DispatchSemaphore`. From Dart that is
/// sound — the caller is an isolate's own OS thread, and blocking it costs the
/// Swift runtime nothing.
///
/// From a test it is a deadlock. A swift-testing test body runs on Swift's
/// cooperative thread pool, which is only as wide as the machine's core count.
/// Waiting on a semaphore there takes one of those threads out of circulation
/// while the detached task it is waiting for needs one to run on. Six tests in
/// this target call blocking entry points; the GitHub macOS runner has three
/// cores. Three of the six were enough to empty the pool, and then nothing in
/// the process could make progress: every one of the 786 tests in the merged
/// test binary announced itself and not one ever finished. CI printed nothing
/// for thirty-one minutes and was killed at the job's forty-five-minute cap,
/// naming no failing test — because none had failed. They had all simply
/// stopped. It passed on every developer Mac, where ten cores and eleven
/// separate test processes left the pool room to breathe.
///
/// Reproducing it takes one environment variable, which is the cheapest way to
/// check this helper is still doing its job:
///
///     LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --filter VoxScriptaFFITests
///
/// That narrows the pool to a single thread. Before this helper existed the run
/// hung with 57 tests started and none finished; it now passes.
///
/// Awaiting a real `Thread` fixes it at the root. The cooperative thread
/// suspends and is handed back to the pool, the blocking call happens on a
/// thread the Swift runtime does not schedule, and the detached task always has
/// somewhere to run. It also makes each test match the caller it is testing —
/// something `errorIsPerThread` in this target already had to discover for a
/// different reason.
func asACCaller<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        let thread = Thread { continuation.resume(returning: body()) }
        thread.name = "voxscripta.c-caller"
        // The default 512 KiB is thin for JSON decoding in a debug build.
        thread.stackSize = 4 << 20
        thread.start()
    }
}

/// `asACCaller` for the common case: an entry point that hands back a C string
/// the caller owns. The string is copied and released on the calling thread,
/// which is the whole ownership protocol and the reason it cannot be done
/// afterwards on another one.
func takingAStringAsACCaller(
    _ body: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?
) async -> String? {
    await asACCaller {
        guard let pointer = body() else { return nil }
        defer { vs_string_free(pointer) }
        return String(cString: pointer)
    }
}
