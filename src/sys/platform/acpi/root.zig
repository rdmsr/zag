//! ACPI definitions and initialization.
const r = @import("root");
const mm = r.mm;
const pl = r.pl;
const arch = @import("arch");
const std = @import("std");
const timer = @import("timer.zig");
const hpet = @import("hpet.zig");
pub const madt = @import("madt.zig");

const acpi = @import("firmware").acpi;
const SdtHeader = acpi.SdtHeader;
const Rsdp = acpi.Rsdp;
const Rsdt = acpi.Rsdt;
const Xsdt = acpi.Xsdt;
const Fadt = acpi.Fadt;

const log = std.log.scoped(.acpi);

pub var xsdt: ?*Xsdt = null;
pub var rsdt: ?*Rsdt = null;

pub fn find_table(signature: []const u8) ?*SdtHeader {
    if (xsdt) |x| {
        const entry_count = (x.header.length - @sizeOf(SdtHeader)) /
            @sizeOf(u64);
        const entries_ptr: [*]align(1) u64 = @ptrCast(&x.entries);

        for (0..entry_count) |i| {
            const hdr: *SdtHeader = @ptrFromInt(mm.p2v(entries_ptr[i]));
            if (std.mem.eql(u8, hdr.signature[0..], signature)) {
                return hdr;
            }
        }
    } else if (rsdt) |rsdt_table| {
        const entry_count = (rsdt_table.header.length - @sizeOf(SdtHeader)) /
            @sizeOf(u32);
        const entries_ptr: [*]align(1) u32 = @ptrCast(&rsdt_table.entries);

        for (0..entry_count) |i| {
            const hdr: *SdtHeader = @ptrFromInt(mm.p2v(entries_ptr[i]));
            if (std.mem.eql(u8, hdr.signature[0..], signature)) {
                return hdr;
            }
        }
    }

    return null;
}

fn format_table(hdr: *SdtHeader, phys_addr: u64) void {
    log.info("{s} 0x{x:0>16} {x:0>6} (v{d:0>2} {s} {s} {x:0>8} {s} {x:0>8})", .{
        hdr.signature,
        phys_addr,
        hdr.length,
        hdr.revision,
        std.mem.trimEnd(u8, &hdr.oem_id, " "),
        std.mem.trimEnd(u8, &hdr.oem_table_id, " "),
        hdr.oem_revision,
        std.mem.asBytes(&hdr.creator_id),
        hdr.creator_revision,
    });
}

fn enumerate_tables() void {
    if (xsdt) |x| {
        const entry_count = (x.header.length - @sizeOf(SdtHeader)) /
            @sizeOf(u64);
        const entries_ptr: [*]align(1) u64 = @ptrCast(&x.entries);

        for (0..entry_count) |i| {
            const phys = entries_ptr[i];
            const hdr: *SdtHeader = @ptrFromInt(mm.p2v(phys));
            format_table(hdr, phys);
        }
    } else if (rsdt) |rsdt_table| {
        const entry_count = (rsdt_table.header.length - @sizeOf(SdtHeader)) /
            @sizeOf(u32);
        const entries_ptr: [*]align(1) u32 = @ptrCast(&rsdt_table.entries);

        for (0..entry_count) |i| {
            const phys: u64 = entries_ptr[i];
            const hdr: *SdtHeader = @ptrFromInt(mm.p2v(phys));
            format_table(hdr, phys);
        }
    }
}

pub fn init() linksection(r.init) void {
    const rsdp_addr = r.boot_info.rsdp orelse return;

    const rsdp: *Rsdp = @ptrFromInt(rsdp_addr);

    if (rsdp.revision >= 2 and rsdp.xsdt_address != 0) {
        xsdt = @ptrFromInt(mm.p2v(rsdp.xsdt_address));
        log.info("XSDT found at {x:0>16}", .{rsdp.xsdt_address});
    } else {
        rsdt = @ptrFromInt(mm.p2v(rsdp.rsdt_address));
        log.info("RSDT found at {x:0>16}", .{rsdp.rsdt_address});
    }

    enumerate_tables();

    // Try getting the HPET first so we don't initialize
    // the legacy timer if we have a better option.
    const hpet_t = find_table(acpi.hpet_signature);
    if (hpet_t) |h| {
        const hpet_struct: *acpi.HpetTable = @ptrCast(h);
        hpet.init(hpet_struct);
    }

    const fadt = find_table(acpi.fadt_signature);
    if (fadt) |f| {
        const fadt_struct: *Fadt = @ptrCast(f);
        timer.init(fadt_struct);
    }

    const madt_t = find_table(acpi.madt_signature);
    if (madt_t) |m| {
        madt.madt_ptr = @ptrCast(m);
    }
}
