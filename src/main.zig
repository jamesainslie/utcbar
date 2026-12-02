// SPDX-License-Identifier: Apache-2.0

//! UTCBar: a macOS menu bar item that shows the current time in UTC.

const std = @import("std");
const objc = @import("objc.zig");
const clock = @import("clock.zig");
const login = @import("login.zig");

const Id = objc.Id;
const Sel = objc.Sel;
const msg = objc.msg;

const log = std.log.scoped(.utcbar);

const show_seconds_key = "ShowSeconds";
/// Set once UTCBar has turned Start at Login on by itself, or the user has
/// toggled it, so a later launch leaves the user's choice alone.
const login_item_configured_key = "LoginItemConfigured";

// NSApplicationActivationPolicyAccessory: no Dock icon, no app menu.
const activation_policy_accessory: isize = 1;
const variable_status_item_length: f64 = -1;
const control_state_on: isize = 1;
const control_state_off: isize = 0;
const font_weight_regular: f64 = 0;

/// Everything the Objective-C callbacks need, resolved once at launch. There
/// is one menu bar item per process, so global state keeps the callbacks
/// simple.
const State = struct {
    controller: Id,
    button: Id,
    date_item: Id,
    seconds_item: Id,
    login_item: Id,
    timer_class: objc.Class,
    run_loop: Id,
    sm_app_service: objc.Class,
    run_loop_modes: Id,
    defaults: Id,
    pasteboard_class: objc.Class,
    pasteboard_string_type: Id,
    timer: ?Id = null,
    precision: clock.Precision,
};

var state: State = undefined;

pub fn main() !void {
    try objc.load();

    const app = app: {
        const pool = objc.poolPush();
        defer objc.poolPop(pool);
        break :app try setUp();
    };
    msg(void, app, "run", .{});
}

/// Build the status item and its menu, start the clock, and return the
/// shared NSApplication.
fn setUp() !Id {
    const app = msg(Id, try objc.class("NSApplication"), "sharedApplication", .{});
    _ = msg(objc.BOOL, app, "setActivationPolicy:", .{activation_policy_accessory});

    const controller_class = try objc.defineClass("UTCBarController", "NSObject", &.{
        .{ .selector = "tick:", .imp = action(update), .types = "v@:@" },
        .{ .selector = "refresh:", .imp = action(update), .types = "v@:@" },
        .{ .selector = "toggleSeconds:", .imp = action(toggleSeconds), .types = "v@:@" },
        .{ .selector = "toggleLoginItem:", .imp = action(toggleLoginItem), .types = "v@:@" },
        .{ .selector = "copyTimestamp:", .imp = action(copyTimestamp), .types = "v@:@" },
        .{ .selector = "menuNeedsUpdate:", .imp = action(menuNeedsUpdate), .types = "v@:@" },
    });
    const controller = msg(Id, msg(Id, controller_class, "alloc", .{}), "init", .{});

    // The status bar holds its items weakly, so keep this one alive for good.
    const status_bar = msg(Id, try objc.class("NSStatusBar"), "systemStatusBar", .{});
    const status_item = msg(Id, status_bar, "statusItemWithLength:", .{variable_status_item_length});
    _ = msg(Id, status_item, "retain", .{});
    const button = msg(?Id, status_item, "button", .{}) orelse return error.NoStatusItemButton;

    // Tabular digits keep the item from changing width as the time ticks.
    const ns_font = try objc.class("NSFont");
    const menu_bar_font = msg(Id, ns_font, "menuBarFontOfSize:", .{@as(f64, 0)});
    const size = msg(f64, menu_bar_font, "pointSize", .{});
    const font = msg(Id, ns_font, "monospacedDigitSystemFontOfSize:weight:", .{ size, font_weight_regular });
    msg(void, button, "setFont:", .{font});

    const ns_menu_item = try objc.class("NSMenuItem");
    const menu = msg(Id, msg(Id, try objc.class("NSMenu"), "alloc", .{}), "initWithTitle:", .{objc.string("")});
    msg(void, menu, "setDelegate:", .{controller});
    const date_item = addItem(menu, "", null, "");
    addSeparator(menu, ns_menu_item);
    const seconds_item = addItem(menu, "Show Seconds", "toggleSeconds:", "s");
    msg(void, seconds_item, "setTarget:", .{controller});
    const login_item = addItem(menu, "Start at Login", "toggleLoginItem:", "");
    msg(void, login_item, "setTarget:", .{controller});
    const copy_item = addItem(menu, "Copy ISO 8601 Timestamp", "copyTimestamp:", "c");
    msg(void, copy_item, "setTarget:", .{controller});
    addSeparator(menu, ns_menu_item);
    const quit_item = addItem(menu, "Quit UTCBar", "terminate:", "q");
    msg(void, quit_item, "setTarget:", .{app});
    msg(void, status_item, "setMenu:", .{menu});

    const defaults = msg(Id, try objc.class("NSUserDefaults"), "standardUserDefaults", .{});
    const show_seconds = objc.toBool(msg(objc.BOOL, defaults, "boolForKey:", .{objc.string(show_seconds_key)}));

    state = .{
        .controller = controller,
        .button = button,
        .date_item = date_item,
        .seconds_item = seconds_item,
        .login_item = login_item,
        .timer_class = try objc.class("NSTimer"),
        // Owned references, so these outlive the setup autorelease pool.
        .run_loop = msg(Id, msg(Id, try objc.class("NSRunLoop"), "mainRunLoop", .{}), "retain", .{}),
        .sm_app_service = try objc.class("SMAppService"),
        .run_loop_modes = try objc.constant(.foundation, "NSRunLoopCommonModes"),
        .defaults = msg(Id, defaults, "retain", .{}),
        .pasteboard_class = try objc.class("NSPasteboard"),
        .pasteboard_string_type = try objc.constant(.appkit, "NSPasteboardTypeString"),
        .precision = if (show_seconds) .seconds else .minutes,
    };
    setItemState(seconds_item, show_seconds);
    try enableLoginItemOnFirstLaunch();

    // Timers do not count time asleep, and the wall clock can jump, so
    // re-sync on wake and on clock changes.
    const workspace = msg(Id, try objc.class("NSWorkspace"), "sharedWorkspace", .{});
    const workspace_center = msg(Id, workspace, "notificationCenter", .{});
    observe(workspace_center, controller, try objc.constant(.appkit, "NSWorkspaceDidWakeNotification"));
    const default_center = msg(Id, try objc.class("NSNotificationCenter"), "defaultCenter", .{});
    observe(default_center, controller, try objc.constant(.foundation, "NSSystemClockDidChangeNotification"));

    update();
    return app;
}

