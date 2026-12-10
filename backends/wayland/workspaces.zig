const std = @import("std");
const wayland = @import("wayland");
const event_loop = @import("event_loop.zig");
const drain_timeout_ns: u64 = 500 * std.time.ns_per_ms;
const wl = wayland.client.wl;
const ext = wayland.client.ext;
const Manager = ext.WorkspaceManagerV1;
const WorkspaceHandle = ext.WorkspaceHandleV1;
const GroupHandle = ext.WorkspaceGroupHandleV1;

/// Session-local lifetime tokens, never recycled when a protocol object id is reused.
pub const WorkspaceKey = u64;
pub const GroupKey = u64;
pub const WorkspaceCapabilities = WorkspaceHandle.WorkspaceCapabilities;
pub const GroupCapabilities = GroupHandle.GroupCapabilities;
pub const WorkspaceState = WorkspaceHandle.State;
pub const Action = enum { activate, deactivate, assign, remove };

/// Identity only: no output name is invented and no borrowed proxy escapes.
pub const OutputIdentity = struct {
    registry_name: u32,
    object_id: u32,
};

pub const Workspace = struct {
    key: WorkspaceKey,
    id: ?[]const u8 = null,
    name: []const u8 = &.{},
    coordinates: []const u32 = &.{},
    state: WorkspaceState = .{},
    capabilities: WorkspaceCapabilities = .{},
    group: ?GroupKey = null,

    pub fn supports(self: Workspace, action: Action) bool {
        return switch (action) {
            .activate => self.capabilities.activate,
            .deactivate => self.capabilities.deactivate,
            .assign => self.capabilities.assign,
            .remove => self.capabilities.remove,
        };
    }
};

pub const Group = struct {
    key: GroupKey,
    capabilities: GroupCapabilities = .{},
    outputs: []const OutputIdentity = &.{},
};

/// Borrowed immutable view. State owns all backing storage; valid until the next
/// successful manager.done, loss of availability, or deinit. Copy before retaining.
pub const Snapshot = struct {
    available: bool = false,
    revision: u64 = 0,
    workspaces: []const Workspace = &.{},
    groups: []const Group = &.{},

    pub fn workspace(self: Snapshot, key: WorkspaceKey) ?Workspace {
        for (self.workspaces) |item| if (item.key == key) return item;
        return null;
    }

    pub fn group(self: Snapshot, key: GroupKey) ?Group {
        for (self.groups) |item| if (item.key == key) return item;
        return null;
    }
};

const PendingGroup = struct {
    key: GroupKey,
    capabilities: GroupCapabilities = .{},
    outputs: std.ArrayList(OutputIdentity) = .empty,
};

