//! Safe memory reclamation (SMR) implementation.
//!
//! Why safe memory reclamation?
//! ----------------------------
//! Safe memory reclamation is used to protect objects from being reclaimed
//! while being accessed by other threads. The problem of safe reclamation
//! naturally arises in lock-less data structures since there is no attempt
//! to synchronize the writers and the readers.
//!
//! Design
//! ------
//! This SMR design is mostly based on FreeBSD's Global Unbounded Sequences,
//! with additional ideas borrowed from XNU and some original contributions of
//! my own.
//!
//! The basic idea is somewhat similar to Epoch-based reclamation (EBR), and
//! revolves around having one global (or per-domain) write epoch which is
//! advanced when an object is retired.
//!
//! Epochs can be thought of as timestamps and are always monotonically
//! increasing, they are referred to as sequences in the implementation.
//!
//! When a CPU enters a read section, it makes a copy of the global write epoch
//! into its local epoch, which gets cleared when the read section is exited.
//!
//! When the time comes to reclaim memory, all CPUs are polled to determine
//! the minimum observed read epoch across the system; objects that were
//! retired before that epoch can then safely be reclaimed. The minimum observed
//! read epoch is then stored into a global read epoch as an optimization
//! to potentially avoid full polls.
//!
//! Ultimately, the scheme can be thought of as the read epoch playing catch-up
//! with the write epoch.

const rtl = @import("rtl");
const config = @import("config");

const r = @import("root");
const ke = r.ke;
const kep = ke.private;

const std = @import("std");
const assert = std.debug.assert;

pub const Sequence = u64;

pub const seq_invalid: Sequence = 0;
const seq_init: Sequence = 1;
const seq_incr: Sequence = 1;

/// Represents a domain's clock state,
/// indicating the current sequences.
const Clock = struct {
    /// Minimum observed read sequence
    read_seq: std.atomic.Value(Sequence),
    write_seq: std.atomic.Value(Sequence),
};

/// SMR-protected safety pointer type.
pub fn PtrType(comptime T: type) type {
    return struct {
        raw: T,

        const Ptr = @This();

        pub fn init(val: T) Ptr {
            return .{ .raw = val };
        }

        pub fn load(ptr: *const Ptr) T {
            return @atomicLoad(T, &ptr.raw, .acquire);
        }

        pub fn load_relaxed(ptr: *const Ptr) T {
            return @atomicLoad(T, &ptr.raw, .monotonic);
        }

        pub fn store(ptr: *Ptr, val: T) void {
            @atomicStore(T, &ptr.raw, val, .release);
        }

        pub fn store_relaxed(ptr: *Ptr, val: T) void {
            @atomicStore(T, &ptr.raw, val, .monotonic);
        }
    };
}

/// Represents per-CPU domain state.
pub const Cpu = struct {
    /// Current observed sequence.
    current_seq: std.atomic.Value(Sequence),
    /// Lock protecting stalled readers.
    stall_lock: ke.SpinLock,
    /// Stalled readers.
    stalled: rtl.List,
    /// Oldest active stalled sequence.
    stall_seq: std.atomic.Value(Sequence),
    stall_goal: Sequence,
};

/// Tracker for preemptible SMR
pub const Tracker = struct {
    dom: *Domain,
    seq: Sequence,
    cpu: ?*Cpu,
    owner: kep.turnstile.Owner,
    ipl: ke.Ipl,
};

/// Used by tests.
pub var full_scans = std.atomic.Value(usize).init(0);

