//! Kernel spinlocks.

const std = @import("std");
const rtl = @import("rtl");
const config = @import("config");

const r = @import("root");
const ke = r.ke;
const kep = ke.private;
const vf = r.vf;

fn LockType(comptime T: type) type {
    comptime {
        if (!@hasDecl(T, "acquire_no_ipl"))
            @compileError("lock backend must implement acquire_no_ipl");
        if (!@hasDecl(T, "release_no_ipl"))
            @compileError("lock backend must implement release_no_ipl");
        if (!@hasDecl(T, "try_acquire_no_ipl"))
            @compileError("lock backend must implement try_acquire_no_ipl");
        if (!@hasDecl(T, "is_locked"))
            @compileError("lock backend must implement is_locked");
    }

    return struct {
        inner: T,
        wd: vf.warden.LockData = undefined,

        const Lock = @This();

        pub fn init(comptime class: []const u8) Lock {
            if (config.warden) {
                const cl = vf.warden.find_or_create_lock_class(class);
                return .{
                    .inner = T.init(),
                    .wd = cl,
                };
            }
            return .{ .inner = T.init() };
        }

        /// Acquire the lock, raising IPL to `ipl`. Returns the previous IPL.
        pub fn acquire_at(self: *Lock, ipl: ke.Ipl) ke.Ipl {
            const old_ipl = ke.ipl.raise(ipl);
            self.acquire_no_ipl();
            return old_ipl;
        }

        /// Acquire the lock, raising IPL to `.Dispatch`.
        /// Returns the previous IPL.
        pub fn acquire(self: *Lock) ke.Ipl {
            return self.acquire_at(.Dispatch);
        }

        /// Release the lock and restore IPL to `ipl`.
        pub fn release(self: *Lock, ipl: ke.Ipl) void {
            self.release_no_ipl();
            ke.ipl.lower(ipl);
        }

        /// Try to acquire the lock at IPL `.Dispatch`.
        /// Returns the previous IPL on success,
        /// null if the lock is already held.
        pub fn try_acquire(self: *Lock) ?ke.Ipl {
            const old_ipl = ke.ipl.raise(.Dispatch);
            if (self.inner.try_acquire_no_ipl()) {
                if (config.warden) {
                    vf.warden.acquired(self, self.wd, .Spin);
                }

                return old_ipl;
            } else {
                ke.ipl.lower(old_ipl);
                return null;
            }
        }

        /// Acquire the lock without changing the IPL.
        pub fn acquire_no_ipl(self: *Lock) void {
            if (config.warden) {
                vf.warden.check(self.wd, .Spin);
            }

            self.inner.acquire_no_ipl();

            if (config.warden) {
                vf.warden.acquired(self, self.wd, .Spin);
            }
        }

        /// Release the lock without changing the IPL.
        pub fn release_no_ipl(self: *Lock) void {
            if (config.warden) {
                vf.warden.released(self, .Spin);
            }

            self.inner.release_no_ipl();
        }

        /// Try to acquire the lock without changing the IPL.
        /// Returns true if the lock was acquired.
        pub fn try_acquire_no_ipl(self: *Lock) bool {
            const ret = self.inner.try_acquire_no_ipl();

            if (ret and config.warden) {
                vf.warden.acquired(self, self.wd, .Spin);
            }

            return ret;
        }

        /// Returns true if the lock is currently held.
        pub fn is_locked(self: *Lock) bool {
            return self.inner.is_locked();
        }
    };
}

/// Simple Spin lock implementation.
pub const SpinLock = LockType(struct {
    locked: std.atomic.Value(u8),

    const Lock = @This();

    pub fn init() Lock {
        return .{
            .locked = std.atomic.Value(u8).init(0),
        };
    }

    /// Acquire the lock without changing the IPL.
    pub fn acquire_no_ipl(self: *Lock) void {
        while (true) {
            if (self.locked.cmpxchgWeak(0, 1, .acquire, .monotonic) == null)
                return;

            while (self.locked.load(.monotonic) != 0) {
                std.atomic.spinLoopHint();
            }
        }
    }

    /// Release the lock without changing the IPL.
    pub fn release_no_ipl(self: *Lock) void {
        self.locked.store(0, .release);
    }

    /// Try to acquire the lock. Return true if lock was acquired.
    pub fn try_acquire_no_ipl(self: *Lock) bool {
        return self.locked.cmpxchgStrong(0, 1, .acquire, .monotonic) == null;
    }

    pub fn is_locked(self: *Lock) bool {
        return self.locked.load(.monotonic) == 1;
    }
});

const McsNode = struct {
    next: std.atomic.Value(?*McsNode),
    locked: std.atomic.Value(u8),
};

const PerCpu = struct {
    nodes: [4]McsNode,
    curr_idx: u32,
};

const pcpu = ke.CpuLocalType(PerCpu, undefined);

/// Initialize a CPU's MCS nodes.
fn init_cpu() linksection(r.init) void {
    var cpu = pcpu.local();
    cpu.curr_idx = 0;

    for (&cpu.nodes) |*node| {
        node.locked.raw = 0;
        node.next.raw = null;
    }
}

comptime {
    _ = r.percpu_init_set.insert(&init_cpu);
}

