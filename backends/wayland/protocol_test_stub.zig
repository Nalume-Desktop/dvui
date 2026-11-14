//! Type-only protocol bindings for standalone event-loop and EGL ABI tests.
//! These functions never open a socket; production imports generated Wayland.
const std = @import("std");

pub const client = struct {
    pub const wl = struct {
        pub const Surface = opaque {};
        pub const Display = opaque {
            pub fn dispatchPending(_: *@This()) std.posix.E {
                return .SUCCESS;
            }
            pub fn prepareRead(_: *@This()) bool {
                return true;
            }
            pub fn getError(_: *@This()) c_int {
                return 0;
            }
            pub fn getFd(_: *@This()) c_int {
                return -1;
            }
            pub fn cancelRead(_: *@This()) void {}
            pub fn readEvents(_: *@This()) std.posix.E {
                return .SUCCESS;
            }
            pub fn flush(_: *@This()) std.posix.E {
                return .SUCCESS;
            }
        };
    };
};
