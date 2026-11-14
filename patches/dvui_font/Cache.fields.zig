active_generation: u64 = 0,
coverage_miss: ?Pipeline.MissFn = null,
coverage_context: ?*anyopaque = null,
coverage_misses: std.AutoHashMapUnmanaged(u64, void) = .empty,
