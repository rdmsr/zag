//! riscv64-specific memory management code.
pub const private = @import("private.zig");

const std = @import("std");
const rtl = @import("rtl");
const r = @import("root");

pub const page_size = 4096;

pub const init = private.init.init;
pub const late_init = private.init.late_init;
pub const vmem = private.vmem;
pub const phys = private.phys;
pub const zone = private.zone;
pub const heap = private.heap;
pub const Space = private.Space;
pub const kalloc = private.kalloc;
pub const Page = private.phys.Page;

pub const MapFlags = bitpack struct {
    read: bool = true,
    write: bool = false,
    user: bool = false,
    execute: bool = false,
    global: bool = false,
    write_through: bool = false,
    cache_disable: bool = false,
};

pub const WaitPolicy = enum {
    WaitForMemory,
    DontWaitForMemory,
};

pub const Error = error{ OutOfMemory, InvalidAddress, InvalidSize };

pub const p2v = private.impl.phys_to_virt;
pub const v2p = private.impl.virt_to_phys;
