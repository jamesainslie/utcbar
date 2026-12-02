// SPDX-License-Identifier: Apache-2.0

//! Release helpers that build.zig runs as build steps. They replace the shell
//! scripts the project used to have.
//!
//!     release plist <template> <version> <out>
//!     release check-version <tag> <zon-version> <CHANGELOG.md>
//!     release notes <CHANGELOG.md> <version> <out>
//!     release sha256 <file> <name> <out>
//!     release sign-app <rcodesign> <certificate.pem> <in.app> <out-dir>
//!     release sign-file <rcodesign> <certificate.pem> <in> <out>
//!     release notarize <rcodesign> <in.dmg> <out.dmg>
//!     release verify <packaged|notarized> <dmg-or-dir> <work-dir>
//!
//! Signing reads DEVELOPER_ID_P12_BASE64 and DEVELOPER_ID_P12_PASSWORD from
//! the environment. Notarizing reads NOTARY_API_KEY (the .p8 contents),
//! NOTARY_API_KEY_ID and NOTARY_ISSUER_ID. Either fails if one is missing, so
//! a release is never published unsigned or without notarization. The secrets
//! are written to an owner-only temporary directory for rcodesign and removed
//! before the command returns.
//!
//! `verify` runs on macOS and checks images with Apple's own tools.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const usage =
    \\usage:
    \\  release plist <template> <version> <out>
    \\  release check-version <tag> <zon-version> <CHANGELOG.md>
    \\  release notes <CHANGELOG.md> <version> <out>
    \\  release sha256 <file> <name> <out>
    \\  release sign-app <rcodesign> <certificate.pem> <in.app> <out-dir>
    \\  release sign-file <rcodesign> <certificate.pem> <in> <out>
    \\  release notarize <rcodesign> <in.dmg> <out.dmg>
    \\  release verify <packaged|notarized> <dmg-or-dir> <work-dir>
    \\
;

/// Largest input file the tool reads into memory: a changelog, a plist
/// template or a disk image.
const max_file_bytes = 256 * 1024 * 1024;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return usageError();
    const command = args[1];
    const rest = args[2..];

    const Command = enum { plist, @"check-version", notes, sha256, @"sign-app", @"sign-file", notarize, verify };
    const which = std.meta.stringToEnum(Command, command) orelse return usageError();
    const arity: usize = switch (which) {
        .@"sign-app", .@"sign-file" => 4,
        else => 3,
    };
    if (rest.len != arity) return usageError();

    const ctx: Context = .{ .io = io, .arena = arena, .env = init.environ_map };
    const result = switch (which) {
        .plist => ctx.plist(rest[0], rest[1], rest[2]),
        .@"check-version" => ctx.checkVersion(rest[0], rest[1], rest[2]),
        .notes => ctx.notes(rest[0], rest[1], rest[2]),
        .sha256 => ctx.sha256(rest[0], rest[1], rest[2]),
        .@"sign-app" => ctx.signApp(rest[0], rest[1], rest[2], rest[3]),
        .@"sign-file" => ctx.signFile(rest[0], rest[1], rest[2], rest[3]),
        .notarize => ctx.notarize(rest[0], rest[1], rest[2]),
        .verify => ctx.verify(rest[0], rest[1], rest[2]),
    };
    result catch |err| switch (err) {
        error.Reported => return 1,
        else => |e| return e,
    };
    return 0;
}

fn usageError() u8 {
    std.debug.print("{s}", .{usage});
    return 2;
}

/// Print a message prefixed with "release: " and return error.Reported, so
/// main exits with status 1 without a stack trace.
fn fail(comptime fmt: []const u8, args: anytype) error{Reported} {
    std.debug.print("release: " ++ fmt ++ "\n", args);
    return error.Reported;
}

// ---------------------------------------------------------------------------
// Pure helpers, unit tested below.

pub const Tag = struct {
    /// The tag without its leading "v", such as "0.3.0-rc.1".
    version: []const u8,
    /// The version without a prerelease suffix, such as "0.3.0".
    base: []const u8,
    prerelease: bool,
};

