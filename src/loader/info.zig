//! Loader boot protocol definition.

const arch = @import("arch");

// Kept in sync with the kernel
pub const page_struct_size = 8;

/// Represents the system memory map.
pub const MemMap = struct {
    /// A memory map entry.
    pub const Entry = struct {
        pub const Type = enum {
            Free,
            Reserved,
            LoaderReclaimable,
            LoaderData,
            AcpiNvs,
            AcpiReclaimable,
        };

        type: Type,
        base: usize,
        size: usize,
        node: ?u8 = null,
    };

    entry_count: usize,
    loader_memory_used: usize,
    entries: [128]Entry,
};

pub const Framebuffer = struct {
    address: usize,
    width: u32,
    height: u32,
    pitch: u32,
    bpp: u8,
};

pub const Topology = struct {
    pub const Cpu = extern struct {
        const PackedId = bitpack struct(u32) {
            // This limits CPU count to u24, which should be fine for now.
            // In the future, we might want to remove this and have CPU ID be a
            // full u32, but let's save space.
            node_id: u8,
            id: u24,
        };

        /// Software CPU ID (as seen by the kernel).
        id: PackedId,

        /// Hardware specific CPU ID (e.g APIC ID).
        hw_id: u32,
    };

    pub const Node = struct {
        hw_id: u32,
    };

    // NOTE: in the future we might want to distinguish between 'online' CPUs
    // and 'available' CPUs.
    num_cpus: u32,
    num_nodes: u8,
    cpus: ?[*]Cpu,
    nodes: ?[*]Node,
    node_distances: ?[*]const u8,
};

kernel_stack: usize,
kernel_stack_size: usize,

/// RSDP on ACPI machines
rsdp: ?usize,

/// Kernel command-line arguments
cmdline: ?[]const u8,

/// Memory map
memory_map: MemMap,

/// Framebuffer info, if available
framebuffer: ?Framebuffer,

/// System topology.
topology: Topology,

/// Architecture-specific information.
arch_info: arch.BootInfo,
