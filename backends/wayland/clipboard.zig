//! Native clipboard transport. All entry points run on the GUI owner thread.
//! The display, manager, seat and reactor are borrowed until deinit; keep one
//! State per display rather than per view. Deinit outside reactor dispatch.
//!
//! DVUI's synchronous clipboard getter can only return cachedText when ready
//! or empty. Unknown/not_ready is NOT an empty clipboard. This module never
//! pumps Wayland or waits in a callback. For delayed paste, requestText records
//! the original widget target/generation; the adapter must check both against
//! the still-live original widget before applying takeResult(). No asynchronous
//! paste is provided merely by returning an empty string to DVUI.
const std = @import("std");
const wl = @import("wayland").client.wl;
const reactor_api = @import("reactor.zig");
const Reactor = reactor_api.Reactor;
const linux = std.os.linux;
const owned_text = @import("owned_text.zig");

pub const max_text_bytes = 4 * 1024 * 1024;
pub const transfer_timeout_ns = 5 * std.time.ns_per_s;
const callback_bytes = 64 * 1024;
const callback_syscalls = 16;
const max_sources = 16;
const max_offers = 32;
const max_writes = 8;
pub const RequestId = u64;
pub const Status = enum { unknown, not_ready, unavailable, empty, ready, failed };
pub const Failure = enum {
    unavailable,
    not_ready,
    cancelled,
    selection_changed,
    timeout,
    too_large,
    invalid_utf8,
    io,
    out_of_memory,
};
pub const Result = struct {
    request_id: RequestId,
    target: u64,
    generation: u64,
    selection_revision: u64,
    outcome: union(enum) { text: []u8, failure: Failure },

    pub fn deinit(self: *Result, gpa: std.mem.Allocator) void {
        switch (self.outcome) {
            .text => |text| owned_text.wipeFree(gpa, text),
            .failure => {},
        }
        self.* = undefined;
    }

    pub fn matches(self: Result, target: u64, generation: u64) bool {
        return self.target == target and self.generation == generation;
    }
};

/// Only UTF-8 text encodings are advertised/accepted, in this preference order.
const Mime = enum {
    utf8,
    utf8_upper,
    utf8_string,
    plain,
    fn name(self: Mime) [:0]const u8 {
        return switch (self) {
            .utf8 => "text/plain;charset=utf-8",
            .utf8_upper => "text/plain;charset=UTF-8",
            .utf8_string => "UTF8_STRING",
            .plain => "text/plain",
        };
    }
    fn parse(name_: []const u8) ?Mime {
        inline for (std.meta.tags(Mime)) |mime| {
            if (std.mem.eql(u8, name_, mime.name())) return mime;
        }
        return null;
    }
    fn prefer(current: ?Mime, candidate: Mime) Mime {
        return if (current) |old| if (@backingInt(old) < @backingInt(candidate)) old else candidate else candidate;
    }
};

const Buffer = struct {
    bytes: std.ArrayList(u8) = .empty,
    fn append(self: *Buffer, gpa: std.mem.Allocator, bytes: []const u8) !void {
        if (bytes.len > max_text_bytes - self.bytes.items.len) return error.TooLarge;
        const needed = self.bytes.items.len + bytes.len;
        if (needed > self.bytes.capacity) {
            // realloc may release plaintext before it can be wiped. Copy first.
            const capacity = @min(max_text_bytes, @max(needed, @max(4096, self.bytes.capacity * 2)));
            var replacement = try std.ArrayList(u8).initCapacity(gpa, capacity);
            replacement.appendSliceAssumeCapacity(self.bytes.items);
            replacement.appendSliceAssumeCapacity(bytes);
            self.deinit(gpa);
            self.bytes = replacement;
        } else self.bytes.appendSliceAssumeCapacity(bytes);
    }
    fn validate(self: *const Buffer) !void {
        if (!std.unicode.utf8ValidateSlice(self.bytes.items)) return error.InvalidUtf8;
    }
    fn deinit(self: *Buffer, gpa: std.mem.Allocator) void {
        owned_text.wipe(self.bytes.allocatedSlice());
        self.bytes.deinit(gpa);
        self.bytes = .empty;
    }
};
const Offer = struct {
    state: *State,
    proxy: *wl.DataOffer,
    mime: ?Mime = null,
    next: ?*Offer = null,
};
const Source = struct {
    state: *State,
    proxy: *wl.DataSource,
    text: []u8,
    cancelled: bool = false,
    next: ?*Source = null,
};
const ReadTransfer = struct {
    state: *State,
    fd: c_int,
    registration: ?reactor_api.SourceId = null,
    request: Result,
    buffer: Buffer = .{},
    /// A failed remove leaves this object/fd live; the next callback retries it.
    terminal: ?Failure = null,
    eof: bool = false,
};
const WriteTransfer = struct {
    state: *State,
    source: *Source,
    fd: c_int,
    registration: ?reactor_api.SourceId = null,
    text: []u8,
    offset: usize = 0,
    done: bool = false,
    next: ?*WriteTransfer = null,
};

