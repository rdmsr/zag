//! TunableType kernel parameters.
//! These are variables set in the cmdline at boot and never changed.
const std = @import("std");
const config = @import("config");
const rtl = @import("rtl");
const r = @import("root");
const pl = r.pl;
const dst = r.vf.dst;

const set = rtl.LinkerSetType("tunables", *const Entry);

const Entry = struct {
    name: []const u8,
    address: *anyopaque,
    type: union(enum) {
        num: std.builtin.Type.Int,
        bool: void,
    },
    buggify: if (config.dst) ?*const fn () void else void,
};

pub fn DstPolicyType(comptime T: type) type {
    if (T == bool) {
        return enum { none, random };
    }
    return union(enum) {
        none,
        /// Pick between those.
        bug_choices: []const T,
        /// Pick uniformly within a range.
        bug_range: struct { min: T, max: T },
    };
}

pub fn TunableType(
    comptime T: type,
    comptime default: T,
    comptime name: []const u8,
    comptime dst_policy: DstPolicyType(T),
) type {
    return struct {
        var storage: T = default;

        fn buggify() void {
            if (!dst.prng_chance(.{ .numerator = 1, .denominator = 2 })) return;

            if (T == bool) {
                storage = dst.prng_bool();
            } else {
                storage = switch (dst_policy) {
                    .none => return,
                    .bug_choices => |cs| cs[dst.prng_index(cs.len)],
                    .bug_range => |rng| dst.prng_range(T, rng.min, rng.max),
                };
            }

            dst.log.info("tunable {s} = {}", .{ name, storage });
        }

        const metadata: Entry =
            .{
                .name = name,
                .address = &storage,
                .type = if (T == bool)
                    .bool
                else switch (@typeInfo(T)) {
                    .int => |info| .{ .num = info },
                    else => @compileError("unsupported type"),
                },
                .buggify = if (config.dst)
                    if (dst_policy != .none) &buggify else null
                else
                    undefined,
            };

        comptime {
            _ = set.insert(&metadata);
        }

        pub fn load() T {
            return storage;
        }
    };
}

fn store_int(comptime T: type, addr: *anyopaque, value: anytype) bool {
    const ptr: *T = @ptrCast(@alignCast(addr));
    ptr.* = std.math.cast(T, value) orelse return false;
    return true;
}

fn apply_num(
    comptime VT: type,
    cmdline: []const u8,
    entry: *const Entry,
    info: std.builtin.Type.Int,
) bool {
    const value = rtl.cmdline.get_number(VT, cmdline, entry.name) catch |e| {
        if (e == error.Format) {
            std.log.warn(
                "Invalid number value for '{s}', falling back.",
                .{entry.name},
            );
        }
        return false;
    };

    const sign = @typeInfo(VT).int.signedness;

    return switch (info.bits) {
        8 => store_int(@Int(sign, 8), entry.address, value),
        16 => store_int(@Int(sign, 16), entry.address, value),
        32 => store_int(@Int(sign, 32), entry.address, value),
        64 => store_int(@Int(sign, 64), entry.address, value),
        else => unreachable,
    };
}

fn apply_bool(cmdline: []const u8, entry: *const Entry) bool {
    const value = rtl.cmdline.get_string(cmdline, entry.name) orelse
        return false;

    const ptr: *bool = @ptrCast(@alignCast(entry.address));

    if (std.mem.eql(u8, value, "true")) {
        ptr.* = true;
        return true;
    } else if (std.mem.eql(u8, value, "false")) {
        ptr.* = false;
        return true;
    } else {
        std.log.warn(
            "Invalid cmdline boolean value for tunable '{s}'",
            .{entry.name},
        );
        return false;
    }
}

pub fn init() void {
    const cmdline = r.boot_info.cmdline;

    for (set.elems()) |entry| {
        const overridden = if (cmdline) |cline| switch (entry.type) {
            .num => |info| switch (info.signedness) {
                .unsigned => apply_num(u64, cline, entry, info),
                .signed => apply_num(i64, cline, entry, info),
            },
            .bool => apply_bool(cline, entry),
        } else false;

        if (config.dst and !overridden) {
            if (entry.buggify) |f| f();
        }
    }
}
