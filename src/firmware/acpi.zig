//! ACPI definitions
const arch = @import("arch");
const std = @import("std");

pub const rsdp_signature = "RSD PTR ";
pub const rsdt_signature = "RSDT";
pub const xsdt_signature = "XSDT";
pub const madt_signature = "APIC";
pub const fadt_signature = "FACP";
pub const mcfg_signature = "MCFG";
pub const hpet_signature = "HPET";
pub const srat_signature = "SRAT";

pub const AddressSpaceId = enum(u8) {
    SystemMemory = 0,
    SystemIo = 1,
    PciConfigurationSpace = 2,
    EmbeddedController = 3,
    SMBus = 4,
    SystemCMOS = 5,
    PciBarTarget = 6,
    IPMI = 7,
    GeneralPurposeIO = 8,
    GenericSerialBus = 9,
    PlatformCommunicationsChannel = 10,
    FunctionalFixedHardware = 0x7F,
};

pub const Rsdp = extern struct {
    signature: [8]u8 align(1),
    checksum: u8 align(1),
    oem_id: [6]u8 align(1),
    revision: u8 align(1),
    rsdt_address: u32 align(1),

    // The following fields are only valid if revision >= 2.
    length: u32 align(1),
    xsdt_address: u64 align(1),
    extended_checksum: u8 align(1),
    reserved: [3]u8 align(1),
};

pub const SdtHeader = extern struct {
    signature: [4]u8 align(1),
    length: u32 align(1),
    revision: u8 align(1),
    checksum: u8 align(1),
    oem_id: [6]u8 align(1),
    oem_table_id: [8]u8 align(1),
    oem_revision: u32 align(1),
    creator_id: u32 align(1),
    creator_revision: u32 align(1),
};

pub const Rsdt = extern struct {
    header: SdtHeader,
    entries: [0]u32 align(1),
};

pub const Xsdt = extern struct {
    header: SdtHeader,
    entries: [0]u64 align(1),
};

pub const MadtEntryHeader = extern struct {
    const Type = enum(u8) {
        LocalApic = 0,
        IoApic = 1,
        Iso = 2,
        NmiSource = 3,
        LocalApicNmi = 4,
        X2LocalApic = 9,
        X2LocalApicNmi = 10,
    };
    type: Type align(1),
    length: u8 align(1),
};

pub const Madt = extern struct {
    header: SdtHeader,
    lapic_address: u32 align(1),
    flags: u32 align(1),
    entries: [0]MadtEntryHeader align(1),

    const Iterator = struct {
        madt: *const Madt,
        i: usize,

        pub fn next(self: *Iterator) ?*const MadtEntryHeader {
            const entries_size = self.madt.header.length - @sizeOf(Madt);
            if (self.i >= entries_size) return null;
            const entry: *const MadtEntryHeader = @ptrFromInt(
                @intFromPtr(&self.madt.entries) + self.i,
            );
            self.i += @max(2, entry.length);
            return entry;
        }
    };

    pub fn iterator(madt: *const Madt) Iterator {
        return .{
            .madt = madt,
            .i = 0,
        };
    }
};

pub const MadtLapic = extern struct {
    header: MadtEntryHeader,
    id: u8 align(1),
    version: u8 align(1),
    flags: u32 align(1),
};

pub const MadtIoapic = extern struct {
    header: MadtEntryHeader,
    id: u8 align(1),
    version: u8 align(1),
    flags: u32 align(1),
    address: u32 align(1),
    global_system_interrupt_base: u32 align(1),
};

pub const MadtX2Lapic = extern struct {
    header: MadtEntryHeader,
    reserved: u16 align(1),
    id: u32 align(1),
    flags: u32 align(1),
    acpi_uid: u32 align(1),
};

