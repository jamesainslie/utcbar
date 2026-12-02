// SPDX-License-Identifier: Apache-2.0

const std = @import("std");
const builtin = @import("builtin");

const minimum_macos: std.SemanticVersion = .{ .major = 13, .minor = 0, .patch = 0 };

pub fn build(b: *std.Build) void {
    // The app only runs on macOS. Off a Mac, cross-compile for Apple Silicon
    // unless -Dtarget says otherwise. No macOS SDK is needed because AppKit is
    // loaded at runtime (see src/objc.zig).
    var query = b.standardTargetOptionsQueryOnly(.{
        .default_target = if (builtin.os.tag == .macos)
            .{}
        else
            .{ .cpu_arch = .aarch64, .os_tag = .macos },
    });
    // Zig defaults to the newest macOS it knows, or to the host's version for
    // a native build. Match LSMinimumSystemVersion in macos/Info.plist
    // instead, unless -Dtarget names a version.
    if ((query.os_tag orelse builtin.os.tag) == .macos and query.os_version_min == null) {
        query.os_version_min = .{ .semver = minimum_macos };
    }
    const target = b.resolveTargetQuery(query);
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSmall });

    // Formatting and login item logic is platform independent, so test it on
    // the host. The step is registered before the target check so that
    // `zig build test` works with any -Dtarget.
    const test_step = b.step("test", "Run unit tests");
    for ([_][]const u8{ "src/clock.zig", "src/login.zig" }) |path| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = b.graph.host,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    if (target.result.os.tag != .macos) {
        const fail = b.addFail(b.fmt("utcbar targets macOS only, got -Dtarget={s}", .{@tagName(target.result.os.tag)}));
        b.getInstallStep().dependOn(&fail.step);
        return;
    }

    const exe = b.addExecutable(.{
        .name = "utcbar",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    // zig-out/UTCBar.app
    const bundle = "UTCBar.app/Contents";
    const install_exe = b.addInstallArtifact(exe, .{
        .dest_dir = .{ .override = .{ .custom = bundle ++ "/MacOS" } },
    });
    const install_plist = b.addInstallFileWithDir(b.path("macos/Info.plist"), .{ .custom = bundle }, "Info.plist");
    b.getInstallStep().dependOn(&install_exe.step);
    b.getInstallStep().dependOn(&install_plist.step);
}