pub const TagError = error{InvalidTag};

/// Parse a release tag of the form vX.Y.Z or vX.Y.Z-suffix, where the suffix
/// is made of letters, digits and dots.
pub fn parseTag(tag: []const u8) TagError!Tag {
    if (tag.len < 2 or tag[0] != 'v') return error.InvalidTag;
    const version = tag[1..];
    const dash = std.mem.indexOfScalar(u8, version, '-');
    const base = version[0 .. dash orelse version.len];
    _ = parseSemver(base) catch return error.InvalidTag;
    if (dash) |d| {
        const suffix = version[d + 1 ..];
        if (suffix.len == 0) return error.InvalidTag;
        for (suffix) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '.') return error.InvalidTag;
        }
    }
    return .{ .version = version, .base = base, .prerelease = dash != null };
}

const Semver = struct { major: u32, minor: u32, patch: u32 };

fn parseSemver(s: []const u8) error{InvalidVersion}!Semver {
    var parts = std.mem.splitScalar(u8, s, '.');
    var out: [3]u32 = undefined;
    for (&out) |*n| {
        const part = parts.next() orelse return error.InvalidVersion;
        if (part.len == 0 or (part.len > 1 and part[0] == '0')) return error.InvalidVersion;
        n.* = std.fmt.parseInt(u32, part, 10) catch return error.InvalidVersion;
    }
    if (parts.next() != null) return error.InvalidVersion;
    return .{ .major = out[0], .minor = out[1], .patch = out[2] };
}

/// CFBundleVersion for a version X.Y.Z: the integer X*10000 + Y*100 + Z.
/// It grows with every release, as macOS expects, as long as the minor and
/// patch numbers stay below 100.
pub fn buildNumber(version: []const u8) error{ InvalidVersion, VersionOutOfRange }!u32 {
    const v = try parseSemver(version);
    if (v.minor >= 100 or v.patch >= 100) return error.VersionOutOfRange;
    const n = @as(u64, v.major) * 10000 + v.minor * 100 + v.patch;
    return std.math.cast(u32, n) orelse error.VersionOutOfRange;
}

/// Fill in @VERSION@ (CFBundleShortVersionString) and @BUILD@
/// (CFBundleVersion) in an Info.plist template. Both placeholders must be
/// present, and no other @...@ placeholder may remain.
pub fn renderPlist(gpa: Allocator, template: []const u8, version: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, template, "@VERSION@") == null) return error.MissingVersionPlaceholder;
    if (std.mem.indexOf(u8, template, "@BUILD@") == null) return error.MissingBuildPlaceholder;
    var build_buf: [16]u8 = undefined;
    const build = std.fmt.bufPrint(&build_buf, "{d}", .{try buildNumber(version)}) catch unreachable;

    const with_version = try std.mem.replaceOwned(u8, gpa, template, "@VERSION@", version);
    defer gpa.free(with_version);
    const out = try std.mem.replaceOwned(u8, gpa, with_version, "@BUILD@", build);
    errdefer gpa.free(out);
    if (std.mem.indexOfScalar(u8, out, '@') != null) return error.UnknownPlaceholder;
    return out;
}

/// The body of the "## [version]" section of a Keep a Changelog file,
/// without its heading or the blank lines around it. Null if the section is
/// missing or empty.
pub fn releaseNotes(changelog: []const u8, version: []const u8) ?[]const u8 {
    var start: ?usize = null;
    var end: usize = changelog.len;
    var pos: usize = 0;
    while (pos < changelog.len) {
        const line_end = std.mem.indexOfScalarPos(u8, changelog, pos, '\n') orelse changelog.len;
        const line = changelog[pos..line_end];
        const next = @min(line_end + 1, changelog.len);
        if (start == null) {
            if (isSectionHeading(line, version)) start = next;
        } else if (std.mem.startsWith(u8, line, "## ") or isLinkReference(line)) {
            end = pos;
            break;
        }
        pos = next;
    }
    const body = std.mem.trim(u8, changelog[start orelse return null .. end], " \t\r\n");
    return if (body.len == 0) null else body;
}

