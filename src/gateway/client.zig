const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const agent_stream_provider = @import("../core/agent/stream_provider.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");

pub fn isRetryableGatewayError(err: anyerror) bool {
    return err == error.HttpConnectionClosing or
        err == error.ConnectionResetByPeer or
        err == error.ConnectionTimedOut;
}

pub fn networkFailureEvidence(
    err: anyerror,
    delivery: DeliveryCertainty.State,
) ?agent_stream_provider.NetworkFailureEvidence {
    const cause: agent_stream_provider.NetworkFailureCause = if (err == error.SystemResumed)
        .system_resumed
    else if (isRetryableAgentNetworkError(err))
        .transport_interrupted
    else
        return null;
    return .{ .cause = cause, .delivery = delivery };
}

fn isRetryableAgentNetworkError(err: anyerror) bool {
    return err == error.TlsInitializationFailed or
        err == error.ConnectionSetupTimedOut or
        err == error.UnknownHostName or
        err == error.NameServerFailure or
        err == error.NoAddressReturned or
        err == error.DetectingNetworkConfigurationFailed or
        err == error.AddressUnavailable or
        err == error.ConnectionPending or
        err == error.ConnectionRefused or
        err == error.HostUnreachable or
        err == error.NetworkUnreachable or
        err == error.NetworkDown or
        err == error.Timeout or
        err == error.WouldBlock or
        err == error.WriteFailed or
        err == error.ReadFailed or
        isRetryableGatewayError(err);
}

test "isRetryableGatewayError matches active retryable transport errors" {
    try std.testing.expect(isRetryableGatewayError(error.HttpConnectionClosing));
    try std.testing.expect(isRetryableGatewayError(error.ConnectionResetByPeer));
    try std.testing.expect(isRetryableGatewayError(error.ConnectionTimedOut));
    try std.testing.expect(!isRetryableGatewayError(error.AccessDenied));
}

test "native network failure evidence covers setup send read and resume failures" {
    const Cases = struct {
        err: anyerror,
        cause: agent_stream_provider.NetworkFailureCause = .transport_interrupted,
    };
    const cases = [_]Cases{
        .{ .err = error.TlsInitializationFailed },
        .{ .err = error.ConnectionSetupTimedOut },
        .{ .err = error.UnknownHostName },
        .{ .err = error.NameServerFailure },
        .{ .err = error.NoAddressReturned },
        .{ .err = error.DetectingNetworkConfigurationFailed },
        .{ .err = error.AddressUnavailable },
        .{ .err = error.ConnectionPending },
        .{ .err = error.ConnectionRefused },
        .{ .err = error.ConnectionResetByPeer },
        .{ .err = error.ConnectionTimedOut },
        .{ .err = error.HostUnreachable },
        .{ .err = error.NetworkUnreachable },
        .{ .err = error.NetworkDown },
        .{ .err = error.Timeout },
        .{ .err = error.WouldBlock },
        .{ .err = error.HttpConnectionClosing },
        .{ .err = error.WriteFailed },
        .{ .err = error.ReadFailed },
        .{ .err = error.SystemResumed, .cause = .system_resumed },
    };

    for (cases) |case| {
        const evidence = networkFailureEvidence(
            case.err,
            .possibly_sent,
        ) orelse return error.TestExpectedNetworkFailureEvidence;
        try std.testing.expectEqual(case.cause, evidence.cause);
        try std.testing.expectEqual(
            DeliveryCertainty.State.possibly_sent,
            evidence.delivery,
        );
    }

    const pre_send = networkFailureEvidence(
        error.ConnectionRefused,
        .definitely_unsent,
    ).?;
    try std.testing.expectEqual(
        DeliveryCertainty.State.definitely_unsent,
        pre_send.delivery,
    );
}

test "native network failure evidence excludes opaque and configuration failures" {
    const excluded = [_]anyerror{
        error.OutOfMemory,
        error.AccessDenied,
        error.UnsupportedUriScheme,
        error.ProtocolUnsupportedBySystem,
        error.ResolvConfParseFailed,
        error.InvalidDnsARecord,
    };

    for (excluded) |err| {
        try std.testing.expectEqual(
            @as(?agent_stream_provider.NetworkFailureEvidence, null),
            networkFailureEvidence(err, .definitely_unsent),
        );
    }
}