/// Pure owned reducer: no Wayland calls and no compositor changes in its tests.
const Reducer = struct {
    gpa: std.mem.Allocator,
    workspaces: std.ArrayList(Workspace) = .empty,
    groups: std.ArrayList(PendingGroup) = .empty,
    published_arena: std.heap.ArenaAllocator,
    published: Snapshot = .{},
    next_key: u64 = 1,

    fn init(gpa: std.mem.Allocator) Reducer {
        return .{ .gpa = gpa, .published_arena = std.heap.ArenaAllocator.init(gpa) };
    }

    fn deinit(self: *Reducer) void {
        self.clearPending();
        self.published_arena.deinit();
    }

    fn freeWorkspace(self: *Reducer, item: Workspace) void {
        if (item.id) |id| self.gpa.free(id);
        self.gpa.free(item.name);
        self.gpa.free(item.coordinates);
    }

    fn clearPending(self: *Reducer) void {
        for (self.workspaces.items) |item| self.freeWorkspace(item);
        self.workspaces.deinit(self.gpa);
        self.workspaces = .empty;
        for (self.groups.items) |*item| item.outputs.deinit(self.gpa);
        self.groups.deinit(self.gpa);
        self.groups = .empty;
    }

    fn unavailable(self: *Reducer) void {
        self.clearPending();
        self.published_arena.deinit();
        self.published_arena = std.heap.ArenaAllocator.init(self.gpa);
        self.published = .{ .revision = self.published.revision +% 1 };
    }

    fn addWorkspace(self: *Reducer) !WorkspaceKey {
        const key = self.next_key;
        try self.workspaces.append(self.gpa, .{ .key = key });
        self.next_key += 1;
        return key;
    }

    fn addGroup(self: *Reducer) !GroupKey {
        const key = self.next_key;
        try self.groups.append(self.gpa, .{ .key = key });
        self.next_key += 1;
        return key;
    }

    fn workspace(self: *Reducer, key: WorkspaceKey) ?*Workspace {
        for (self.workspaces.items) |*item| if (item.key == key) return item;
        return null;
    }

    fn group(self: *Reducer, key: GroupKey) ?*PendingGroup {
        for (self.groups.items) |*item| if (item.key == key) return item;
        return null;
    }

    fn setString(self: *Reducer, destination: *[]const u8, value: []const u8) !void {
        const owned = try self.gpa.dupe(u8, value);
        self.gpa.free(destination.*);
        destination.* = owned;
    }

    fn setId(self: *Reducer, item: *Workspace, value: []const u8) !void {
        const owned = try self.gpa.dupe(u8, value);
        if (item.id) |old| self.gpa.free(old);
        item.id = owned;
    }

    fn setCoordinates(self: *Reducer, item: *Workspace, value: []const u32) !void {
        const owned = try self.gpa.dupe(u32, value);
        self.gpa.free(item.coordinates);
        item.coordinates = owned;
    }

    fn removeWorkspace(self: *Reducer, key: WorkspaceKey) void {
        for (self.workspaces.items, 0..) |item, i| {
            if (item.key == key) {
                self.freeWorkspace(self.workspaces.orderedRemove(i));
                return;
            }
        }
    }

    fn removeGroup(self: *Reducer, key: GroupKey) void {
        for (self.workspaces.items) |*item| if (item.group == key) {
            item.group = null;
        };
        for (self.groups.items, 0..) |item, i| {
            if (item.key == key) {
                var removed = self.groups.orderedRemove(i);
                removed.outputs.deinit(self.gpa);
                return;
            }
        }
    }

    fn enterWorkspace(self: *Reducer, key: WorkspaceKey, group_key: GroupKey) void {
        if (self.workspace(key)) |item| item.group = group_key;
    }

    fn leaveWorkspace(self: *Reducer, key: WorkspaceKey, group_key: GroupKey) void {
        if (self.workspace(key)) |item| {
            // Enter/leave for a move may arrive in either order across groups.
            if (item.group == group_key) item.group = null;
        }
    }

    fn enterOutput(self: *Reducer, key: GroupKey, output: OutputIdentity) !void {
        const item = self.group(key) orelse return;
        for (item.outputs.items) |old| if (old.registry_name == output.registry_name) return;
        try item.outputs.append(self.gpa, output);
    }

    fn leaveOutput(self: *Reducer, key: GroupKey, registry_name: u32) void {
        const item = self.group(key) orelse return;
        for (item.outputs.items, 0..) |output, i| {
            if (output.registry_name == registry_name) {
                _ = item.outputs.orderedRemove(i);
                return;
            }
        }
    }

    fn removeOutput(self: *Reducer, registry_name: u32) void {
        for (self.groups.items) |item| self.leaveOutput(item.key, registry_name);
    }

    fn done(self: *Reducer) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const workspaces = try alloc.alloc(Workspace, self.workspaces.items.len);
        for (self.workspaces.items, workspaces) |pending, *item| {
            item.* = pending;
            item.id = if (pending.id) |id| try alloc.dupe(u8, id) else null;
            item.name = try alloc.dupe(u8, pending.name);
            item.coordinates = try alloc.dupe(u32, pending.coordinates);
        }
        const groups = try alloc.alloc(Group, self.groups.items.len);
        for (self.groups.items, groups) |pending, *item| {
            item.* = .{
                .key = pending.key,
                .capabilities = pending.capabilities,
                .outputs = try alloc.dupe(OutputIdentity, pending.outputs.items),
            };
        }
        // Swap only after all allocations succeed; OOM preserves the last revision.
        self.published_arena.deinit();
        self.published_arena = arena;
        self.published = .{
            .available = true,
            .revision = self.published.revision +% 1,
            .workspaces = workspaces,
            .groups = groups,
        };
    }
    fn requireWorkspace(self: *Reducer, key: WorkspaceKey, action: Action) !void {
        if (!self.published.available) return error.WorkspacesUnavailable;
        const published = self.published.workspace(key) orelse return error.UnknownWorkspace;
        const pending = self.workspace(key) orelse return error.UnknownWorkspace;
        if (!published.supports(action) or !pending.supports(action)) return error.CapabilityUnavailable;
    }

    fn requireCreate(self: *Reducer, key: GroupKey) !void {
        if (!self.published.available) return error.WorkspacesUnavailable;
        const published = self.published.group(key) orelse return error.UnknownGroup;
        const pending = self.group(key) orelse return error.UnknownGroup;
        if (!published.capabilities.create_workspace or !pending.capabilities.create_workspace)
            return error.CapabilityUnavailable;
    }
};

