//! Deterministic Simulation Testing (DST) framework.
//!
//! Intro
//! -----
//! DST is a technique from the database world applied on the kernel to weed out
//! robustness bugs. The basic idea is to shim all the external events into
//! deterministic states which are seeded by a single seed, faults are then
//! injected in a pseudo-random manner and invariants are checked all across
//! the kernel. The kernel must not break an invariant or panic for a given
//! run to succeed. Most of the determinism comes from testing using qemu's
//! icount flag.
//!
//! Implementation
//! --------------
//! This module implements all the common functionality related to DST, and is
//! called by the kernel's entry point when configured for testing.
//! Everything is single-threaded as to avoid complexities on that front,
//! this should be enough as this is meant to test adversarial constraints, not
//! concurrency bugs.
//!
//! For now, this is pretty basic, but I hope this can be extended to simulate
//! e.g failing devices in the future.

const std = @import("std");
const assert = std.debug.assert;

const config = @import("config");

const rtl = @import("rtl");
const Prng = rtl.Prng;
const Ratio = Prng.Ratio;

const r = @import("root");
const ke = r.ke;
const kep = ke.private;

const Simulation = struct {
    seed: u64,
    prng: Prng,
};

const BuggifyPoint = struct {
    enabled: bool,
    src: std.lang.SourceLocation,
};

var sim: Simulation = undefined;
const buggifies = rtl.LinkerSetType("buggify", *BuggifyPoint);

pub const log = std.log.scoped(.dst);

/// Returns true randomly to inject faults with a given probability.
/// Should be checked alongside error conditions to randomly trigger them.
pub fn buggify_with_prob(
    comptime src: std.lang.SourceLocation,
    comptime prob: Prng.Ratio,
) bool {
    if (!config.dst) return false;

    const S = struct {
        var point: BuggifyPoint = .{
            .enabled = false,
            .src = src,
        };
    };

    comptime {
        _ = buggifies.insert(&S.point);
    }

    if (!@as(*volatile bool, &S.point.enabled).*) return false;

    const ints = kep.impl.disable_interrupts();
    defer kep.impl.restore_interrupts(ints);

    return sim.prng.chance(prob);
}

/// Returns true randomly to inject faults.
/// Should be checked alongside error conditions to randomly trigger them.
/// By default, a given point has a 25% x 25% = 6.25% chance of triggering.
pub fn buggify(comptime src: std.lang.SourceLocation) bool {
    return buggify_with_prob(src, .{ .numerator = 1, .denominator = 4 });
}

/// Like `buggify` but with a 10% probability.
pub fn buggify_rarely(comptime src: std.lang.SourceLocation) bool {
    return buggify_with_prob(src, .{ .numerator = 1, .denominator = 10 });
}

/// Returns true with the given rational probability using the DST PRNG.
pub fn prng_chance(prob: Ratio) bool {
    if (!config.dst) return false;
    const ints = kep.impl.disable_interrupts();
    defer kep.impl.restore_interrupts(ints);

    return sim.prng.chance(prob);
}

/// Returns a random boolean from the DST PRNG.
pub fn prng_bool() bool {
    if (!config.dst) return false;
    const ints = kep.impl.disable_interrupts();
    defer kep.impl.restore_interrupts(ints);

    return sim.prng.boolean();
}

/// Returns a uniform index in `[0, len - 1]` from the DST PRNG.
pub fn prng_index(len: usize) usize {
    assert(len > 0);
    const ints = kep.impl.disable_interrupts();
    defer kep.impl.restore_interrupts(ints);

    return sim.prng.int_inclusive(usize, len - 1);
}

/// Returns a uniform integer in `[min, max]` from the DST PRNG.
pub fn prng_range(comptime T: type, min: T, max: T) T {
    assert(min <= max);
    const info = @typeInfo(T).int;
    const ints = kep.impl.disable_interrupts();
    defer kep.impl.restore_interrupts(ints);

    if (info.signedness == .unsigned) {
        return sim.prng.range_inclusive(T, min, max);
    }

    const U = @Int(.unsigned, info.bits);
    const span: U = @bitCast(max -% min);
    const off = sim.prng.int_inclusive(U, span);
    return @bitCast(@as(U, @bitCast(min)) +% off);
}

/// Get the current DST seed.
pub fn seed() u64 {
    return sim.seed;
}

pub fn init(init_seed: u64) void {
    sim = .{
        .seed = init_seed,
        .prng = .from_seed(init_seed),
    };
}

/// Start sprinkling chaos everywhere.
pub fn enable() void {
    const points = buggifies.elems();
    var count: usize = 0;

    for (points) |point| {
        // Enable a given point 25% of the time.
        const enabled = sim.prng.chance(.{ .numerator = 1, .denominator = 4 });
        point.*.enabled = enabled;
        if (enabled) count += 1;
    }

    log.info("enabled {}/{} buggify points:", .{ count, points.len });
    for (points) |point| {
        if (point.*.enabled) {
            log.info("  {s}:{} ({s})", .{
                point.*.src.file,
                point.*.src.line,
                point.*.src.fn_name,
            });
        }
    }
}