/// Identifies fiber on every AI Gateway request; the zig std.http default
/// (`zig/<version> (std.http)`) is never sent to the gateway.
pub const user_agent = "fiber/" ++ build_options.app_version;
var test_cancel_watcher_spawn_error: ?anyerror = null;
var test_stall_shutdown_failures_remaining: std.atomic.Value(u8) = .init(0);

/// Monotonic request-delivery evidence. It becomes possibly sent before the
/// first body write so any later transport failure is treated as potentially billed.
pub const DeliveryCertainty = agent_stream_provider.DeliveryCertainty;

const ResponseHeadTiming = struct {
    timeout_ms: i64 = 30_000,
};

test "response head wait keeps the production timeout" {
    const timing = ResponseHeadTiming{};

    try std.testing.expectEqual(@as(i64, 30_000), timing.timeout_ms);
}

const ConnectedRequestWatch = struct {
    const Phase = enum(u8) {
        sending,
        awaiting_head,
        streaming,
        completed,
        timed_out,
        cancelled,
        system_resumed,
        stream_stalled,
    };

    phase: std.atomic.Value(Phase) = .init(.sending),
    response_head_deadline: std.Io.Clock.Timestamp = undefined,
    timing: ResponseHeadTiming,

    fn init(timing: ResponseHeadTiming) ConnectedRequestWatch {
        return .{ .timing = timing };
    }

    fn arm_response_head(self: *ConnectedRequestWatch) ?anyerror {
        self.response_head_deadline = std.Io.Clock.Timestamp.fromNow(
            io_mod.getIo(),
            .{
                .clock = .awake,
                .raw = .fromMilliseconds(self.timing.timeout_ms),
            },
        );
        if (self.phase.cmpxchgStrong(
            .sending,
            .awaiting_head,
            .seq_cst,
            .seq_cst,
        )) |winner| return phase_error(winner);
        return null;
    }

    fn commit_response_head(self: *ConnectedRequestWatch) ?anyerror {
        if (self.phase.cmpxchgStrong(
            .awaiting_head,
            .streaming,
            .seq_cst,
            .seq_cst,
        )) |winner| return phase_error(winner);
        return null;
    }

    fn finish(self: *ConnectedRequestWatch) ?anyerror {
        var current = self.phase.load(.seq_cst);
        while (is_active(current)) {
            if (self.phase.cmpxchgWeak(
                current,
                .completed,
                .seq_cst,
                .seq_cst,
            )) |observed| {
                current = observed;
                continue;
            }
            return null;
        }
        return phase_error(current);
    }

    fn win(self: *ConnectedRequestWatch, winner: Phase) bool {
        std.debug.assert(!is_active(winner));
        std.debug.assert(winner != .completed);
        var current = self.phase.load(.seq_cst);
        while (is_active(current)) {
            if (self.phase.cmpxchgWeak(
                current,
                winner,
                .seq_cst,
                .seq_cst,
            )) |observed| {
                current = observed;
                continue;
            }
            return true;
        }
        return false;
    }

    fn win_response_head_timeout(self: *ConnectedRequestWatch) bool {
        return self.phase.cmpxchgStrong(
            .awaiting_head,
            .timed_out,
            .seq_cst,
            .seq_cst,
        ) == null;
    }

    fn response_head_expired(
        self: *const ConnectedRequestWatch,
        now: std.Io.Clock.Timestamp,
    ) bool {
        if (self.phase.load(.seq_cst) != .awaiting_head) return false;
        return !std.Io.Clock.Timestamp.compare(
            now,
            .lt,
            self.response_head_deadline,
        );
    }

    fn is_active(phase: Phase) bool {
        return switch (phase) {
            .sending, .awaiting_head, .streaming => true,
            .completed, .timed_out, .cancelled, .system_resumed, .stream_stalled => false,
        };
    }

    fn phase_error(phase: Phase) ?anyerror {
        return switch (phase) {
            .timed_out => error.Timeout,
            .cancelled => error.Cancelled,
            .system_resumed => error.SystemResumed,
            .stream_stalled => error.OpenAICodexStreamStalled,
            .sending, .awaiting_head, .streaming, .completed => null,
        };
    }
};