/// An IMP for a `v@:@` action method that runs `body` in its own autorelease
/// pool, so objects made on each tick are freed even when no events arrive.
fn action(comptime body: fn () void) objc.Imp {
    return &struct {
        fn imp(_: Id, _: Sel, _: ?Id) callconv(.c) void {
            const pool = objc.poolPush();
            defer objc.poolPop(pool);
            body();
        }
    }.imp;
}

fn addItem(menu: Id, title: []const u8, action_name: ?[*:0]const u8, key: []const u8) Id {
    const selector: ?Sel = if (action_name) |a| objc.sel(a) else null;
    return msg(Id, menu, "addItemWithTitle:action:keyEquivalent:", .{ objc.string(title), selector, objc.string(key) });
}

fn addSeparator(menu: Id, ns_menu_item: objc.Class) void {
    msg(void, menu, "addItem:", .{msg(Id, ns_menu_item, "separatorItem", .{})});
}

fn setItemState(item: Id, on: bool) void {
    msg(void, item, "setState:", .{if (on) control_state_on else control_state_off});
}

fn observe(center: Id, observer: Id, name: Id) void {
    msg(void, center, "addObserver:selector:name:object:", .{ observer, objc.sel("refresh:"), name, @as(?Id, null) });
}

/// Unix time in fractional seconds, read without an Objective-C round trip.
fn now() f64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) @panic("clock_gettime(CLOCK_REALTIME) failed");
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / std.time.ns_per_s;
}

/// Redraw the title and schedule the next redraw just past the next boundary.
fn update() void {
    const t = now();
    var buf: [clock.title_max]u8 = undefined;
    const title = clock.formatTitle(&buf, clock.unixSeconds(t), state.precision);
    msg(void, state.button, "setTitle:", .{objc.string(title)});
    log.debug("title {s} at {d:.3}", .{ title, t });
    schedule(t);
}