fn isSectionHeading(line: []const u8, version: []const u8) bool {
    const prefix = "## [";
    if (!std.mem.startsWith(u8, line, prefix)) return false;
    const rest = line[prefix.len..];
    return std.mem.startsWith(u8, rest, version) and rest.len > version.len and rest[version.len] == ']';
}

/// A Markdown link reference definition, such as "[0.1.0]: https://...".
fn isLinkReference(line: []const u8) bool {
    if (line.len == 0 or line[0] != '[') return false;
    const close = std.mem.indexOf(u8, line, "]: ") orelse return false;
    return close > 1;
}

/// A line in the format `shasum -a 256` writes: hex digest, two spaces, name.
pub fn sha256Line(data: []const u8, name: []const u8, buf: []u8) error{NoSpaceLeft}![]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bufPrint(buf, "{s}  {s}\n", .{ &std.fmt.bytesToHex(digest, .lower), name });
}

// ---------------------------------------------------------------------------
// Commands.

const Context = struct {
    io: Io,
    arena: Allocator,
    env: *const std.process.Environ.Map,

    fn read(ctx: Context, path: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(max_file_bytes)) catch |err|
            return fail("cannot read {s}: {t}", .{ path, err });
    }

    fn write(ctx: Context, path: []const u8, data: []const u8) !void {
        Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch |err|
            return fail("cannot write {s}: {t}", .{ path, err });
    }

    fn plist(ctx: Context, template_path: []const u8, version: []const u8, out: []const u8) !void {
        const template = try ctx.read(template_path);
        const rendered = renderPlist(ctx.arena, template, version) catch |err|
            return fail("cannot render {s} for version {s}: {t}", .{ template_path, version, err });
        try ctx.write(out, rendered);
    }

    fn checkVersion(ctx: Context, tag_text: []const u8, zon_version: []const u8, changelog_path: []const u8) !void {
        const tag = parseTag(tag_text) catch
            return fail("tag {s} is not of the form vX.Y.Z or vX.Y.Z-suffix", .{tag_text});
        if (!std.mem.eql(u8, tag.base, zon_version))
            return fail("tag {s} does not match .version {s} in build.zig.zon", .{ tag_text, zon_version });
        const changelog = try ctx.read(changelog_path);
        if (releaseNotes(changelog, tag.base) == null)
            return fail("{s} has no section for {s}", .{ changelog_path, tag.base });
        std.debug.print("release: tag {s} matches build.zig.zon and {s}\n", .{ tag_text, changelog_path });
    }

    fn notes(ctx: Context, changelog_path: []const u8, version: []const u8, out: []const u8) !void {
        const changelog = try ctx.read(changelog_path);
        const body = releaseNotes(changelog, version) orelse
            return fail("{s} has no notes for {s}", .{ changelog_path, version });
        try ctx.write(out, try std.mem.concat(ctx.arena, u8, &.{ body, "\n" }));
    }

    fn sha256(ctx: Context, path: []const u8, name: []const u8, out: []const u8) !void {
        const data = try ctx.read(path);
        var buf: [std.fs.max_name_bytes + 80]u8 = undefined;
        const line = sha256Line(data, name, &buf) catch return fail("file name {s} is too long", .{name});
        try ctx.write(out, line);
    }

    fn secret(ctx: Context, name: []const u8) ![]const u8 {
        const value = ctx.env.get(name) orelse "";
        if (std.mem.trim(u8, value, " \t\r\n").len == 0)
            return fail("{s} is not set. Releases are signed and notarized, never published without.", .{name});
        return value;
    }

    /// rcodesign arguments for signing as the Developer ID: the public
    /// certificate first, then the private key from the .p12, which is
    /// written with its password where rcodesign can read them.
    ///
    /// rcodesign signs with the first certificate it is given. From a .p12
    /// it keeps only the last certificate inside, which in an export that
    /// includes the chain is Apple's intermediate CA rather than the
    /// Developer ID certificate. Passing the certificate as PEM, ahead of
    /// the .p12, makes it the signing certificate whatever the .p12 holds.
    fn signingArgs(ctx: Context, secrets: Secrets, certificate: []const u8) ![]const []const u8 {
        const p12_base64 = try ctx.secret("DEVELOPER_ID_P12_BASE64");
        const password = try ctx.secret("DEVELOPER_ID_P12_PASSWORD");
        const pem = try ctx.read(certificate);
        if (std.mem.count(u8, pem, "-----BEGIN CERTIFICATE-----") != 1 or std.mem.indexOf(u8, pem, "PRIVATE KEY") != null)
            return fail("{s} must hold exactly one certificate and no key", .{certificate});
        const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
        const p12 = try ctx.arena.alloc(u8, p12_base64.len);
        const p12_len = decoder.decode(p12, p12_base64) catch
            return fail("DEVELOPER_ID_P12_BASE64 is not valid base64", .{});
        const p12_path = try secrets.write(ctx, "developer-id.p12", p12[0..p12_len]);
        const password_path = try secrets.write(ctx, "developer-id.password", password);
        return ctx.arena.dupe([]const u8, &.{
            "--pem-file",          certificate,
            "--p12-file",          p12_path,
            "--p12-password-file", password_path,
        });
    }

    fn signApp(ctx: Context, rcodesign: []const u8, certificate: []const u8, app: []const u8, out_dir: []const u8) !void {
        const secrets = try Secrets.create(ctx);
        defer secrets.remove(ctx);
        const output = try std.fs.path.join(ctx.arena, &.{ out_dir, std.fs.path.basename(app) });
        // rcodesign copies the bundle to the output path and signs the copy.
        Io.Dir.cwd().deleteTree(ctx.io, output) catch {};
        const argv = try std.mem.concat(ctx.arena, []const u8, &.{
            &.{ rcodesign, "sign", "--for-notarization", "--code-signature-flags", "runtime" },
            try ctx.signingArgs(secrets, certificate),
            &.{ app, output },
        });
        _ = try ctx.run(argv, .{ .echo = false, .timeout_s = 600 });
    }

    fn signFile(ctx: Context, rcodesign: []const u8, certificate: []const u8, input: []const u8, output: []const u8) !void {
        const secrets = try Secrets.create(ctx);
        defer secrets.remove(ctx);
        // The certificate was already checked against Apple's requirements
        // when the app was signed with --for-notarization, and rcodesign
        // timestamps signatures by default.
        const argv = try std.mem.concat(ctx.arena, []const u8, &.{
            &.{ rcodesign, "sign" },
            try ctx.signingArgs(secrets, certificate),
            &.{ input, output },
        });
        _ = try ctx.run(argv, .{ .echo = false, .timeout_s = 600 });
    }

    fn notarize(ctx: Context, rcodesign: []const u8, input: []const u8, output: []const u8) !void {
        const issuer = try ctx.secret("NOTARY_ISSUER_ID");
        const key_id = try ctx.secret("NOTARY_API_KEY_ID");
        const key = try ctx.secret("NOTARY_API_KEY");

        const secrets = try Secrets.create(ctx);
        defer secrets.remove(ctx);
        const p8_path = try secrets.write(ctx, "notary-api-key.p8", try std.mem.concat(ctx.arena, u8, &.{ std.mem.trim(u8, key, " \t\r\n"), "\n" }));
        const json_path = try std.fs.path.join(ctx.arena, &.{ secrets.path, "notary-api-key.json" });
        _ = try ctx.run(&.{
            rcodesign,                           "encode-app-store-connect-api-key",  "--output-path", json_path,
            std.mem.trim(u8, issuer, " \t\r\n"), std.mem.trim(u8, key_id, " \t\r\n"), p8_path,
        }, .{ .echo = false, .timeout_s = 60 });

        // notary-submit staples in place, so work on the output copy.
        Io.Dir.copyFile(.cwd(), input, .cwd(), output, ctx.io, .{}) catch |err|
            return fail("cannot copy {s} to {s}: {t}", .{ input, output, err });
        _ = try ctx.run(&.{
            rcodesign, "notary-submit",      "--api-key-file", json_path,
            "--wait",  "--max-wait-seconds", "1800",           "--staple",
            output,
        }, .{ .echo = true, .timeout_s = 2400 });
    }

    const RunOptions = struct {
        /// Whether to print the whole command line. Off for commands whose
        /// arguments name the secret files, to keep the log short. The
        /// paths themselves are not secret.
        echo: bool,
        /// Collect stdout and stderr, for commands whose output is checked.
        /// Otherwise they stream to the build log as the command runs,
        /// which matters for notarization's long wait.
        capture: bool = false,
        /// Applies to captured commands. Streamed ones are bounded by the
        /// build job, and notarization by rcodesign's own --max-wait-seconds.
        timeout_s: i64,
    };

    const Output = struct { stdout: []const u8 = "", stderr: []const u8 = "" };

    /// Run a command. Fails with a message if it does not exit 0.
    fn run(ctx: Context, argv: []const []const u8, options: RunOptions) !Output {
        const label = std.fs.path.basename(argv[0]);
        if (options.echo) {
            std.debug.print("$ {s}\n", .{try std.mem.join(ctx.arena, " ", argv)});
        } else {
            std.debug.print("$ {s} {s} ...\n", .{ label, argv[1] });
        }
        if (options.capture) {
            const result = std.process.run(ctx.arena, ctx.io, .{
                .argv = argv,
                .timeout = .{ .duration = .{ .raw = .fromSeconds(options.timeout_s), .clock = .awake } },
            }) catch |err| return fail("cannot run {s}: {t}", .{ label, err });
            std.debug.print("{s}{s}", .{ result.stdout, result.stderr });
            if (!result.term.success()) return fail("{s} {s} failed: {any}", .{ label, argv[1], result.term });
            return .{ .stdout = result.stdout, .stderr = result.stderr };
        }
        var child = std.process.spawn(ctx.io, .{ .argv = argv, .stdin = .ignore }) catch |err|
            return fail("cannot run {s}: {t}", .{ label, err });
        const term = child.wait(ctx.io) catch |err| return fail("cannot wait for {s}: {t}", .{ label, err });
        if (!term.success()) return fail("{s} {s} failed: {any}", .{ label, argv[1], term });
        return .{};
    }

    fn verify(ctx: Context, mode_text: []const u8, target: []const u8, work_dir: []const u8) !void {
        const builtin = @import("builtin");
        if (builtin.os.tag != .macos) return fail("verify needs macOS, for hdiutil, codesign and spctl", .{});
        const mode = std.meta.stringToEnum(verify_mac.Mode, mode_text) orelse
            return fail("verify mode must be packaged or notarized, got {s}", .{mode_text});
        const images = try ctx.findImages(target);
        if (images.len == 0) return fail("no .dmg files in {s}", .{target});
        for (images) |image| try verify_mac.image(ctx, mode, image, work_dir);
    }

    /// `target` itself if it is a file, or every .dmg directly inside it.
    fn findImages(ctx: Context, target: []const u8) ![]const []const u8 {
        const cwd = Io.Dir.cwd();
        var dir = cwd.openDir(ctx.io, target, .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => return ctx.arena.dupe([]const u8, &.{try cwd.realPathFileAlloc(ctx.io, target, ctx.arena)}),
            else => return fail("cannot open {s}: {t}", .{ target, err }),
        };
        defer dir.close(ctx.io);
        var list: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(ctx.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".dmg")) continue;
            const joined = try std.fs.path.join(ctx.arena, &.{ target, entry.name });
            try list.append(ctx.arena, try cwd.realPathFileAlloc(ctx.io, joined, ctx.arena));
        }
        std.mem.sort([]const u8, list.items, {}, lessThan);
        return list.items;
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// An owner-only temporary directory for signing secrets.
const Secrets = struct {
    path: []const u8,

    fn create(ctx: Context) !Secrets {
        const tmp = ctx.env.get("RUNNER_TEMP") orelse ctx.env.get("TMPDIR") orelse "/tmp";
        var random: [8]u8 = undefined;
        ctx.io.random(&random);
        const path = try std.fmt.allocPrint(ctx.arena, "{s}/utcbar-release-{s}", .{
            std.mem.trimEnd(u8, tmp, "/"), &std.fmt.bytesToHex(random, .lower),
        });
        Io.Dir.cwd().createDir(ctx.io, path, .fromMode(0o700)) catch |err|
            return fail("cannot create {s}: {t}", .{ path, err });
        return .{ .path = path };
    }

    fn write(secrets: Secrets, ctx: Context, name: []const u8, data: []const u8) ![]const u8 {
        const path = try std.fs.path.join(ctx.arena, &.{ secrets.path, name });
        Io.Dir.cwd().writeFile(ctx.io, .{
            .sub_path = path,
            .data = data,
            .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) },
        }) catch |err| return fail("cannot write {s}: {t}", .{ path, err });
        return path;
    }

    fn remove(secrets: Secrets, ctx: Context) void {
        Io.Dir.cwd().deleteTree(ctx.io, secrets.path) catch |err|
            std.debug.print("release: warning: cannot remove {s}: {t}\n", .{ secrets.path, err });
    }
};

