//! Platform implementation for a generic amd64 PC.
const rtl = @import("rtl");
const r = @import("root");
const pl = r.pl;
const amd64 = r.arch;
const kep = r.ke.private;

const fw = @import("firmware");
const fw_cfg = fw.fw_cfg;

const config = @import("config");
const std = @import("std");

const tsc = @import("tsc.zig");
const pvclock = @import("pvclock.zig");
pub const apic = @import("apic.zig");
pub const smp = @import("smp.zig");

pub const name: []const u8 = "PC";

const com1 = 0x3F8;
const com2 = 0x2F8;

const log = std.log.scoped(.@"amd64/pc");

fn com_init(addr: u16) linksection(r.init) void {
    amd64.outb(addr + 0x3, 0x80);
    amd64.outb(addr + 0x0, 0x0c);
    amd64.outb(addr + 0x1, 0x00);
    amd64.outb(addr + 0x3, 0x03);
    amd64.outb(addr + 0x2, 0xc7);
    amd64.outb(addr + 0x4, 0x00);
}

fn com1_write(c: u8) void {
    while ((amd64.inb(com1 + 0x5) & 0x20) == 0) {}
    if (c == '\n') {
        amd64.outb(com1, '\r');
    }
    amd64.outb(com1, c);
}

fn com2_write(c: u8) void {
    while ((amd64.inb(com2 + 0x5) & 0x20) == 0) {}
    amd64.outb(com2, c);
}

pub fn early_init() linksection(r.init) void {
    // COM1 was already initialized for us by the loader.
    com_init(com2);

    const f = amd64.cpu_features;

    log.info("CPU: {s}", .{&f.brand_string});
    log.info("vendor={s} family={x} features={}{}{}{}{}{}{}{}{}{}{}{}", .{
        @tagName(f.vendor),
        f.family,
        @intFromBool(f.x2apic),
        @intFromBool(f.five_level_paging),
        @intFromBool(f.nx),
        @intFromBool(f.pcid),
        @intFromBool(f.pge),
        @intFromBool(f.smap),
        @intFromBool(f.smep),
        @intFromBool(f.gib_pages),
        @intFromBool(f.invariant_tsc),
        @intFromBool(f.xsave),
        @intFromBool(f.fxsave),
        @intFromBool(f.tsc_deadline),
    });

    if (amd64.hypervisor.info) |h| {
        log.info("running on hypervisor {s}", .{@tagName(h.vendor)});
    }
}

fn init_hypervisor(hv: amd64.hypervisor.Info) void {
    switch (hv.data) {
        .KVM => |kvm_info| {
            if (kvm_info.features.clocksource2 == true) {
                pvclock.init();
            }
        },
        else => {},
    }
}

pub fn init_ap() void {
    if (amd64.cpu_features.x2apic) {
        apic.enter_x2apic();
    }
    apic.init_local();
}

pub fn late_init() linksection(r.init) void {
    if (amd64.hypervisor.info) |hv| {
        init_hypervisor(hv);
    }

    pl.acpi.init();

    tsc.init();

    apic.init();

    if (r.boot_info.topology.num_cpus != 0) {
        smp.init();
    }

    if (amd64.cpu_features.x2apic) {
        apic.enter_x2apic();
    }
}

pub fn debug_write(c: u8) void {
    com1_write(c);
}

pub fn debug_read() u8 {
    while ((amd64.inb(com2 + 0x5) & 0x01) == 0) {
        std.atomic.spinLoopHint();
    }
    return amd64.inb(com2);
}

pub fn dbg_write_raw(c: u8) void {
    com2_write(c);
}

pub fn arm_timer(duration: rtl.Duration) void {
    apic.arm_timer(duration);
}

pub fn send_ipi(target_cpu: r.Cpu) void {
    apic.send_ipi(smp.apic_id.remote(target_cpu).*, 240, 0);
}