pub fn runBoundedHttpOperation(
    comptime Result: type,
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    operation: anytype,
) !Result {
    if (cancel_flag.load(.seq_cst)) {
        debug_trace.logf("stream", "bounded termination cause=cancellation phase=admission", .{});
        return error.Cancelled;
    }
    std.debug.assert(deadline.clock == .awake);

    const zio = io_mod.getIo();
    const now = std.Io.Clock.Timestamp.now(zio, .awake);
    if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline)) {
        debug_trace.logf("stream", "bounded termination cause=deadline phase=admission", .{});
        return error.Timeout;
    }

    const Event = union(enum) {
        request: anyerror!Result,
        cancelled: anyerror!void,
        deadline: anyerror!void,
    };
    const Operation = @TypeOf(operation);
    const Runner = struct {
        fn run(value: Operation) anyerror!Result {
            return value.run();
        }
    };
    const Cleanup = struct {
        fn drain(result_alloc: std.mem.Allocator, select: *std.Io.Select(Event)) void {
            while (select.cancel()) |item| switch (item) {
                .request => |request_result| {
                    var late_result = request_result catch continue;
                    late_result.deinit(result_alloc);
                },
                .cancelled, .deadline => {},
            };
        }
    };

    var select_buffer: [3]Event = undefined;
    var select: std.Io.Select(Event) = .init(zio, &select_buffer);
    select.concurrent(.cancelled, waitForBoundedCancellation, .{cancel_flag}) catch |err| {
        return err;
    };
    select.concurrent(.deadline, waitForBoundedDeadline, .{deadline}) catch |err| {
        select.cancelDiscard();
        return err;
    };
    select.concurrent(.request, Runner.run, .{operation}) catch |err| {
        select.cancelDiscard();
        return err;
    };

    const event = select.await() catch |err| {
        Cleanup.drain(alloc, &select);
        return err;
    };
    switch (event) {
        .request => |request_result| {
            Cleanup.drain(alloc, &select);
            if (cancel_flag.load(.seq_cst)) {
                debug_trace.logf("stream", "bounded termination cause=cancellation phase=request_result", .{});
                var owned_result = request_result catch return error.Cancelled;
                owned_result.deinit(alloc);
                return error.Cancelled;
            }
            return request_result;
        },
        .cancelled => |cancel_result| {
            cancel_result catch |err| {
                Cleanup.drain(alloc, &select);
                return err;
            };
            Cleanup.drain(alloc, &select);
            debug_trace.logf("stream", "bounded termination cause=cancellation phase=control", .{});
            return error.Cancelled;
        },
        .deadline => |deadline_result| {
            deadline_result catch |err| {
                Cleanup.drain(alloc, &select);
                return err;
            };
            Cleanup.drain(alloc, &select);
            if (cancel_flag.load(.seq_cst)) {
                debug_trace.logf("stream", "bounded termination cause=cancellation phase=deadline_cleanup", .{});
                return error.Cancelled;
            }
            debug_trace.logf("stream", "bounded termination cause=deadline phase=control", .{});
            return error.Timeout;
        },
    }
}

fn waitForBoundedCancellation(cancel_flag: *std.atomic.Value(bool)) anyerror!void {
    while (!cancel_flag.load(.seq_cst)) {
        try io_mod.getIo().sleep(.fromMilliseconds(5), .awake);
    }
}

fn waitForBoundedDeadline(deadline: std.Io.Clock.Timestamp) anyerror!void {
    try deadline.wait(io_mod.getIo());
}