pub const State = struct {
    gpa: std.mem.Allocator,
    display: *wl.Display,
    manager: ?*wl.DataDeviceManager,
    seat: ?*wl.Seat,
    reactor: *Reactor,
    device: ?*wl.DataDevice = null,
    offers: ?*Offer = null,
    selection: ?*Offer = null,
    sources: ?*Source = null,
    current_source: ?*Source = null,
    writes: ?*WriteTransfer = null,
    read_transfer: ?*ReadTransfer = null,
    result: ?Result = null,
    cache: ?[]u8 = null,
    cache_status: Status = .unavailable,
    cache_failure: ?Failure = null,
    cache_revision: u64 = 0,
    selection_revision: u64 = 0,
    next_request: RequestId = 1,
    offer_count: usize = 0,
    source_count: usize = 0,
    write_count: usize = 0,

    pub fn init(gpa: std.mem.Allocator, display: *wl.Display, manager: ?*wl.DataDeviceManager, seat: ?*wl.Seat, reactor: *Reactor) !*State {
        const self = try gpa.create(State);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .display = display, .manager = manager, .seat = seat, .reactor = reactor };
        if (manager != null and seat != null) {
            self.device = try manager.?.getDataDevice(seat.?);
            self.device.?.setListener(*State, deviceListener, self);
            self.cache_status = .unknown;
        }
        return self;
    }

    pub fn deinit(self: *State) void {
        std.debug.assert(!self.reactor.dispatching);
        if (self.read_transfer) |transfer| {
            if (transfer.registration) |id| self.reactor.remove(id) catch unreachable;
            closeFd(transfer.fd);
            transfer.buffer.deinit(self.gpa);
            self.gpa.destroy(transfer);
        }
        while (self.writes) |transfer| self.finishWrite(transfer) catch unreachable;
        while (self.sources) |source| self.destroySource(source);
        while (self.offers) |offer| self.destroyOffer(offer);
        if (self.result) |*result| result.deinit(self.gpa);
        if (self.cache) |cache| owned_text.wipeFree(self.gpa, cache);
        if (self.device) |device| {
            if (device.getVersion() >= wl.DataDevice.release_since_version) device.release() else device.destroy();
        }
        self.gpa.destroy(self);
    }

    pub fn capability(self: *const State) bool {
        return self.device != null;
    }
    pub fn status(self: *const State) Status {
        return self.cache_status;
    }
    pub fn failure(self: *const State) ?Failure {
        return self.cache_failure;
    }
    /// Cache status/content revision; not the identity of a selection offer.
    pub fn revision(self: *const State) u64 {
        return self.cache_revision;
    }
    /// Selection identity revision, stable across transfer/cache updates.
    pub fn selectionRevision(self: *const State) u64 {
        return self.selection_revision;
    }
    /// Borrowed data; invalidate on ANY State mutation. null is not empty text.
    pub fn cachedText(self: *const State) ?[]const u8 {
        return switch (self.cache_status) {
            .ready => self.cache,
            .empty => "",
            else => null,
        };
    }

    /// serial must be an actual seat input event serial supplied by the caller.
    /// Zero is refused, not replaced with an invented serial. A fresh source is
    /// created for every setSelection; used sources are never reused.
    pub fn setText(self: *State, text: []const u8, serial: u32) !void {
        try validateSet(text, serial);
        const device = self.device orelse return error.Unavailable;
        if (self.source_count >= max_sources) return error.Busy;
        const source = try self.gpa.create(Source);
        errdefer self.gpa.destroy(source);
        const copy = try self.gpa.dupe(u8, text);
        errdefer owned_text.wipeFree(self.gpa, copy);
        const cache = try self.gpa.dupe(u8, text);
        errdefer owned_text.wipeFree(self.gpa, cache);
        const proxy = try self.manager.?.createDataSource();
        source.* = .{ .state = self, .proxy = proxy, .text = copy, .next = self.sources };
        proxy.setListener(*Source, sourceListener, source);
        inline for (std.meta.tags(Mime)) |mime| proxy.offer(mime.name());
        self.sources = source;
        self.source_count += 1;
        self.selection_revision +%= 1;
        if (self.read_transfer) |transfer| {
            transfer.terminal = .selection_changed;
            self.finishRead(transfer) catch {};
        }
        self.current_source = source;
        device.setSelection(proxy, serial);
        self.replaceCache(cache, if (text.len == 0) .empty else .ready, null);
    }

    /// One request or unconsumed result at a time. The result always retains the
    /// original target/generation; moving focus never retargets an active read.
    pub fn requestText(self: *State, target: u64, generation: u64) !RequestId {
        if (self.read_transfer != null or self.result != null) return error.Busy;
        if (self.next_request == std.math.maxInt(RequestId)) return error.RequestIdsExhausted;
        const id = self.next_request;
        var result: Result = .{ .request_id = id, .target = target, .generation = generation, .selection_revision = self.selection_revision, .outcome = .{ .failure = .not_ready } };
        if (self.cachedText()) |cache| {
            result.outcome = .{ .text = try self.gpa.dupe(u8, cache) };
            self.result = result;
        } else if (self.cache_status == .unavailable or self.cache_status == .unknown or self.selection == null) {
            result.outcome = .{ .failure = if (self.cache_status == .unknown) .not_ready else .unavailable };
            self.result = result;
        } else {
            const offer = self.selection.?;
            const mime = offer.mime orelse return error.Unavailable;
            const deadline = deadlineNs(self.reactor.io);
            var fds: [2]c_int = undefined;
            if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
            errdefer closeFd(fds[0]);
            defer closeFd(fds[1]);
            // Keep the remote writer blocking; only our retained read end is
            // nonblocking. pipe2(NONBLOCK) would also alter the source's end.
            try makeNonblocking(fds[0]);
            const transfer = try self.gpa.create(ReadTransfer);
            errdefer self.gpa.destroy(transfer);
            transfer.* = .{ .state = self, .fd = fds[0], .request = result };
            transfer.registration = try self.reactor.add(.{ .fd = fds[0], .events = std.posix.POLL.IN, .deadline_ns = deadline, .userdata = transfer, .callback = readReady });
            self.read_transfer = transfer;
            self.cache_status = .not_ready;
            self.cache_failure = null;
            self.cache_revision +%= 1;
            // libwayland wl_closure_init duplicates WL_ARG_FD during marshal.
            // receive borrows our write end; defer closes the original even if
            // the display socket still needs a later owner-loop flush.
            offer.proxy.receive(mime.name(), fds[1]);
        }
        self.next_request += 1;
        return id;
    }

    pub fn cancelRequest(self: *State, id: RequestId) !void {
        if (self.read_transfer) |transfer| {
            if (transfer.request.request_id != id) return error.InvalidRequest;
            transfer.terminal = .cancelled;
            try self.finishRead(transfer);
        } else if (self.result) |*result| {
            if (result.request_id != id) return error.InvalidRequest;
            switch (result.outcome) {
                .text => |text| owned_text.wipeFree(self.gpa, text),
                .failure => {},
            }
            result.outcome = .{ .failure = .cancelled };
        } else return error.InvalidRequest;
    }

    /// Take only this request's result; a different owner's result stays queued.
    pub fn takeResultFor(self: *State, id: RequestId) ?Result {
        const result = self.result orelse return null;
        if (result.request_id != id) return null;
        return self.takeResult();
    }

    /// Transfers Result ownership to the caller, who calls Result.deinit(gpa).
    pub fn takeResult(self: *State) ?Result {
        const result = self.result;
        self.result = null;
        return result;
    }

    /// The parent calls this on loss of external keyboard focus or capability.
    /// Unlike a protocol selection(null), losing permission is not empty text.
    /// Do not call merely when switching views within this same client.
    pub fn invalidateSelection(self: *State) void {
        self.selection_revision +%= 1;
        if (self.read_transfer) |transfer| {
            transfer.terminal = .selection_changed;
            self.finishRead(transfer) catch {};
        }
        if (self.selection) |offer| self.destroyOffer(offer);
        self.replaceCache(null, if (self.capability()) .unknown else .unavailable, null);
    }

    /// Owner-loop cleanup after dispatchReady, never from a foreign callback.
    /// In particular, this retries terminal removals if dispatch ran out of
    /// memory after a one-shot deadline was consumed. It does not poll or wait.
    pub fn maintain(self: *State) !void {
        if (self.reactor.dispatching) return error.ReentrantMaintenance;
        if (self.read_transfer) |transfer| {
            if (transfer.terminal != null or transfer.eof) try self.finishRead(transfer);
        }
        var cursor = self.writes;
        while (cursor) |transfer| {
            cursor = transfer.next;
            if (transfer.done) try self.finishWrite(transfer);
        }
    }

    fn replaceCache(self: *State, bytes: ?[]u8, status_: Status, failure_: ?Failure) void {
        if (self.cache) |old| owned_text.wipeFree(self.gpa, old);
        self.cache = bytes;
        self.cache_status = status_;
        self.cache_failure = failure_;
        self.cache_revision +%= 1;
    }

    fn selectionChanged(self: *State, proxy: ?*wl.DataOffer) void {
        // An actual selection event supersedes our optimistic local cache, even
        // if cancellation of the previous source is delivered afterwards.
        self.current_source = null;
        self.selection_revision +%= 1;
        if (self.read_transfer) |transfer| {
            transfer.terminal = .selection_changed;
            self.finishRead(transfer) catch {};
        }
        const old = self.selection;
        self.selection = null;
        var cursor = self.offers;
        while (cursor) |offer| : (cursor = offer.next) {
            if (offer.proxy == proxy) {
                self.selection = offer;
                break;
            }
        }
        if (old) |offer| if (offer != self.selection) self.destroyOffer(offer);
        self.replaceCache(null, if (proxy == null) .empty else if (self.selection != null and self.selection.?.mime != null) .not_ready else .unavailable, null);
    }

    fn destroyOffer(self: *State, offer: *Offer) void {
        var link = &self.offers;
        while (link.*) |item| {
            if (item == offer) {
                link.* = item.next;
                break;
            }
            link = &item.next;
        }
        if (self.selection == offer) self.selection = null;
        offer.proxy.destroy();
        self.offer_count -= 1;
        self.gpa.destroy(offer);
    }

    fn destroySource(self: *State, source: *Source) void {
        var link = &self.sources;
        while (link.*) |item| {
            if (item == source) {
                link.* = item.next;
                break;
            }
            link = &item.next;
        }
        source.proxy.destroy();
        owned_text.wipeFree(self.gpa, source.text);
        self.source_count -= 1;
        self.gpa.destroy(source);
    }

    fn beginWrite(self: *State, source: *Source, fd: c_int, mime: []const u8) !void {
        errdefer closeFd(fd);
        if (source.cancelled) return error.SourceCancelled;
        if (Mime.parse(mime) == null) return error.UnsupportedMime;
        if (self.write_count >= max_writes) return error.Busy;
        try makeNonblocking(fd);
        if (linux.errno(linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC)) != .SUCCESS) return error.FcntlFailed;
        const deadline = deadlineNs(self.reactor.io);
        const transfer = try self.gpa.create(WriteTransfer);
        errdefer self.gpa.destroy(transfer);
        const copy = try self.gpa.dupe(u8, source.text);
        errdefer owned_text.wipeFree(self.gpa, copy);
        transfer.* = .{ .state = self, .source = source, .fd = fd, .text = copy, .next = self.writes };
        transfer.registration = try self.reactor.add(.{ .fd = fd, .events = std.posix.POLL.OUT, .deadline_ns = deadline, .userdata = transfer, .callback = writeReady });
        self.writes = transfer;
        self.write_count += 1;
    }

    fn finishRead(self: *State, transfer: *ReadTransfer) !void {
        // Never free userdata/close the borrowed fd before successful removal.
        if (transfer.registration) |id| try self.reactor.remove(id);
        transfer.registration = null;
        closeFd(transfer.fd);
        defer self.gpa.destroy(transfer);
        defer transfer.buffer.deinit(self.gpa);
        self.read_transfer = null;
        var result = transfer.request;
        if (transfer.terminal == null) transfer.buffer.validate() catch {
            transfer.terminal = .invalid_utf8;
        };
        if (transfer.terminal == null) {
            const bytes = self.gpa.dupe(u8, transfer.buffer.bytes.items) catch {
                transfer.terminal = .out_of_memory;
                self.completeFailure(result, transfer.terminal.?);
                return;
            };
            result.outcome = .{ .text = bytes };
            const cache = self.gpa.dupe(u8, bytes) catch {
                self.replaceCache(null, .failed, .out_of_memory);
                self.result = result;
                return;
            };
            self.replaceCache(cache, if (bytes.len == 0) .empty else .ready, null);
            self.result = result;
        } else self.completeFailure(result, transfer.terminal.?);
    }

    fn completeFailure(self: *State, result_: Result, failure_: Failure) void {
        var result = result_;
        result.outcome = .{ .failure = failure_ };
        self.result = result;
        // A previous read must never overwrite a newly announced selection.
        if (result.selection_revision == self.selection_revision)
            self.replaceCache(null, if (failure_ == .cancelled) .not_ready else .failed, failure_);
    }

    fn finishWrite(self: *State, transfer: *WriteTransfer) !void {
        if (transfer.registration) |id| try self.reactor.remove(id);
        transfer.registration = null;
        closeFd(transfer.fd);
        var link = &self.writes;
        while (link.*) |item| {
            if (item == transfer) {
                link.* = item.next;
                break;
            }
            link = &item.next;
        }
        self.write_count -= 1;
        owned_text.wipeFree(self.gpa, transfer.text);
        const source = transfer.source;
        self.gpa.destroy(transfer);
        if (source.cancelled) {
            var cursor = self.writes;
            while (cursor) |write| : (cursor = write.next) {
                if (write.source == source) return;
            }
            self.destroySource(source);
        }
    }
};