/// Checks that run on macOS with Apple's tools.
const verify_mac = struct {
    const Mode = enum {
        /// An unsigned image from `zig build package`.
        packaged,
        /// A signed, notarized and stapled image from `zig build release`.
        notarized,
    };

    fn image(ctx: Context, mode: Mode, path: []const u8, work_dir: []const u8) !void {
        const cwd = Io.Dir.cwd();
        const name = std.fs.path.basename(path);
        std.debug.print("release: verifying {s} as {t}\n", .{ name, mode });

        // The .sha256 file next to the image, when there is one, must match.
        const sum_path = try std.mem.concat(ctx.arena, u8, &.{ path, ".sha256" });
        if (cwd.readFileAlloc(ctx.io, sum_path, ctx.arena, .limited(4096))) |expected| {
            var buf: [std.fs.max_name_bytes + 80]u8 = undefined;
            const actual = try sha256Line(try ctx.read(path), name, &buf);
            if (!std.mem.eql(u8, expected, actual)) return fail("{s} does not match {s}", .{ sum_path, name });
            std.debug.print("release: {s} matches\n", .{std.fs.path.basename(sum_path)});
        } else |_| {}

        _ = try ctx.run(&.{ "/usr/bin/hdiutil", "verify", path }, .{ .echo = true, .timeout_s = 300 });
        if (mode == .notarized) {
            _ = try ctx.run(&.{ "/usr/bin/codesign", "--verify", "--strict", "--verbose=2", path }, .{ .echo = true, .timeout_s = 120 });
            _ = try ctx.run(&.{ "/usr/bin/xcrun", "stapler", "validate", path }, .{ .echo = true, .timeout_s = 120 });
            _ = try ctx.run(&.{ "/usr/sbin/spctl", "--assess", "--type", "open", "--context", "context:primary-signature", "--verbose=2", path }, .{ .echo = true, .timeout_s = 120 });
        }

        try cwd.createDirPath(ctx.io, work_dir);
        const work = try cwd.realPathFileAlloc(ctx.io, work_dir, ctx.arena);
        const mnt = try std.fs.path.join(ctx.arena, &.{ work, "mnt" });
        cwd.deleteTree(ctx.io, mnt) catch {};
        try cwd.createDirPath(ctx.io, mnt);
        _ = try ctx.run(&.{ "/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noverify", "-mountpoint", mnt, path }, .{ .echo = true, .timeout_s = 300 });
        defer _ = ctx.run(&.{ "/usr/bin/hdiutil", "detach", mnt }, .{ .echo = true, .timeout_s = 120 }) catch {};

        var link_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const link_path = try std.fs.path.join(ctx.arena, &.{ mnt, "Applications" });
        const link_len = cwd.readLink(ctx.io, link_path, &link_buf) catch |err|
            return fail("{s} has no Applications link: {t}", .{ name, err });
        if (!std.mem.eql(u8, link_buf[0..link_len], "/Applications"))
            return fail("Applications links to {s}", .{link_buf[0..link_len]});

        const app = try std.fs.path.join(ctx.arena, &.{ mnt, "UTCBar.app" });
        const exe = try std.fs.path.join(ctx.arena, &.{ app, "Contents/MacOS/utcbar" });
        _ = try ctx.run(&.{ "/usr/bin/lipo", exe, "-verify_arch", "arm64", "x86_64" }, .{ .echo = true, .timeout_s = 60 });

        const plist_path = try std.fs.path.join(ctx.arena, &.{ app, "Contents/Info.plist" });
        _ = try ctx.run(&.{ "/usr/bin/plutil", "-lint", plist_path }, .{ .echo = true, .timeout_s = 60 });
        const shown = try ctx.run(&.{ "/usr/bin/plutil", "-extract", "CFBundleShortVersionString", "raw", "-o", "-", plist_path }, .{ .echo = true, .capture = true, .timeout_s = 60 });
        const version = std.mem.trim(u8, shown.stdout, " \t\r\n");
        // UTCBar-0.3.0.dmg or UTCBar-0.3.0-rc.1.dmg holds version 0.3.0.
        const expected = try std.mem.concat(ctx.arena, u8, &.{ "UTCBar-", version });
        if (!std.mem.startsWith(u8, name, expected))
            return fail("{s} holds UTCBar {s}", .{ name, version });

        if (mode == .notarized) {
            _ = try ctx.run(&.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", "--verbose=2", app }, .{ .echo = true, .timeout_s = 120 });
            const display = try ctx.run(&.{ "/usr/bin/codesign", "--display", "--verbose=2", app }, .{ .echo = true, .capture = true, .timeout_s = 60 });
            // codesign --display prints to stderr.
            if (std.mem.indexOf(u8, display.stderr, "flags=0x10000(runtime)") == null)
                return fail("UTCBar.app is not signed with the hardened runtime", .{});
            if (std.mem.indexOf(u8, display.stderr, "Authority=Developer ID Application:") == null)
                return fail("UTCBar.app is not signed with a Developer ID", .{});
            _ = try ctx.run(&.{ "/usr/sbin/spctl", "--assess", "--type", "execute", "--verbose=2", app }, .{ .echo = true, .timeout_s = 120 });
        }
        std.debug.print("release: {s} verified as {t}\n", .{ name, mode });
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;

test parseTag {
    const t = try parseTag("v0.3.0");
    try testing.expectEqualStrings("0.3.0", t.version);
    try testing.expectEqualStrings("0.3.0", t.base);
    try testing.expect(!t.prerelease);

    const rc = try parseTag("v1.2.10-rc.1");
    try testing.expectEqualStrings("1.2.10-rc.1", rc.version);
    try testing.expectEqualStrings("1.2.10", rc.base);
    try testing.expect(rc.prerelease);

    for ([_][]const u8{ "", "v", "0.3.0", "v0.3", "v0.3.0.1", "v0.3.0-", "v0.3.0-rc_1", "v01.2.3", "vX.Y.Z", "v0.3.0 " }) |bad| {
        try testing.expectError(error.InvalidTag, parseTag(bad));
    }
}

test buildNumber {
    try testing.expectEqual(@as(u32, 200), try buildNumber("0.2.0"));
    try testing.expectEqual(@as(u32, 201), try buildNumber("0.2.1"));
    try testing.expectEqual(@as(u32, 10000), try buildNumber("1.0.0"));
    try testing.expectEqual(@as(u32, 12_345), try buildNumber("1.23.45"));
    // Later versions always get larger build numbers.
    try testing.expect(try buildNumber("0.10.0") > try buildNumber("0.9.99"));
    try testing.expect(try buildNumber("1.0.0") > try buildNumber("0.99.99"));
    try testing.expectError(error.VersionOutOfRange, buildNumber("0.100.0"));
    try testing.expectError(error.VersionOutOfRange, buildNumber("0.1.100"));
    try testing.expectError(error.VersionOutOfRange, buildNumber("500000.0.0"));
    try testing.expectError(error.InvalidVersion, buildNumber("0.2"));
}

test renderPlist {
    const template =
        \\<key>CFBundleShortVersionString</key>
        \\<string>@VERSION@</string>
        \\<key>CFBundleVersion</key>
        \\<string>@BUILD@</string>
    ;
    const out = try renderPlist(testing.allocator, template, "0.3.1");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        \\<key>CFBundleShortVersionString</key>
        \\<string>0.3.1</string>
        \\<key>CFBundleVersion</key>
        \\<string>301</string>
    , out);

    try testing.expectError(error.MissingVersionPlaceholder, renderPlist(testing.allocator, "<string>@BUILD@</string>", "0.3.1"));
    try testing.expectError(error.MissingBuildPlaceholder, renderPlist(testing.allocator, "<string>@VERSION@</string>", "0.3.1"));
    try testing.expectError(error.UnknownPlaceholder, renderPlist(testing.allocator, "@VERSION@ @BUILD@ @NAME@", "0.3.1"));
    try testing.expectError(error.InvalidVersion, renderPlist(testing.allocator, "@VERSION@ @BUILD@", "0.3"));
}

test "the repository's Info.plist template renders" {
    const template = @embedFile("Info.plist");
    const out = try renderPlist(testing.allocator, template, "0.2.1");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "<string>0.2.1</string>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<string>201</string>") != null);
}

