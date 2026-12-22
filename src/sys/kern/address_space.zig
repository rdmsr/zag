//! Kernel-side address space management.
//! Contains the mechanism for asynchronous TLB shootdowns and deferred
//! memory reclamation.

const std = @import("std");
const config = @import("config");
const rtl = @import("rtl");
const r = @import("root");
const ke = r.ke;
const kep = ke.private;
const mm = r.mm;
const pl = r.pl;

pub const AddressSpace = struct {
    root: r.PAddr,

    pub fn activate(self: *const AddressSpace) void {
        kep.impl.activate_aspace(self.root);
    }
};

/// Structure representing a single shootdown request.
pub const ShootdownState = struct {
    /// State of the request.
    /// This is used as a counter when the request is outstanding,
    /// otherwise it is set to the `slot_*` values below.
    state: std.atomic.Value(u16),
    link: ?*anyopaque,
    /// Base virtual address of the shootdown.
    base: r.VAddr,
    /// Number of pages to flush.
    npages: u32,
    /// Additional metadata.
    payload: [2]usize,

    pub fn release(self: *ShootdownState) void {
        self.state.store(slot_free, .release);
    }
};

const PerCpu = struct {
    /// States attached to this CPU.
    states: [64]ShootdownState,
    /// States relevant to each CPU.
    /// If CPU0 sent a shootdown to CPU1, then CPU0 will have
    /// `valid_states[CPU1]` pointing to that shootdown,
    /// which will sit in `states`.
    valid_states: [config.ncpus]std.atomic.Value(u64),
    /// CPUs that have sent this CPU a shootdown.
    senders: ke.AtomicCpuMask,

    npages: std.atomic.Value(u32),
    sync_addr: r.VAddr,
    sync_count: usize,
};

const slot_free: u16 = std.math.maxInt(u16);
const slot_reserved: u16 = std.math.maxInt(u16) - 1;
const percpu = ke.CpuLocalType(PerCpu, undefined);

pub var shootdowns: rtl.HandoffList = undefined;

fn pcpu_init() linksection(r.init) void {
    const local = percpu.local();

    local.valid_states = @splat(std.atomic.Value(u64).init(0));
    local.senders = ke.AtomicCpuMask.init(false);
    local.states = @splat(.{
        .base = 0,
        .npages = 0,
        .state = std.atomic.Value(u16).init(slot_free),
        .payload = undefined,
        .link = undefined,
    });

    local.npages = std.atomic.Value(u32).init(0);
}

comptime {
    _ = r.percpu_init_set.insert(&pcpu_init);
}

/// Allocate an invalidation state slot on this CPU.
/// O(N) algorithm but N is tiny.
fn allocate_slot(cpu: *PerCpu) ?usize {
    for (0.., &cpu.states) |slot, *state| {
        if (state.state.load(.monotonic) != slot_free) continue;

        if (state.state.cmpxchgStrong(
            slot_free,
            slot_reserved,
            .acquire,
            .monotonic,
        ) == null) {
            return slot;
        }
    }

    return null;
}

fn flush_range(va: r.VAddr, npages: usize) void {
    if (npages > kep.impl.tlb_max_pages) {
        // Just flush the entire thing.
        kep.impl.flush_full_tlb();
        return;
    }

    for (0..npages) |i| {
        kep.impl.flush_tlb(va + i * mm.page_size);
    }
}

/// Synchronous shootdown path.
fn do_synchronous_shootdown(state: ShootdownState) void {
    const cpu = percpu.local();

    cpu.sync_addr = state.base;
    cpu.sync_count = state.npages;

    ke.ipi.broadcast(flush_tlb, null);
}

fn flush_tlb(sender: r.Cpu, _: ?*anyopaque) void {
    const cpu = percpu.remote(sender);
    flush_range(cpu.sync_addr, cpu.sync_count);
}

/// Called in a quiescent state to process the pending shootdowns.
/// This must be called at IPL dispatch.
pub fn process_shootdowns() void {
    const cpu = percpu.local();
    const curcpu = ke.cpu.current();

    rtl.barrier.fence(.acquire);

    if (cpu.senders.is_all(false, .monotonic)) {
        // Nothing to do.
        return;
    }

    var claimed: [config.ncpus]u64 = @splat(0);
    var nreq: usize = 0;

    var iter = cpu.senders.iter(.monotonic);

    while (iter.next()) |sender| {
        if (sender == curcpu) continue;

        cpu.senders.clear(sender, .monotonic);

        const remote = percpu.remote(sender);
        const states = remote.valid_states[curcpu.id()].swap(
            0,
            .acquire,
        );

        claimed[sender.id()] = states;
        nreq += @popCount(states);
    }

    if (nreq == 0) return;

    // npages is just a hint, we don't need it to be accurate.
    const full = cpu.npages.load(.monotonic) >= kep.impl.tlb_max_pages;
    cpu.npages.store(0, .monotonic);

    if (full) {
        // Just flush the entire thing.
        kep.impl.flush_full_tlb();
    }

    // Go through every sender and release their states.
    // Additionally flush the ranges that didn't get flushed previously.
    var cpu_iter = ke.cpu.iter();
    while (cpu_iter.next()) |cpu_id| {
        const states = claimed[cpu_id.id()];
        if (states == 0) continue;

        const sender = percpu.remote(cpu_id);
        var bits = states;

        while (bits != 0) : (bits &= bits - 1) {
            const state = &sender.states[@ctz(bits)];

            if (!full) flush_range(state.base, state.npages);

            if (state.state.fetchSub(1, .release) == 1) {
                shootdowns.insert(&state.link);
            }
        }
    }
}

/// Submit a shootdown to occur asynchronously on `target_mask`.
/// Returns an error if a synchronous shootdown was done instead.
pub fn submit(state: ShootdownState, target_mask: ke.CpuMask) !void {
    const ipl = ke.ipl.raise(.Dispatch);
    defer ke.ipl.lower(ipl);

    // Flush on our local TLB.
    flush_range(state.base, state.npages);

    if (target_mask.is_all(false)) {
        return error.AllDone;
    }

    // Get a slot and fill it.
    const curcpu = ke.cpu.current();
    const cpu = percpu.local();
    const slot = allocate_slot(cpu) orelse {
        do_synchronous_shootdown(state);
        return error.NoSlot;
    };

    cpu.states[slot] = state;
    cpu.states[slot].state.store(
        @truncate(target_mask.count()),
        .release,
    );

    var iter = target_mask.iter();

    while (iter.next()) |target| {
        if (target == curcpu) continue;

        _ = cpu.valid_states[target.id()].fetchOr(
            @as(u64, 1) << @truncate(slot),
            .release,
        );

        const remote = percpu.remote(target);

        // Tell him we have something for him.
        _ = remote.npages.fetchAdd(state.npages, .monotonic);
        remote.senders.set(curcpu, .release);

        rtl.barrier.fence(.release);
        kep.ipl.set_softint_pending(target, .Dispatch);
    }
}
