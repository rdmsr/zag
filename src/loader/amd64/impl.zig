//! amd64-specific loader code.

const amd64 = @import("arch");
const r = @import("root");
const pmap = @import("../pmap.zig");
const topology = @import("topology.zig");

pub const levels = [_]pmap.PMapLevel{
    .{ .shift = 12, .mask = 0x1ff, .leaf = true }, // 4K
    .{ .shift = 21, .mask = 0x1ff, .leaf = true }, // 2M
    .{ .shift = 30, .mask = 0x1ff, .leaf = true }, // 1G
    .{ .shift = 39, .mask = 0x1ff, .leaf = false }, // root
};

pub const virtual_bits: usize = 48;

pub const Pte = bitpack struct(u64) {
    present: bool,
    writable: bool,
    user: bool,
    write_through: bool,
    cache_disable: bool,
    accessed: bool,
    dirty: bool,
    huge_page: bool,
    global: bool,
    available: u3,
    addr: u40,
    ignored_2: u11,
    nx: bool,

    pub fn address(self: Pte) usize {
        return @as(usize, self.addr) << 12;
    }

    pub fn is_present(self: Pte) bool {
        return self.present;
    }

    pub fn load(table: *Pte) Pte {
        return @atomicLoad(Pte, table, .monotonic);
    }

    pub fn zero() Pte {
        return Pte{
            .present = false,
            .writable = false,
            .user = false,
            .write_through = false,
            .cache_disable = false,
            .accessed = false,
            .dirty = false,
            .huge_page = false,
            .global = false,
            .available = 0,
            .addr = 0,
            .ignored_2 = 0,
            .nx = false,
        };
    }
};

pub inline fn make_table_pte(pa: usize) Pte {
    return Pte{
        .present = true,
        .writable = true,
        .user = true,
        .write_through = false,
        .cache_disable = false,
        .accessed = false,
        .dirty = false,
        .huge_page = false,
        .global = false,
        .available = 0,
        .addr = @truncate(pa >> 12),
        .ignored_2 = 0,
        .nx = false,
    };
}

pub inline fn make_leaf_pte(
    pa: usize,
    flags: r.mem.MapFlags,
    level: usize,
) Pte {
    return Pte{
        .present = true,
        .writable = flags.write,
        .user = flags.user,
        .write_through = flags.write_through,
        .cache_disable = flags.cache_disable,
        .accessed = false,
        .dirty = false,
        .huge_page = (level > 0),
        .global = flags.global,
        .available = 0,
        .addr = @truncate(pa >> 12),
        .ignored_2 = 0,
        .nx = !flags.execute,
    };
}

pub inline fn activate(root_pa: usize) void {
    amd64.write_cr(3, root_pa);
}

pub inline fn flush(va: usize) void {
    amd64.invlpg(va);
}

pub fn is_leaf_level_enabled(level: usize) bool {
    if (!levels[level].leaf) return false;
    if (level == 2) return amd64.cpu_features.gib_pages;
    return true;
}

const com1 = 0x3F8;

pub fn debug_write(c: u8) void {
    while ((amd64.inb(com1 + 0x5) & 0x20) == 0) {}
    if (c == '\n') {
        amd64.outb(com1, '\r');
    }
    amd64.outb(com1, c);
}

pub fn init() void {
    // Set up COM1.
    amd64.outb(com1 + 0x3, 0x80);
    amd64.outb(com1 + 0x0, 0x0c);
    amd64.outb(com1 + 0x1, 0x00);
    amd64.outb(com1 + 0x3, 0x03);
    amd64.outb(com1 + 0x2, 0xc7);
    amd64.outb(com1 + 0x4, 0x00);

    amd64.detect_cpu_features();
    r.loader_info.arch_info.cpu_features = amd64.cpu_features;
    r.loader_info.arch_info.hypervisor_info = amd64.hypervisor.info;
}

pub fn init_stage2() void {
    topology.init();
}
