//! Physical page management.
const r = @import("root");
const pl = r.pl;
const mm = r.mm;
const mmp = mm.private;
const ke = r.ke;
const dst = r.vf.dst;

const rtl = @import("rtl");

const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.@"mm/phys");

// How aggressive is memory reclamation.
const threshold_scale_factor = 10;

pub const PfnList = rtl.AdaptedListType(PfnAdapter);

const PfnAdapter = struct {
    pub const Ref = Pfn;
    pub const Context = void;
    pub const nil = Pfn.Nil;

    pub fn entry(_: void, idx: Pfn) *PfnList.Entry {
        return &idx.to_page().link;
    }
};

pub const Page = extern union {
    desc: u64,
    link: PfnList.Entry,

    pub inline fn to_pfn(page: *const Page) Pfn {
        return Pfn.from_page(page);
    }

    pub inline fn to_paddr(page: *const Page) r.PAddr {
        return page.to_pfn().to_paddr();
    }

    pub inline fn from_paddr(paddr: r.PAddr) *Page {
        return Pfn.from_paddr(paddr).to_page();
    }
};

// 16 TB of maximum physical memory.
// This should be fine on consumer hardware for at least a decade :^)
pub const Pfn = enum(u32) {
    Nil = std.math.maxInt(u32),
    _,

    pub inline fn to_paddr(pfn: Pfn) r.PAddr {
        return pfn.as_usize() << 12;
    }

    pub inline fn from_paddr(addr: r.PAddr) Pfn {
        return @fromBackingInt(@intCast(addr >> 12));
    }

    pub inline fn to_page(pfn: Pfn) *Page {
        return @ptrFromInt(mmp.impl.pfndb_base +
            (pfn.as_usize() * @sizeOf(Page)));
    }

    pub inline fn from_page(page: *const Page) Pfn {
        const diff: usize = (@intFromPtr(page) - mmp.impl.pfndb_base) /
            @sizeOf(Page);

        return @fromBackingInt(@intCast(diff));
    }

    pub inline fn as_usize(pfn: Pfn) usize {
        return @as(usize, @backingInt(pfn));
    }
};

comptime {
    if (@sizeOf(Page) != r.BootInfo.page_struct_size) {
        @compileError(
            std.fmt.comptimePrint(
                "'Page' size mismatch between loader and kernel: k={} l={}",
                .{ @sizeOf(Page), r.BootInfo.page_struct_size },
            ),
        );
    }
}

/// Threshold at which most memory allocations block, only high priority
/// allocations are allowed.
pub var min_memory_threshold: usize = 0;

/// Threshold at which reclamation starts.
pub var low_memory_threshold: usize = 0;

/// Threshold at which reclamation stops.
pub var high_memory_threshold: usize = 0;

/// Event triggered when memory is low.
pub var low_memory_event: ke.Event = undefined;

var list_lock: ke.SpinLock = undefined;
var free_list: PfnList = undefined;
var reclaimable_list: PfnList = undefined;
var reclaimable_pages: usize = 0;

var free_page_event: ke.Event = undefined;
var free_pages: usize = 0;

pub var usable_memory = std.atomic.Value(usize).init(0);

// Wait for pages to be available.
// List lock is held.
fn wait_for_pages(old_ipl: ke.Ipl) void {
    var ipl = old_ipl;

    assert(@backingInt(ipl) < @backingInt(ke.Ipl.Dispatch));

    if (free_pages >= min_memory_threshold) {
        return;
    }

    var cnt = free_pages;

    while (cnt < min_memory_threshold) {
        free_page_event.reset();

        list_lock.release(ipl);

        _ = ke.wait_one(&free_page_event.hdr, "wait_for_pages", .{}) catch
            unreachable;

        ipl = list_lock.acquire();
        cnt = free_pages;
    }
}

/// Allocate a page of physical memory.
/// This may block if no memory is available.
pub fn alloc() r.PAddr {
    const ipl = list_lock.acquire();
    defer list_lock.release(ipl);

    wait_for_pages(ipl);

    assert(!free_list.is_empty());

    const head = free_list.remove_head({}) orelse unreachable;

    _ = usable_memory.fetchSub(mm.page_size, .monotonic);
    free_pages -= 1;

    if (free_pages < min_memory_threshold or
        dst.buggify_with_prob(@src(), .percent(10)))
    {
        low_memory_event.signal();
    }

    return head.to_paddr();
}