/// Represents a single SMR domain.
pub const Domain = struct {
    clock: Clock,
    cpus: [*]Cpu,
    preempt: PreemptionStatus,

    fn local_cpu(dom: *Domain) *Cpu {
        return &dom.cpus[ke.cpu.current().id()];
    }

    pub const PreemptionStatus = enum {
        NonPreemptible,
        Preemptible,
    };

    pub fn init(self: *Domain, preempt: PreemptionStatus) void {
        self.clock.read_seq = std.atomic.Value(Sequence).init(seq_init);
        self.clock.write_seq = std.atomic.Value(Sequence).init(seq_init);
        self.preempt = preempt;

        var it = ke.cpu.iter();
        while (it.next()) |cpu| {
            self.cpus[cpu.id()] = .{
                .current_seq = std.atomic.Value(Sequence).init(seq_invalid),
                .stall_lock = ke.SpinLock.init("stall_lock"),
                .stall_seq = std.atomic.Value(Sequence).init(seq_invalid),
                .stalled = undefined,
                .stall_goal = seq_invalid,
            };

            self.cpus[cpu.id()].stalled.init();
        }
    }

    /// Poll to determine whether all CPUs have reached `goal`.
    /// If wait is true then this will spinloop until the goal is met.
    /// This will advance the domain read sequence if applicable.
    pub fn poll(dom: *Domain, goal: Sequence, should_wait: bool) bool {
        var clk: Clock = undefined;

        // Load read_seq and write_seq in the right order
        // so that we can't observe a read_seq larger than write_seq.
        // This is to ensure the read_seq <= write_seq invariant.
        clk.read_seq.raw = dom.clock.read_seq.load(.acquire);

        if (goal <= clk.read_seq.raw) {
            // Goal reached.
            return true;
        }

        clk.write_seq.raw = dom.clock.write_seq.load(.monotonic);

        if (goal == clk.write_seq.raw + seq_incr) {
            // The goal is a deferred advance that was never committed,
            // there is nothing to wait for unless we commit it ourselves.
            if (!should_wait) return false;

            if (dom.clock.write_seq.cmpxchgStrong(
                clk.write_seq.raw,
                goal,
                .monotonic,
                .monotonic,
            )) |val| {
                clk.write_seq.raw = val;
            } else {
                clk.write_seq.raw = goal;
            }
        }

        const oldest = scan(dom, goal, clk, should_wait);

        if (goal <= oldest) {
            return true;
        }

        return false;
    }

    /// Advance the write sequence and return the value for use as a wait goal.
    ///
    /// It is guaranteed that all previous memory writes made by the calling
    /// thread are visible.
    pub fn advance(dom: *Domain) Sequence {
        return dom.clock.write_seq.fetchAdd(seq_incr, .release) + seq_incr;
    }

    /// Pretend-advance the write sequence and return the value for use as a
    /// wait goal.
    ///
    /// It is guaranteed that all previous memory writes made by the calling
    /// thread are visible.
    ///
    /// Unlike `advance`, this needs to be committed eventually.
    pub fn deferred_advance(dom: *Domain) Sequence {
        rtl.barrier.fence(.seq_cst);
        return dom.clock.write_seq.load(.monotonic) + seq_incr;
    }

    /// Actually advance the global clock to a value previously returned by
    /// a deferred advance.
    pub fn deferred_advance_commit(dom: *Domain, seq: Sequence) void {
        if (seq == seq_invalid) return;

        _ = dom.clock.write_seq.cmpxchgStrong(
            seq - seq_incr,
            seq,
            .monotonic,
            .monotonic,
        );
    }

    /// Wait for a given goal to happen.
    pub fn wait(dom: *Domain, goal: Sequence) void {
        _ = poll(dom, goal, true);
    }

    /// Wait until all readers have left their read sections.
    pub fn synchronize(dom: *Domain) void {
        wait(dom, advance(dom));
    }

    /// Enter a read section.
    pub fn enter(dom: *Domain, tracker: *Tracker) void {
        if (dom.preempt == .Preemptible) {
            dom.enter_preempt(tracker);
        } else {
            dom.enter_nopreempt(tracker);
        }
    }

    /// Exit a read section.
    pub fn exit(dom: *Domain, tracker: *Tracker) void {
        if (dom.preempt == .Preemptible) {
            dom.exit_preempt(tracker);
        } else {
            dom.exit_nopreempt(tracker);
        }
    }

    fn enter_internal(dom: *Domain) Sequence {
        const cpu = dom.local_cpu();

        // Store the currently observed write sequence into our CPU state.
        // Subsequent loads must not be re-ordered w.r.t the store here.
        //
        // On AMD64, we can simply use XADD as this is faster and provides the
        // same guarantees, on other architectures we have to rely on a full
        // fence + store.
        // This is valid because current_seq is always 0 (seq_invalid) when we
        // we write to it.
        //
        // There can be a large pause between the load from the domain write
        // sequence and the store to current_seq because of e.g an interrupt.
        // This could lead to a state where another CPU advances the global
        // write sequence and current_seq ends up lower than the global write
        // sequence.
        //
        // This is not an issue with the ordering in scan(), which has a barrier
        // that pairs with ours, as it is guaranteed that the CPU was treated
        // as inactive and cannot possibly hold a reference to anything the poll
        // declared reclaimable. See the code in scan().
        assert(cpu.current_seq.load(.monotonic) == seq_invalid);

        const wr_seq = dom.clock.write_seq.load(.monotonic);

        if (config.arch == .amd64) {
            _ = cpu.current_seq.fetchAdd(wr_seq, .seq_cst);
        } else {
            cpu.current_seq.store(wr_seq, .monotonic);
            rtl.barrier.fence(.seq_cst);
        }

        return wr_seq;
    }

    /// Enter a read section.
    fn enter_nopreempt(dom: *Domain, tracker: *Tracker) void {
        tracker.ipl = ke.ipl.raise(.Dispatch);
        _ = enter_internal(dom);
    }

    /// Enter a preemptible read section.
    fn enter_preempt(dom: *Domain, tracker: *Tracker) void {
        const ipl = ke.ipl.raise(.Dispatch);
        const curtd = ke.thread.current();

        const s = enter_internal(dom);

        tracker.* = .{
            .cpu = null,
            .dom = dom,
            .seq = s,
            .owner = .{
                .thread = curtd,
                .link = undefined,
                .boost = .{ .link = undefined, .donated = null },
            },
            .ipl = undefined,
        };

        curtd.smr_sections.insert_tail(&tracker.owner.link);
        ke.ipl.lower(ipl);
    }

    /// Exit a read section.
    fn exit_nopreempt(dom: *Domain, tracker: *Tracker) void {
        const cpu = dom.local_cpu();

        // Ensure all previous memory ops complete.
        cpu.current_seq.store(seq_invalid, .release);
        ke.ipl.lower(tracker.ipl);
    }

    /// Exit a preemptible read section.
    fn exit_preempt(dom: *Domain, tracker: *Tracker) void {
        const ipl = ke.ipl.raise(.Dispatch);

        if (tracker.cpu == null) {
            tracker.owner.link.remove();
            tracker.ipl = ipl;
            // We didn't get preempted, simply exit as we would normally.
            exit_nopreempt(dom, tracker);
            return;
        }

        const cpu = tracker.cpu orelse unreachable;

        // We got preempted.
        cpu.stall_lock.acquire_no_ipl();

        const turnstile = kep.turnstile.lookup(cpu);

        // Remove ourselves from the stalled list.
        tracker.owner.link.remove();

        kep.turnstile.owner_leave(&tracker.owner);

        var wake = false;

        if (cpu.stalled.is_empty()) {
            cpu.stall_seq.store(seq_invalid, .release);
            wake = true;
        } else {
            const first_owner: *kep.turnstile.Owner = @fieldParentPtr(
                "link",
                cpu.stalled.first(),
            );

            const first: *Tracker = @fieldParentPtr("owner", first_owner);
            cpu.stall_seq.store(first.seq, .release);
            wake = cpu.stall_goal <= first.seq;
        }

        if (wake and turnstile != null) {
            const ts = turnstile orelse unreachable;
            var waiters: rtl.List = undefined;
            kep.turnstile.signal(ts, .Exclusive, ts.waiters, null, &waiters);
            kep.turnstile.exit(cpu, turnstile);
            kep.turnstile.wakeup(&waiters);
        } else {
            kep.turnstile.exit(cpu, turnstile);
        }

        cpu.stall_lock.release_no_ipl();

        ke.ipl.lower(ipl);
    }

    /// Scan all CPUs and return the minimum observed value.
    /// If `should_wait` is true, this will spinloop (or block)
    /// until all CPUs have reached the given goal.
    fn scan(
        dom: *Domain,
        goal: Sequence,
        clock: Clock,
        should_wait: bool,
    ) Sequence {
        rtl.barrier.fence(.seq_cst);

        const clk_write = clock.write_seq.raw;
        const clk_read = clock.read_seq.raw;

        _ = full_scans.fetchAdd(1, .monotonic);

        // Current minimum value.
        var read_seq = clk_write;

        var it = ke.cpu.iter();
        while (it.next()) |c| {
            const cpu = &dom.cpus[c.id()];
            var seq = cpu.current_seq.load(.monotonic);

            while (seq != seq_invalid) {
                if (seq < clk_read) {
                    // The sequence for this CPU is somehow lower than the
                    // current read sequence. This is caused by the race
                    // explained in enter(). Treat the stale reader as if
                    // it entered at clk_read instead to prevent it from
                    // advancing until the section has expired.
                    seq = clk_read;
                }

                if (goal <= seq) {
                    // The goal has been reached.
                    break;
                }

                if (!should_wait) break;

                // Wait until the current sequence is changed,
                // this does not guarantee that we've reached the goal yet, but
                // it also lets us detect possible stale values.
                std.atomic.spinLoopHint();
                seq = cpu.current_seq.load(.monotonic);
            }

            if (seq != seq_invalid) {
                // Update the minimum read sequence.
                read_seq = @min(read_seq, seq);
            }
        }

        if (dom.preempt == .Preemptible) {
            read_seq = scan_preempt(dom, clk_read, goal, should_wait, read_seq);
        }

        // The orderings here serve two purposes:
        //
        // 1. All subsequent operations are ordered after the sequence has
        //    advanced.
        //
        // 2. Fast-path pollers must see all operations before the updated
        //    read_seq.
        //
        // (1) is achieved by the acquire fence below, and (2) is achieved via
        // the release success ordering in the CAS, which pairs with acquire
        // load in poll().
        // It would also be valid to relax the CAS and have a full fence here.
        rtl.barrier.fence(.acquire);

        // Advance the global read sequence.
        var dom_rd_seq = dom.clock.read_seq.load(.acquire);

        while (read_seq > dom_rd_seq) {
            if (dom.clock.read_seq.cmpxchgWeak(
                dom_rd_seq,
                read_seq,
                .release,
                .acquire,
            )) |seq| {
                dom_rd_seq = seq;
            } else {
                dom_rd_seq = read_seq;
                break;
            }
        }

        return dom_rd_seq;
    }

    fn scan_preempt(
        dom: *Domain,
        goal: Sequence,
        clk_read: Sequence,
        should_wait: bool,
        last_read_seq: Sequence,
    ) Sequence {
        rtl.barrier.fence(.seq_cst);
        var read_seq = last_read_seq;

        // Preemption is enabled, check stalled readers.
        var it = ke.cpu.iter();
        while (it.next()) |c| {
            const cpu = &dom.cpus[c.id()];

            var seq = cpu.stall_seq.load(.monotonic);

            while (seq != seq_invalid) {
                if (seq < clk_read) {
                    seq = clk_read;
                }

                if (goal <= seq) {
                    // The goal has been reached.
                    break;
                }

                if (!should_wait) break;

                const ipl = ke.ipl.raise(.Dispatch);

                cpu.stall_lock.acquire_no_ipl();
                cpu.stall_goal = goal;
                cpu.stall_lock.release_no_ipl();

                const ts = kep.turnstile.lookup(cpu);

                seq = cpu.stall_seq.load(.monotonic);

                // Re-check under the chain lock.
                if (seq == seq_invalid or goal <= seq) {
                    kep.turnstile.exit(cpu, ts);
                    ke.ipl.lower(ipl);
                    break;
                }

                kep.turnstile.block(
                    ts,
                    cpu,
                    .{ .shared = &cpu.stalled },
                    .Exclusive,
                );

                seq = cpu.stall_seq.load(.monotonic);
            }

            if (seq != seq_invalid) {
                // Update the minimum read sequence.
                read_seq = @min(read_seq, seq);
            }
        }

        return read_seq;
    }
};

// Called by the scheduler when a thread in an SMR section got preempted.
pub fn mark_thread_stalled(td: *ke.Thread) void {
    var it = td.smr_sections.iterator();
    while (it.next()) {
        // Advance here because we change the stalled_sections linkage thruogh
        // owner.link.
        const entry = it.get();
        it.advance();

        const owner: *kep.turnstile.Owner = @fieldParentPtr("link", entry);
        const tracker: *Tracker = @fieldParentPtr("owner", owner);

        if (tracker.cpu == null) {
            const cpu = tracker.dom.local_cpu();

            cpu.stall_lock.acquire_no_ipl();

            if (cpu.stalled.is_empty()) {
                cpu.stall_seq.store(tracker.seq, .monotonic);
            }

            tracker.cpu = cpu;

            cpu.current_seq.store(seq_invalid, .release);

            const turnstile = kep.turnstile.lookup(cpu);

            entry.remove();
            cpu.stalled.insert_tail(&tracker.owner.link);

            if (turnstile) |ts| {
                kep.turnstile.owner_enter(ts, &tracker.owner);
            }

            kep.turnstile.exit(cpu, turnstile);

            cpu.stall_lock.release_no_ipl();
        }
    }
}
