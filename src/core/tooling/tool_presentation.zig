const std = @import("std");
const builtin = @import("builtin");
const command_policy = @import("command_policy.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_args = @import("tool_args.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_ui_projection = @import("../terminal/ui_projection.zig");
const background_sessions = @import("../terminal/background_sessions.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const max_run_command_activity_bytes = 120;
const max_run_command_activity_source_bytes = max_run_command_activity_bytes * max_run_command_activity_bytes;

pub const ToolActionInput = struct {
    tool_registry: tool_dispatch.Registry,
    call: ToolCall,
    workspace_root: []const u8 = "",
    display_target: ?[]const u8 = null,
    is_available_dynamic_mcp_tool: bool = false,
    completed: bool = false,
};

pub const RunCommandActivity = struct {
    detail: []const u8,
    compatibility_tool: ?*const tool_dispatch.Tool,
};

/// Typed terminal state for one subagent transcript row. Active and
/// completed rows derive from the typed lifecycle state; failed rows derive
/// from the typed execution status and interrupted rows from the typed
/// cancellation signal. Display labels never participate.
pub const SubagentActionState = enum {
    active,
    completed,
    failed,
    interrupted,
};

pub const SubagentAction = struct {
    label: []u8,
    detail: []u8,

    pub fn deinit(self: SubagentAction, alloc: Allocator) void {
        alloc.free(self.label);
        alloc.free(self.detail);
    }
};

/// Projects one subagent transcript row from the typed request arguments and
/// the typed terminal state. Returns null unless the call targets the
/// subagent tool with a valid run/message request; callers keep their generic
/// row then. Full requests and replies stay in the tool details. The caller
/// owns the returned label and detail.
pub fn subagentAction(
    alloc: Allocator,
    call: ToolCall,
    state: SubagentActionState,
) Allocator.Error!?SubagentAction {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const outer = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const args = if (outer.get("request")) |request| switch (request) {
        .object => |object| object,
        else => return null,
    } else outer;
    const action = tool_args.optionalStringArg(args, "action") orelse return null;
    const named = std.mem.eql(u8, action, "message");
    if (!named and !std.mem.eql(u8, action, "run")) return null;
    const raw_name = if (named) tool_args.optionalStringArg(args, "agent") orelse return null else "Subagent";
    const raw_preview = tool_args.optionalStringArg(args, if (named) "message" else "task") orelse return null;
    const name = try text_utils.encodeTerminalSafe(scratch, raw_name, 64);
    const preview = try subagentPreview(scratch, raw_preview);
    const label = switch (state) {
        .active => try std.fmt.allocPrint(alloc, "{s} working", .{name.bytes}),
        .completed => try std.fmt.allocPrint(alloc, "{s} {s}", .{ name.bytes, if (named) "replied" else "finished" }),
        .failed => try std.fmt.allocPrint(alloc, "{s} failed", .{name.bytes}),
        .interrupted => try std.fmt.allocPrint(alloc, "{s} interrupted", .{name.bytes}),
    };
    errdefer alloc.free(label);
    const detail = if (preview.len == 0)
        try alloc.dupe(u8, "")
    else
        try std.fmt.allocPrint(alloc, "· {s}", .{preview});
    return .{ .label = label, .detail = detail };
}

fn subagentPreview(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var buffer: [124]u8 = undefined;
    var len: usize = 0;
    var pending_space = false;
    // Bound scanning even when a large request contains only whitespace.
    const source = raw[0..text_utils.utf8BackwardBoundary(raw, @min(raw.len, 16 * 1024))];
    for (source) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            pending_space = len > 0;
            continue;
        }
        if (pending_space) {
            buffer[len] = ' ';
            len += 1;
            pending_space = false;
        }
        if (len == buffer.len) break;
        buffer[len] = byte;
        len += 1;
        if (len == buffer.len) break;
    }
    const encoded = try text_utils.encodeTerminalSafe(alloc, buffer[0..len], 120);
    return encoded.bytes;
}

/// The caller owns the returned styled transcript row.
pub fn formatSubagentStatusLine(alloc: Allocator, action: SubagentAction) ![]u8 {
    return std.fmt.allocPrint(alloc, "● {s}\x1b[0m \x1b[38;5;245m{s}\x1b[0m", .{ action.label, action.detail });
}

/// Projects one styled subagent transcript row, or null for other tools.
/// Callers use this instead of repeating the project-and-style sequence.
/// The caller owns the returned row.
pub fn subagentStatusLine(alloc: Allocator, call: ToolCall, state: SubagentActionState) Allocator.Error!?[]u8 {
    const action = try subagentAction(alloc, call, state) orelse return null;
    defer action.deinit(alloc);
    return try formatSubagentStatusLine(alloc, action);
}

/// The caller owns the returned plain subagent row.
fn formatSubagentPlainAction(alloc: Allocator, call: ToolCall, state: SubagentActionState) Allocator.Error!?[]u8 {
    const action = try subagentAction(alloc, call, state) orelse return null;
    defer action.deinit(alloc);
    return try std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ action.label, if (action.detail.len == 0) "" else " ", action.detail });
}

test "subagent rows project request identity state and bounded safe previews" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { args: []const u8, state: SubagentActionState, label: []const u8, detail: []const u8 }{
        .{ .args = "{\"request\":{\"action\":\"run\",\"task\":\" Check\\n cancellation\\tcleanup \"}}", .state = .active, .label = "Subagent working", .detail = "· Check cancellation cleanup" },
        .{ .args = "{\"action\":\"run\",\"task\":\"Check cleanup\"}", .state = .completed, .label = "Subagent finished", .detail = "· Check cleanup" },
        .{ .args = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check replay\",\"instructions\":\"Never display this\"}}", .state = .completed, .label = "reviewer replied", .detail = "· Check replay" },
        .{ .args = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check again\"}", .state = .active, .label = "reviewer working", .detail = "· Check again" },
        .{ .args = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check again\"}", .state = .failed, .label = "reviewer failed", .detail = "· Check again" },
        .{ .args = "{\"action\":\"run\",\"task\":\"Check again\"}", .state = .interrupted, .label = "Subagent interrupted", .detail = "· Check again" },
    };
    for (cases) |case| {
        const action = (try subagentAction(alloc, .{ .id = "child", .name = "subagent", .arguments_json = case.args }, case.state)).?;
        defer action.deinit(alloc);
        try std.testing.expectEqualStrings(case.label, action.label);
        try std.testing.expectEqualStrings(case.detail, action.detail);
    }
    for ([_][]const u8{ "{", "[]", "{\"request\":null}", "{\"action\":\"inspect\"}", "{\"action\":\"message\",\"message\":\"hello\"}" }) |args| {
        try std.testing.expectEqual(@as(?SubagentAction, null), try subagentAction(alloc, .{ .id = "child", .name = "subagent", .arguments_json = args }, .active));
    }
    try std.testing.expectEqual(@as(?SubagentAction, null), try subagentAction(alloc, .{ .id = "other", .name = "read_file", .arguments_json = "{\"path\":\"x\"}" }, .active));
    const unsafe = (try subagentAction(alloc, .{ .id = "child", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"a\\u001b[2J\",\"message\":\"Check 日本語\\u001b[31m\"}" }, .active)).?;
    defer unsafe.deinit(alloc);
    try std.testing.expect(text_utils.isTerminalSafe(unsafe.label));
    try std.testing.expect(text_utils.isTerminalSafe(unsafe.detail));
    try std.testing.expect(std.mem.find(u8, unsafe.detail, "日本語") != null);
    const long = try subagentPreview(alloc, "日本語" ** 100);
    defer alloc.free(long);
    try std.testing.expect(long.len <= 120);
    try std.testing.expect(text_utils.isTerminalSafe(long));
    try std.testing.expect(std.mem.endsWith(u8, long, "..."));
}

