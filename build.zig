const std = @import("std");

pub fn build(builder: *std.Build) void {
    const target = builder.standardTargetOptions(.{});
    const optimize: std.builtin.OptimizeMode = .ReleaseSafe;
    const translated = builder.addTranslateC(.{
        .root_source_file = builder.path("windows_api.h"),
        .target = target,
        .optimize = optimize,
    });
    const executable = builder.addExecutable(.{
        .name = "DwmReset",
        .root_module = builder.createModule(.{
            .root_source_file = builder.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "win", .module = translated.createModule() }},
        }),
        .win32_manifest = builder.path("app.manifest"),
    });
    executable.subsystem = .Windows;
    for ([_][]const u8{ "kernel32", "user32", "comctl32", "advapi32", "psapi", "wintrust", "crypt32", "shell32" }) |library| {
        executable.root_module.linkSystemLibrary(library, .{});
    }
    builder.installArtifact(executable);
}
