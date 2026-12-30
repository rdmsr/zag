//! Topology parsing on amd64.

const r = @import("root");
const std = @import("std");
const config = @import("config");
const amd64 = @import("arch");

const acpi = @import("firmware").acpi;
const SdtHeader = acpi.SdtHeader;
const Rsdp = acpi.Rsdp;
const Rsdt = acpi.Rsdt;
const Xsdt = acpi.Xsdt;
const Fadt = acpi.Fadt;
const Topology = r.BootInfo.Topology;

var xsdt: ?*acpi.Xsdt = null;
var rsdt: ?*acpi.Rsdt = null;
var cpus: [config.ncpus]Topology.Cpu = undefined;

var nodes: [config.max_nodes]Topology.Node = @splat(.{
    .hw_id = std.math.maxInt(u32),
});

var num_nodes: u8 = 0;

fn find_table(signature: []const u8) ?*acpi.SdtHeader {
    if (xsdt) |x| {
        const entry_count = (x.header.length - @sizeOf(SdtHeader)) /
            @sizeOf(u64);
        const entries_ptr: [*]align(1) u64 = @ptrCast(&x.entries);

        for (0..entry_count) |i| {
            const hdr: *SdtHeader = @ptrFromInt(r.mem.p2v(entries_ptr[i]));
            if (std.mem.eql(u8, hdr.signature[0..], signature)) {
                return hdr;
            }
        }
    } else if (rsdt) |rsdt_table| {
        const entry_count = (rsdt_table.header.length - @sizeOf(SdtHeader)) /
            @sizeOf(u32);
        const entries_ptr: [*]align(1) u32 = @ptrCast(&rsdt_table.entries);

        for (0..entry_count) |i| {
            const hdr: *SdtHeader = @ptrFromInt(r.mem.p2v(entries_ptr[i]));
            if (std.mem.eql(u8, hdr.signature[0..], signature)) {
                return hdr;
            }
        }
    }

    return null;
}

fn bsp_apic_id() u32 {
    if (amd64.read_msr(.LapicBase) & (1 << 10) != 0) {
        // Already in x2apic mode.
        return @truncate(amd64.rdmsr(@backingInt(amd64.Msr.X2ApicBase) + 2));
    }

    const max_basic = amd64.cpuid(0, 0).eax;

    // Extended Topology v2 info.
    if (max_basic >= 0x1F) {
        const res = amd64.cpuid(0x1F, 0);
        if (res.ebx != 0 and ((res.ecx >> 8) & 0xFF) != 0) return res.edx;
    }

    // Extended Topology v1 info.
    if (max_basic >= 0x0B) {
        const res = amd64.cpuid(0x0B, 0);
        if (res.ebx != 0 and ((res.ecx >> 8) & 0xFF) != 0) return res.edx;
    }

    const v = amd64.cpu_features.vendor;
    if (v == .Amd or v == .Hygon) {
        const max_ext = amd64.cpuid(0x80000000, 0).eax;
        if (max_ext >= 0x8000001E and
            (amd64.cpuid(0x80000001, 0).ecx & (1 << 22)) != 0)
        {
            return amd64.cpuid(0x8000001E, 0).eax;
        }
    }

    return amd64.cpuid(0x01, 0).ebx >> 24;
}

fn parse_madt(madt: *const acpi.Madt) void {
    var iter = madt.iterator();

    const bsp_id = bsp_apic_id();
    var cpu_id: u16 = 1;

    cpus[0] = .{ .id = .{ .id = 0, .node_id = 0 }, .hw_id = bsp_id };

    // First, we iterate to check if we find *any* APICs.
    // If we do, then we must use them over x2APIC entries for IDs under 255.
    var has_lapics = false;
    while (iter.next()) |entry| {
        switch (entry.type) {
            .LocalApic => {
                const lapic: *const acpi.MadtLapic = @ptrCast(entry);
                if (lapic.flags & 1 == 0) continue;
                has_lapics = true;
                break;
            },
            else => {},
        }
    }

    // Now, actually iterate and add the APIC IDs to the list.
    iter = madt.iterator();

    while (iter.next()) |entry| {
        switch (entry.type) {
            .LocalApic => {
                const lapic: *const acpi.MadtLapic = @ptrCast(entry);
                if (lapic.flags & 1 == 0 or lapic.id == bsp_id) continue;

                cpus[cpu_id] = .{
                    .id = .{ .id = cpu_id, .node_id = 0 },
                    .hw_id = lapic.id,
                };

                cpu_id += 1;
            },
            .X2LocalApic => {
                const x2lapic: *const acpi.MadtX2Lapic = @ptrCast(entry);
                if (has_lapics and x2lapic.id <= 0xFF) continue;
                if (x2lapic.flags & 1 == 0 or x2lapic.id == bsp_id)
                    continue;

                cpus[cpu_id] = .{
                    .id = .{ .id = cpu_id, .node_id = 0 },
                    .hw_id = x2lapic.id,
                };

                cpu_id += 1;
            },
            else => {},
        }
    }

    r.loader_info.topology.cpus = &cpus;
    r.loader_info.topology.num_cpus = cpu_id;
}