test "subagent plain and styled rows share one projection" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{ .id = "child", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check replay\"}}" };
    const plain = (try formatSubagentPlainAction(alloc, call, .completed)).?;
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("reviewer replied · Check replay", plain);

    const action = (try subagentAction(alloc, call, .completed)).?;
    defer action.deinit(alloc);
    const styled = try formatSubagentStatusLine(alloc, action);
    defer alloc.free(styled);
    try std.testing.expectEqualStrings("● reviewer replied\x1b[0m \x1b[38;5;245m· Check replay\x1b[0m", styled);
}

test "plain subagent rows thread the completed state" {
    // cli_ask.describeToolActionCompleted routes completed rows through
    // formatPlainAction: a finished subagent renders finished/replied,
    // not working.
    const alloc = std.testing.allocator;
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.subagent} };
    const call: ToolCall = .{ .id = "child", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check replay\"}}" };
    const active = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = call });
    defer alloc.free(active);
    try std.testing.expectEqualStrings("reviewer working · Check replay", active);
    const completed = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = call, .completed = true });
    defer alloc.free(completed);
    try std.testing.expectEqualStrings("reviewer replied · Check replay", completed);
    const one_off: ToolCall = .{ .id = "run", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"run\",\"task\":\"Check cleanup\"}}" };
    const one_off_completed = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = one_off, .completed = true });
    defer alloc.free(one_off_completed);
    try std.testing.expectEqualStrings("Subagent finished · Check cleanup", one_off_completed);
}

pub fn isProviderSearchAlias(name: []const u8) bool {
    return std.mem.eql(u8, name, "exa_search") or
        std.mem.eql(u8, name, "perplexity_search") or
        std.mem.eql(u8, name, "parallel_search");
}

fn projectRunCommandActivitySource(
    command: []const u8,
    workspace_root_input: []const u8,
    storage: *[max_run_command_activity_bytes + 1]u8,
) []const u8 {
    const display_command = stripNoopCurrentDirectoryPrefix(command);
    var workspace_root_end = workspace_root_input.len;
    while (workspace_root_end > 1 and workspace_root_input[workspace_root_end - 1] == '/') {
        workspace_root_end -= 1;
    }
    const workspace_root = workspace_root_input[0..workspace_root_end];
    const can_abbreviate_workspace = workspace_root.len > 1 and workspace_root[0] == '/';
    const source_limit = @min(display_command.len, max_run_command_activity_source_bytes);
    var source_index: usize = 0;
    var projected_len: usize = 0;
    var line_boundary_pending = false;

    while (source_index < source_limit) {
        const byte = display_command[source_index];
        if (byte == '\r' or byte == '\n') {
            line_boundary_pending = true;
            source_index += 1;
            continue;
        }
        if (line_boundary_pending and (byte == ' ' or byte == '\t')) {
            source_index += 1;
            continue;
        }
        if (line_boundary_pending) {
            line_boundary_pending = false;
            if (projected_len > 0) {
                storage[projected_len] = ' ';
                projected_len += 1;
                if (projected_len == storage.len) break;
            }
        }

        if (can_abbreviate_workspace and
            workspace_root.len <= source_limit - source_index and
            workspaceRootMatchesAt(display_command, workspace_root, source_index))
        {
            storage[projected_len] = '.';
            projected_len += 1;
            if (projected_len == storage.len) break;
            source_index += workspace_root.len;
            continue;
        }

        storage[projected_len] = byte;
        projected_len += 1;
        if (projected_len == storage.len) break;
        source_index += 1;
    }

    return storage[0..projected_len];
}

fn stripNoopCurrentDirectoryPrefix(command: []const u8) []const u8 {
    const prefix = "cd . &&";
    if (!std.mem.startsWith(u8, command, prefix)) return command;
    if (command.len == prefix.len or !std.ascii.isWhitespace(command[prefix.len])) return command;

    const remainder = std.mem.trimStart(u8, command[prefix.len..], " \t\r\n");
    return if (remainder.len > 0) remainder else command;
}

fn workspaceRootMatchesAt(command: []const u8, workspace_root: []const u8, index: usize) bool {
    if (!std.mem.startsWith(u8, command[index..], workspace_root)) return false;
    if (index > 0 and isPathTokenByte(command[index - 1])) return false;

    const next_index = index + workspace_root.len;
    if (next_index == command.len) return true;
    return command[next_index] == '/' or !isPathTokenByte(command[next_index]);
}

fn isPathTokenByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or switch (byte) {
        '/', '-', '.', '_', '~' => true,
        else => false,
    };
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatRunCommandPermissionLabel(
    alloc: Allocator,
    command: []const u8,
) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const encoded = try text_utils.encodeTerminalSafe(
        scratch,
        command,
        max_run_command_activity_bytes,
    );
    const suffix = try commandApprovalLabelSuffix(scratch, "shell", command);
    return std.fmt.allocPrint(alloc, "shell.run {s}{s}", .{ encoded.bytes, suffix });
}

pub fn isAdvertisedDynamicMcpName(registry: tool_dispatch.Registry, name: []const u8, advertised: []const []const u8) bool {
    if (registry.lookup(name) != null) return false;
    for (advertised) |advertised_name| {
        if (std.mem.eql(u8, advertised_name, name)) return true;
    }
    return false;
}