fn schedule(t: f64) void {
    if (state.timer) |old| {
        msg(void, old, "invalidate", .{});
        // Safe even inside the old timer's own callback: the run loop keeps
        // a firing timer retained until its callback returns.
        msg(void, old, "release", .{});
    }

    const timer = msg(Id, state.timer_class, "timerWithTimeInterval:target:selector:userInfo:repeats:", .{
        clock.secondsUntilNextTick(t, state.precision),
        state.controller,
        objc.sel("tick:"),
        @as(?Id, null),
        objc.fromBool(false),
    });
    // A little tolerance lets macOS coalesce wakeups.
    const tolerance: f64 = switch (state.precision) {
        .seconds => 0.05,
        .minutes => 0.5,
    };
    msg(void, timer, "setTolerance:", .{tolerance});
    _ = msg(Id, timer, "retain", .{});
    state.timer = timer;

    // Common modes keep the clock ticking while the menu is open.
    msg(void, state.run_loop, "addTimer:forMode:", .{ timer, state.run_loop_modes });
}

fn toggleSeconds() void {
    const show_seconds = state.precision == .minutes;
    state.precision = if (show_seconds) .seconds else .minutes;
    setItemState(state.seconds_item, show_seconds);
    msg(void, state.defaults, "setBool:forKey:", .{ objc.fromBool(show_seconds), objc.string(show_seconds_key) });
    update();
}

fn loginService() Id {
    return msg(Id, state.sm_app_service, "mainAppService", .{});
}

fn loginStatus() login.Status {
    return @fromBackingInt(@intCast(msg(isize, loginService(), "status", .{})));
}

/// `std.mem.span` of an NSString's UTF-8 bytes, valid while `s` is alive.
fn utf8(s: Id) []const u8 {
    return std.mem.span(msg([*:0]const u8, s, "UTF8String", .{}));
}

/// Register or unregister the app as a login item. Logs and returns false
/// when ServiceManagement refuses.
fn applyLoginAction(change: login.Action) bool {
    var err: ?Id = null;
    const selector: [*:0]const u8 = switch (change) {
        .register => "registerAndReturnError:",
        .unregister => "unregisterAndReturnError:",
    };
    if (objc.toBool(msg(objc.BOOL, loginService(), selector, .{&err}))) return true;
    if (err) |e| {
        log.err("{s} failed: {s}", .{ @tagName(change), utf8(msg(Id, e, "localizedDescription", .{})) });
    }
    return false;
}

fn markLoginItemConfigured() void {
    msg(void, state.defaults, "setBool:forKey:", .{ objc.fromBool(true), objc.string(login_item_configured_key) });
}

fn enableLoginItemOnFirstLaunch() !void {
    const configured = objc.toBool(msg(objc.BOOL, state.defaults, "boolForKey:", .{objc.string(login_item_configured_key)}));
    if (configured) return;

    const bundle = msg(Id, try objc.class("NSBundle"), "mainBundle", .{});
    const file_manager = msg(Id, try objc.class("NSFileManager"), "defaultManager", .{});
    const home_url = msg(Id, file_manager, "homeDirectoryForCurrentUser", .{});
    const bundle_path = utf8(msg(Id, bundle, "bundlePath", .{}));
    const home = utf8(msg(Id, home_url, "path", .{}));
    if (!login.shouldEnableOnLaunch(configured, bundle_path, home)) return;

    // Leave the flag unset on failure so the next launch tries again.
    if (!applyLoginAction(.register)) return;
    markLoginItemConfigured();
}

fn toggleLoginItem() void {
    const change = login.toggleAction(loginStatus());
    if (applyLoginAction(change)) markLoginItemConfigured();
    // macOS may hold a new login item until the user allows it.
    if (change == .register and loginStatus() == .requires_approval) {
        msg(void, state.sm_app_service, "openSystemSettingsLoginItems", .{});
    }
}

fn copyTimestamp() void {
    var buf: [clock.iso8601_max]u8 = undefined;
    const stamp = clock.formatIso8601(&buf, clock.unixSeconds(now()));
    // Fetched on each use: AppKit does not promise the shared pasteboard
    // object lives for the whole process.
    const pasteboard = msg(Id, state.pasteboard_class, "generalPasteboard", .{});
    _ = msg(isize, pasteboard, "clearContents", .{});
    _ = msg(objc.BOOL, pasteboard, "setString:forType:", .{ objc.string(stamp), state.pasteboard_string_type });
}

fn menuNeedsUpdate() void {
    var buf: [clock.date_max]u8 = undefined;
    msg(void, state.date_item, "setTitle:", .{objc.string(clock.formatDate(&buf, clock.unixSeconds(now())))});
    // Read the status each time: it can also change in System Settings.
    msg(void, state.login_item, "setState:", .{@backingInt(login.menuState(loginStatus()))});
}
