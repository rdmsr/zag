//! Generic cross-core call mechanisms.

const r = @import("root");
const std = @import("std");

const ke = r.ke;
const kep = ke.private;
const pl = r.pl;

const State = enum(u8) {
    /// Not currently processing IPIs.
    Idle = 0,
    /// Has IPIs pending.
    Pending = 1,
    /// Is currently processing IPIs.
    Running = 2,
};

const PerCpu = struct {
    /// Function to be called on other CPUs.
    func: *const fn (r.Cpu, ?*anyopaque) void,
    /// Argument passed to the function.
    arg: ?*anyopaque,
    /// Pending work from other CPUs.
    pending: ke.AtomicCpuMask,
    /// Pending CPUs.
    counter: std.atomic.Value(u16),
    /// IPI state.
    state: std.atomic.Value(State),
};

const percpu = ke.CpuLocalType(PerCpu, undefined);

var frozen_cpus = std.atomic.Value(u32).init(0);

/// Call a function on another CPU.
/// The function will be executed synchronously, i.e this will block until
/// the function finishes running. The callback is called with the sender cpu
/// and provided argument as arguments.
pub fn unicast(
    cpu: r.Cpu,
    func: *const fn (r.Cpu, ?*anyopaque) void,
    arg: ?*anyopaque,
) void {
    const ipl = ke.ipl.raise(.Dispatch);
    const curcpu = percpu.local();
    const remote = percpu.remote(cpu);

    curcpu.func = func;
    curcpu.arg = arg;
    curcpu.counter.store(1, .monotonic);

    remote.pending.set(ke.cpu.current(), .monotonic);

    const state = remote.state.swap(.Pending, .release);

    if (state == .Idle) {
        pl.send_ipi(cpu);
    }

    while (curcpu.counter.load(.acquire) != 0) {
        std.atomic.spinLoopHint();
    }

    ke.ipl.lower(ipl);
}

/// Call a function on all other CPUs.
/// The function will be executed synchronously, i.e this will block until
/// the function finishes running. The callback is called with the sender cpu
/// and provided argument as arguments.
pub fn broadcast(
    func: *const fn (r.Cpu, ?*anyopaque) void,
    arg: ?*anyopaque,
) void {
    const ipl = ke.ipl.raise(.Dispatch);
    const curcpu = percpu.local();

    curcpu.func = func;
    curcpu.arg = arg;
    curcpu.counter = std.atomic.Value(u16).init(@truncate(ke.ncpus - 1));

    var it = ke.cpu.iter();
    while (it.next()) |cpu| {
        if (cpu == ke.cpu.current()) continue;
        const remote = percpu.remote(cpu);

        remote.pending.set(ke.cpu.current(), .monotonic);

        const state = remote.state.swap(.Pending, .release);

        if (state == .Idle) {
            pl.send_ipi(cpu);
        }
    }

    while (curcpu.counter.load(.acquire) != 0) {
        std.atomic.spinLoopHint();
    }

    ke.ipl.lower(ipl);
}

/// Freeze all other CPUs.
/// Called at IPL >= Dispatch.
pub fn freeze_cpus() void {
    frozen_cpus.store(1, .monotonic);

    var it = ke.cpu.iter();
    while (it.next()) |cpu| {
        if (cpu == ke.cpu.current()) continue;
        const remote = percpu.remote(cpu);
        remote.pending.set(ke.cpu.current(), .monotonic);

        const state = remote.state.swap(.Pending, .release);

        if (state == .Idle) {
            pl.send_ipi(cpu);
        }
    }

    while (frozen_cpus.load(.monotonic) != ke.ncpus) {
        std.atomic.spinLoopHint();
    }
}

pub fn ipi_handler() void {
    const curcpu = percpu.local();

    while (true) {
        // Mark the current CPU as processing IPIs, if the CAS fails here,
        // then it's probably some kind of IPI that was sent to force us to
        // check software interrupts (like a rescheduling IPI).
        const val = curcpu.state.cmpxchgStrong(
            .Pending,
            .Running,
            .acquire,
            .monotonic,
        );

        if (frozen_cpus.load(.monotonic) != 0) {
            // We have been requested to freeze, ack and do it now.
            _ = frozen_cpus.fetchAdd(1, .monotonic);

            while (true) {
                kep.impl.halt();
            }
        }

        if (val != null) {
            // CAS failed.
            return;
        }

        const pending = curcpu.pending.swap(false, .monotonic);
        var it = pending.iter();

        // Go through every CPU in our pending mask.
        while (it.next()) |cpu| {
            // Call its function and decrement the counter.
            const remote = percpu.remote(cpu);
            remote.func(cpu, remote.arg);

            // Ensure all previous memory operations complete.
            _ = remote.counter.fetchSub(1, .release);
        }

        // Try to make the CPU state go from running to idle, if this fails
        // then we still have work to do.
        _ = curcpu.state.cmpxchgStrong(
            .Running,
            .Idle,
            .monotonic,
            .monotonic,
        ) orelse return;
    }
}