fn deviceListener(_: *wl.DataDevice, event: wl.DataDevice.Event, self: *State) void {
    switch (event) {
        .data_offer => |ev| {
            if (self.offer_count >= max_offers) {
                ev.id.destroy();
                return;
            }
            const offer = self.gpa.create(Offer) catch {
                ev.id.destroy();
                return;
            };
            offer.* = .{ .state = self, .proxy = ev.id, .next = self.offers };
            self.offers = offer;
            self.offer_count += 1;
            ev.id.setListener(*Offer, offerListener, offer);
        },
        .selection => |ev| self.selectionChanged(ev.id),
        .enter => |ev| {
            // Ignore DnD, but destroy its offer; do not keep foreign drag data.
            if (ev.id) |proxy| {
                var cursor = self.offers;
                while (cursor) |offer| : (cursor = offer.next) {
                    if (offer.proxy == proxy and offer != self.selection) {
                        self.destroyOffer(offer);
                        break;
                    }
                }
            }
        },
        .leave, .motion, .drop => {},
    }
}
fn offerListener(_: *wl.DataOffer, event: wl.DataOffer.Event, offer: *Offer) void {
    switch (event) {
        .offer => |ev| if (Mime.parse(std.mem.span(ev.mime_type))) |mime| {
            offer.mime = Mime.prefer(offer.mime, mime);
        },
        .source_actions, .action => {},
    }
}
fn sourceListener(_: *wl.DataSource, event: wl.DataSource.Event, source: *Source) void {
    const self = source.state;
    switch (event) {
        .send => |ev| self.beginWrite(source, ev.fd, std.mem.span(ev.mime_type)) catch {},
        .cancelled => {
            // The last successfully removed write destroys its cancelled source.
            source.cancelled = true;
            if (self.current_source == source) {
                self.current_source = null;
                self.invalidateSelection();
            }
            var cursor = self.writes;
            var found = false;
            while (cursor) |transfer| {
                cursor = transfer.next;
                if (transfer.source == source) {
                    found = true;
                    transfer.done = true;
                    self.finishWrite(transfer) catch {};
                }
            }
            if (!found) self.destroySource(source);
        },
        .target, .dnd_drop_performed, .dnd_finished, .action => {},
    }
}