/// The caller owns `detail` and must free it with `alloc`.
pub fn formatRunCommandActivity(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
) !?RunCommandActivity {
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch return null;
    if (!isCapturedCommandCall(registry, call, args)) return null;
    const command = tool_args.optionalStringArg(args, "command") orelse return null;
    var projected_storage: [max_run_command_activity_bytes + 1]u8 = undefined;
    const projected = projectRunCommandActivitySource(command, workspace_root, &projected_storage);
    const encoded = try text_utils.encodeTerminalSafe(scratch, projected, max_run_command_activity_bytes);
    return .{
        .detail = try alloc.dupe(u8, encoded.bytes),
        .compatibility_tool = if (try tool_dispatch.matchRunCommandCompatibility(registry, command)) |matched| matched.tool else null,
    };
}

/// The caller owns the returned allocation and must free it with `alloc`.
fn resolveTerminalDisplayTargetFromRows(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
    rows: []const terminal_ui_projection.Row,
) !?[]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const session_id = terminalDisplayTargetSessionId(
        scratch_state.allocator(),
        registry,
        call,
    ) orelse return null;
    return @as(?[]const u8, try resolveTerminalSessionTargetFromRows(
        alloc,
        workspace_root,
        session_id,
        rows,
    ));
}

pub fn terminalDisplayTargetSessionId(
    scratch: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) ?[]const u8 {
    const spec = registry.lookup(call.name) orelse return null;
    if (spec.executor_kind != .terminal) return null;
    const args = tool_args.parseToolArgsObject(
        scratch,
        call.arguments_json,
    ) catch return null;
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (presentation.label_arg_kind != .session_id) return null;
    return tool_args.optionalStringArg(args, "session_id");
}

/// The caller owns the returned allocation and must free it with `alloc`.
fn resolveTerminalSessionTargetFromRows(
    alloc: Allocator,
    workspace_root: []const u8,
    session_id: []const u8,
    rows: []const terminal_ui_projection.Row,
) ![]const u8 {
    if (commandLabelForSession(rows, session_id)) |label| {
        return try formatTerminalDisplayTarget(
            alloc,
            workspace_root,
            label,
        );
    }

    var encoded = try text_utils.encodeTerminalSafe(
        alloc,
        session_id,
        max_run_command_activity_bytes - "session ".len,
    );
    defer encoded.deinit(alloc);
    return try std.fmt.allocPrint(alloc, "session {s}", .{encoded.bytes});
}

fn commandLabelForSession(
    rows: []const terminal_ui_projection.Row,
    session_id: []const u8,
) ?[]const u8 {
    for (rows) |row| {
        if (!std.mem.eql(u8, row.session_id, session_id)) continue;
        if (row.label.len == 0 or std.mem.eql(u8, row.label, session_id)) return null;
        return row.label;
    }
    return null;
}

/// Snapshot-only display target for a terminal-session call. Reads the
/// in-memory projection when a client is provided (mutex plus copy, no IPC)
/// and otherwise formats `session <id>` from the arguments. Never indexes an
/// owned TTY or syncs with the host.
/// The caller owns the returned allocation and must free it with `alloc`.
pub fn resolveTerminalDisplayTargetFromProjection(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    terminal_client: ?*terminal_client_runtime.Runtime,
    call: ToolCall,
) !?[]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer scratch_state.deinit();
    const session_id = terminalDisplayTargetSessionId(
        scratch_state.allocator(),
        registry,
        call,
    ) orelse return null;

    var snapshot_storage: ?terminal_ui_projection.Snapshot = null;
    defer if (snapshot_storage) |*snapshot| snapshot.deinit();
    if (terminal_client) |runtime| {
        snapshot_storage = try runtime.terminalProjection(std.heap.c_allocator);
    }
    const rows = if (snapshot_storage) |snapshot| snapshot.rows else &.{};
    return @as(?[]const u8, try resolveTerminalSessionTargetFromRows(
        alloc,
        workspace_root,
        session_id,
        rows,
    ));
}

fn shouldIndexOwnedTty(
    terminal_client: ?*terminal_client_runtime.Runtime,
    session_id: []const u8,
    rows: []const terminal_ui_projection.Row,
) bool {
    if (commandLabelForSession(rows, session_id) != null) return false;
    if (terminal_client) |runtime| {
        if (runtime.unresolvedDisplayTargetContains(session_id)) return false;
    }
    return true;
}

/// The caller owns the returned allocation and must free it with `alloc`.
/// A resumed TTY is indexed only when the projection does not already hold
/// its launch command. An id that still does not resolve is not indexed again.
pub fn resolveTerminalDisplayTarget(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    terminal_client: ?*terminal_client_runtime.Runtime,
    call: ToolCall,
    managed_executions: ?*managed_execution.Runtime,
    session_ctx: background_sessions.SessionContext,
) !?[]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer scratch_state.deinit();
    const session_id = terminalDisplayTargetSessionId(
        scratch_state.allocator(),
        registry,
        call,
    ) orelse return null;

    var snapshot_storage: ?terminal_ui_projection.Snapshot = null;
    defer if (snapshot_storage) |*snapshot| snapshot.deinit();
    if (terminal_client) |runtime| {
        snapshot_storage = try runtime.terminalProjection(std.heap.c_allocator);
    }
    const initial_rows = if (snapshot_storage) |snapshot| snapshot.rows else &.{};

    if (managed_executions) |runtime| {
        if (shouldIndexOwnedTty(terminal_client, session_id, initial_rows)) {
            if (comptime builtin.is_test) TestOwnedTtyIndexCalls.count += 1;
            if (background_sessions.ensureOwnedTtyIndexed(
                session_ctx,
                runtime,
                session_id,
            )) |_| {
                if (terminal_client) |client_runtime| {
                    const refreshed = try client_runtime.terminalProjection(std.heap.c_allocator);
                    if (snapshot_storage) |*snapshot| snapshot.deinit();
                    snapshot_storage = refreshed;
                }
                const rows = if (snapshot_storage) |snapshot| snapshot.rows else &.{};
                if (commandLabelForSession(rows, session_id) == null) {
                    if (terminal_client) |client_runtime| {
                        client_runtime.rememberUnresolvedDisplayTarget(session_id);
                    }
                }
            } else |err| {
                debug_trace.logf(
                    "tool_presentation",
                    "owned session index failed session={s} err={s}",
                    .{ session_id, @errorName(err) },
                );
            }
        }
    }

    const rows = if (snapshot_storage) |snapshot| snapshot.rows else &.{};
    return @as(?[]const u8, try resolveTerminalSessionTargetFromRows(
        alloc,
        workspace_root,
        session_id,
        rows,
    ));
}