/// Pure registry eligibility state; selection waits while a stopped proxy drains.
const ManagerCandidates = struct {
    const Candidate = struct { name: u32, version: u32 };

    items: std.ArrayList(Candidate) = .empty,
    closed: bool = false,

    fn announce(self: *ManagerCandidates, gpa: std.mem.Allocator, name: u32, version: u32) !void {
        if (self.closed or version < 1) return;
        for (self.items.items) |*candidate| {
            if (candidate.name == name) {
                candidate.version = version;
                return;
            }
        }
        try self.items.append(gpa, .{ .name = name, .version = version });
    }

    fn remove(self: *ManagerCandidates, name: u32) void {
        for (self.items.items, 0..) |candidate, i| {
            if (candidate.name == name) {
                _ = self.items.orderedRemove(i);
                return;
            }
        }
    }

    fn next(self: *const ManagerCandidates, manager_live: bool) ?Candidate {
        if (self.closed or manager_live or self.items.items.len == 0) return null;
        return self.items.items[0];
    }

    fn close(self: *ManagerCandidates) void {
        self.closed = true;
    }
};

pub const State = struct {
    const WorkspaceProxy = struct { key: WorkspaceKey, handle: *WorkspaceHandle };
    const GroupProxy = struct { key: GroupKey, handle: *GroupHandle };
    const OutputProxy = struct { identity: OutputIdentity, handle: *wl.Output };

    gpa: std.mem.Allocator,
    display: *wl.Display,
    registry: *wl.Registry,
    stopping: bool = false,
    manager_candidates: ManagerCandidates = .{},
    manager: ?*Manager = null,
    manager_global: ?u32 = null,
    reducer: Reducer,
    workspace_proxies: std.ArrayList(WorkspaceProxy) = .empty,
    group_proxies: std.ArrayList(GroupProxy) = .empty,
    output_proxies: std.ArrayList(OutputProxy) = .empty,
    /// Sticky latch: parent must call check() after every display dispatch.
    oom: bool = false,

    pub fn init(gpa: std.mem.Allocator, display: *wl.Display) !*State {
        const registry = try display.getRegistry();
        errdefer registry.destroy();
        const self = try gpa.create(State);
        self.* = .{ .gpa = gpa, .display = display, .registry = registry, .reducer = Reducer.init(gpa) };
        errdefer {
            self.release();
            gpa.destroy(self);
        }
        registry.setListener(*State, registryListener, self);
        // First sync enumerates globals; second receives events from our bindings.
        for (0..2) |_| {
            if (display.roundtrip() != .SUCCESS) return error.WaylandRoundtripFailed;
            try self.check();
        }
        return self;
    }

    /// Graceful shutdown dispatches the shared default queue until manager.finished.
    /// Call before display.disconnect; a compositor that never finishes can block this.
    pub fn deinit(self: *State) void {
        self.release();
        self.registry.destroy();
        self.gpa.destroy(self);
    }

    pub fn snapshot(self: *const State) Snapshot {
        return self.reducer.published;
    }

    pub fn supports(self: *const State) bool {
        return self.manager != null and self.reducer.published.available and !self.oom;
    }

    pub fn check(self: *const State) error{OutOfMemory}!void {
        if (self.oom) return error.OutOfMemory;
    }

    pub fn activate(self: *State, id: WorkspaceKey) !void {
        const manager = try self.requireManager();
        (try self.requireWorkspace(id, .activate)).activate();
        manager.commit();
    }

    pub fn deactivate(self: *State, id: WorkspaceKey) !void {
        const manager = try self.requireManager();
        (try self.requireWorkspace(id, .deactivate)).deactivate();
        manager.commit();
    }

    pub fn remove(self: *State, id: WorkspaceKey) !void {
        const manager = try self.requireManager();
        (try self.requireWorkspace(id, .remove)).remove();
        manager.commit();
    }

    pub fn assign(self: *State, id: WorkspaceKey, group: GroupKey) !void {
        const manager = try self.requireManager();
        const workspace = try self.requireWorkspace(id, .assign);
        workspace.assign(try self.requireGroup(group));
        manager.commit();
    }

    pub fn create(self: *State, group: GroupKey, name: []const u8) !void {
        const manager = try self.requireManager();
        const handle = try self.requireGroup(group);
        try self.reducer.requireCreate(group);
        if (std.mem.findScalar(u8, name, 0) != null) return error.InvalidName;
        const terminated = try self.gpa.dupeSentinel(u8, name, 0);
        defer self.gpa.free(terminated);
        handle.createWorkspace(terminated);
        manager.commit();
    }

    fn requireManager(self: *State) !*Manager {
        try self.check();
        if (!self.supports()) return error.WorkspacesUnavailable;
        return self.manager orelse error.WorkspacesUnavailable;
    }

    fn requireWorkspace(self: *State, key: WorkspaceKey, action: Action) !*WorkspaceHandle {
        try self.reducer.requireWorkspace(key, action);
        for (self.workspace_proxies.items) |proxy| if (proxy.key == key) return proxy.handle;
        return error.UnknownWorkspace;
    }

    fn requireGroup(self: *State, key: GroupKey) !*GroupHandle {
        _ = self.snapshot().group(key) orelse return error.UnknownGroup;
        for (self.group_proxies.items) |proxy| if (proxy.key == key) return proxy.handle;
        return error.UnknownGroup;
    }

    fn releaseHandles(self: *State) void {
        for (self.workspace_proxies.items) |proxy| proxy.handle.destroy();
        self.workspace_proxies.deinit(self.gpa);
        self.workspace_proxies = .empty;
        for (self.group_proxies.items) |proxy| proxy.handle.destroy();
        self.group_proxies.deinit(self.gpa);
        self.group_proxies = .empty;
    }

    fn bindNextManager(self: *State) !void {
        if (self.oom) return;
        const candidate = self.manager_candidates.next(self.manager != null) orelse return;
        const manager = try self.registry.bind(candidate.name, Manager, @min(candidate.version, 1));
        self.manager = manager;
        self.manager_global = candidate.name;
        manager.setListener(*State, managerListener, self);
    }

    fn latchOom(self: *State) void {
        self.oom = true;
        self.stop();
    }

    fn loseManager(self: *State, request_stop: bool) void {
        if (!request_stop) {
            if (self.manager_global) |name| self.manager_candidates.remove(name);
        }
        self.releaseHandles();
        self.manager_global = null;
        self.reducer.unavailable();
        if (self.manager) |manager| {
            if (request_stop) {
                if (!self.stopping) manager.stop();
                self.stopping = true;
                return;
            }
            // finished is a server destructor; generated destroy frees the local proxy.
            manager.destroy();
        }
        self.manager = null;
        self.stopping = false;
    }

    fn nowNs() ?u64 {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return null;
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }

    fn drainManager(self: *State) void {
        // stop permits further new_id events until finished. Keep listener data alive
        // and destroy each announced child, rather than orphaning queued child proxies.
        // Bound the wait so a stalled compositor cannot hang teardown indefinitely.
        if (self.manager == null) return;
        const start = nowNs() orelse {
            if (self.manager) |manager| manager.destroy();
            self.manager = null;
            self.stopping = false;
            return;
        };
        const deadline = start +| drain_timeout_ns;
        while (self.manager != null) {
            const now = nowNs() orelse deadline;
            const remaining_ns = deadline -| now;
            if (remaining_ns == 0) {
                if (self.manager) |manager| manager.destroy();
                self.manager = null;
                self.stopping = false;
                break;
            }
            const remaining_ms = remaining_ns / std.time.ns_per_ms + @intFromBool(remaining_ns % std.time.ns_per_ms != 0);
            const timeout_ms: i32 = @intCast(@min(remaining_ms, std.math.maxInt(i32)));
            event_loop.dispatch(self.display, timeout_ms) catch {
                if (self.manager) |manager| manager.destroy();
                self.manager = null;
                self.stopping = false;
                break;
            };
        }
    }

    /// Starts asynchronous shutdown; subsequent dispatches drain through finished.
    pub fn stop(self: *State) void {
        self.manager_candidates.close();
        self.loseManager(true);
    }

    fn release(self: *State) void {
        self.stop();
        self.drainManager();
        for (self.output_proxies.items) |proxy| destroyOutput(proxy.handle);
        self.output_proxies.deinit(self.gpa);
        self.manager_candidates.items.deinit(self.gpa);
        self.reducer.deinit();
    }

    fn destroyOutput(output: *wl.Output) void {
        // XML wl_output.release is available since v3; older objects can only
        // destroy the local proxy and their server resource lives until disconnect.
        if (output.getVersion() >= 3) output.release() else output.destroy();
    }

    fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, self: *State) void {
        if (self.manager_candidates.closed) return;
        switch (event) {
            .global => |global| {
                if (self.oom) return;
                if (std.mem.orderZ(u8, global.interface, Manager.interface.name) == .eq) {
                    self.manager_candidates.announce(self.gpa, global.name, global.version) catch {
                        self.latchOom();
                        return;
                    };
                    self.bindNextManager() catch self.latchOom();
                } else if (std.mem.orderZ(u8, global.interface, wl.Output.interface.name) == .eq) {
                    if (global.version < 1) return;
                    const output = registry.bind(global.name, wl.Output, @min(global.version, 3)) catch {
                        self.latchOom();
                        return;
                    };
                    self.output_proxies.append(self.gpa, .{
                        .handle = output,
                        .identity = .{ .registry_name = global.name, .object_id = output.getId() },
                    }) catch {
                        destroyOutput(output);
                        self.latchOom();
                        return;
                    };
                    output.setListener(*State, outputListener, self);
                }
            },
            .global_remove => |removed| {
                self.manager_candidates.remove(removed.name);
                if (self.manager_global == removed.name) self.loseManager(true);
                for (self.output_proxies.items, 0..) |proxy, i| {
                    if (proxy.identity.registry_name == removed.name) {
                        self.reducer.removeOutput(removed.name);
                        destroyOutput(proxy.handle);
                        _ = self.output_proxies.orderedRemove(i);
                        break;
                    }
                }
            },
        }
    }

    fn outputListener(_: *wl.Output, _: wl.Output.Event, _: *State) void {}

    fn managerListener(_: *Manager, event: Manager.Event, self: *State) void {
        switch (event) {
            .workspace => |ev| {
                if (self.stopping) {
                    ev.workspace.destroy();
                    return;
                }
                self.addWorkspaceProxy(ev.workspace) catch {
                    self.latchOom();
                };
            },
            .workspace_group => |ev| {
                if (self.stopping) {
                    ev.workspace_group.destroy();
                    return;
                }
                self.addGroupProxy(ev.workspace_group) catch {
                    self.latchOom();
                };
            },
            .done => {
                if (!self.oom and !self.stopping) self.reducer.done() catch {
                    self.latchOom();
                };
            },
            .finished => {
                self.loseManager(false);
                self.bindNextManager() catch self.latchOom();
            },
        }
    }

    fn addWorkspaceProxy(self: *State, handle: *WorkspaceHandle) !void {
        errdefer handle.destroy();
        if (self.oom) return error.OutOfMemory;
        const key = try self.reducer.addWorkspace();
        errdefer self.reducer.removeWorkspace(key);
        try self.workspace_proxies.append(self.gpa, .{ .key = key, .handle = handle });
        handle.setListener(*State, workspaceListener, self);
    }

    fn addGroupProxy(self: *State, handle: *GroupHandle) !void {
        errdefer handle.destroy();
        if (self.oom) return error.OutOfMemory;
        const key = try self.reducer.addGroup();
        errdefer self.reducer.removeGroup(key);
        try self.group_proxies.append(self.gpa, .{ .key = key, .handle = handle });
        handle.setListener(*State, groupListener, self);
    }

    fn workspaceKey(self: *State, handle: *WorkspaceHandle) ?WorkspaceKey {
        for (self.workspace_proxies.items) |proxy| if (proxy.handle == handle) return proxy.key;
        return null;
    }

    fn workspaceListener(handle: *WorkspaceHandle, event: WorkspaceHandle.Event, self: *State) void {
        const key = self.workspaceKey(handle) orelse return;
        if (event == .removed) {
            self.reducer.removeWorkspace(key);
            for (self.workspace_proxies.items, 0..) |proxy, i| {
                if (proxy.key == key) {
                    _ = self.workspace_proxies.orderedRemove(i);
                    handle.destroy();
                    break;
                }
            }
            return;
        }
        if (self.oom) return;
        self.workspaceEvent(key, event) catch {
            self.latchOom();
        };
    }

    fn workspaceEvent(self: *State, key: WorkspaceKey, event: WorkspaceHandle.Event) !void {
        const item = self.reducer.workspace(key) orelse return;
        switch (event) {
            .id => |ev| try self.reducer.setId(item, std.mem.span(ev.id)),
            .name => |ev| try self.reducer.setString(&item.name, std.mem.span(ev.name)),
            .coordinates => |ev| {
                if (ev.coordinates.size % @sizeOf(u32) != 0) return;
                try self.reducer.setCoordinates(item, ev.coordinates.slice(u32));
            },
            .state => |ev| item.state = ev.state,
            .capabilities => |ev| item.capabilities = ev.capabilities,
            .removed => unreachable,
        }
    }

    fn groupListener(handle: *GroupHandle, event: GroupHandle.Event, self: *State) void {
        var key: ?GroupKey = null;
        for (self.group_proxies.items) |proxy| if (proxy.handle == handle) {
            key = proxy.key;
            break;
        };
        const group_key = key orelse return;
        if (event == .removed) {
            self.reducer.removeGroup(group_key);
            for (self.group_proxies.items, 0..) |proxy, i| {
                if (proxy.key == group_key) {
                    _ = self.group_proxies.orderedRemove(i);
                    handle.destroy();
                    break;
                }
            }
            return;
        }
        if (self.oom) return;
        self.groupEvent(group_key, event) catch {
            self.latchOom();
        };
    }

    fn outputIdentity(self: *State, handle: *wl.Output) ?OutputIdentity {
        // Other registries on this display may bind the same output. Ignore
        // their aliases: our owned binding alone determines association identity.
        for (self.output_proxies.items) |proxy| if (proxy.handle == handle) return proxy.identity;
        return null;
    }

    fn groupEvent(self: *State, key: GroupKey, event: GroupHandle.Event) !void {
        const item = self.reducer.group(key) orelse return;
        switch (event) {
            .capabilities => |ev| item.capabilities = ev.capabilities,
            .output_enter => |ev| {
                const output = ev.output orelse return;
                try self.reducer.enterOutput(key, self.outputIdentity(output) orelse return);
            },
            .output_leave => |ev| {
                const output = ev.output orelse return;
                const identity = self.outputIdentity(output) orelse return;
                self.reducer.leaveOutput(key, identity.registry_name);
            },
            .workspace_enter => |ev| {
                const workspace = ev.workspace orelse return;
                self.reducer.enterWorkspace(self.workspaceKey(workspace) orelse return, key);
            },
            .workspace_leave => |ev| {
                const workspace = ev.workspace orelse return;
                self.reducer.leaveWorkspace(self.workspaceKey(workspace) orelse return, key);
            },
            .removed => unreachable,
        }
    }
};