fn readReady(userdata: *anyopaque, ready: reactor_api.Ready) !void {
    const transfer: *ReadTransfer = @ptrCast(@alignCast(userdata));
    if (transfer.terminal != null or transfer.eof) return transfer.state.finishRead(transfer);
    if (ready.timer_due) {
        transfer.terminal = .timeout;
        return transfer.state.finishRead(transfer);
    }
    if (ready.revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
        transfer.terminal = .io;
        return transfer.state.finishRead(transfer);
    }
    var buffer: [4096]u8 = undefined;
    defer owned_text.wipe(&buffer);
    var bytes: usize = 0;
    var calls: usize = 0;
    while (calls < callback_syscalls and bytes < callback_bytes) : (calls += 1) {
        const rc = linux.read(transfer.fd, &buffer, buffer.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    transfer.eof = true;
                    return transfer.state.finishRead(transfer);
                }
                bytes += rc;
                transfer.buffer.append(transfer.state.gpa, buffer[0..rc]) catch |err| {
                    transfer.terminal = if (err == error.TooLarge) .too_large else .out_of_memory;
                    return transfer.state.finishRead(transfer);
                };
            },
            .AGAIN => return,
            .INTR => continue,
            else => {
                transfer.terminal = .io;
                return transfer.state.finishRead(transfer);
            },
        }
    }
}
fn writeReady(userdata: *anyopaque, ready: reactor_api.Ready) !void {
    const transfer: *WriteTransfer = @ptrCast(@alignCast(userdata));
    if (transfer.done or ready.timer_due or ready.revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) {
        transfer.done = true;
        return transfer.state.finishWrite(transfer);
    }
    var bytes: usize = 0;
    var calls: usize = 0;
    while (calls < callback_syscalls and bytes < callback_bytes) : (calls += 1) {
        if (transfer.offset == transfer.text.len) {
            transfer.done = true;
            return transfer.state.finishWrite(transfer);
        }
        const text = transfer.text[transfer.offset..][0..@min(transfer.text.len - transfer.offset, callback_bytes - bytes)];
        const rc = writeWithoutSigpipe(transfer.fd, text);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    transfer.done = true;
                    return transfer.state.finishWrite(transfer);
                }
                transfer.offset += rc;
                bytes += rc;
            },
            .AGAIN => return,
            .INTR => continue,
            else => {
                transfer.done = true;
                return transfer.state.finishWrite(transfer);
            },
        }
    }
}
fn validateSet(text: []const u8, serial: u32) !void {
    if (serial == 0) return error.InvalidSerial;
    if (text.len > max_text_bytes) return error.TooLarge;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
}
fn closeFd(fd: c_int) void {
    _ = linux.close(fd);
}
fn makeNonblocking(fd: c_int) !void {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS) return error.FcntlFailed;
    const nonblock: linux.O = .{ .NONBLOCK = true };
    if (linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | @as(u32, @bitCast(nonblock)))) != .SUCCESS) return error.FcntlFailed;
}
fn deadlineNs(io: std.Io) u64 {
    const raw = std.Io.Clock.awake.now(io).nanoseconds;
    const now: u64 = if (raw < 0) 0 else @intCast(raw);
    return now +| transfer_timeout_ns;
}