/// The caller owns the returned allocation and must free it with `alloc`.
fn formatTerminalDisplayTarget(
    alloc: Allocator,
    workspace_root: []const u8,
    raw: []const u8,
) ![]u8 {
    var projected_storage: [max_run_command_activity_bytes + 1]u8 = undefined;
    const projected = projectRunCommandActivitySource(
        raw,
        workspace_root,
        &projected_storage,
    );
    const encoded = try text_utils.encodeTerminalSafe(
        alloc,
        projected,
        max_run_command_activity_bytes,
    );
    return encoded.bytes;
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatPlainAction(alloc: Allocator, input: ToolActionInput) ![]const u8 {
    const call = input.call;
    if (try formatSubagentPlainAction(alloc, call, if (input.completed) .completed else .active)) |line| return line;
    if (file_mutation_contract.isToolName(call.name)) {
        const spec = input.tool_registry.lookup(call.name) orelse
            return std.fmt.allocPrint(alloc, "Working: {s}", .{call.name});
        return std.fmt.allocPrint(
            alloc,
            "{s} {s}",
            .{ spec.action_label, input.display_target orelse spec.label_arg_default },
        );
    }

    if (try formatRunCommandActivity(alloc, input.tool_registry, input.workspace_root, call)) |activity| {
        defer alloc.free(activity.detail);
        const action_label = if (activity.compatibility_tool) |tool| tool.action_label else "Running";
        return std.fmt.allocPrint(alloc, "{s} {s}", .{ action_label, activity.detail });
    }

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const spec = input.tool_registry.lookup(call.name) orelse {
        if (isProviderSearchAlias(call.name)) {
            const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch {
                return std.fmt.allocPrint(alloc, "Searching web", .{});
            };
            return std.fmt.allocPrint(alloc, "Searching {s}", .{try formatWebSearchActionDetail(scratch, args)});
        }
        if (input.is_available_dynamic_mcp_tool) return std.fmt.allocPrint(alloc, "MCP: {s}", .{call.name});
        return std.fmt.allocPrint(alloc, "Working: {s}", .{call.name});
    };
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch {
        return std.fmt.allocPrint(alloc, "Working: {s}", .{call.name});
    };

    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (spec.executor_kind == .web_search) {
        return std.fmt.allocPrint(alloc, "{s} {s}", .{ presentation.action_label, try formatWebSearchActionDetail(scratch, args) });
    }
    const value = input.display_target orelse
        tool_dispatch.presentationLabelValue(presentation, args) orelse
        presentation.label_arg_default;
    return std.fmt.allocPrint(alloc, "{s} {s}", .{ presentation.action_label, value });
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatPermissionLabel(alloc: Allocator, registry: tool_dispatch.Registry, call: ToolCall) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    if (try runCommandCompatibilitySource(scratch, registry, call)) |source| {
        return std.fmt.allocPrint(alloc, "{s} {s}", .{ source.tool.name, source.command });
    }
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch {
        return try alloc.dupe(u8, call.name);
    };
    if (isCapturedCommandCall(registry, call, args)) {
        const command = tool_args.optionalStringArg(args, "command") orelse
            return try alloc.dupe(u8, call.name);
        return formatRunCommandPermissionLabel(alloc, command);
    }
    const spec = registry.lookup(call.name) orelse return try alloc.dupe(u8, call.name);
    if (file_mutation_contract.isToolName(call.name)) {
        return std.fmt.allocPrint(
            alloc,
            "{s} {s}",
            .{ call.name, spec.label_arg_default },
        );
    }
    const value = tool_dispatch.toolLabelValue(spec.*, args) orelse return try alloc.dupe(u8, call.name);

    if (spec.label_arg_kind == .command) {
        const suffix = try commandApprovalLabelSuffix(scratch, call.name, value);
        if (tool_args.optionalStringArg(args, "cwd")) |cwd| {
            return std.fmt.allocPrint(alloc, "{s} {s} @ {s}{s}", .{ call.name, value, cwd, suffix });
        }
        return std.fmt.allocPrint(alloc, "{s} {s}{s}", .{ call.name, value, suffix });
    }

    return std.fmt.allocPrint(alloc, "{s} {s}", .{ call.name, value });
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatWebSearchActionDetail(alloc: Allocator, args: std.json.ObjectMap) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var label_buf: [160]u8 = undefined;
    const query = tool_args.optionalStringArg(args, "query") orelse "web";
    try out.writer.writeAll(text_utils.clippedLabel(&label_buf, query, 120));
    try appendWebSearchDomains(&out.writer, "allowed", args.get("allowed_domains"));
    try appendWebSearchDomains(&out.writer, "blocked", args.get("blocked_domains"));
    return try out.toOwnedSlice();
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatWebSearchProgressPlain(alloc: Allocator, progress: types.WebSearchProgress) ![]u8 {
    var query_buf: [160]u8 = undefined;
    return switch (progress) {
        .query_started => |query| std.fmt.allocPrint(
            alloc,
            "Searching {s}",
            .{text_utils.clippedLabel(&query_buf, query, 120)},
        ),
        .results_received => |entry| std.fmt.allocPrint(
            alloc,
            "Found {d} result{s} for {s}",
            .{ entry.result_count, if (entry.result_count == 1) "" else "s", text_utils.clippedLabel(&query_buf, entry.query, 120) },
        ),
    };
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatWebFetchProgressPlain(alloc: Allocator, progress: types.WebFetchProgress) ![]u8 {
    var url_buf: [types.WebFetchCompletion.max_url_len]u8 = undefined;
    return switch (progress) {
        .fetching => |url| std.fmt.allocPrint(alloc, "Fetching {s}", .{text_utils.clippedLabel(&url_buf, url, 96)}),
        .converting => |url| std.fmt.allocPrint(alloc, "Converting {s}", .{text_utils.clippedLabel(&url_buf, url, 96)}),
    };
}

fn appendWebSearchDomains(writer: *std.Io.Writer, label: []const u8, value: ?std.json.Value) !void {
    const array = value orelse return;
    if (array != .array or array.array.items.len == 0) return;
    try writer.print(" | {s}: ", .{label});
    var domain_buf: [64]u8 = undefined;
    const shown = @min(array.array.items.len, 3);
    for (array.array.items[0..shown], 0..) |item, index| {
        if (index > 0) try writer.writeAll(", ");
        if (item != .string) {
            try writer.writeAll("?");
            continue;
        }
        try writer.writeAll(text_utils.clippedLabel(&domain_buf, item.string, 48));
    }
    if (array.array.items.len > shown) try writer.print(" +{d}", .{array.array.items.len - shown});
}

fn commandApprovalLabelSuffix(alloc: Allocator, tool_name: []const u8, command: []const u8) ![]const u8 {
    if (!std.mem.eql(u8, tool_name, "run_command") and
        !std.mem.eql(u8, tool_name, "terminal") and
        !std.mem.eql(u8, tool_name, "shell")) return "";
    const risk = command_policy.command_risk_note_for(command);
    const safer = command_policy.command_safer_alternative_for(command);
    if (risk == null and safer == null) return "";
    const risk_text = if (risk) |note| stripNotePrefix(note) else null;
    if (risk_text) |note| {
        if (safer) |alternative| {
            return std.fmt.allocPrint(alloc, " (risk: {s}; {s})", .{ note, alternative });
        }
        return std.fmt.allocPrint(alloc, " (risk: {s})", .{note});
    }
    if (safer) |alternative| {
        return std.fmt.allocPrint(alloc, " ({s})", .{alternative});
    }
    return "";
}

fn stripNotePrefix(note: []const u8) []const u8 {
    const prefix = "note: ";
    if (std.mem.startsWith(u8, note, prefix)) return note[prefix.len..];
    return note;
}

const RunCommandCompatibilitySource = struct {
    tool: *const tool_dispatch.Tool,
    command: []const u8,
};

fn runCommandCompatibilitySource(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !?RunCommandCompatibilitySource {
    const args = tool_args.parseToolArgsObject(alloc, call.arguments_json) catch return null;
    if (!isCapturedCommandCall(registry, call, args)) return null;
    const command = tool_args.optionalStringArg(args, "command") orelse return null;
    const matched = (try tool_dispatch.matchRunCommandCompatibility(registry, command)) orelse return null;
    return .{ .tool = matched.tool, .command = command };
}

fn isCapturedCommandCall(
    registry: tool_dispatch.Registry,
    call: ToolCall,
    args: std.json.ObjectMap,
) bool {
    // Historical sessions retain their original tool name. Presentation may
    // interpret those records, but execution remains unavailable because the
    // registry no longer contains a `run_command` tool.
    if (std.mem.eql(u8, call.name, "run_command")) return true;
    const tool = registry.lookup(call.name) orelse return false;
    if (tool.executor_kind == .run_command) return true;
    const expected = tool.captured_command_action orelse return false;
    const action = tool_args.optionalStringArg(args, "action") orelse return false;
    return std.mem.eql(u8, action, expected);
}

fn matchesTestSkillInstall(command: []const u8) bool {
    return std.mem.startsWith(u8, command, "npx skills add ");
}

fn executeTestSkillInstall(
    ctx: tool_dispatch.DispatchContext,
    _: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .success = try ctx.allocator.dupe(u8, "installed") };
}

const test_install_skill = blk: {
    var tool = test_builtin_tools.skill;
    tool.name = "install_skill";
    tool.model_schema.name = "install_skill";
    tool.executor_kind = .install_skill;
    tool.activity_kind = .write;
    tool.requires_approval = true;
    tool.action_label = "Installing skill";
    tool.completed_action_label = "Installed skill";
    tool.label_arg_kind = .source;
    tool.label_arg_default = "skill";
    tool.run_command_compatibility = .{
        .matches = matchesTestSkillInstall,
        .execute = executeTestSkillInstall,
    };
    break :blk tool;
};

const test_web_search = blk: {
    var tool = test_builtin_tools.read_file;
    tool.name = "web_search";
    tool.model_schema.name = "web_search";
    tool.executor_kind = .web_search;
    tool.action_label = "Searching";
    tool.completed_action_label = "Searched";
    tool.label_arg_kind = .query;
    tool.label_arg_default = "web";
    break :blk tool;
};

const test_tools = [_]tool_dispatch.Tool{
    test_builtin_tools.read_file,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
    test_web_search,
    test_builtin_tools.shell,
    test_builtin_tools.skill,
    test_install_skill,
    test_builtin_tools.ask_user_question,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };
const custom_presentation_tool = blk: {
    var tool = test_builtin_tools.read_file;
    tool.name = "custom_presentation";
    tool.action_label = "Inspecting";
    tool.label_arg_kind = .name;
    tool.label_arg_default = "custom fallback";
    break :blk tool;
};
const custom_presentation_registry = tool_dispatch.Registry{ .tools = &.{custom_presentation_tool} };

test "tool presentation formats dynamic MCP availability distinctly" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{
        .id = "dynamic",
        .name = "mcp_lookup",
        .arguments_json = "{}",
    };

    const available = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = call,
        .is_available_dynamic_mcp_tool = true,
    });
    defer alloc.free(available);
    try std.testing.expectEqualStrings("MCP: mcp_lookup", available);

    const unavailable = try formatPlainAction(alloc, .{ .tool_registry = test_tool_registry, .call = call });
    defer alloc.free(unavailable);
    try std.testing.expectEqualStrings("Working: mcp_lookup", unavailable);
}

