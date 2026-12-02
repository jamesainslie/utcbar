// SPDX-License-Identifier: Apache-2.0

//! A small Objective-C runtime binding.
//!
//! The runtime, Foundation, AppKit and ServiceManagement are opened with dlopen at startup rather
//! than linked, so the app builds with nothing but Zig, from any host, without
//! a macOS SDK.

const std = @import("std");
const builtin = @import("builtin");

// Distinct opaque types, so passing a selector where an object belongs, or
// the reverse, fails to compile wherever a parameter is typed. `msg` takes
// its message arguments as `anytype`, so those are not checked.
pub const Id = *opaque {};
pub const Sel = *opaque {};
pub const Class = *opaque {};

/// Objective-C BOOL: C `bool` on arm64, `signed char` on x86_64.
pub const BOOL = if (builtin.cpu.arch == .aarch64) bool else i8;

pub fn toBool(v: BOOL) bool {
    return if (BOOL == bool) v else v != 0;
}

pub fn fromBool(v: bool) BOOL {
    return if (BOOL == bool) v else @intFromBool(v);
}

pub const Error = error{ LibraryNotFound, SymbolNotFound, ClassNotFound, ClassDefinitionFailed };

pub const Framework = enum { foundation, appkit };

const paths = struct {
    const objc = "/usr/lib/libobjc.A.dylib";
    const foundation = "/System/Library/Frameworks/Foundation.framework/Foundation";
    const appkit = "/System/Library/Frameworks/AppKit.framework/AppKit";
    // For SMAppService, which manages Start at Login.
    const service_management = "/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement";
};

/// A method implementation: a C function taking `self` and `_cmd` first.
pub const Imp = *const anyopaque;

var ns_string: Class = undefined;

var libs: struct {
    objc: *anyopaque,
    foundation: *anyopaque,
    appkit: *anyopaque,
    service_management: *anyopaque,
} = undefined;

/// libobjc entry points, each field named after the symbol it holds.
var rt: struct {
    objc_getClass: *const fn ([*:0]const u8) callconv(.c) ?Class,
    sel_registerName: *const fn ([*:0]const u8) callconv(.c) Sel,
    objc_msgSend: Imp,
    objc_allocateClassPair: *const fn (Class, [*:0]const u8, usize) callconv(.c) ?Class,
    objc_registerClassPair: *const fn (Class) callconv(.c) void,
    class_addMethod: *const fn (Class, Sel, Imp, [*:0]const u8) callconv(.c) BOOL,
    objc_autoreleasePoolPush: *const fn () callconv(.c) *anyopaque,
    objc_autoreleasePoolPop: *const fn (*anyopaque) callconv(.c) void,
} = undefined;

fn open(path: [*:0]const u8) Error!*anyopaque {
    return std.c.dlopen(path, .{ .NOW = true, .GLOBAL = true }) orelse error.LibraryNotFound;
}

fn lookup(comptime T: type, handle: *anyopaque, name: [*:0]const u8) Error!T {
    const sym = std.c.dlsym(handle, name) orelse return error.SymbolNotFound;
    return @ptrCast(@alignCast(sym));
}

/// Open the runtime and frameworks. Call once before anything else here.
pub fn load() Error!void {
    libs = .{
        .objc = try open(paths.objc),
        .foundation = try open(paths.foundation),
        .appkit = try open(paths.appkit),
        .service_management = try open(paths.service_management),
    };
    const info = @typeInfo(@TypeOf(rt)).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        @field(rt, name) = try lookup(T, libs.objc, name);
    }
    ns_string = try class("NSString");
}

pub fn class(name: [*:0]const u8) Error!Class {
    return rt.objc_getClass(name) orelse error.ClassNotFound;
}

pub fn sel(name: [*:0]const u8) Sel {
    return rt.sel_registerName(name);
}

/// Read an exported object constant, such as `NSRunLoopCommonModes`.
pub fn constant(framework: Framework, name: [*:0]const u8) Error!Id {
    const handle = switch (framework) {
        .foundation => libs.foundation,
        .appkit => libs.appkit,
    };
    const ptr = try lookup(*const Id, handle, name);
    return ptr.*;
}

pub fn poolPush() *anyopaque {
    return rt.objc_autoreleasePoolPush();
}

pub fn poolPop(pool: *anyopaque) void {
    rt.objc_autoreleasePoolPop(pool);
}

fn MsgFn(comptime R: type, comptime Receiver: type, comptime Args: type) type {
    const info = @typeInfo(Args).@"struct";
    var params: [info.field_types.len + 2]type = undefined;
    params[0] = Receiver;
    params[1] = Sel;
    for (info.field_types, info.field_names, 2..) |T, name, i| {
        switch (@typeInfo(T)) {
            .comptime_int, .comptime_float => @compileError("give message argument " ++
                name ++ " a concrete type, such as @as(f64, 1)"),
            else => {},
        }
        params[i] = T;
    }
    const attrs: [params.len]std.lang.Type.Fn.ParamAttributes = @splat(.{});
    return @Fn(&params, &attrs, R, .{ .@"callconv" = .c });
}

/// Send `selector` to `receiver` with `args` (a tuple) and return an `R`.
/// Argument types must match the method's C signature exactly.
pub fn msg(comptime R: type, receiver: anytype, selector: [*:0]const u8, args: anytype) R {
    const F = MsgFn(R, @TypeOf(receiver), @TypeOf(args));
    const f: *const F = @ptrCast(@alignCast(rt.objc_msgSend));
    return @call(.auto, f, .{ receiver, sel(selector) } ++ args);
}

/// An autoreleased NSString holding a copy of `s`.
pub fn string(s: []const u8) Id {
    const utf8: usize = 4; // NSUTF8StringEncoding
    const obj = msg(Id, ns_string, "alloc", .{});
    const str = msg(Id, obj, "initWithBytes:length:encoding:", .{ s.ptr, s.len, utf8 });
    return msg(Id, str, "autorelease", .{});
}

pub const Method = struct {
    selector: [*:0]const u8,
    imp: Imp,
    /// Objective-C type encoding, such as "v@:@".
    types: [*:0]const u8,
};

/// Create and register a class at runtime.
pub fn defineClass(name: [*:0]const u8, superclass: [*:0]const u8, methods: []const Method) Error!Class {
    const cls = rt.objc_allocateClassPair(try class(superclass), name, 0) orelse return error.ClassDefinitionFailed;
    for (methods) |m| {
        if (!toBool(rt.class_addMethod(cls, sel(m.selector), m.imp, m.types))) return error.ClassDefinitionFailed;
    }
    rt.objc_registerClassPair(cls);
    return cls;
}