fn node_id_for_pxm(pxm: u32) error{TooManyNodes}!u8 {
    for (nodes[0..num_nodes], 0..) |node, i| {
        if (node.hw_id == pxm) return @intCast(i);
    }

    if (num_nodes >= config.max_nodes) {
        return error.TooManyNodes;
    }

    const node_id = num_nodes;
    num_nodes += 1;

    nodes[node_id] = .{
        .hw_id = pxm,
    };

    return node_id;
}

fn parse_srat(srat: *const acpi.Srat) error{TooManyNodes}!void {
    const SratEntry = acpi.SratEntry;
    const ncpus = r.loader_info.topology.num_cpus;

    var iter = srat.iterator();

    while (iter.next()) |entry| {
        switch (entry.type) {
            .LocalApic => {
                const lapic: *const SratEntry.LocalApic = @ptrCast(entry);

                if (lapic.flags.enabled == false) continue;

                for (0..ncpus) |i| find_cpu: {
                    if (cpus[i].hw_id == lapic.apic_id) {
                        const pxm = @as(u32, lapic.domain_low) |
                            (@as(u32, lapic.domain_high[0]) << 8) |
                            (@as(u32, lapic.domain_high[1]) << 16) |
                            (@as(u32, lapic.domain_high[2]) << 24);

                        cpus[i].id.node_id = try node_id_for_pxm(pxm);
                        break :find_cpu;
                    }
                }
            },

            .X2LocalApic => {
                const lapic: *const SratEntry.X2LocalApic = @ptrCast(entry);

                if (lapic.flags.enabled == false) continue;

                for (0..ncpus) |i| {
                    if (cpus[i].hw_id == lapic.apic_id) {
                        cpus[i].id.node_id = try node_id_for_pxm(lapic.domain);
                    }
                }
            },

            .Memory => {
                const mem: *const SratEntry.Memory = @ptrCast(entry);
                if (mem.flags.enabled == false) continue;

                const node_id = try node_id_for_pxm(mem.domain);

                const node_start = mem.base;
                const node_end = mem.base + mem.length;

                // Now, assign the memory map entries to their respective node.
                var memmap = &r.loader_info.memory_map;
                const entries = memmap.entries[0..memmap.entry_count];

                for (entries) |*mentry| {
                    const entry_start = mentry.base;
                    const entry_end = mentry.base + mentry.size;

                    if (node_start >= entry_end or node_end <= entry_start) {
                        continue;
                    }

                    if (mentry.node == node_id) continue;

                    // The node currently assigned to this entry differs from
                    // ours. We must split the entry so that each sub-entry is
                    // of a distinct node.

                    // The original entry becomes the intersection of the
                    // existing entry and the node.
                    mentry.*.base = @max(entry_start, node_start);
                    mentry.*.size = @min(entry_end, node_end) - mentry.base;
                    mentry.*.node = node_id;

                    // Left split.
                    if (entry_start < node_start) {
                        r.mem.add_entry(.{
                            .base = entry_start,
                            .size = node_start - entry_start,
                            .type = mentry.type,
                            .node = mentry.node,
                        });
                    }

                    // Right split.
                    if (node_end < entry_end) {
                        r.mem.add_entry(.{
                            .base = node_end,
                            .size = entry_end - node_end,
                            .type = mentry.type,
                            .node = mentry.node,
                        });
                    }
                }
            },
        }
    }

    r.loader_info.topology.num_nodes = num_nodes + 1;
    r.loader_info.topology.nodes = &nodes;
}

pub fn init() void {
    // Ensure we get a consistent state no matter what.
    r.loader_info.topology.cpus = &cpus;
    r.loader_info.topology.num_cpus = 1;
    r.loader_info.topology.num_nodes = 1;

    const rsdp_addr = r.loader_info.rsdp orelse return;
    const rsdp: *Rsdp = @ptrFromInt(r.mem.p2v(rsdp_addr));

    if (rsdp.revision >= 2 and rsdp.xsdt_address != 0) {
        xsdt = @ptrFromInt(r.mem.p2v(rsdp.xsdt_address));
    } else {
        rsdt = @ptrFromInt(r.mem.p2v(rsdp.rsdt_address));
    }

    const madt_t = find_table(acpi.madt_signature);

    if (madt_t) |madt| {
        parse_madt(@ptrCast(madt));
    }

    const srat_t = find_table(acpi.srat_signature);

    if (srat_t) |srat| {
        parse_srat(@ptrCast(srat)) catch {
            // If too many nodes, just fallback to a single node.
            std.log.warn("too many nodes, falling back to one node", .{});

            r.loader_info.topology.num_nodes = 1;

            for (0..r.loader_info.topology.num_cpus) |i| {
                cpus[i].id.node_id = 0;
            }
        };
    }
}