test "tool presentation reads labels from the supplied registry" {
    const alloc = std.testing.allocator;
    const label = try formatPlainAction(alloc, .{
        .tool_registry = custom_presentation_registry,
        .call = .{
            .id = "custom",
            .name = "custom_presentation",
            .arguments_json = "{\"name\":\"registry metadata\"}",
        },
    });
    defer alloc.free(label);

    try std.testing.expectEqualStrings("Inspecting registry metadata", label);
}

test "tool presentation formats plain web progress variants" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        text: []const u8,
        progress: union(enum) {
            search: types.WebSearchProgress,
            fetch: types.WebFetchProgress,
        },
    }{
        .{ .text = "Searching current Zig release", .progress = .{ .search = .{ .query_started = "current Zig release" } } },
        .{ .text = "Found 1 result for current Zig release", .progress = .{ .search = .{ .results_received = .{ .query = "current Zig release", .result_count = 1 } } } },
        .{ .text = "Fetching https://ziglang.org", .progress = .{ .fetch = .{ .fetching = "https://ziglang.org" } } },
        .{ .text = "Converting https://ziglang.org", .progress = .{ .fetch = .{ .converting = "https://ziglang.org" } } },
    };

    for (cases) |case| {
        const text = switch (case.progress) {
            .search => |progress| try formatWebSearchProgressPlain(alloc, progress),
            .fetch => |progress| try formatWebFetchProgressPlain(alloc, progress),
        };
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.text, text);
    }
}