/// Mask signals on only this thread for the bounded nonblocking write, so the
/// zero-time SIGPIPE drain cannot itself be interrupted. Preserve pre-existing
/// pending SIGPIPE and restore the exact mask, with no process-wide changes.
fn writeWithoutSigpipe(fd: c_int, text: []const u8) usize {
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, .PIPE);
    var old: linux.sigset_t = undefined;
    const blocked = linux.sigfillset();
    const block = linux.sigprocmask(linux.SIG.BLOCK, &blocked, &old);
    if (linux.errno(block) != .SUCCESS) return block;
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
    var pending = linux.sigemptyset();
    const rc_pending = linux.syscall2(.rt_sigpending, @intFromPtr(&pending), linux.NSIG / 8);
    if (linux.errno(rc_pending) != .SUCCESS) return rc_pending;
    const rc = linux.write(fd, text.ptr, text.len);
    if (linux.errno(rc) == .PIPE and !linux.sigismember(&pending, .PIPE)) {
        const zero: linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = linux.syscall4(.rt_sigtimedwait, @intFromPtr(&mask), 0, @intFromPtr(&zero), linux.NSIG / 8);
    }
    return rc;
}

test "MIME preference selects UTF-8 without accepting arbitrary binary" {
    try std.testing.expect(Mime.parse("image/png") == null);
    try std.testing.expect(Mime.parse("text/plain;charset=latin1") == null);
    var mime: ?Mime = null;
    inline for (.{ "text/plain", "UTF8_STRING", "text/plain;charset=UTF-8", "text/plain;charset=utf-8", "text/plain" }) |name| {
        mime = Mime.prefer(mime, Mime.parse(name).?);
    }
    try std.testing.expectEqual(Mime.utf8, mime.?);
}
test "serial and UTF-8 publication validation precedes Wayland" {
    try std.testing.expectError(error.InvalidSerial, validateSet("hello", 0));
    try std.testing.expectError(error.InvalidUtf8, validateSet(&.{0xff}, 7));
    try validateSet("", 7);
    try validateSet("hello", 0xffffffff);
}
test "receive buffer limits and UTF-8 final validation" {
    var buffer: Buffer = .{};
    defer buffer.deinit(std.testing.allocator);
    try buffer.append(std.testing.allocator, &.{0xc3});
    try std.testing.expectError(error.InvalidUtf8, buffer.validate());
    try buffer.append(std.testing.allocator, &.{0xa9});
    try buffer.validate();
    const large = try std.testing.allocator.alloc(u8, max_text_bytes);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    try std.testing.expectError(error.TooLarge, buffer.append(std.testing.allocator, large));
    try std.testing.expectEqual(@as(usize, 2), buffer.bytes.items.len);
    buffer.bytes.clearRetainingCapacity();
    try buffer.append(std.testing.allocator, large);
    try std.testing.expectError(error.TooLarge, buffer.append(std.testing.allocator, "x"));
    try validateSet(large, 1);
}
const BufferWipeObserver = struct {
    threadlocal var calls: usize = 0;
    threadlocal var first_capacity: usize = 0;
    threadlocal var last_capacity: usize = 0;
    threadlocal var nonzero: bool = false;

    fn reset() void {
        calls = 0;
        first_capacity = 0;
        last_capacity = 0;
        nonzero = false;
    }

    fn observe(bytes: []const u8) void {
        for (bytes) |byte| {
            if (byte != 0) nonzero = true;
        }
        if (bytes.len == 0) return;
        calls += 1;
        if (calls == 1) first_capacity = bytes.len;
        last_capacity = bytes.len;
    }
};