/// Queued spin lock implementation.
/// See https://rdmsr.github.io/writing/qspinlocks
pub const QSpinLock = LockType(struct {
    const Tail = bitpack struct(u16) {
        idx: u2,
        cpu: u14,
    };

    const Data = extern union {
        val: std.atomic.Value(u32),
        low_word: extern struct {
            locked: std.atomic.Value(u8),
            pending: std.atomic.Value(u8),
        },
        split: extern struct {
            locked_pending: std.atomic.Value(u16),
            tail: std.atomic.Value(u16),
        },
    };

    const locked_val: u32 = 1;
    const locked_mask: u32 = 0xFF;
    const tail_mask: u32 = 0xFFFF0000;
    const pending_mask: u32 = 0x0000FF00;
    const pending_val: u32 = 0x00000100;
    const pending_loops = 512;

    const Lock = @This();

    data: Data,

    pub fn init() Lock {
        return .{ .data = .{ .val = std.atomic.Value(u32).init(0) } };
    }

    pub fn acquire_no_ipl(self: *Lock) void {
        // Fast path: try to acquire the lock.
        var v = self.data.val.cmpxchgStrong(
            0,
            locked_val,
            .acquire,
            .monotonic,
        ) orelse return;

        // Medium path: if only pending is set, the pending waiter is
        // in the process of clearing pending and setting `locked` to take
        // ownership. Spin for a bit to let the transition complete.
        if (v == pending_val) {
            for (0..pending_loops) |_| {
                v = self.data.val.load(.monotonic);
                if (v != pending_val) break;
                std.atomic.spinLoopHint();
            }
        }

        if ((v & ~locked_mask) != 0) {
            // If another bit is set, this means there is another waiter.
            // Go to the slow path.
            self.queue();
            return;
        }

        // No one is contending, set the pending bit.
        v = self.data.val.fetchOr(pending_val, .acquire);

        // We may have raced and someone modified the lock between our initial
        // check and the fetchOr. Validate the value.
        if ((v & ~locked_mask) != 0) {
            @branchHint(.unlikely);

            if ((v & pending_mask) == 0) {
                // We set the pending bit but we shouldn't have, undo it.
                _ = self.data.val.fetchAnd(~pending_val, .release);
            }

            self.queue();
            return;
        }

        // Spin on locked.
        if ((v & locked_mask) != 0) {
            while (self.data.low_word.locked.load(.acquire) != 0) {
                std.atomic.spinLoopHint();
            }
        }

        // Clear pending and set locked.
        self.data.split.locked_pending.store(1, .release);
    }

    pub fn release_no_ipl(self: *Lock) void {
        self.data.low_word.locked.store(0, .release);
    }

    pub fn try_acquire_no_ipl(self: *Lock) bool {
        return self.data.val.cmpxchgStrong(
            0,
            locked_val,
            .acquire,
            .monotonic,
        ) == null;
    }

    pub fn is_locked(self: *Lock) bool {
        return self.data.low_word.locked.load(.monotonic) != 0;
    }

    fn queue(self: *Lock) void {
        // Claim an index from our CPU.
        const idx = pcpu.local().curr_idx;
        pcpu.local().curr_idx += 1;

        // Don't forget to release it once we're done.
        defer pcpu.local().curr_idx -= 1;

        if (idx >= 4) {
            // Exhausted all indices, spin.
            while (true) {
                _ = self.data.val.cmpxchgWeak(
                    0,
                    locked_val,
                    .acquire,
                    .monotonic,
                ) orelse break;
                std.atomic.spinLoopHint();
            }

            return;
        }

        var node = &pcpu.local().nodes[idx];
        node.locked.store(0, .monotonic);
        node.next.store(null, .monotonic);

        // Try one last time.
        if (self.try_acquire_no_ipl()) {
            return;
        }

        // Store cpu + 1 so that we can distinguish from an empty tail field.
        rtl.barrier.fence(.release);

        const tail: u16 = @bitCast(Tail{
            .cpu = @intCast(ke.cpu.current().id() + 1),
            .idx = @intCast(idx),
        });
        const old: Tail = @bitCast(self.data.split.tail.swap(tail, .acq_rel));

        if (old.cpu != 0) {
            // Someone else is already waiting, link ourselves to their node.
            const prev_cpu = r.Cpu.from_id(@intCast(old.cpu - 1));
            const prev = &pcpu.remote(prev_cpu).nodes[old.idx];

            prev.next.store(node, .release);

            // Spin until the previous waiter passes ownership to us.
            while (node.locked.load(.acquire) == 0) {
                std.atomic.spinLoopHint();
            }
        }

        // We are now at the head of the queue.
        // Spin on the main lock word until both locked and pending are clear.
        var v = self.data.val.load(.acquire);

        while ((v & (locked_mask | pending_mask)) != 0) {
            std.atomic.spinLoopHint();
            v = self.data.val.load(.acquire);
        }

        if ((v & tail_mask) == @as(u32, tail) << 16) {
            // We are the only waiter in the queue.
            // Try to claim the lock and clear the tail atomically.
            if (self.data.val.cmpxchgStrong(
                v,
                locked_val,
                .acquire,
                .monotonic,
            ) == null) {
                return;
            }
        }

        // There's someone else waiting behind us, we can't clear the tail.
        // Set locked and wake our successor.
        self.data.low_word.locked.store(1, .release);

        // Spin until next is set. There is a race in the two-step enqueue:
        // a successor may have swapped the tail but not yet written their
        // next pointer.
        var next: ?*McsNode = null;

        while (true) {
            next = node.next.load(.acquire);
            if (next != null) break;
            std.atomic.spinLoopHint();
        }

        const n = next orelse unreachable;

        n.locked.store(1, .release);
    }
});