pub fn alloc_opts(opts: struct { policy: mm.WaitPolicy }) ?r.PAddr {
    const ipl = list_lock.acquire();
    defer list_lock.release(ipl);

    if (opts.policy == .DontWaitForMemory and
        dst.buggify_with_prob(@src(), .percent(10)))
    {
        return null;
    }

    if (free_list.is_empty() and opts.policy == .DontWaitForMemory) {
        return null;
    } else if (opts.policy == .WaitForMemory) {
        wait_for_pages(ipl);
    }

    assert(free_pages > 0);
    assert(!free_list.is_empty());

    const head = free_list.remove_head({}) orelse unreachable;

    _ = usable_memory.fetchSub(mm.page_size, .monotonic);
    free_pages -= 1;

    if (free_pages < min_memory_threshold) {
        low_memory_event.signal();
    }

    return head.to_paddr();
}

/// Free a page of physical memory.
pub fn free(addr: r.PAddr) void {
    const ipl = list_lock.acquire();
    _ = usable_memory.fetchAdd(mm.page_size, .monotonic);
    free_list.insert_head({}, Pfn.from_paddr(addr));
    free_pages += 1;
    if (free_pages >= min_memory_threshold) {
        free_page_event.signal();
    }
    list_lock.release(ipl);
}

/// Free a list of pages of physical memory.
pub fn free_batch(batch: PfnList, count: usize) void {
    const ipl = list_lock.acquire();

    var list = batch;
    free_list.splice_head({}, &list);

    _ = usable_memory.fetchAdd(count * mm.page_size, .monotonic);

    free_pages += count;

    if (free_pages >= min_memory_threshold) {
        free_page_event.signal();
    }

    list_lock.release(ipl);
}

pub fn init() linksection(r.init) void {
    const memory_map = &r.boot_info.memory_map;
    free_list = .{};
    reclaimable_list = .{};

    free_page_event.init(.Notification);
    low_memory_event.init(.Notification);
    list_lock = ke.SpinLock.init("PageList");

    var total_usable_memory: usize = memory_map.loader_memory_used;
    log.info("physical memory map:", .{});

    for (0..memory_map.entry_count) |i| {
        const entry = memory_map.entries[i];

        if (entry.node) |node| {
            log.info("[{x:0>16}-{x:0>16}] {s:<18} @ node{}", .{
                entry.base,
                entry.base + entry.size,
                @tagName(entry.type),
                node,
            });
        } else {
            log.info("[{x:0>16}-{x:0>16}] {s:<18} -", .{
                entry.base,
                entry.base + entry.size,
                @tagName(entry.type),
            });
        }

        if (entry.type == .Free or entry.type == .LoaderReclaimable) {
            total_usable_memory += entry.size;
        }
    }

    const pfndb_size_required = @sizeOf(Page) *
        (std.math.divCeil(usize, total_usable_memory, mm.page_size) catch
            unreachable);

    log.info(
        "using {} KiB for pfndb ({} bytes per page)",
        .{ pfndb_size_required / 1024, @sizeOf(Page) },
    );

    // Get the kernel pagemap from the loader,
    // we are already in it so no need to activate it.
    mmp.impl.init_kernel();

    // Calculate the minimum amount of free memory we accept,
    // this formula is from Linux and does not grow linearly;
    // it would be wasteful to take a fixed percentage of memory from a large
    // server.
    // We clamp this between 128 KiB and 256 MiB.
    const min_free_kb = std.math.clamp(
        std.math.sqrt((total_usable_memory / 1024) * 16),
        128,
        256 * 1024,
    );

    min_memory_threshold = min_free_kb / 4;

    const total_usable_pages = total_usable_memory / mm.page_size;

    const gap = @max(
        min_memory_threshold / 4,
        total_usable_pages * threshold_scale_factor / 10000,
    );

    low_memory_threshold = min_memory_threshold + gap;
    high_memory_threshold = low_memory_threshold + gap;

    // Initialize the free list from the PFNDB linkage.
    for (0..memory_map.entry_count) |i| {
        const entry = memory_map.entries[i];

        if (entry.type != .Free and entry.type != .LoaderReclaimable) {
            continue;
        }

        if (entry.size < mm.page_size) {
            continue;
        }

        const npages = entry.size / mm.page_size;

        for (0..npages) |j| {
            const page = Pfn.from_paddr(entry.base + (j * mm.page_size));

            if (entry.type == .Free) {
                free_list.insert_head({}, page);
                free_pages += 1;
                _ = usable_memory.fetchAdd(mm.page_size, .monotonic);
            } else {
                reclaimable_list.insert_head({}, page);
                reclaimable_pages += 1;
            }
        }
    }
}

pub fn reclaim_loader() void {
    free_batch(reclaimable_list, reclaimable_pages);
}
