//! CPU-local data.

const std = @import("std");
const AtomicOrder = std.builtin.AtomicOrder;
const config = @import("config");
const rtl = @import("rtl");
const r = @import("root");

const ke = r.ke;
const kep = r.ke.private;

const id = CpuLocalType(r.Cpu, .from_id(0));

/// Initialize a CPU. Must be called on all CPUs.
pub fn init_cpu(cpu_id: r.Cpu) void {
    const elems = r.percpu_init_set.elems();

    id.local().* = cpu_id;

    for (elems) |func| {
        func();
    }
}

pub fn current() r.Cpu {
    return id.local().*;
}

/// Iterator over all active CPUs.
pub const Iterator = struct {
    curr: usize = 0,
    end: usize,

    pub fn next(self: *Iterator) ?r.Cpu {
        if (self.curr >= self.end) return null;
        const cpu = r.Cpu.from_id(@intCast(self.curr));
        self.curr += 1;
        return cpu;
    }
};

/// Return an iterator over all active CPUs.
pub fn iter() Iterator {
    return .{ .end = ke.ncpus };
}

/// Wraps around CPU-local data.
pub fn CpuLocalType(comptime T: type, comptime init: T) type {
    return struct {
        var storage: T linksection(".data.percpu") = init;

        /// Return a pointer to local CPU data.
        pub fn local() *T {
            return kep.impl.percpu_ptr(&storage);
        }

        /// Return a pointer to remote CPU data.
        pub fn remote(cpu: r.Cpu) *T {
            return kep.impl.percpu_ptr_other(&storage, cpu);
        }
    };
}

/// Wraps around CPU-local data with a designated symbol name.
pub fn ExportedCpuLocalType(
    comptime T: type,
    comptime init: T,
    comptime name: []const u8,
) type {
    const S = struct {
        var storage: T linksection(".data.percpu") = init;

        pub fn local() @TypeOf(kep.impl.percpu_ptr(&storage)) {
            return kep.impl.percpu_ptr(&storage);
        }
        pub fn remote(cpu: r.Cpu) *T {
            return kep.impl.percpu_ptr_other(&storage, cpu);
        }
    };
    @export(&S.storage, .{ .name = name, .linkage = .strong });
    return S;
}

/// Bitmask of CPUs.
pub const CpuMask = struct {
    const Inner = rtl.BitmapType(config.ncpus);

    inner: Inner,

    pub fn init(val: bool) CpuMask {
        return .{ .inner = Inner.init(val) };
    }

    pub fn set(self: *CpuMask, cpu: r.Cpu) void {
        self.inner.set(cpu.id());
    }

    pub fn clear(self: *CpuMask, cpu: r.Cpu) void {
        self.inner.clear(cpu.id());
    }

    pub fn get(self: *const CpuMask, cpu: r.Cpu) bool {
        return self.inner.get(cpu.id());
    }

    pub fn count(self: *const CpuMask) usize {
        return self.inner.count();
    }

    pub fn is_all(self: *const CpuMask, value: bool) bool {
        return self.inner.is_all(value);
    }

    pub const MaskIterator = struct {
        inner: Inner.Iterator,

        pub fn next(self: *MaskIterator) ?r.Cpu {
            const bit = self.inner.next() orelse return null;
            return r.Cpu.from_id(@intCast(bit));
        }
    };

    pub fn iter(self: *const CpuMask) MaskIterator {
        return .{ .inner = self.inner.iter() };
    }
};

/// Atomic bitmask of CPUs.
pub const AtomicCpuMask = struct {
    const Inner = rtl.AtomicBitmapType(config.ncpus);

    inner: Inner,

    pub fn init(val: bool) AtomicCpuMask {
        return .{ .inner = Inner.init(val) };
    }

    pub fn set(
        self: *AtomicCpuMask,
        cpu: r.Cpu,
        comptime order: AtomicOrder,
    ) void {
        self.inner.set(cpu.id(), order);
    }

    pub fn clear(
        self: *AtomicCpuMask,
        cpu: r.Cpu,
        comptime order: AtomicOrder,
    ) void {
        self.inner.clear(cpu.id(), order);
    }

    pub fn get(
        self: *const AtomicCpuMask,
        cpu: r.Cpu,
        comptime order: AtomicOrder,
    ) bool {
        return self.inner.get(cpu.id(), order);
    }

    pub fn count(
        self: *const AtomicCpuMask,
        comptime order: AtomicOrder,
    ) usize {
        return self.inner.count(order);
    }

    pub fn is_all(
        self: *const AtomicCpuMask,
        value: bool,
        comptime order: AtomicOrder,
    ) bool {
        return self.inner.is_all(value, order);
    }

    /// Atomically replace all bits with `val` and return the previous mask.
    pub fn swap(
        self: *AtomicCpuMask,
        val: bool,
        comptime order: AtomicOrder,
    ) CpuMask {
        var result: CpuMask = undefined;
        const fill: Inner.Word = if (val) std.math.maxInt(Inner.Word) else 0;
        for (0..self.inner.storage.len) |i| {
            result.inner.storage[i] = self.inner.storage[i].swap(fill, order);
        }
        return result;
    }

    pub fn MaskIterator(comptime order: AtomicOrder) type {
        return struct {
            inner: Inner.Iterator(order),

            pub fn next(self: *@This()) ?r.Cpu {
                const bit = self.inner.next() orelse return null;
                return r.Cpu.from_id(@intCast(bit));
            }
        };
    }

    pub fn iter(
        self: *const AtomicCpuMask,
        comptime order: AtomicOrder,
    ) MaskIterator(order) {
        return .{ .inner = self.inner.iter(order) };
    }
};
