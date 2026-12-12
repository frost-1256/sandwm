const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // wlroots 0.20 is the version pinned by the dev shell. Linking through
    // pkg-config also supplies the correct include paths (wlroots keeps its
    // headers in include/wlroots-0.20).
    const system_libraries = [_][]const u8{
        "wlroots-0.20",
        "wayland-server",
        "xkbcommon",
        "pixman-1",
        "luajit",
        "libdrm",
        "libinput",
        "egl",
        "glesv2",
    };

    // Generate the xdg-shell protocol bindings at build time. The XML lives in
    // the wayland-protocols package, whose data directory pkg-config knows.
    const wayland_protocols_dir = std.mem.trim(
        u8,
        b.run(&.{ "pkg-config", "--variable=pkgdatadir", "wayland-protocols" }),
        " \t\r\n",
    );
    const xdg_shell_xml = b.pathJoin(&.{
        wayland_protocols_dir,
        "stable",
        "xdg-shell",
        "xdg-shell.xml",
    });

    const header_step = b.addSystemCommand(&.{ "wayland-scanner", "server-header" });
    header_step.addArg(xdg_shell_xml);
    const xdg_shell_header = header_step.addOutputFileArg("xdg-shell-protocol.h");

    const code_step = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
    code_step.addArg(xdg_shell_xml);
    const xdg_shell_code = code_step.addOutputFileArg("xdg-shell-protocol.c");

    const exe = b.addExecutable(.{
        .name = "sandwm",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    configureCompile(exe, &system_libraries, xdg_shell_header, xdg_shell_code);

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run sandwm");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    configureCompile(unit_tests, &system_libraries, xdg_shell_header, xdg_shell_code);

    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}

fn configureCompile(
    compile: *std.Build.Step.Compile,
    system_libraries: []const []const u8,
    xdg_shell_header: std.Build.LazyPath,
    xdg_shell_code: std.Build.LazyPath,
) void {
    compile.linkLibC();
    for (system_libraries) |lib| compile.linkSystemLibrary(lib);
    compile.addIncludePath(xdg_shell_header.dirname());
    compile.addCSourceFile(.{
        .file = xdg_shell_code,
        .flags = &.{"-std=c11"},
    });
}