test "workspace reducer publishes owned new and changed data only at done" {
    var reducer = Reducer.init(std.testing.allocator);
    defer reducer.deinit();
    const group = try reducer.addGroup();
    const key = try reducer.addWorkspace();
    const workspace = reducer.workspace(key).?;
    var name = [_]u8{ 'o', 'n', 'e' };
    try reducer.setString(&workspace.name, &name);
    try reducer.setId(workspace, "stable-id");
    try reducer.setCoordinates(workspace, &.{ 4, 7 });
    workspace.state = .{ .active = true, .urgent = true };
    workspace.capabilities = .{ .activate = true };
    reducer.enterWorkspace(key, group);
    try reducer.enterOutput(group, .{ .registry_name = 7, .object_id = 8 });
    try std.testing.expect(!reducer.published.available);
    try std.testing.expectEqual(@as(usize, 0), reducer.published.workspaces.len);
    name[0] = 'x';
    try reducer.done();
    try std.testing.expectEqual(@as(u64, 1), reducer.published.revision);
    const first = reducer.published.workspace(key).?;
    try std.testing.expectEqualStrings("one", first.name);
    try std.testing.expectEqualStrings("stable-id", first.id.?);
    try std.testing.expectEqualSlices(u32, &.{ 4, 7 }, first.coordinates);
    try std.testing.expect(first.state.active and first.state.urgent);
    try std.testing.expectEqual(group, first.group.?);
    try reducer.setString(&workspace.name, "two");
    workspace.state = .{ .hidden = true };
    try reducer.setCoordinates(workspace, &.{});
    try std.testing.expectEqualStrings("one", reducer.published.workspace(key).?.name);
    try reducer.done();
    const changed = reducer.published.workspace(key).?;
    try std.testing.expectEqualStrings("two", changed.name);
    try std.testing.expect(!changed.state.active and changed.state.hidden);
    try std.testing.expectEqual(@as(usize, 0), changed.coordinates.len);
    try std.testing.expectEqual(@as(u64, 2), reducer.published.revision);
}

