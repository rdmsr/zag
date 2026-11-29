//! Balance manager.
//! The balance manager is called periodically (or when memory is low) to do
//! the following actions:
//! 1. Reap unused kernel stacks
//! 2. Zone trimming
//! 3. Working-set trimming (eventually...)

const rtl = @import("rtl");
const r = @import("root");
const std = @import("std");
const ps = r.ps;
const ke = r.ke;
const mm = r.mm;
const mmp = mm.private;

const dst = @import("dst");

const balance_interval = ke.TunableType(u32, 1000, "mm.balance.interval_ms", .{
    .bug_range = .{ .min = 50, .max = 500 },
});

const stack_reap_interval = 5;
const zone_update_interval = mm.zone.update_interval_s;

var stack_reap_time: u8 = stack_reap_interval;
var zone_update_time: u8 = zone_update_interval;

pub fn init() void {
    const td = ps.thread.create_kernel(.LowRealtime, .{
        .func = balance_manager,
        .arg = null,
    }, true) catch
        @panic("Could not create balance manager thread");

    ke.sched.enqueue(&td.kern);
}

fn reap_stacks() void {
    if (ke.thread.stack_cache_update()) |lst| {
        // Reap all the excess stacks.
        var entry: ?*ke.Stack = lst;

        while (entry) |e| {
            const next = e.next;
            mm.heap.free(
                (@intFromPtr(e) + @sizeOf(ke.Stack)) -
                    ps.thread.kernel_thread_stack_size,
                ps.thread.kernel_thread_stack_size,
            );
            entry = next;
        }
    }
}

fn balance_manager(_: ?*anyopaque) void {
    const low_memory = 0;
    const timeout = 1;

    var timer: ke.Timer = undefined;
    timer.init();

    var which: usize = timeout;

    while (true) {
        if (which == timeout) {
            const interval = if (dst.buggify(@src()))
                100
            else
                balance_interval.load();

            timer.set(rtl.Duration.ms(interval), .{});
        }

        which = ke.wait_any(
            &.{ &mmp.phys.low_memory_event.hdr, &timer.hdr },
            "balmgr",
            .{},
        ) catch
            unreachable;

        if (which == low_memory) {
            reap_stacks();
            mm.zone.drain();
            mmp.phys.low_memory_event.reset();
        } else if (which == timeout or dst.buggify(@src())) {
            stack_reap_time -= 1;
            zone_update_time -= 1;

            if (zone_update_time == 0) {
                zone_update_time = zone_update_interval;
                mm.zone.update();
            }

            if (stack_reap_time == 0) {
                stack_reap_time = stack_reap_interval;
                reap_stacks();
            }
        }
    }
}
