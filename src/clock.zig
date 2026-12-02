// SPDX-License-Identifier: Apache-2.0

//! Pure UTC formatting and tick scheduling. No platform dependencies, so it
//! is tested on any host with `zig build test`.

const std = @import("std");
const epoch = std.time.epoch;

pub const Precision = enum { minutes, seconds };

const month_names = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

// 1970-01-01 was a Thursday.
const weekday_names = [_][]const u8{
    "Thursday", "Friday", "Saturday", "Sunday", "Monday", "Tuesday", "Wednesday",
};

const Civil = struct {
    year: u16,
    month: u4,
    day: u5,
    weekday: u3,
    hour: u5,
    minute: u6,
    second: u6,

    fn from(unix_secs: u64) Civil {
        const es: epoch.EpochSeconds = .{ .secs = unix_secs };
        const ed = es.getEpochDay();
        const yd = ed.calculateYearDay();
        const md = yd.calculateMonthDay();
        const ds = es.getDaySeconds();
        return .{
            .year = yd.year,
            .month = md.month.numeric(),
            .day = md.day_index + 1,
            .weekday = @intCast(ed.day % 7),
            .hour = ds.getHoursIntoDay(),
            .minute = ds.getMinutesIntoHour(),
            .second = ds.getSecondsIntoMinute(),
        };
    }
};

// Buffer sizes for the longest output of each formatter. Years are u16, so
// they cover five-digit years.

/// "14:05:09 UTC"
pub const title_max = 12;
/// "Wednesday, 30 September 65535"
pub const date_max = 29;
/// "65535-12-31T23:59:59Z"
pub const iso8601_max = 21;

/// Menu bar title, such as "14:05 UTC" or "14:05:09 UTC". Reads only the
/// time of day, so it skips the calendar conversion.
pub fn formatTitle(buf: *[title_max]u8, unix_secs: u64, precision: Precision) []const u8 {
    const es: epoch.EpochSeconds = .{ .secs = unix_secs };
    const ds = es.getDaySeconds();
    const hour = ds.getHoursIntoDay();
    const minute = ds.getMinutesIntoHour();
    return switch (precision) {
        .minutes => std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2} UTC", .{ hour, minute }),
        .seconds => std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2} UTC", .{ hour, minute, ds.getSecondsIntoMinute() }),
    } catch unreachable;
}

/// Long UTC date, such as "Tuesday, 1 December 2026".
pub fn formatDate(buf: *[date_max]u8, unix_secs: u64) []const u8 {
    const t = Civil.from(unix_secs);
    return std.fmt.bufPrint(buf, "{s}, {d} {s} {d}", .{
        weekday_names[t.weekday], t.day, month_names[t.month - 1], t.year,
    }) catch unreachable;
}

/// ISO 8601 UTC timestamp, such as "2026-12-01T14:05:09Z".
pub fn formatIso8601(buf: *[iso8601_max]u8, unix_secs: u64) []const u8 {
    const t = Civil.from(unix_secs);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        t.year, t.month, t.day, t.hour, t.minute, t.second,
    }) catch unreachable;
}

/// Whole Unix seconds in `t`, a Unix time in fractional seconds. Times before
/// 1970 clamp to the epoch.
pub fn unixSeconds(t: f64) u64 {
    return @intFromFloat(@max(0, @floor(t)));
}

/// Slack added after a boundary so the timer never fires a hair early and
/// shows the previous value.
const boundary_slack = 0.01;

/// Seconds to wait from `now` (Unix time) until just past the next second or
/// minute boundary.
pub fn secondsUntilNextTick(now: f64, precision: Precision) f64 {
    const period: f64 = switch (precision) {
        .minutes => 60,
        .seconds => 1,
    };
    const next = (@floor(now / period) + 1) * period;
    return next - now + boundary_slack;
}

const testing = std.testing;

// 2026-12-01T14:05:09Z, a Tuesday.
const sample: u64 = 1796133909;

// 10000-01-01T00:00:00Z, a Saturday: the first five-digit year.
const year_10000: u64 = 253402300800;

test "title shows hours and minutes" {
    var buf: [title_max]u8 = undefined;
    try testing.expectEqualStrings("14:05 UTC", formatTitle(&buf, sample, .minutes));
}

test "title shows seconds when asked" {
    var buf: [title_max]u8 = undefined;
    try testing.expectEqualStrings("14:05:09 UTC", formatTitle(&buf, sample, .seconds));
}

test "title zero-pads midnight" {
    var buf: [title_max]u8 = undefined;
    try testing.expectEqualStrings("00:00:00 UTC", formatTitle(&buf, 0, .seconds));
}

test "date names weekday, day, month and year" {
    var buf: [date_max]u8 = undefined;
    try testing.expectEqualStrings("Tuesday, 1 December 2026", formatDate(&buf, sample));
    try testing.expectEqualStrings("Thursday, 1 January 1970", formatDate(&buf, 0));
}

test "date handles a leap day" {
    var buf: [date_max]u8 = undefined;
    // 2024-02-29T23:59:59Z
    try testing.expectEqualStrings("Thursday, 29 February 2024", formatDate(&buf, 1709251199));
}

test "date fits the longest names and a five-digit year" {
    var buf: [date_max]u8 = undefined;
    try testing.expectEqualStrings("Saturday, 1 January 10000", formatDate(&buf, year_10000));
    // 2026-09-30, a Wednesday: the longest weekday and month names.
    try testing.expectEqualStrings("Wednesday, 30 September 2026", formatDate(&buf, 1790726400));
    // 10000-09-13, a Wednesday: fills date_max exactly.
    const longest = formatDate(&buf, 253424419200);
    try testing.expectEqualStrings("Wednesday, 13 September 10000", longest);
    try testing.expectEqual(date_max, longest.len);
}

test "iso 8601 timestamp" {
    var buf: [iso8601_max]u8 = undefined;
    try testing.expectEqualStrings("2026-12-01T14:05:09Z", formatIso8601(&buf, sample));
}

test "iso 8601 timestamp fits a five-digit year" {
    var buf: [iso8601_max]u8 = undefined;
    try testing.expectEqualStrings("10000-01-01T00:00:00Z", formatIso8601(&buf, year_10000));
}

test "unix seconds truncate toward the past" {
    try testing.expectEqual(@as(u64, 1), unixSeconds(1.9));
    try testing.expectEqual(sample, unixSeconds(@as(f64, @floatFromInt(sample)) + 0.999));
}

test "unix seconds clamp times before 1970 to the epoch" {
    try testing.expectEqual(@as(u64, 0), unixSeconds(-0.5));
}

test "next tick lands just after the next second" {
    const wait = secondsUntilNextTick(100.25, .seconds);
    try testing.expect(wait > 0.75 and wait < 0.8);
}

test "next tick lands just after the next minute" {
    const wait = secondsUntilNextTick(125.5, .minutes);
    try testing.expect(wait > 54.5 and wait < 54.55);
}

test "next tick on an exact boundary waits a full period" {
    const wait = secondsUntilNextTick(120.0, .minutes);
    try testing.expect(wait > 60.0 and wait < 60.05);
}
