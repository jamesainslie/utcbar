// SPDX-License-Identifier: Apache-2.0

const std = @import("std");
const builtin = @import("builtin");
const zon = @import("build.zig.zon");

const minimum_macos: std.SemanticVersion = .{ .major = 13, .minor = 0, .patch = 0 };
const app_name = "UTCBar";
const exe_name = "utcbar";
const archs = [_]std.Target.Cpu.Arch{ .aarch64, .x86_64 };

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
    const tag = b.option([]const u8, "tag", "Release tag, such as v0.3.0 or v0.3.0-rc.1, for `zig build release`");
    const dist = b.option([]const u8, "dist", "Directory of disk images for `zig build verify-release` (default zig-out/dist)") orelse "zig-out/dist";

    const release_tool = b.addExecutable(.{
        .name = "release",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/release.zig"),
            .target = b.graph.host,
        }),
    });

    addTests(b);
    const plist = renderPlist(b, release_tool);
    addPackageSteps(b, release_tool, plist, tag, dist);

    if (target.result.os.tag != .macos) {
        const fail = b.addFail(b.fmt("utcbar targets macOS only, got -Dtarget={s}", .{@tagName(target.result.os.tag)}));
        b.getInstallStep().dependOn(&fail.step);
        return;
    }

    // zig-out/UTCBar.app, for the target Mac: a quick build to run locally.
    const exe = addApp(b, target, optimize);
    const bundle = app_name ++ ".app/Contents";
    const install_exe = b.addInstallArtifact(exe, .{
        .dest_dir = .{ .override = .{ .custom = bundle ++ "/MacOS" } },
    });
    const install_plist = b.addInstallFileWithDir(plist, .{ .custom = bundle }, "Info.plist");
    b.getInstallStep().dependOn(&install_exe.step);
    b.getInstallStep().dependOn(&install_plist.step);
}

/// Unit tests for the platform independent code, run on the host. The step is
/// registered before the target check so that `zig build test` works with any
/// -Dtarget.
fn addTests(b: *std.Build) void {
    const test_step = b.step("test", "Run unit tests");
    for ([_][]const u8{ "src/clock.zig", "src/login.zig", "tools/release.zig" }) |path| {
        const module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = b.graph.host,
        });
        // The release tool's tests check the real template and changelog.
        module.addAnonymousImport("Info.plist", .{ .root_source_file = b.path("macos/Info.plist") });
        module.addAnonymousImport("CHANGELOG.md", .{ .root_source_file = b.path("CHANGELOG.md") });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }
}

fn addApp(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = exe_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
}

/// Info.plist with the version from build.zig.zon filled in.
fn renderPlist(b: *std.Build, release_tool: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addRunArtifact(release_tool);
    run.addArg("plist");
    run.addFileArg(b.path("macos/Info.plist"));
    run.addArg(zon.version);
    return run.addOutputFileArg("Info.plist");
}