test "receive growth and disposal wipe full capacity without losing retained bytes" {
    BufferWipeObserver.reset();
    const previous_observer = owned_text.TestObserver.callback;
    owned_text.TestObserver.callback = BufferWipeObserver.observe;
    defer owned_text.TestObserver.callback = previous_observer;
    var storage: [16384]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const gpa = fixed.allocator();
    var buffer: Buffer = .{};
    defer buffer.deinit(gpa);
    try buffer.append(gpa, "secret");
    @memset(buffer.bytes.allocatedSlice()[buffer.bytes.items.len..], 0xa5);
    var incoming: [4097]u8 = undefined;
    @memset(&incoming, 'x');
    try buffer.append(gpa, &incoming);
    try std.testing.expectEqual(@as(usize, 1), BufferWipeObserver.calls);
    try std.testing.expectEqual(@as(usize, 4096), BufferWipeObserver.first_capacity);
    try std.testing.expectEqualStrings("secret", buffer.bytes.items[0..6]);
    try std.testing.expectEqualSlices(u8, &incoming, buffer.bytes.items[6..]);
    @memset(buffer.bytes.allocatedSlice()[buffer.bytes.items.len..], 0xa5);
    buffer.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), BufferWipeObserver.calls);
    try std.testing.expectEqual(@as(usize, 8192), BufferWipeObserver.last_capacity);
    try std.testing.expect(!BufferWipeObserver.nonzero);
    try std.testing.expectEqual(@as(usize, 0), buffer.bytes.capacity);
}

test "receive growth OOM retains bytes until full-capacity disposal" {
    BufferWipeObserver.reset();
    const previous_observer = owned_text.TestObserver.callback;
    owned_text.TestObserver.callback = BufferWipeObserver.observe;
    defer owned_text.TestObserver.callback = previous_observer;
    var storage: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const gpa = fixed.allocator();
    var buffer: Buffer = .{};
    defer buffer.deinit(gpa);
    try buffer.append(gpa, "secret");
    @memset(buffer.bytes.allocatedSlice()[buffer.bytes.items.len..], 0xa5);
    var incoming: [4097]u8 = undefined;
    @memset(&incoming, 'x');
    try std.testing.expectError(error.OutOfMemory, buffer.append(gpa, &incoming));
    try std.testing.expectEqual(@as(usize, 0), BufferWipeObserver.calls);
    try std.testing.expectEqualStrings("secret", buffer.bytes.items);
    buffer.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), BufferWipeObserver.calls);
    try std.testing.expectEqual(@as(usize, 4096), BufferWipeObserver.last_capacity);
    try std.testing.expect(!BufferWipeObserver.nonzero);
    try std.testing.expectEqual(@as(usize, 0), fixed.end_index);
}

test "receive growth copies incoming aliases before wiping the old allocation" {
    BufferWipeObserver.reset();
    const previous_observer = owned_text.TestObserver.callback;
    owned_text.TestObserver.callback = BufferWipeObserver.observe;
    defer owned_text.TestObserver.callback = previous_observer;
    var buffer: Buffer = .{};
    defer buffer.deinit(std.testing.allocator);
    const seed: [4096]u8 = @splat('q');
    try buffer.append(std.testing.allocator, &seed);
    const incoming = buffer.bytes.items[0..7];
    try buffer.append(std.testing.allocator, incoming);
    try std.testing.expectEqualSlices(u8, &seed, buffer.bytes.items[0..seed.len]);
    try std.testing.expectEqualStrings("qqqqqqq", buffer.bytes.items[seed.len..]);
    try std.testing.expectEqual(@as(usize, 1), BufferWipeObserver.calls);
    try std.testing.expectEqual(@as(usize, 4096), BufferWipeObserver.first_capacity);
    buffer.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), BufferWipeObserver.calls);
    try std.testing.expectEqual(@as(usize, 8192), BufferWipeObserver.last_capacity);
    try std.testing.expect(!BufferWipeObserver.nonzero);
}

test "result preserves original delayed paste target and generation" {
    var result: Result = .{ .request_id = 4, .target = 91, .generation = 7, .selection_revision = 3, .outcome = .{ .text = try std.testing.allocator.dupe(u8, "synthetic") } };
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.matches(91, 7));
    try std.testing.expect(!result.matches(91, 8));
    try std.testing.expect(!result.matches(92, 7));
}
test "offline state distinguishes unavailable empty and unknown, cancels result" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    const display: *wl.Display = @ptrFromInt(1);
    const state = try State.init(std.testing.allocator, display, null, null, &reactor);
    defer state.deinit();
    try std.testing.expect(!state.capability());
    try std.testing.expectEqual(Status.unavailable, state.status());
    try std.testing.expect(state.cachedText() == null);
    const id = try state.requestText(15, 2);
    try std.testing.expectError(error.Busy, state.requestText(16, 3));
    try state.cancelRequest(id);
    var result = state.takeResult().?;
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(Failure.cancelled, result.outcome.failure);
    try std.testing.expect(result.matches(15, 2));
    state.replaceCache(null, .unknown, null);
    try std.testing.expect(state.cachedText() == null);
    state.replaceCache(null, .not_ready, null);
    try std.testing.expect(state.cachedText() == null);
    state.replaceCache(null, .empty, null);
    try std.testing.expectEqualStrings("", state.cachedText().?);
    const empty_id = try state.requestText(20, 5);
    var empty = state.takeResult().?;
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqual(empty_id, empty.request_id);
    try std.testing.expectEqualStrings("", empty.outcome.text);
}