const GatewayCancelWatcher = struct {
    fn run(
        done: *std.atomic.Value(bool),
        cancel_flag: *std.atomic.Value(bool),
        system_resumed: ?*std.atomic.Value(bool),
        deadline: ?std.Io.Clock.Timestamp,
        connected_watch: ?*ConnectedRequestWatch,
        stream: std.Io.net.Stream,
        stall: ?*StreamStallWatch,
    ) void {
        var previous = SuspendClockSample.now();
        while (!done.load(.seq_cst)) {
            if (cancel_flag.load(.seq_cst)) {
                if (connected_watch == null or connected_watch.?.win(.cancelled)) {
                    stream.shutdown(io_mod.getIo(), .both) catch {};
                }
                return;
            }
            const current = SuspendClockSample.now();
            if (system_resumed != null and suspendGapDetected(previous, current)) {
                if (cancel_flag.load(.seq_cst)) {
                    if (connected_watch == null or connected_watch.?.win(.cancelled)) {
                        stream.shutdown(io_mod.getIo(), .both) catch {};
                    }
                    return;
                }
                if (connected_watch == null or connected_watch.?.win(.system_resumed)) {
                    system_resumed.?.store(true, .seq_cst);
                    stream.shutdown(io_mod.getIo(), .both) catch {};
                }
                return;
            }
            if (deadline) |limit| {
                const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
                if (!std.Io.Clock.Timestamp.compare(now, .lt, limit)) {
                    stream.shutdown(io_mod.getIo(), .both) catch {};
                    return;
                }
            }
            if (stall) |watch| {
                if (watch.tryExpire()) {
                    if (!shutdownStallWatch(stream)) {
                        watch.releaseClaim();
                    } else {
                        if (connected_watch) |connected| _ = connected.win(.stream_stalled);
                        return;
                    }
                }
            }
            if (connected_watch) |watch| {
                const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
                if (watch.response_head_expired(now) and watch.win_response_head_timeout()) {
                    stream.shutdown(io_mod.getIo(), .both) catch {};
                    return;
                }
                if (watch.phase.load(.seq_cst) == .completed) return;
            }
            previous = current;
            io_mod.sleep(10 * std.time.ns_per_ms);
        }
    }
};

const suspend_gap_tolerance_ns: i128 = 100 * std.time.ns_per_ms;

const SuspendClockSample = struct {
    awake_ns: i128,
    boot_ns: i128,

    fn now() SuspendClockSample {
        const io = io_mod.getIo();
        return .{
            .awake_ns = @intCast(std.Io.Clock.Timestamp.now(io, .awake).raw.toNanoseconds()),
            .boot_ns = @intCast(std.Io.Clock.Timestamp.now(io, .boot).raw.toNanoseconds()),
        };
    }
};

fn suspendGapDetected(previous: SuspendClockSample, current: SuspendClockSample) bool {
    const awake_elapsed = current.awake_ns - previous.awake_ns;
    const boot_elapsed = current.boot_ns - previous.boot_ns;
    if (awake_elapsed < 0 or boot_elapsed < 0) return false;
    return boot_elapsed - awake_elapsed > suspend_gap_tolerance_ns;
}

/// Awake-clock milliseconds, never a StreamStallWatch sentinel. CLOCK_MONOTONIC
/// is milliseconds since boot and can be 0; clock_gettime failure is also 0.
pub fn stallClockMillis() i64 {
    const ms = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake).raw.toMilliseconds();
    return if (ms < StreamStallWatch.min_progress_ms)
        StreamStallWatch.min_progress_ms
    else
        ms;
}

fn shutdownStallWatch(stream: std.Io.net.Stream) bool {
    if (builtin.is_test) {
        const remaining = test_stall_shutdown_failures_remaining.load(.seq_cst);
        if (remaining > 0) {
            test_stall_shutdown_failures_remaining.store(remaining - 1, .seq_cst);
            return false;
        }
    }
    stream.shutdown(io_mod.getIo(), .both) catch return false;
    return true;
}