test "run command presentation resolves registered compatibility" {
    const alloc = std.testing.allocator;
    const call = ToolCall{
        .id = "install",
        .name = "run_command",
        .arguments_json = "{\"command\":\"npx skills add vercel-labs/agent-skills -g -y\"}",
    };
    const activity = (try formatRunCommandActivity(alloc, test_tool_registry, "", call)) orelse
        return error.TestExpectedEqual;
    defer alloc.free(activity.detail);

    const compatibility_tool = activity.compatibility_tool orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("install_skill", compatibility_tool.name);

    const action = try formatPlainAction(alloc, .{ .tool_registry = test_tool_registry, .call = call });
    defer alloc.free(action);
    try std.testing.expectEqualStrings("Installing skill npx skills add vercel-labs/agent-skills -g -y", action);

    const permission = try formatPermissionLabel(alloc, test_tool_registry, call);
    defer alloc.free(permission);
    try std.testing.expectEqualStrings("install_skill npx skills add vercel-labs/agent-skills -g -y", permission);
}

test "run command activity projects line boundaries without changing other bytes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        arguments_json: []const u8,
        expected: []const u8,
    }{
        .{
            .arguments_json = "{\"command\":\"cat <<'EOF'\\nline one\\nEOF\"}",
            .expected = "cat <<'EOF' line one EOF",
        },
        .{
            .arguments_json = "{\"command\":\"\\r\\n\\tprintf first\\r\\n    printf  second\\r\\t\\n\"}",
            .expected = "printf first printf  second",
        },
        .{
            .arguments_json = "{\"command\":\"printf  'literal \\\\x0a'\"}",
            .expected = "printf  'literal \\x0a'",
        },
        .{
            .arguments_json = "{\"command\":\"printf \\u0007\"}",
            .expected = "printf \\x07",
        },
    };

    for (cases) |case| {
        const activity = (try formatRunCommandActivity(alloc, test_tool_registry, "", .{
            .id = "projected_command",
            .name = "run_command",
            .arguments_json = case.arguments_json,
        })) orelse return error.TestExpectedEqual;
        defer alloc.free(activity.detail);

        try std.testing.expectEqualStrings(case.expected, activity.detail);
    }
}

test "run command activity abbreviates only active workspace paths" {
    const alloc = std.testing.allocator;
    const workspace_root = "/Users/example/workspace";
    const cases = [_]struct {
        arguments_json: []const u8,
        expected: []const u8,
    }{
        .{
            .arguments_json = "{\"command\":\"cd /Users/example/workspace/packages/cli && pwd\"}",
            .expected = "cd ./packages/cli && pwd",
        },
        .{
            .arguments_json = "{\"command\":\"printf '/Users/example/workspace'\"}",
            .expected = "printf '.'",
        },
        .{
            .arguments_json = "{\"command\":\"printf \\\"/Users/example/workspace/src/main.zig\\\"\"}",
            .expected = "printf \"./src/main.zig\"",
        },
        .{
            .arguments_json = "{\"command\":\"printf /Users/example/workspace /Users/example/workspace/src\"}",
            .expected = "printf . ./src",
        },
        .{
            .arguments_json = "{\"command\":\"cd /Users/example/workspace-other && pwd\"}",
            .expected = "cd /Users/example/workspace-other && pwd",
        },
        .{
            .arguments_json = "{\"command\":\"cd /Users/example/other && pwd\"}",
            .expected = "cd /Users/example/other && pwd",
        },
        .{
            .arguments_json = "{\"command\":\"cd /prefix/Users/example/workspace && pwd\"}",
            .expected = "cd /prefix/Users/example/workspace && pwd",
        },
    };

    for (cases) |case| {
        const call: ToolCall = .{
            .id = "workspace_command",
            .name = "run_command",
            .arguments_json = case.arguments_json,
        };
        const activity = (try formatRunCommandActivity(
            alloc,
            test_tool_registry,
            workspace_root ++ "/",
            call,
        )) orelse return error.TestExpectedEqual;
        defer alloc.free(activity.detail);
        try std.testing.expectEqualStrings(case.expected, activity.detail);
    }

    const permission = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "raw_workspace_command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"cd /Users/example/workspace/packages/cli && pwd\"}",
    });
    defer alloc.free(permission);
    try std.testing.expectEqualStrings(
        "shell.run cd /Users/example/workspace/packages/cli && pwd",
        permission,
    );
}

test "run command activity hides only a leading no-op current directory prefix" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        command: []const u8,
        expected: []const u8,
    }{
        .{ .command = "cd . && zig build", .expected = "zig build" },
        .{ .command = "cd . &&\n  zig build test", .expected = "zig build test" },
        .{ .command = "cd ./packages && pwd", .expected = "cd ./packages && pwd" },
        .{ .command = "cd .. && pwd", .expected = "cd .. && pwd" },
        .{ .command = "cd . || pwd", .expected = "cd . || pwd" },
        .{ .command = "printf 'cd . && pwd'", .expected = "printf 'cd . && pwd'" },
        .{ .command = "cd . &&", .expected = "cd . &&" },
    };

    for (cases) |case| {
        const arguments_json = try std.fmt.allocPrint(alloc, "{{\"command\":{f}}}", .{std.json.fmt(case.command, .{})});
        defer alloc.free(arguments_json);
        const activity = (try formatRunCommandActivity(alloc, test_tool_registry, "", .{
            .id = "current_directory_command",
            .name = "run_command",
            .arguments_json = arguments_json,
        })) orelse return error.TestExpectedEqual;
        defer alloc.free(activity.detail);

        try std.testing.expectEqualStrings(case.expected, activity.detail);
    }

    const permission = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "raw_current_directory_command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"cd . && zig build\"}",
    });
    defer alloc.free(permission);
    try std.testing.expectEqualStrings("shell.run cd . && zig build", permission);
}

test "tool presentation formats bounded web search action detail" {
    const alloc = std.testing.allocator;
    const label = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = .{
            .id = "call_search",
            .name = "web_search",
            .arguments_json = "{\"query\":\"current Zig release\",\"blocked_domains\":[\"spam.example\",\"ads.example\"]}",
        },
    });
    defer alloc.free(label);
    try std.testing.expectEqualStrings("Searching current Zig release | blocked: spam.example, ads.example", label);
}