test "workspace reducer moves groups and outputs atomically and removes handles" {
    var reducer = Reducer.init(std.testing.allocator);
    defer reducer.deinit();
    const a = try reducer.addGroup();
    const b = try reducer.addGroup();
    const key = try reducer.addWorkspace();
    const output = OutputIdentity{ .registry_name = 50, .object_id = 51 };
    reducer.enterWorkspace(key, a);
    try reducer.enterOutput(a, output);
    try reducer.done();
    reducer.enterWorkspace(key, b);
    reducer.leaveWorkspace(key, a);
    try reducer.enterOutput(b, output);
    reducer.leaveOutput(a, output.registry_name);
    try std.testing.expectEqual(a, reducer.published.workspace(key).?.group.?);
    try reducer.done();
    try std.testing.expectEqual(b, reducer.published.workspace(key).?.group.?);
    try std.testing.expectEqual(@as(usize, 0), reducer.published.group(a).?.outputs.len);
    try std.testing.expectEqual(@as(usize, 1), reducer.published.group(b).?.outputs.len);
    reducer.removeOutput(output.registry_name);
    reducer.removeGroup(b);
    reducer.removeWorkspace(key);
    try std.testing.expect(reducer.published.workspace(key) != null);
    try reducer.done();
    try std.testing.expect(reducer.published.workspace(key) == null);
    try std.testing.expect(reducer.published.group(b) == null);
    const replacement = try reducer.addWorkspace();
    try std.testing.expect(replacement != key);
}