/// Post-header idle watchdog. Timeout 0 means unarmed; arm after the response
/// head so connect/header waits are not classified as a mid-stream stall.
/// Sentinels sit at i64.min so a real awake-clock reading of 0 still arms.
/// Mark and expire race through one compare-and-swap.
pub const StreamStallWatch = struct {
    const unarmed_ms: i64 = std.math.minInt(i64);
    const expired_claimed_ms: i64 = std.math.minInt(i64) + 1;
    const min_progress_ms: i64 = expired_claimed_ms + 1;

    last_progress_ms: std.atomic.Value(i64) = .init(unarmed_ms),
    stall_timeout_ms: std.atomic.Value(i64) = .init(0),

    pub fn arm(self: *StreamStallWatch, timeout_ms: i64) void {
        self.stall_timeout_ms.store(timeout_ms, .seq_cst);
        self.last_progress_ms.store(stallClockMillis(), .seq_cst);
    }

    pub fn markProgress(self: *StreamStallWatch) void {
        while (true) {
            const last = self.last_progress_ms.load(.seq_cst);
            if (isSentinel(last)) return;
            if (self.last_progress_ms.cmpxchgWeak(
                last,
                stallClockMillis(),
                .seq_cst,
                .seq_cst,
            )) |_| continue;
            return;
        }
    }

    pub fn claimedExpired(self: *const StreamStallWatch) bool {
        return self.last_progress_ms.load(.seq_cst) == expired_claimed_ms;
    }

    pub fn isArmed(self: *const StreamStallWatch) bool {
        return !isSentinel(self.last_progress_ms.load(.seq_cst));
    }

    fn tryExpire(self: *StreamStallWatch) bool {
        while (true) {
            const timeout = self.stall_timeout_ms.load(.seq_cst);
            if (timeout <= 0) return false;
            const last = self.last_progress_ms.load(.seq_cst);
            if (last == expired_claimed_ms) return true;
            if (last == unarmed_ms) return false;
            if (!idleExpired(last, stallClockMillis(), timeout)) return false;
            if (self.last_progress_ms.cmpxchgWeak(
                last,
                expired_claimed_ms,
                .seq_cst,
                .seq_cst,
            )) |_| continue;
            return true;
        }
    }

    fn releaseClaim(self: *StreamStallWatch) void {
        const timeout = self.stall_timeout_ms.load(.seq_cst);
        const now = stallClockMillis();
        const restored = now -| @max(timeout, 0);
        const progress = if (restored < min_progress_ms) min_progress_ms else restored;
        _ = self.last_progress_ms.cmpxchgStrong(
            expired_claimed_ms,
            progress,
            .seq_cst,
            .seq_cst,
        );
    }

    fn expiredNow(self: *const StreamStallWatch, now_ms: i64) bool {
        const timeout = self.stall_timeout_ms.load(.seq_cst);
        if (timeout <= 0) return false;
        const last = self.last_progress_ms.load(.seq_cst);
        if (last == expired_claimed_ms) return true;
        if (last == unarmed_ms) return false;
        return idleExpired(last, now_ms, timeout);
    }

    pub fn expired(self: *const StreamStallWatch) bool {
        return self.expiredNow(stallClockMillis());
    }

    fn isSentinel(ms: i64) bool {
        return ms == unarmed_ms or ms == expired_claimed_ms;
    }

    fn idleExpired(last_progress_ms: i64, now_ms: i64, timeout_ms: i64) bool {
        return now_ms - last_progress_ms >= timeout_ms;
    }
};

test "stream stall watch fires when armed at clock zero" {
    var watch: StreamStallWatch = .{};
    watch.stall_timeout_ms.store(1, .seq_cst);
    watch.last_progress_ms.store(0, .seq_cst);
    try std.testing.expect(watch.expiredNow(1));
    try std.testing.expect(watch.tryExpire());
    try std.testing.expect(watch.claimedExpired());
}

test "stream stall watch expires on idle not total duration" {
    var watch: StreamStallWatch = .{};
    try std.testing.expect(!watch.expiredNow(1_000));
    watch.last_progress_ms.store(1_000, .seq_cst);
    watch.stall_timeout_ms.store(600_000, .seq_cst);
    try std.testing.expect(!watch.expiredNow(1_000 + 599_999));
    try std.testing.expect(watch.expiredNow(1_000 + 600_000));
    watch.last_progress_ms.store(1_000 + 500_000, .seq_cst);
    try std.testing.expect(!watch.expiredNow(1_000 + 500_000 + 50));
}

