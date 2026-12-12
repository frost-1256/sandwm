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
    const wayland_protocols_dir = pkgConfigVariable(b, "wayland-protocols");
    const xdg_shell_xml = b.pathJoin(&.{
        wayland_protocols_dir,
        "stable",
        "xdg-shell",
        "xdg-shell.xml",
    });

    const xdg_shell_header = generateProtocol(
        b,
        "server-header",
        xdg_shell_xml,
        "xdg-shell-protocol.h",
    );
    const xdg_shell_code = generateProtocol(
        b,
        "private-code",
        xdg_shell_xml,
        "xdg-shell-protocol.c",
    );

    // wlroots 0.20 ships `wlr/types/wlr_layer_shell_v1.h` but not the generated
    // protocol header it includes. wlr-protocols provides the canonical XML.
    const wlr_protocols_dir = pkgConfigVariable(b, "wlr-protocols");
    const layer_shell_xml = b.pathJoin(&.{
        wlr_protocols_dir,
        "unstable",
        "wlr-layer-shell-unstable-v1.xml",
    });
    const layer_shell_header = generateProtocol(
        b,
        "server-header",
        layer_shell_xml,
        "wlr-layer-shell-unstable-v1-protocol.h",
    );
    const layer_shell_code = generateProtocol(
        b,
        "private-code",
        layer_shell_xml,
        "wlr-layer-shell-unstable-v1-protocol.c",
    );

    const output_power_xml = b.pathJoin(&.{
        wlr_protocols_dir,
        "unstable",
        "wlr-output-power-management-unstable-v1.xml",
    });
    const output_power_header = generateProtocol(
        b,
        "server-header",
        output_power_xml,
        "wlr-output-power-management-unstable-v1-protocol.h",
    );
    const output_power_code = generateProtocol(
        b,
        "private-code",
        output_power_xml,
        "wlr-output-power-management-unstable-v1-protocol.c",
    );

    const protocols = ProtocolSources{
        .headers = &.{ xdg_shell_header, layer_shell_header, output_power_header },
        .codes = &.{ xdg_shell_code, layer_shell_code, output_power_code },
    };

    const exe = b.addExecutable(.{
        .name = "sandwm",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    configureCompile(exe, &system_libraries, protocols);
    b.installArtifact(exe);

    // `sandctl` talks to the running compositor over its Unix socket and only
    // needs libc + Zig's standard library.
    const sandctl = b.addExecutable(.{
        .name = "sandctl",
        .root_source_file = b.path("src/sandctl.zig"),
        .target = target,
        .optimize = optimize,
    });
    sandctl.linkLibC();
    b.installArtifact(sandctl);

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
    configureCompile(unit_tests, &system_libraries, protocols);

    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}

const ProtocolSources = struct {
    headers: []const std.Build.LazyPath,
    codes: []const std.Build.LazyPath,
};

fn pkgConfigVariable(b: *std.Build, package: []const u8) []const u8 {
    return std.mem.trim(
        u8,
        b.run(&.{ "pkg-config", "--variable=pkgdatadir", package }),
        " \t\r\n",
    );
}

fn generateProtocol(
    b: *std.Build,
    comptime scanner_mode: []const u8,
    xml_path: []const u8,
    output_name: []const u8,
) std.Build.LazyPath {
    const step = b.addSystemCommand(&.{ "wayland-scanner", scanner_mode });
    step.addArg(xml_path);
    return step.addOutputFileArg(output_name);
}

fn configureCompile(
    compile: *std.Build.Step.Compile,
    system_libraries: []const []const u8,
    protocols: ProtocolSources,
) void {
    compile.linkLibC();
    for (system_libraries) |lib| compile.linkSystemLibrary(lib);
    for (protocols.headers) |header| compile.addIncludePath(header.dirname());
    for (protocols.codes) |code| {
        compile.addCSourceFile(.{
            .file = code,
            .flags = &.{"-std=c11"},
        });
    }
}
