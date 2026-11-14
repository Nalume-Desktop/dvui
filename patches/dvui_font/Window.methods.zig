/// Validate a complete generation before publication. Bytes/variation strings are
/// borrowed from the service and remain leased until retire/discard returns.
/// Call outside begin/end. The owning renderer context must be current.
pub fn stageFontSources(self: *Self, sources: []const dvui.Font.Source) !void {
    if (sources.len == 0) return error.EmptyFontGeneration;
    const generation = sources[0].generation;
    if (generation == 0) return error.InvalidFontGeneration;
    for (self.fonts.database.items) |existing| {
        if (existing.generation == generation) return error.DuplicateFontGeneration;
    }
    for (sources, 0..) |source, index| {
        if (source.generation != generation or source.identity == 0 or source.allocator != null or
            source.bytes.len == 0 or source.familyName().len == 0) return error.InvalidFontSource;
        if (source.variations.len != 0) return error.UnsupportedVariation;
        if (!dvui.useFreeType and source.face_index != 0) return error.UnsupportedFaceIndex;
        for (source.matrix) |value| {
            if (!std.math.isFinite(value) or value < -32768 or value >= 32768) return error.InvalidFontTransform;
        }
        if (!dvui.useFreeType and (source.embolden or !std.mem.eql(f64, &source.matrix, &.{ 1, 0, 0, 1 })))
            return error.UnsupportedFontTransform;
        if (source.hint_style < 0 or source.hint_style > 3) return error.InvalidHintStyle;
        if (!dvui.useFreeType and (!source.antialias or !source.hinting or source.autohint or !source.embedded_bitmap or source.hint_style != 3))
            return error.UnsupportedRasterParameters;
        for (sources[0..index]) |prior| {
            if (source.identity == prior.identity and std.mem.eql(u8, source.familyName(), prior.familyName()) and
                source.weight == prior.weight and source.style == prior.style) return error.DuplicateFontSource;
        }
        const font = source.font().withSize(16);
        var entry = try dvui.Font.Cache.Entry.init(self.gpa, source, font, false);
        entry.deinit(self.gpa, self.backend);
    }
    try self.fonts.database.appendSlice(self.gpa, sources);
}

/// Allocation-free commit. Controller stages every view before committing any.
/// Aliases must change for each generation. Preview aliases are usable when staged.
pub fn publishFontGeneration(self: *Self, generation: u64, miss: ?dvui.Font.Pipeline.MissFn, context: ?*anyopaque) void {
    var ready = false;
    for (self.fonts.database.items) |source| {
        if (source.generation == generation) {
            ready = true;
            break;
        }
    }
    std.debug.assert(ready);
    std.debug.assert(self.font_epoch != std.math.maxInt(u64));
    self.fonts.active_generation = generation;
    self.fonts.coverage_miss = miss;
    self.fonts.coverage_context = context;
    self.fonts.coverage_misses.clearRetainingCapacity();
    self.font_epoch += 1;
    // Minimums contain font-dependent parent aggregates as well as text leaves.
    // Preserve IDs, data_store, focus, selection, scroll, text and IME state.
    self.min_sizes.map.clearRetainingCapacity();
    self.min_sizes.retain_map.clearRetainingCapacity();
    self.refreshWindow(@src(), null);
}

/// Restore cached-miss eligibility after rejecting a fallback candidate. This
/// changes neither registered sources nor active generation. Generation matching
/// also permits a staged preview and ignores failures from retired snapshots.
/// Call at the render-sweep boundary, once for each newly rejected candidate.
pub fn retryFontCoverage(self: *Self, generation: u64) void {
    var registered = false;
    for (self.fonts.database.items) |source| {
        if (source.generation == generation) {
            registered = true;
            break;
        }
    }
    if (!registered) return;
    self.fonts.coverage_misses.clearRetainingCapacity();
    // Cached layouts must traverse the cluster resolver again to enqueue a miss.
    std.debug.assert(self.font_epoch != std.math.maxInt(u64));
    self.font_epoch += 1;
    self.refreshWindow(@src(), null);
}

/// Explicit retirement also works for paused menu ancestors that never render
/// again. Call after old render commands/end have drained, in this view's context.
/// Neither Window nor Source owns the borrowed service blob.
pub fn retireFontGeneration(self: *Self, generation: u64) void {
    std.debug.assert(generation != self.fonts.active_generation);
    // Remove one key at a time; removing while iterating can invalidate iterators.
    while (true) {
        var victim: ?u64 = null;
        var it = self.fonts.cache.iterator();
        while (it.next()) |item| {
            if (item.value_ptr.source_generation == generation) {
                victim = item.key_ptr.*;
                break;
            }
        }
        const key = victim orelse break;
        if (self.fonts.cache.fetchRemove(key)) |kv| {
            var entry = kv.value;
            entry.deinit(self.gpa, self.backend);
        }
    }
    var i: usize = 0;
    while (i < self.fonts.database.items.len) {
        if (self.fonts.database.items[i].generation == generation) {
            _ = self.fonts.database.orderedRemove(i);
        } else i += 1;
    }
}
pub fn discardFontGeneration(self: *Self, generation: u64) void {
    self.retireFontGeneration(generation);
}