test "workspace reducer unavailable is empty and discards incomplete batch" {
    var reducer = Reducer.init(std.testing.allocator);
    defer reducer.deinit();
    try std.testing.expect(!reducer.published.available);
    try std.testing.expectEqual(@as(u64, 0), reducer.published.revision);
    _ = try reducer.addWorkspace();
    try reducer.done();
    _ = try reducer.addWorkspace();
    reducer.unavailable();
    try std.testing.expect(!reducer.published.available);
    try std.testing.expectEqual(@as(usize, 0), reducer.published.workspaces.len);
    try std.testing.expectEqual(@as(usize, 0), reducer.published.groups.len);
    try std.testing.expectEqual(@as(usize, 0), reducer.workspaces.items.len);
    try std.testing.expectEqual(@as(u64, 2), reducer.published.revision);
}

test "workspace capabilities are advertised flags, never inferred" {
    var workspace = Workspace{ .key = 1 };
    for (std.enums.values(Action)) |action| try std.testing.expect(!workspace.supports(action));
    workspace.capabilities = .{ .activate = true, .assign = true };
    try std.testing.expect(workspace.supports(.activate));
    try std.testing.expect(workspace.supports(.assign));
    try std.testing.expect(!workspace.supports(.deactivate));
    try std.testing.expect(!workspace.supports(.remove));
    const group = Group{ .key = 2 };
    try std.testing.expect(!group.capabilities.create_workspace);
}