test "stream stall watch uses the monotonic awake clock" {
    var watch: StreamStallWatch = .{};
    watch.arm(600_000);
    const last = watch.last_progress_ms.load(.seq_cst);
    const awake = stallClockMillis();
    const wall = io_mod.milliTimestamp();
    try std.testing.expect(watch.isArmed());
    try std.testing.expect(@abs(last - awake) < 1_000);
    try std.testing.expect(@abs(last - wall) > 1_000);
}

test "stream stall watch progress wins against a stale expiry observation" {
    var watch: StreamStallWatch = .{};
    watch.arm(1);
    io_mod.sleep(5 * std.time.ns_per_ms);
    try std.testing.expect(watch.expired());
    watch.markProgress();
    try std.testing.expect(!watch.tryExpire());
    try std.testing.expect(!watch.claimedExpired());
}

test "stream stall watch claimed expiry ignores later progress" {
    var watch: StreamStallWatch = .{};
    watch.arm(1);
    io_mod.sleep(5 * std.time.ns_per_ms);
    try std.testing.expect(watch.tryExpire());
    try std.testing.expect(watch.claimedExpired());
    watch.markProgress();
    try std.testing.expect(watch.claimedExpired());
    try std.testing.expect(watch.tryExpire());
}

test "stream stall watch cancel starvation leaves the claim unset" {
    var pair = try testSocketPair();
    defer pair.deinit();

    var watch: StreamStallWatch = .{};
    watch.arm(20);
    io_mod.sleep(25 * std.time.ns_per_ms);
    pair.watched.shutdown(io_mod.getIo(), .both) catch {};

    var read_buf: [32]u8 = undefined;
    var reader = pair.watched.reader(io_mod.getIo(), &read_buf);
    _ = reader.interface.takeByte() catch {
        try std.testing.expect(watch.expired());
        try std.testing.expect(!watch.claimedExpired());
        return;
    };
    return error.TestExpectedBlockedReadToFail;
}

test "stream stall watch shuts down a blocked socket" {
    try expectBlockedSocketStall(20, 0);
}

test "stream stall watch retries a failed expiry shutdown" {
    try expectBlockedSocketStall(20, 1);
}

const TestSocketPair = struct {
    watched: std.Io.net.Stream,
    peer: std.Io.net.Stream,

    fn deinit(self: *TestSocketPair) void {
        self.watched.close(io_mod.getIo());
        self.peer.close(io_mod.getIo());
    }
};

fn testSocketPair() !TestSocketPair {
    var handles: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &handles) != 0) {
        return error.SocketPairFailed;
    }
    return .{
        .watched = .{ .socket = .{ .handle = handles[0], .address = undefined } },
        .peer = .{ .socket = .{ .handle = handles[1], .address = undefined } },
    };
}

fn expectBlockedSocketStall(timeout_ms: i64, shutdown_failures: u8) !void {
    var pair = try testSocketPair();
    defer pair.deinit();

    test_stall_shutdown_failures_remaining.store(shutdown_failures, .seq_cst);
    defer test_stall_shutdown_failures_remaining.store(0, .seq_cst);

    var watch: StreamStallWatch = .{};
    var done = std.atomic.Value(bool).init(false);
    var cancel = std.atomic.Value(bool).init(false);
    var hang_fired = std.atomic.Value(bool).init(false);
    const watcher = try spawnHttpCancelWatcher(&done, &cancel, pair.watched, &watch);
    var safety_thread: ?std.Thread = null;
    defer {
        done.store(true, .seq_cst);
        if (safety_thread) |thread| thread.join();
        watcher.join();
    }
    const Safety = struct {
        done: *std.atomic.Value(bool),
        peer: std.Io.net.Stream,
        fired: *std.atomic.Value(bool),
        fn run(self: *@This()) void {
            var waited: u64 = 0;
            while (!self.done.load(.seq_cst) and waited < 5_000) {
                io_mod.sleep(20 * std.time.ns_per_ms);
                waited += 20;
            }
            if (!self.done.load(.seq_cst)) {
                self.fired.store(true, .seq_cst);
                self.peer.shutdown(io_mod.getIo(), .both) catch {};
            }
        }
    };
    var safety = Safety{ .done = &done, .peer = pair.peer, .fired = &hang_fired };
    safety_thread = try std.Thread.spawn(.{}, Safety.run, .{&safety});
    watch.arm(timeout_ms);

    var read_buf: [32]u8 = undefined;
    var reader = pair.watched.reader(io_mod.getIo(), &read_buf);
    _ = reader.interface.takeByte() catch {
        if (hang_fired.load(.seq_cst)) return error.TestStallWatcherDidNotShutdown;
        try std.testing.expect(watch.claimedExpired());
        return;
    };
    return error.TestExpectedBlockedReadToFail;
}