/// Generic address structure.
pub const Gas = extern struct {
    /// The address space where the structure exists.
    address_space_id: AddressSpaceId align(1),

    /// The size in bits of the given register.
    register_bit_width: u8 align(1),

    /// The bit offset of the given register at the given address.
    register_bit_offset: u8 align(1),

    /// The access size of the given register.
    /// (1 = byte, 2 = word, 3 = dword, 4 = qword).
    access_size: u8 align(1),

    /// The address of the register.
    address: u64 align(1),

    pub fn read(self: Gas) u64 {
        const raw: u64 = switch (self.address_space_id) {
            .SystemMemory => switch (self.access_size) {
                1 => arch.mmio_read(u8, self.address),
                2 => arch.mmio_read(u16, self.address),
                3 => arch.mmio_read(u32, self.address),
                4 => arch.mmio_read(u64, self.address),
                else => unreachable,
            },
            .SystemIo => switch (self.access_size) {
                1 => arch.pio_read(u8, @truncate(self.address)),
                2 => arch.pio_read(u16, @truncate(self.address)),
                3 => arch.pio_read(u32, @truncate(self.address)),
                else => unreachable,
            },
            else => @panic("unsupported GAS address space"),
        };

        const shifted = raw >> @intCast(self.register_bit_offset);
        const mask = if (self.register_bit_width == 64)
            std.math.maxInt(u64)
        else
            (@as(u64, 1) << @intCast(self.register_bit_width)) - 1;
        return shifted & mask;
    }

    pub fn write(self: Gas, value: u64) void {
        const masked_value = value & if (self.register_bit_width == 64)
            std.math.maxInt(u64)
        else
            (@as(u64, 1) << @intCast(self.register_bit_width)) - 1;
        const shifted_value = masked_value << self.register_bit_offset;

        switch (self.address_space_id) {
            .SystemMemory => switch (self.access_size) {
                1 => arch.mmio_write(
                    u8,
                    self.address,
                    @truncate(shifted_value),
                ),
                2 => arch.mmio_write(
                    u16,
                    self.address,
                    @truncate(shifted_value),
                ),
                3 => arch.mmio_write(
                    u32,
                    self.address,
                    @truncate(shifted_value),
                ),
                4 => arch.mmio_write(
                    u64,
                    self.address,
                    shifted_value,
                ),
                else => unreachable,
            },
            .SystemIo => switch (self.access_size) {
                1 => arch.pio_write(
                    u8,
                    @truncate(self.address),
                    @truncate(shifted_value),
                ),
                2 => arch.pio_write(
                    u16,
                    @truncate(self.address),
                    @truncate(shifted_value),
                ),
                3 => arch.pio_write(
                    u32,
                    @truncate(self.address),
                    @truncate(shifted_value),
                ),
                else => unreachable,
            },
            else => @panic("unsupported GAS address space"),
        }
    }
};

pub const Fadt = extern struct {
    header: SdtHeader,
    firmware_ctrl: u32 align(1),
    dsdt: u32 align(1),
    reserved: u8 align(1),
    preferred_pm_profile: u8 align(1),
    sci_interrupt: u16 align(1),
    smi_command_port: u32 align(1),
    acpi_enable: u8 align(1),
    acpi_disable: u8 align(1),
    s4bios_req: u8 align(1),
    pstate_control: u8 align(1),
    pm1a_evt_blk: u32 align(1),
    pm1b_evt_blk: u32 align(1),
    pm1a_cnt_blk: u32 align(1),
    pm1b_cnt_blk: u32 align(1),
    pm2_cnt_blk: u32 align(1),
    pm_tmr_blk: u32 align(1),
    gpe0_blk: u32 align(1),
    gpe1_blk: u32 align(1),
    pm1_evt_len: u8 align(1),
    pm1_cnt_len: u8 align(1),
    pm2_cnt_len: u8 align(1),
    pm_tmr_len: u8 align(1),
    gpe0_blk_len: u8 align(1),
    gpe1_blk_len: u8 align(1),
    gpe1_base: u8 align(1),
    cst_cnt: u8 align(1),
    p_lvl2_lat: u16 align(1),
    p_lvl3_lat: u16 align(1),
    flush_size: u16 align(1),
    flush_stride: u16 align(1),
    duty_offset: u8 align(1),
    duty_width: u8 align(1),
    day_alarm: u8 align(1),
    month_alarm: u8 align(1),
    century: u8 align(1),
    iapc_boot_arch: u16 align(1),
    reserved2: u8 align(1),
    flags: u32 align(1),
    reset_reg: Gas,
    reset_value: u8 align(1),
    arm_boot_arch: u16 align(1),
    fadt_minor_version: u8 align(1),
    x_firmware_ctrl: u64 align(1),
    x_dsdt: u64 align(1),
    x_pm1a_evt_blk: Gas,
    x_pm1b_evt_blk: Gas,
    x_pm1a_cnt_blk: Gas,
    x_pm1b_cnt_blk: Gas,
    x_pm2_cnt_blk: Gas,
    x_pm_tmr_blk: Gas,
    x_gpe0_blk: Gas,
    x_gpe1_blk: Gas,
    sleep_control_reg: Gas,
    sleep_status_reg: Gas,
    hypervisor_vendor_id: [8]u8 align(1),

    const version_sizes = [_]usize{ 116, 132, 244, 244, 268, 276 };

    pub fn revision(self: Fadt) u8 {
        // We can't rely on firmware to set the revision field correctly,
        // so we infer it from the length field.
        const declared: usize = self.header.revision;
        const len: u32 = self.header.length;

        const idx = for (version_sizes, 0..) |size, i| {
            if (len <= size) break i;
        } else version_sizes.len;

        const inferred: usize = @min(idx + 1, version_sizes.len);

        if (declared == inferred or (inferred == 3 and declared == 4)) {
            return @intCast(declared);
        }

        return @intCast(inferred);
    }
};

