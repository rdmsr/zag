//! Kernel initialization.

const config = @import("config");
const std = @import("std");
const dst = @import("dst");
const rtl = @import("rtl");

const r = @import("root");
const pl = r.pl;
const ke = r.ke;
const arch = r.arch;
const kep = ke.private;
const ex = r.ex;
const bv = r.bv;

var thread0: ke.Thread = undefined;

// Put this in kernel memory because we are going to reclaim the loader's
// eventually.
var cmdline: [256]u8 = undefined;

export fn kmain(boot_info: *r.BootInfo) callconv(.c) void {
    r.boot_info = boot_info;

    if (config.warden) {
        // Try to do this as early as possible so we register as many classes
        // as we can.
        kep.warden.init();
    }

    // Immediately initialize the context of what will eventually become
    // our idle thread. At this point we're already running on the kernel stack.
    thread0.init(.{
        .stack = 0,
        .priority = .IdleThread,
        .entry = undefined,
        // Shouldn't block
        .turnstile = undefined,
    });

    thread0.continuation = null;
    thread0.pinned = true;

    thread0.context = .init_with_stack(
        boot_info.kernel_stack + boot_info.kernel_stack_size,
    );

    init();
}

fn init() linksection(r.init) void {
    ke.ncpus = 1;
    kep.impl.early_init();
    bv.init(r.boot_info);
    kep.log.init();

    if (config.dst) {
        const cline = r.boot_info.cmdline orelse @panic("dst needs seed");
        const seed = rtl.cmdline.get_number(u64, cline, "seed") catch {
            @panic("dst: no seed specified");
        };

        dst.log.info("started with seed {x}", .{seed});

        const obj = struct {
            pub fn disable_ints() bool {
                return kep.impl.disable_interrupts();
            }

            pub fn restore_ints(a: bool) void {
                kep.impl.restore_interrupts(a);
            }
        };

        dst.init(
            seed,
            obj.disable_ints,
            obj.restore_ints,
        );
    }

    kep.tunable.init();

    std.log.info("Welcome to the machine", .{});
    pl.early_init();
    kep.thread.init();
    kep.cpu.init_cpu(0);
    kep.turnstile.init_turnstiles();

    kep.sched.current_thread.local().* = &thread0;
    kep.sched.percpu.local().idle_thread = &thread0;

    if (r.boot_info.cmdline) |cline| {
        @memcpy(cmdline[0..cline.len], cline);
        r.boot_info.cmdline = cmdline[0..cline.len];
    }

    std.log.info("ZNU for {s} ({s}), cmdline is \"{?s}\"", .{
        pl.name,
        arch.name,
        r.boot_info.cmdline,
    });

    ex.init();
    kep.sched.idle(null);
}