test "workspace request guards require published and currently advertised capabilities" {
    var reducer = Reducer.init(std.testing.allocator);
    defer reducer.deinit();
    const key = try reducer.addWorkspace();
    const group = try reducer.addGroup();
    try std.testing.expectError(error.WorkspacesUnavailable, reducer.requireWorkspace(key, .activate));
    try std.testing.expectError(error.WorkspacesUnavailable, reducer.requireCreate(group));
    try reducer.done();
    try std.testing.expectError(error.CapabilityUnavailable, reducer.requireWorkspace(key, .activate));
    try std.testing.expectError(error.CapabilityUnavailable, reducer.requireCreate(group));
    reducer.workspace(key).?.capabilities = .{ .activate = true, .deactivate = true, .assign = true, .remove = true };
    reducer.group(group).?.capabilities = .{ .create_workspace = true };
    try std.testing.expectError(error.CapabilityUnavailable, reducer.requireWorkspace(key, .activate));
    try reducer.done();
    for (std.enums.values(Action)) |action| try reducer.requireWorkspace(key, action);
    try reducer.requireCreate(group);
    reducer.workspace(key).?.capabilities = .{};
    reducer.group(group).?.capabilities = .{};
    try std.testing.expectError(error.CapabilityUnavailable, reducer.requireWorkspace(key, .activate));
    try std.testing.expectError(error.CapabilityUnavailable, reducer.requireCreate(group));
    reducer.removeWorkspace(key);
    reducer.removeGroup(group);
    try std.testing.expectError(error.UnknownWorkspace, reducer.requireWorkspace(key, .activate));
    try std.testing.expectError(error.UnknownGroup, reducer.requireCreate(group));
}