/// `zig build package`, `zig build release` and the macOS checks for them.
fn addPackageSteps(
    b: *std.Build,
    release_tool: *std.Build.Step.Compile,
    plist: std.Build.LazyPath,
    tag: ?[]const u8,
    dist: []const u8,
) void {
    const package_step = b.step("package", "Build an unsigned universal " ++ app_name ++ ".app and disk image into zig-out/dist");
    const release_step = b.step("release", "Build, sign, notarize and staple the disk image for -Dtag into zig-out/dist (needs signing secrets)");
    const verify_package_step = b.step("verify-package", "Check the `zig build package` disk image with Apple's tools (macOS)");
    const verify_release_step = b.step("verify-release", "Check signed disk images in -Ddist with Apple's tools (macOS)");

    if (builtin.os.tag == .macos) {
        const verify = verifyRun(b, release_tool, "notarized");
        verify.addArg(dist);
        _ = verify.addOutputDirectoryArg("verify-release");
        verify_release_step.dependOn(&verify.step);
    } else {
        const fail = b.addFail("verify-release needs macOS, for hdiutil, codesign and spctl");
        verify_release_step.dependOn(&fail.step);
        const fail_package = b.addFail("verify-package needs macOS, for hdiutil and lipo");
        verify_package_step.dependOn(&fail_package.step);
    }

    const macpack = b.lazyImport(@This(), "macpack") orelse return;
    const macpack_dep = b.lazyDependency("macpack", .{ .optimize = .ReleaseSafe }) orelse return;

    // One universal binary from an Apple Silicon and an Intel build.
    var thin: [archs.len]std.Build.LazyPath = undefined;
    for (archs, &thin) |arch, *bin| {
        const arch_target = b.resolveTargetQuery(.{
            .cpu_arch = arch,
            .os_tag = .macos,
            .os_version_min = .{ .semver = minimum_macos },
        });
        bin.* = addApp(b, arch_target, .ReleaseSmall).getEmittedBin();
    }
    const universal = macpack.addUniversal(b, macpack_dep, .{ .inputs = &thin, .name = exe_name });

    const bundle = b.addWriteFiles();
    _ = bundle.addCopyFile(universal, app_name ++ ".app/Contents/MacOS/" ++ exe_name);
    _ = bundle.addCopyFile(plist, app_name ++ ".app/Contents/Info.plist");
    const app = bundle.getDirectory().path(b, app_name ++ ".app");

    // zig build package: unsigned, named after the build.zig.zon version.
    {
        const name = b.fmt("{s}-{s}.dmg", .{ app_name, zon.version });
        const dmg = addDmg(b, macpack, macpack_dep, app, name);
        installDist(b, package_step, release_tool, dmg, name);
        if (builtin.os.tag == .macos) {
            const verify = verifyRun(b, release_tool, "packaged");
            verify.addFileArg(dmg);
            _ = verify.addOutputDirectoryArg("verify-package");
            verify_package_step.dependOn(&verify.step);
        }
    }

    // zig build release -Dtag=vX.Y.Z: signed, notarized and stapled.
    const tag_text = tag orelse {
        release_step.dependOn(&b.addFail("zig build release needs -Dtag=vX.Y.Z, matching .version in build.zig.zon").step);
        return;
    };
    const rcodesign = rcodesignPath(b) orelse {
        release_step.dependOn(&b.addFail("no rcodesign build for this host; release from Linux (x86_64 or aarch64) or macOS").step);
        return;
    };
    const version = if (std.mem.startsWith(u8, tag_text, "v")) tag_text[1..] else tag_text;
    const name = b.fmt("{s}-{s}.dmg", .{ app_name, version });

    // The public Developer ID Application certificate that signs releases.
    // The private key comes from the DEVELOPER_ID_P12_BASE64 secret.
    const certificate = b.path("macos/developer-id-application.pem");

    // Fail before signing anything if the tag, build.zig.zon and the
    // changelog disagree.
    const check = b.addRunArtifact(release_tool);
    check.addArgs(&.{ "check-version", tag_text, zon.version });
    check.addFileArg(b.path("CHANGELOG.md"));

    const sign_app = b.addRunArtifact(release_tool);
    sign_app.addArg("sign-app");
    sign_app.addFileArg(rcodesign);
    sign_app.addFileArg(certificate);
    sign_app.addDirectoryArg(app);
    const signed_app = sign_app.addOutputDirectoryArg("signed").path(b, app_name ++ ".app");
    sign_app.step.dependOn(&check.step);

    const dmg = addDmg(b, macpack, macpack_dep, signed_app, name);

    const sign_dmg = b.addRunArtifact(release_tool);
    sign_dmg.addArg("sign-file");
    sign_dmg.addFileArg(rcodesign);
    sign_dmg.addFileArg(certificate);
    sign_dmg.addFileArg(dmg);
    const signed_dmg = sign_dmg.addOutputFileArg(name);

    const notarize = b.addRunArtifact(release_tool);
    notarize.addArg("notarize");
    notarize.addFileArg(rcodesign);
    notarize.addFileArg(signed_dmg);
    const notarized_dmg = notarize.addOutputFileArg(name);

    installDist(b, release_step, release_tool, notarized_dmg, name);

    const notes = b.addRunArtifact(release_tool);
    notes.addArg("notes");
    notes.addFileArg(b.path("CHANGELOG.md"));
    notes.addArg(zon.version);
    const notes_file = notes.addOutputFileArg("release-notes.md");
    notes.step.dependOn(&check.step);
    release_step.dependOn(&b.addInstallFile(notes_file, "release-notes.md").step);
}

fn addDmg(b: *std.Build, macpack: type, dep: *std.Build.Dependency, app: std.Build.LazyPath, name: []const u8) std.Build.LazyPath {
    return macpack.addDmg(b, dep, .{
        .app = app,
        .app_name = app_name ++ ".app",
        .volume_name = app_name,
        .name = name,
    });
}

/// Install a disk image and its .sha256 file into zig-out/dist.
fn installDist(b: *std.Build, step: *std.Build.Step, release_tool: *std.Build.Step.Compile, dmg: std.Build.LazyPath, name: []const u8) void {
    const sum = b.addRunArtifact(release_tool);
    sum.addArg("sha256");
    sum.addFileArg(dmg);
    sum.addArg(name);
    const sum_file = sum.addOutputFileArg(b.fmt("{s}.sha256", .{name}));
    step.dependOn(&b.addInstallFileWithDir(dmg, .{ .custom = "dist" }, name).step);
    step.dependOn(&b.addInstallFileWithDir(sum_file, .{ .custom = "dist" }, b.fmt("{s}.sha256", .{name})).step);
}

fn verifyRun(b: *std.Build, release_tool: *std.Build.Step.Compile, mode: []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(release_tool);
    run.addArgs(&.{ "verify", mode });
    // It checks the image as it is now, so never reuse an earlier result.
    run.has_side_effects = true;
    return run;
}

/// The rcodesign executable for the build host, fetched on first use.
fn rcodesignPath(b: *std.Build) ?std.Build.LazyPath {
    const dep_name: []const u8 = switch (builtin.os.tag) {
        .linux => switch (builtin.cpu.arch) {
            .x86_64 => "rcodesign_x86_64_linux",
            .aarch64 => "rcodesign_aarch64_linux",
            else => return null,
        },
        .macos => "rcodesign_macos",
        else => return null,
    };
    const dep = b.lazyDependency(dep_name, .{}) orelse return null;
    return dep.path("rcodesign");
}