test "tool presentation bounds a large multiline run command activity" {
    const alloc = std.testing.allocator;
    const arguments_json = "{\"command\":\"" ++ ("é\\r\\n" ** 20_000) ++ "\"}";
    const label = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = .{
            .id = "large_command",
            .name = "run_command",
            .arguments_json = arguments_json,
        },
    });
    defer alloc.free(label);

    try std.testing.expect(label.len <= 128);
    try std.testing.expect(std.mem.findScalar(u8, label, '\r') == null);
    try std.testing.expect(std.mem.findScalar(u8, label, '\n') == null);
    try std.testing.expect(std.mem.find(u8, label, "\\x0a") == null);
    try std.testing.expect(std.mem.find(u8, label, "\\x0d") == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(label));
    try std.testing.expect(std.mem.endsWith(u8, label, "..."));
}

test "tool presentation formats permission labels" {
    const alloc = std.testing.allocator;
    const cwd = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"npm test\",\"cwd\":\"/tmp/fiber\"}",
    });
    defer alloc.free(cwd);
    try std.testing.expectEqualStrings("shell.run npm test", cwd);

    const risk = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "risk",
        .name = "run_command",
        .arguments_json = "{\"command\":\"git reset --hard\"}",
    });
    defer alloc.free(risk);
    try expectContains(risk, "risk: command may discard version-control state");
    try expectContains(risk, "safer: inspect git status first");
}

test "tool presentation preserves plain action fallbacks" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        call: ToolCall,
        expected: []const u8,
    }{
        .{ .call = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"src/main.zig\"}" }, .expected = "Reading src/main.zig" },
        .{ .call = .{ .id = "command", .name = "run_command", .arguments_json = "{\"command\":\"zig build\"}" }, .expected = "Running zig build" },
        .{ .call = .{ .id = "ask", .name = "ask_user_question", .arguments_json = "{}" }, .expected = "Asking " },
        .{ .call = .{ .id = "skill", .name = "skill", .arguments_json = "{\"name\":\"workflow\"}" }, .expected = "Loading skill workflow" },
        .{ .call = .{ .id = "skill-resource", .name = "skill", .arguments_json = "{\"name\":\"workflow\",\"resource\":\"references/contract-design.md\"}" }, .expected = "Reading skill resource references/contract-design.md" },
        .{ .call = .{ .id = "install", .name = "install_skill", .arguments_json = "{\"source\":\"vercel-labs/agent-skills\",\"skill\":\"workflow\"}" }, .expected = "Installing skill vercel-labs/agent-skills" },
        .{ .call = .{ .id = "unknown", .name = "unknown_tool", .arguments_json = "{}" }, .expected = "Working: unknown_tool" },
    };

    for (cases) |case| {
        const label = try formatPlainAction(alloc, .{ .tool_registry = test_tool_registry, .call = case.call });
        defer alloc.free(label);
        try std.testing.expectEqualStrings(case.expected, label);
    }
}

test "captured session display target is the launch command" {
    const alloc = std.testing.allocator;
    var projection: terminal_ui_projection.Store = .{};
    defer projection.deinit(alloc);
    try projection.recordLabel(alloc, "shell-captured", "printf CAPTURED_READY");
    const call = ToolCall{
        .id = "observe",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-captured\"}",
    };
    var snapshot = try projection.snapshot(alloc);
    defer snapshot.deinit();
    const target = (try resolveTerminalDisplayTargetFromRows(
        alloc,
        test_tool_registry,
        "/tmp/workspace",
        call,
        snapshot.rows,
    )) orelse return error.TestExpectedEqual;
    defer alloc.free(target);
    try std.testing.expectEqualStrings("printf CAPTURED_READY", target);
}

test "captured session display target survives a catalog refresh" {
    const alloc = std.testing.allocator;
    var projection: terminal_ui_projection.Store = .{};
    defer projection.deinit(alloc);
    try projection.recordLabel(alloc, "shell-resume", "printf TTY_RESUME_READY");
    try projection.observe(
        alloc,
        .{ .list = .{} },
        .{ .success = .{ .list = .{ .sessions = &.{
            terminal_contracts.SessionFacts{
                .session_id = "terminal-other",
                .lifecycle = .running,
                .attention = .{},
                .backend = .native,
                .output_cursor = .{ .segment = 1, .offset = 0 },
                .screen_recovery = .{ .unavailable = .missing },
            },
        } } } },
    );
    const call = ToolCall{
        .id = "stop",
        .name = "shell",
        .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-resume\"}",
    };
    var snapshot = try projection.snapshot(alloc);
    defer snapshot.deinit();
    const target = (try resolveTerminalDisplayTargetFromRows(
        alloc,
        test_tool_registry,
        "/tmp/workspace",
        call,
        snapshot.rows,
    )) orelse return error.TestExpectedEqual;
    defer alloc.free(target);
    try std.testing.expectEqualStrings("printf TTY_RESUME_READY", target);
}

test "terminal display target is call-local across a cold inspect projection update" {
    const alloc = std.testing.allocator;
    const session_id = "terminal-cold-session";
    const facts = terminal_contracts.SessionFacts{
        .session_id = session_id,
        .lifecycle = .running,
        .attention = .{},
        .backend = .native,
        .output_cursor = .{ .segment = 1, .offset = 0 },
        .screen_recovery = .{ .unavailable = .missing },
    };
    var projection: terminal_ui_projection.Store = .{};
    defer projection.deinit(alloc);
    try projection.observe(
        alloc,
        .{ .list = .{} },
        .{ .success = .{ .list = .{ .sessions = &.{facts} } } },
    );

    const inspect_call = ToolCall{
        .id = "interact",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"terminal-cold-session\"}",
    };
    var cold_snapshot = try projection.snapshot(alloc);
    const current_target = try resolveTerminalDisplayTargetFromRows(
        alloc,
        test_tool_registry,
        "/tmp/workspace",
        inspect_call,
        cold_snapshot.rows,
    ) orelse return error.TestExpectedEqual;
    cold_snapshot.deinit();
    defer alloc.free(current_target);
    try std.testing.expectEqualStrings("session terminal-cold-session", current_target);

    try projection.observe(
        alloc,
        .{ .inspect = .{ .session_id = session_id } },
        .{ .success = .{ .inspect = .{
            .session = facts,
            .shell = "/bin/zsh",
            .cwd = "/tmp/workspace",
            .command = "npm run dev",
        } } },
    );
    try std.testing.expectEqualStrings("session terminal-cold-session", current_target);

    var learned_snapshot = try projection.snapshot(alloc);
    defer learned_snapshot.deinit();
    const next_target = try resolveTerminalDisplayTargetFromRows(
        alloc,
        test_tool_registry,
        "/tmp/workspace",
        .{
            .id = "interact-next",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"terminal-cold-session\"}",
        },
        learned_snapshot.rows,
    ) orelse return error.TestExpectedEqual;
    defer alloc.free(next_target);
    try std.testing.expectEqualStrings("npm run dev", next_target);
}