fn allocationFailureExercise(gpa: std.mem.Allocator) !void {
    var reducer = Reducer.init(gpa);
    defer reducer.deinit();
    const group = try reducer.addGroup();
    const key = try reducer.addWorkspace();
    const workspace = reducer.workspace(key).?;
    try reducer.setString(&workspace.name, "one");
    try reducer.setId(workspace, "stable-id");
    try reducer.setCoordinates(workspace, &.{ 1, 2, 3 });
    try reducer.enterOutput(group, .{ .registry_name = 20, .object_id = 21 });
    try reducer.done();
    try reducer.setString(&workspace.name, "two");
    reducer.done() catch |err| {
        try std.testing.expectEqual(@as(u64, 1), reducer.published.revision);
        try std.testing.expectEqualStrings("one", reducer.published.workspace(key).?.name);
        return err;
    };
}

test "workspace reducer allocation failures preserve published revision without leaks" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationFailureExercise, .{});
}

test "workspace manager replacement waits for old finished without another announcement" {
    const gpa = std.testing.allocator;
    var candidates: ManagerCandidates = .{};
    defer candidates.items.deinit(gpa);
    try candidates.announce(gpa, 10, 0);
    try std.testing.expect(candidates.next(false) == null);
    try candidates.announce(gpa, 10, 1);
    try std.testing.expectEqual(@as(u32, 10), candidates.next(false).?.name);

    // remove A, announce B while A drains, then finish A.
    candidates.remove(10);
    try candidates.announce(gpa, 20, 3);
    try std.testing.expect(candidates.next(true) == null);
    try std.testing.expectEqual(@as(u32, 20), candidates.next(false).?.name);
    try std.testing.expectEqual(@as(u32, 3), candidates.next(false).?.version);
}

test "workspace manager candidates invalidate removed replacements before finished" {
    const gpa = std.testing.allocator;
    var candidates: ManagerCandidates = .{};
    defer candidates.items.deinit(gpa);
    try candidates.announce(gpa, 10, 1);
    try candidates.announce(gpa, 20, 1);
    try candidates.announce(gpa, 30, 2);
    try candidates.announce(gpa, 20, 3);
    try std.testing.expectEqual(@as(usize, 3), candidates.items.items.len);
    try std.testing.expect(candidates.next(true) == null);

    // B was announced while A was live, then removed before A finished.
    candidates.remove(10);
    candidates.remove(20);
    try std.testing.expect(candidates.next(true) == null);
    try std.testing.expectEqual(@as(u32, 30), candidates.next(false).?.name);
    candidates.remove(30);
    try std.testing.expect(candidates.next(false) == null);
}

test "workspace manager shutdown prevents rebinding and ignores new announcements" {
    const gpa = std.testing.allocator;
    var candidates: ManagerCandidates = .{};
    defer candidates.items.deinit(gpa);
    try candidates.announce(gpa, 10, 1);
    try candidates.announce(gpa, 20, 1);
    // State.stop and deinit use this exact allocation-free close operation.
    candidates.close();
    candidates.remove(10);
    try std.testing.expect(candidates.next(true) == null);
    try std.testing.expect(candidates.next(false) == null);
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try candidates.announce(failing.allocator(), 30, 1);
    try std.testing.expectEqual(@as(usize, 1), candidates.items.items.len);
}

fn candidateAllocationFailureExercise(gpa: std.mem.Allocator) !void {
    var candidates: ManagerCandidates = .{};
    defer candidates.items.deinit(gpa);
    for (0..24) |i| {
        candidates.announce(gpa, @as(u32, @intCast(i)) + 100, 1) catch |err| {
            try std.testing.expectEqual(i, candidates.items.items.len);
            for (candidates.items.items, 0..) |candidate, j| {
                try std.testing.expectEqual(@as(u32, @intCast(j)) + 100, candidate.name);
                try std.testing.expectEqual(@as(u32, 1), candidate.version);
            }
            return err;
        };
    }
    candidates.remove(108);
    candidates.close();
    try candidates.announce(gpa, 200, 1);
    try std.testing.expect(candidates.next(false) == null);
}

test "workspace manager candidate allocation failures preserve eligible globals without leaks" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, candidateAllocationFailureExercise, .{});
}
