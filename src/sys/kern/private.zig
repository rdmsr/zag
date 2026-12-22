//! Private kernel definitions.

const config = @import("config");
const init_mod = @import("init.zig");
const r = @import("root");
const rtl = @import("rtl");
const ke = r.ke;

pub const impl = switch (config.arch) {
    .amd64 => @import("amd64/impl.zig"),
    .riscv64 => @import("riscv64/impl.zig"),
    else => @compileError("unsupported architecture"),
};

const ImplSchema = struct {
    pub const ThreadContext = type;

    /// Maximum number of pages that can be flushed by individual TLB flushes
    /// before it is more efficient to flush the entire TLB.
    pub const tlb_max_pages = comptime_int;

    /// Set the hardware interrupt priority level.
    pub const set_hardware_ipl = fn (ipl.Ipl) void;

    /// Read a per-cpu pointer on another CPU.
    pub fn percpu_ptr_other(variable: anytype, id: r.Cpu) @TypeOf(variable) {
        _ = id;
    }

    /// Read a per-cpu pointer on the current CPU.
    pub fn percpu_ptr(variable: anytype) @TypeOf(variable) {}

    /// Flush the entire TLB on the current CPU.
    pub const flush_full_tlb = fn () void;

    /// Flush the TLB entry matching `va` on the current CPU.
    pub const flush_tlb = fn (r.VAddr) void;

    /// Load the address space rooted at `root`.
    pub const activate_aspace = fn (r.PAddr) void;

    /// Enable interrupts.
    pub const enable_interrupts = fn () void;

    /// Disable interrupts.
    /// Return the previous interrupt state.
    pub const disable_interrupts = fn () bool;

    /// Halt the CPU. This is called on crashes.
    pub const halt = fn () void;

    /// Restore the state of interrupts.
    pub const restore_interrupts = fn (bool) void;

    /// Implementation-defined early initialization.
    pub const early_init = fn () void;

    /// Raise software IPL to the given value.
    /// Returns true if the raise failed.
    pub const raise_software_ipl = fn (ke.Ipl, *ke.Ipl) bool;

    /// Lower software IPL to the given value.
    /// Returns true if the lower failed.
    pub const lower_software_ipl = fn (ke.Ipl, *ke.Ipl) bool;

    /// Return a pointer to the current thread.
    /// This must be atomic with regards to migration (i.e this should be a
    /// consistent pointer no matter what).
    pub const current_thread = fn () ?*ke.Thread;

    /// Try to read a u8 from `src` into `dst`.
    /// Returns true if a fault occurred.
    pub const try_read8 = fn (*const anyopaque, *u8) bool;

    /// Try to read a u16 from `src` into `dst`.
    /// Returns true if a fault occurred.
    pub const try_read16 = fn (*const anyopaque, *u16) bool;

    /// Try to read a u32 from `src` into `dst`.
    /// Returns true if a fault occurred.
    pub const try_read32 = fn (*const anyopaque, *u32) bool;

    /// Try to read a u64 from `src` into `dst`.
    /// Returns true if a fault occurred.
    pub const try_read64 = fn (*const anyopaque, *u64) bool;

    /// Try to write a u8 into `dst`.
    /// Returns true if a fault occurred.
    pub const try_write8 = fn (*anyopaque, u8) bool;

    /// Try to write a u16 into `dst`.
    /// Returns true if a fault occurred.
    pub const try_write16 = fn (*anyopaque, u16) bool;

    /// Try to write a u32 into `dst`.
    /// Returns true if a fault occurred.
    pub const try_write32 = fn (*anyopaque, u32) bool;

    /// Try to write a u64 into `dst`.
    /// Returns true if a fault occurred.
    pub const try_write64 = fn (*anyopaque, u64) bool;

    /// Try to copy N bytes from `src` into `dst`.
    /// Returns true if a fault occurred.
    pub const try_copy = fn (*anyopaque, *const anyopaque, usize) bool;
};

comptime {
    rtl.assert_interface(impl, ImplSchema);
}

pub const init = init_mod.init;

// === Exported Modules ===
pub const ipl = @import("ipl.zig");
pub const panic = @import("panic.zig");
pub const spinlock = @import("spinlock.zig");
pub const log = @import("log.zig");
pub const cpu = @import("cpu.zig");
pub const thread = @import("thread.zig");
pub const dpc = @import("dpc.zig");
pub const sched = @import("sched.zig");
pub const wait = @import("wait.zig");
pub const timer = @import("timer.zig");
pub const event = @import("event.zig");
pub const turnstile = @import("turnstile.zig");
pub const mutex = @import("mutex.zig");
pub const queue = @import("queue.zig");
pub const address_space = @import("address_space.zig");
pub const smr = @import("smr.zig");
pub const ipi = @import("ipi.zig");
pub const process = @import("process.zig");
pub const abort = @import("abort.zig");