// Synthetic local pipes exercise transport only: never connect to a display,
// inspect the desktop clipboard, publish a selection, or read clipboard history.
fn testReadPipe(state: *State) !c_int {
    var fds: [2]c_int = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.PipeFailed;
    errdefer {
        closeFd(fds[0]);
        closeFd(fds[1]);
    }
    const transfer = try state.gpa.create(ReadTransfer);
    errdefer state.gpa.destroy(transfer);
    transfer.* = .{ .state = state, .fd = fds[0], .request = .{ .request_id = 1, .target = 41, .generation = 9, .selection_revision = state.selection_revision, .outcome = .{ .failure = .not_ready } } };
    transfer.registration = try state.reactor.add(.{ .fd = fds[0], .events = std.posix.POLL.IN, .deadline_ns = deadlineNs(state.reactor.io), .userdata = transfer, .callback = readReady });
    state.read_transfer = transfer;
    state.cache_status = .not_ready;
    state.cache_revision +%= 1;
    return fds[1];
}
fn testState(gpa: std.mem.Allocator, reactor: *Reactor) !*State {
    return State.init(gpa, @ptrFromInt(1), null, null, reactor);
}

test "synthetic read handles EAGAIN partial UTF-8 and EOF without waiting" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    const state = try testState(std.testing.allocator, &reactor);
    defer state.deinit();
    const writer = try testReadPipe(state);
    var writer_open = true;
    defer if (writer_open) closeFd(writer);
    const transfer = state.read_transfer.?;
    const registration = transfer.registration.?;
    try readReady(transfer, .{ .revents = std.posix.POLL.IN });
    try std.testing.expect(state.read_transfer != null);
    try std.testing.expectEqual(@as(usize, 0), transfer.buffer.bytes.items.len);
    try std.testing.expectEqual(@as(usize, 1), linux.write(writer, &.{0xc3}, 1));
    try readReady(transfer, .{ .revents = std.posix.POLL.IN });
    try std.testing.expectEqual(@as(usize, 1), transfer.buffer.bytes.items.len);
    try std.testing.expectEqual(@as(usize, 1), linux.write(writer, &.{0xa9}, 1));
    closeFd(writer);
    writer_open = false;
    try readReady(transfer, .{ .revents = std.posix.POLL.IN | std.posix.POLL.HUP });
    try std.testing.expect(state.read_transfer == null);
    try std.testing.expectError(error.InvalidSource, reactor.remove(registration));
    var result = state.takeResult().?;
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.matches(41, 9));
    try std.testing.expectEqualSlices(u8, &.{ 0xc3, 0xa9 }, result.outcome.text);
    try std.testing.expectEqualSlices(u8, result.outcome.text, state.cachedText().?);
}
test "synthetic read timeout IO failure invalid UTF-8 and cancellation" {
    inline for (.{ Failure.timeout, Failure.io, Failure.invalid_utf8, Failure.cancelled, Failure.selection_changed }) |expected| {
        var reactor = Reactor.init(std.testing.allocator, std.testing.io);
        defer reactor.deinit();
        const state = try testState(std.testing.allocator, &reactor);
        defer state.deinit();
        const writer = try testReadPipe(state);
        defer closeFd(writer);
        const transfer = state.read_transfer.?;
        const fd = transfer.fd;
        switch (expected) {
            .timeout => try readReady(transfer, .{ .timer_due = true }),
            .io => try readReady(transfer, .{ .revents = std.posix.POLL.NVAL }),
            .invalid_utf8 => {
                try transfer.buffer.append(std.testing.allocator, &.{0xff});
                transfer.eof = true;
                try readReady(transfer, .{});
            },
            .cancelled => {
                try std.testing.expectError(error.InvalidRequest, state.cancelRequest(2));
                try state.cancelRequest(1);
            },
            .selection_changed => state.selectionChanged(null),
            else => unreachable,
        }
        try std.testing.expect(state.read_transfer == null);
        try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
        var result = state.takeResult().?;
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(expected, result.outcome.failure);
        try std.testing.expect(result.matches(41, 9));
        if (expected == .selection_changed) try std.testing.expectEqual(Status.empty, state.status());
    }
}
test "failed reactor removal retains owned fd and userdata until maintenance" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var reactor = Reactor.init(failing.allocator(), std.testing.io);
    defer reactor.deinit();
    const state = try testState(std.testing.allocator, &reactor);
    defer state.deinit();
    const writer = try testReadPipe(state);
    defer closeFd(writer);
    const transfer = state.read_transfer.?;
    const fd = transfer.fd;
    failing.fail_index = failing.alloc_index;
    reactor.dispatching = true;
    try std.testing.expectError(error.OutOfMemory, readReady(transfer, .{ .timer_due = true }));
    try std.testing.expectError(error.ReentrantMaintenance, state.maintain());
    reactor.dispatching = false;
    try std.testing.expect(state.read_transfer == transfer);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    try state.maintain();
    try std.testing.expect(state.read_transfer == null);
    try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    var result = state.takeResult().?;
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(Failure.timeout, result.outcome.failure);
}
test "source send failure timeout and unsupported MIME always close given fd" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    const state = try testState(std.testing.allocator, &reactor);
    defer state.deinit();
    var source: Source = .{ .state = state, .proxy = @ptrFromInt(1), .text = @constCast("synthetic") };
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })));
    defer closeFd(fds[0]);
    try std.testing.expectError(error.UnsupportedMime, state.beginWrite(&source, fds[1], "image/png"));
    try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fds[1], linux.F.GETFD, 0)));
    inline for (.{ true, false }) |timeout| {
        var pipe: [2]c_int = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true })));
        defer closeFd(pipe[0]);
        try state.beginWrite(&source, pipe[1], "text/plain");
        try writeReady(state.writes.?, if (timeout) .{ .timer_due = true } else .{ .revents = std.posix.POLL.ERR });
        try std.testing.expect(state.writes == null);
        try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(pipe[1], linux.F.GETFD, 0)));
    }
}
test "synthetic source write advances partial data and EAGAIN without blocking" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    const state = try testState(std.testing.allocator, &reactor);
    defer state.deinit();
    const text = try std.testing.allocator.alloc(u8, 128 * 1024);
    defer std.testing.allocator.free(text);
    @memset(text, 's');
    var source: Source = .{ .state = state, .proxy = @ptrFromInt(1), .text = text };
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })));
    defer closeFd(fds[0]);
    try state.beginWrite(&source, fds[1], "text/plain;charset=utf-8");
    const transfer = state.writes.?;
    try writeReady(transfer, .{ .revents = std.posix.POLL.OUT });
    try std.testing.expect(transfer.offset > 0 and transfer.offset <= callback_bytes);
    const offset = transfer.offset;
    try writeReady(transfer, .{ .revents = std.posix.POLL.OUT });
    try std.testing.expectEqual(offset, transfer.offset);
    var buffer: [16384]u8 = undefined;
    var received: usize = 0;
    var iterations: usize = 0;
    while (state.writes != null and iterations < 128) : (iterations += 1) {
        while (true) {
            const rc = linux.read(fds[0], &buffer, buffer.len);
            if (linux.errno(rc) == .AGAIN or rc == 0) break;
            try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
            for (buffer[0..rc]) |byte| try std.testing.expectEqual(@as(u8, 's'), byte);
            received += rc;
        }
        try writeReady(state.writes.?, .{ .revents = std.posix.POLL.OUT });
    }
    try std.testing.expect(state.writes == null);
    while (true) {
        const rc = linux.read(fds[0], &buffer, buffer.len);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        if (rc == 0) break;
        received += rc;
    }
    try std.testing.expectEqual(text.len, received);
}
test "closed source receiver cannot terminate process through SIGPIPE" {
    var pipe: [2]c_int = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })));
    closeFd(pipe[0]);
    defer closeFd(pipe[1]);
    try std.testing.expectEqual(linux.E.PIPE, linux.errno(writeWithoutSigpipe(pipe[1], "synthetic")));
}
fn testAllocationLifecycle(gpa: std.mem.Allocator) !void {
    var reactor = Reactor.init(gpa, std.testing.io);
    defer reactor.deinit();
    const state = try testState(gpa, &reactor);
    defer state.deinit();
    const writer = try testReadPipe(state);
    defer closeFd(writer);
    try state.read_transfer.?.buffer.append(gpa, "synthetic allocation test");
    // deinit removes a live registration before closing/freeing its transfer.
    state.replaceCache(try gpa.dupe(u8, "cached"), .ready, null);
}
test "allocation failures unwind state cache buffer and registration lifecycle" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testAllocationLifecycle, .{});
}
fn testSendAllocationLifecycle(gpa: std.mem.Allocator) !void {
    var reactor = Reactor.init(gpa, std.testing.io);
    defer reactor.deinit();
    const state = try testState(gpa, &reactor);
    defer state.deinit();
    var source: Source = .{ .state = state, .proxy = @ptrFromInt(1), .text = @constCast("synthetic allocation send") };
    var pipe: [2]c_int = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.PipeFailed;
    defer closeFd(pipe[0]);
    // beginWrite owns pipe[1] even on OutOfMemory; deinit owns it on success.
    state.beginWrite(&source, pipe[1], "text/plain") catch |err| {
        try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(pipe[1], linux.F.GETFD, 0)));
        return err;
    };
}
test "source send allocation failures unwind owned event fd and text" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testSendAllocationLifecycle, .{});
}

