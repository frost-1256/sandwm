const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "sandwm",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe.linkLibC();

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
    for (system_libraries) |lib| exe.linkSystemLibrary(lib);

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
    exe.addIncludePath(xdg_shell_header.dirname());

    const code_step = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
    code_step.addArg(xdg_shell_xml);
    const xdg_shell_code = code_step.addOutputFileArg("xdg-shell-protocol.c");
    exe.addCSourceFile(.{
        .file = xdg_shell_code,
        .flags = &.{"-std=c11"},
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run sandwm");
    run_step.dependOn(&run_cmd.step);
}