test "tool presentation frees all formatted output with a normal allocator" {
    const alloc = std.testing.allocator;

    const search = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = .{
            .id = "search",
            .name = "web_search",
            .arguments_json = "{\"query\":\"current Zig release\",\"allowed_domains\":[\"ziglang.org\"]}",
        },
    });
    defer alloc.free(search);
    try std.testing.expectEqualStrings("Searching current Zig release | allowed: ziglang.org", search);

    const provider_search = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = .{
            .id = "provider_search",
            .name = "exa_search",
            .arguments_json = "{}",
            .provenance = .provider_executed,
        },
    });
    defer alloc.free(provider_search);
    try std.testing.expectEqualStrings("Searching web", provider_search);

    const command = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"git reset --hard\"}",
    });
    defer alloc.free(command);
    try expectContains(command, "risk: command may discard version-control state");

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"query\":\"current Zig release\",\"blocked_domains\":[\"spam.example\"]}", .{});
    defer parsed.deinit();
    const detail = try formatWebSearchActionDetail(alloc, parsed.value.object);
    defer alloc.free(detail);
    try std.testing.expectEqualStrings("current Zig release | blocked: spam.example", detail);
}

fn expectContains(text: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, text, needle) != null);
}

const TestOwnedTtyIndexCalls = if (builtin.is_test) struct {
    var count: usize = 0;
} else struct {};

fn resolveDisplayTargetForTest(
    alloc: Allocator,
    arguments_json: []const u8,
    terminal_client: ?*terminal_client_runtime.Runtime,
    managed_executions: *managed_execution.Runtime,
) ![]const u8 {
    const target = (try resolveTerminalDisplayTarget(
        alloc,
        test_tool_registry,
        "/tmp/workspace",
        terminal_client,
        .{
            .id = "observe",
            .name = "shell",
            .arguments_json = arguments_json,
        },
        managed_executions,
        .{ .alloc = alloc, .lifecycle_allocator = alloc },
    )) orelse return error.TestExpectedEqual;
    return target;
}

test "unresolvable session id indexes owned TTY at most once" {
    const alloc = std.testing.allocator;
    var executions = managed_execution.Runtime.init(alloc);
    defer executions.deinit();
    var terminal: terminal_client_runtime.Runtime = .{};
    defer terminal.deinit();
    TestOwnedTtyIndexCalls.count = 0;

    const first = try resolveDisplayTargetForTest(
        alloc,
        "{\"action\":\"interact\",\"session_id\":\"shell-unresolved-382\"}",
        &terminal,
        &executions,
    );
    defer alloc.free(first);
    const second = try resolveDisplayTargetForTest(
        alloc,
        "{\"action\":\"interact\",\"session_id\":\"shell-unresolved-382\"}",
        &terminal,
        &executions,
    );
    defer alloc.free(second);

    try std.testing.expectEqualStrings("session shell-unresolved-382", first);
    try std.testing.expectEqualStrings("session shell-unresolved-382", second);
    try std.testing.expectEqual(@as(usize, 1), TestOwnedTtyIndexCalls.count);
}

test "known command label does not index owned TTY" {
    const alloc = std.testing.allocator;
    var executions = managed_execution.Runtime.init(alloc);
    defer executions.deinit();
    var terminal: terminal_client_runtime.Runtime = .{};
    defer terminal.deinit();
    try terminal.recordSessionLabel(alloc, "shell-known-382", "printf KNOWN_READY");
    TestOwnedTtyIndexCalls.count = 0;

    const target = try resolveDisplayTargetForTest(
        alloc,
        "{\"action\":\"interact\",\"session_id\":\"shell-known-382\"}",
        &terminal,
        &executions,
    );
    defer alloc.free(target);
    try std.testing.expectEqualStrings("printf KNOWN_READY", target);
    try std.testing.expectEqual(@as(usize, 0), TestOwnedTtyIndexCalls.count);
}

fn resolveProjectionOnlyForTest(
    alloc: Allocator,
    arguments_json: []const u8,
    terminal_client: ?*terminal_client_runtime.Runtime,
) ![]const u8 {
    const target = (try resolveTerminalDisplayTargetFromProjection(
        alloc,
        test_tool_registry,
        "/tmp/workspace",
        terminal_client,
        .{
            .id = "observe",
            .name = "shell",
            .arguments_json = arguments_json,
        },
    )) orelse return error.TestExpectedEqual;
    return target;
}

test "projection-only resolver uses in-memory label without indexing owned TTY" {
    const alloc = std.testing.allocator;
    var terminal: terminal_client_runtime.Runtime = .{};
    defer terminal.deinit();
    try terminal.recordSessionLabel(alloc, "shell-projected-426", "printf PROJECTED_READY");
    TestOwnedTtyIndexCalls.count = 0;

    const target = try resolveProjectionOnlyForTest(
        alloc,
        "{\"action\":\"stop\",\"session_id\":\"shell-projected-426\"}",
        &terminal,
    );
    defer alloc.free(target);

    try std.testing.expectEqualStrings("printf PROJECTED_READY", target);
    try std.testing.expectEqual(@as(usize, 0), TestOwnedTtyIndexCalls.count);
}

test "projection-only resolver falls back to session id without indexing owned TTY" {
    const alloc = std.testing.allocator;
    var terminal: terminal_client_runtime.Runtime = .{};
    defer terminal.deinit();
    TestOwnedTtyIndexCalls.count = 0;

    const with_client = try resolveProjectionOnlyForTest(
        alloc,
        "{\"action\":\"stop\",\"session_id\":\"shell-unindexed-426\"}",
        &terminal,
    );
    defer alloc.free(with_client);
    const without_client = try resolveProjectionOnlyForTest(
        alloc,
        "{\"action\":\"stop\",\"session_id\":\"shell-unindexed-426\"}",
        null,
    );
    defer alloc.free(without_client);

    try std.testing.expectEqualStrings("session shell-unindexed-426", with_client);
    try std.testing.expectEqualStrings("session shell-unindexed-426", without_client);
    try std.testing.expectEqual(@as(usize, 0), TestOwnedTtyIndexCalls.count);
}