test "cache revision changes during transfer preserve selection revision" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    const state = try testState(std.testing.allocator, &reactor);
    defer state.deinit();
    state.selection_revision = 37;
    const selection_revision = state.selectionRevision();
    const before_request = state.revision();
    const writer = try testReadPipe(state);
    defer closeFd(writer);
    try std.testing.expect(state.revision() != before_request);
    try std.testing.expectEqual(selection_revision, state.selectionRevision());
    const during_transfer = state.revision();
    const transfer = state.read_transfer.?;
    try transfer.buffer.append(std.testing.allocator, "synthetic");
    transfer.eof = true;
    try readReady(transfer, .{});
    try std.testing.expect(state.revision() != during_transfer);
    try std.testing.expectEqual(selection_revision, state.selectionRevision());
    var result = state.takeResultFor(1).?;
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(selection_revision, result.selection_revision);
    try std.testing.expectEqualStrings("synthetic", result.outcome.text);
}

test "taking a mismatched request preserves the result and its ownership" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    const state = try testState(std.testing.allocator, &reactor);
    defer state.deinit();
    try std.testing.expect(state.takeResultFor(1) == null);
    state.replaceCache(try std.testing.allocator.dupe(u8, "owned"), .ready, null);
    const id = try state.requestText(41, 9);
    try std.testing.expect(state.takeResultFor(id + 1) == null);
    try std.testing.expectError(error.Busy, state.requestText(42, 10));
    var result = state.takeResultFor(id).?;
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.matches(41, 9));
    try std.testing.expectEqualStrings("owned", result.outcome.text);
    try std.testing.expect(state.takeResultFor(id) == null);
}