pub const HpetTable = extern struct {
    hdr: SdtHeader,
    hardware_rev_id: u8 align(1),
    bits: bitpack struct(u8) {
        comparator_count: u5,
        counter_size_capability: u1,
        reserved: u1,
        legacy_replacement_capability: u1,
    } align(1),
    pci_vendor_id: u16 align(1),
    base_address: Gas,
    hpet_number: u8 align(1),
    minimum_tick: u16 align(1),
    page_protection: u8 align(1),
};

pub const HpetRegs = extern struct {
    general_capabilities: u64,
    reserved0: u64,
    general_configuration: u64,
    reserved1: u64,
    general_interrupt_status: u64,
    reserved2: [25]u64,
    main_counter_value: u64,
};

pub const Srat = extern struct {
    header: SdtHeader,
    reserved: [12]u8 align(1),
    entries: [0]SratEntry align(1),

    const Iterator = struct {
        srat: *const Srat,
        i: usize,

        pub fn next(self: *Iterator) ?*const SratEntry.Header {
            const entries_size = self.srat.header.length - @sizeOf(Srat);
            if (self.i >= entries_size) return null;
            const entry: *const SratEntry.Header = @ptrFromInt(
                @intFromPtr(&self.srat.entries) + self.i,
            );
            self.i += @max(2, entry.length);
            return entry;
        }
    };

    pub fn iterator(srat: *const Srat) Iterator {
        return .{
            .srat = srat,
            .i = 0,
        };
    }
};

pub const SratEntry = extern struct {
    pub const Type = enum(u8) {
        LocalApic = 0,
        Memory = 1,
        X2LocalApic = 2,
    };

    pub const Header = extern struct {
        type: Type align(1),
        length: u8 align(1),
    };

    pub const LocalApic = extern struct {
        pub const Flags = bitpack struct(u32) {
            enabled: bool,
            reserved: u31,
        };

        header: Header align(1),
        domain_low: u8 align(1),
        apic_id: u8 align(1),
        flags: Flags align(1),
        sapic_eid: u8 align(1),
        domain_high: [3]u8 align(1),
        clock_domain: u32 align(1),
    };

    pub const Memory = extern struct {
        pub const Flags = bitpack struct(u32) {
            enabled: bool,
            hotplug: bool,
            non_volatile: bool,
            reserved: u29,
        };

        header: Header align(1),
        domain: u32 align(1),
        reserved: u16 align(1),
        base: u64 align(1),
        length: u64 align(1),
        reserved1: u32 align(1),
        flags: Flags align(1),
        reserved2: u64 align(1),
    };

    pub const X2LocalApic = extern struct {
        pub const Flags = bitpack struct(u32) {
            enabled: bool,
            reserved: u31,
        };

        header: Header align(1),
        reserved: u16 align(1),
        domain: u32 align(1),
        apic_id: u32 align(1),
        flags: Flags align(1),
        clock_domain: u32 align(1),
        reserved1: u64 align(1),
    };
};