test releaseNotes {
    const changelog =
        \\# Changelog
        \\
        \\## [Unreleased]
        \\
        \\## [0.3.0] - 2026-12-02
        \\
        \\### Changed
        \\
        \\- Built on Linux.
        \\
        \\## [0.2.0] - 2026-12-01
        \\
        \\### Added
        \\
        \\- Start at Login.
        \\
        \\[0.3.0]: https://example.com/0.3.0
        \\[0.2.0]: https://example.com/0.2.0
        \\
    ;
    try testing.expectEqualStrings("### Changed\n\n- Built on Linux.", releaseNotes(changelog, "0.3.0").?);
    // The last section stops at the link references.
    try testing.expectEqualStrings("### Added\n\n- Start at Login.", releaseNotes(changelog, "0.2.0").?);
    // An empty section has no notes, and "0.3" is not "0.3.0".
    try testing.expectEqual(@as(?[]const u8, null), releaseNotes(changelog, "Unreleased"));
    try testing.expectEqual(@as(?[]const u8, null), releaseNotes(changelog, "0.3"));
    try testing.expectEqual(@as(?[]const u8, null), releaseNotes(changelog, "0.1.0"));
    // A section at the very end of a file with no trailing newline.
    try testing.expectEqualStrings("- Last.", releaseNotes("## [1.0.0]\n- Last.", "1.0.0").?);
}

test "the repository's changelog has notes for every released version" {
    const changelog = @embedFile("CHANGELOG.md");
    try testing.expect(releaseNotes(changelog, "0.1.0") != null);
    try testing.expect(releaseNotes(changelog, "0.2.0") != null);
}

test sha256Line {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  empty.dmg\n",
        try sha256Line("", "empty.dmg", &buf),
    );
    try testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  abc\n",
        try sha256Line("abc", "abc", &buf),
    );
    try testing.expectError(error.NoSpaceLeft, sha256Line("abc", "abc", buf[0..10]));
}
