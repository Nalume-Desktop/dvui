const std = @import("std");
const Scanner = @import("wayland").Scanner;

pub const Backend = enum { wayland, testing };
const dynamic_link: std.Build.Module.LinkSystemLibraryOptions = .{
    .preferred_link_mode = .dynamic,
    .search_strategy = .mode_first,
};

pub fn build(b: *std.Build) void {
    if (b.graph.environ_map.get("PKG_CONFIG")) |value| {
        if (value.len == 0) _ = b.graph.environ_map.swapRemove("PKG_CONFIG");
    }
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const backend = b.option(Backend, "backend", "Platform backend (default: wayland)") orelse .wayland;
    const native_types = b.option(bool, "native-types", "Expose native backend types with the testing DVUI instance") orelse false;
    _ = b.systemIntegrationOption("freetype", .{ .default = true });
    const upstream = if (backend == .wayland)
        b.dependency("upstream", .{ .target = target, .optimize = optimize, .backend = .custom, .renderer = .opengl, .libc = true, .freetype = true, .@"stb-image" = true, .tvg = true })
    else
        b.dependency("upstream", .{ .target = target, .optimize = optimize, .backend = .testing, .libc = true, .freetype = true, .@"stb-image" = true, .tvg = true });
    const dvui = upstream.module(if (backend == .wayland) "dvui" else "dvui_testing");
    @import("patches/dvui_font_patch.zig").apply(b, upstream, dvui) catch |err|
        std.debug.panic("DVUI font patch failed: {s}", .{@errorName(err)});
    @import("patches/dvui_scrollbar_patch.zig").apply(b, upstream, dvui) catch |err|
        std.debug.panic("DVUI scrollbar patch failed: {s}", .{@errorName(err)});
    b.modules.put(b.allocator, "dvui", dvui) catch @panic("OOM");

    const checks = b.addModule("font-native-checks", .{
        .root_source_file = b.path("patches/dvui_font/NativeChecks.zig"),
        .target = target,
        .optimize = optimize,
    });
    checks.addImport("dvui", dvui);
    const tests = b.step("test", "Run DVUI patch and backend regression tests");
    inline for (.{ "dvui_clipboard_patch.zig", "dvui_font_patch.zig", "dvui_scrollbar_patch.zig" }) |file| {
        const module = b.createModule(.{ .root_source_file = b.path("patches/" ++ file), .target = target, .optimize = optimize });
        addTests(b, tests, module);
    }

    if (backend == .wayland or native_types) {
        const scanner = Scanner.create(b, .{});
        const wayland = b.addModule("wayland", .{ .root_source_file = scanner.result, .target = target, .optimize = optimize });
        wayland.linkSystemLibrary("wayland-client", dynamic_link);
        scanner.generate("zwlr_foreign_toplevel_manager_v1", 3);
        scanner.generate("zwlr_layer_shell_v1", 4);
        scanner.generate("zwlr_screencopy_manager_v1", 3);
        scanner.generate("ext_workspace_manager_v1", 1);
        scanner.generate("wl_output", 4);
        scanner.generate("wl_compositor", 4);
        scanner.generate("wl_seat", 9);
        scanner.generate("wl_shm", 2);
        scanner.generate("wl_data_device_manager", 3);
        scanner.generate("xdg_wm_base", 6);
        scanner.generate("xdg_activation_v1", 1);
        scanner.generate("zwp_linux_dmabuf_v1", 5);
        scanner.generate("wp_viewporter", 1);
        scanner.generate("zwp_text_input_manager_v3", 1);
        scanner.generate("zwp_input_method_manager_v2", 1);
        scanner.generate("wp_fractional_scale_manager_v1", 1);
        scanner.generate("wp_cursor_shape_manager_v1", 1);
        b.step("build-protocols", "Generate backend protocol bindings").dependOn(&scanner.run.step);
        const xkb = b.dependency("xkbcommon", .{}).module("xkbcommon");
        const gl = b.dependency("zgl", .{ .target = target, .optimize = optimize }).module("zgl");
        b.modules.put(b.allocator, "xkb", xkb) catch @panic("OOM");
        b.modules.put(b.allocator, "zgl", gl) catch @panic("OOM");
        const platform = b.addModule(if (backend == .wayland) "backend" else "backend-types", .{
            .root_source_file = b.path("backends/wayland.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        platform.addImport("dvui", dvui);
        platform.addImport("wayland", wayland);
        platform.addImport("xkb", xkb);
        platform.addImport("gl", gl);
        if (backend == .wayland) {
            inline for (.{ "xkbcommon", "wayland-egl", "EGL", "GLESv2" }) |library| platform.linkSystemLibrary(library, dynamic_link);
            dvui.addImport("backend", platform);
            @import("patches/dvui_opengl_blend_patch.zig").apply(b, upstream, dvui) catch |err|
                std.debug.panic("DVUI OpenGL patch failed: {s}", .{@errorName(err)});
            addTests(b, tests, platform);
            const mock = b.createModule(.{ .root_source_file = b.path("backends/wayland/egl_mock_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
            mock.addImport("wayland", b.createModule(.{ .root_source_file = b.path("backends/wayland/protocol_test_stub.zig"), .target = target, .optimize = optimize }));
            addTests(b, tests, mock);
        }
    }
}

fn addTests(b: *std.Build, step: *std.Build.Step, module: *std.Build.Module) void {
    const tests = b.addTest(.{ .use_llvm = true, .root_module = module });
    step.dependOn(&b.addRunArtifact(tests).step);
}