pub fn spawnHttpCancelWatcher(
    done: *std.atomic.Value(bool),
    cancel_flag: *std.atomic.Value(bool),
    stream: std.Io.net.Stream,
    stall: ?*StreamStallWatch,
) !std.Thread {
    return spawn_gateway_cancel_watcher(done, cancel_flag, null, null, null, stream, stall);
}

fn spawn_gateway_cancel_watcher(
    done: *std.atomic.Value(bool),
    cancel_flag: *std.atomic.Value(bool),
    system_resumed: ?*std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    connected_watch: ?*ConnectedRequestWatch,
    stream: std.Io.net.Stream,
    stall: ?*StreamStallWatch,
) !std.Thread {
    if (builtin.is_test) {
        if (test_cancel_watcher_spawn_error) |err| return err;
    }
    return std.Thread.spawn(.{}, GatewayCancelWatcher.run, .{
        done,
        cancel_flag,
        system_resumed,
        deadline,
        connected_watch,
        stream,
        stall,
    });
}

test "suspend gap classification compares boot and awake clocks" {
    const before = SuspendClockSample{ .awake_ns = 1_000, .boot_ns = 10_000 };
    try std.testing.expect(!suspendGapDetected(before, .{
        .awake_ns = before.awake_ns + 10 * std.time.ns_per_ms,
        .boot_ns = before.boot_ns + 10 * std.time.ns_per_ms,
    }));
    try std.testing.expect(!suspendGapDetected(before, .{
        .awake_ns = before.awake_ns + 10 * std.time.ns_per_ms,
        .boot_ns = before.boot_ns + 10 * std.time.ns_per_ms + suspend_gap_tolerance_ns,
    }));
    try std.testing.expect(suspendGapDetected(before, .{
        .awake_ns = before.awake_ns + 10 * std.time.ns_per_ms,
        .boot_ns = before.boot_ns + 10 * std.time.ns_per_ms + suspend_gap_tolerance_ns + 1,
    }));
}

test "connected request watch keeps the first terminal winner" {
    var cancelled = ConnectedRequestWatch.init(.{});
    try std.testing.expect(cancelled.win(.cancelled));
    try std.testing.expect(!cancelled.win_response_head_timeout());
    try std.testing.expectEqual(error.Cancelled, cancelled.finish().?);

    var resumed = ConnectedRequestWatch.init(.{});
    try std.testing.expect(resumed.win(.system_resumed));
    try std.testing.expect(!resumed.win(.cancelled));
    try std.testing.expectEqual(error.SystemResumed, resumed.finish().?);

    var ordinary = ConnectedRequestWatch.init(.{});
    try std.testing.expect(ordinary.finish() == null);
    try std.testing.expect(!ordinary.win(.cancelled));

    var stalled = ConnectedRequestWatch.init(.{});
    try std.testing.expect(stalled.win(.stream_stalled));
    try std.testing.expectEqual(error.OpenAICodexStreamStalled, stalled.finish().?);
    try std.testing.expect(!stalled.win(.cancelled));
}

test "connected request watch disarms timeout at response head" {
    var watch = ConnectedRequestWatch.init(.{ .timeout_ms = 1 });
    try std.testing.expect(watch.arm_response_head() == null);
    try std.testing.expect(watch.commit_response_head() == null);
    try std.testing.expect(!watch.win_response_head_timeout());
    try std.testing.expect(watch.finish() == null);
}

pub fn isLoopbackHttpUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") or
        uri.user != null or
        uri.password != null or
        uri.port == null)
    {
        return false;
    }

    const host_component = uri.host orelse return false;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return false;
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]");
}
