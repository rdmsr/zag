const std = @import("std");
const config = @import("config.zig");
const image = @import("image.zig");
const builtin = @import("builtin");

const QemuArgs = struct {
    suffix: []u8,
    args: [][]u8,
};

fn gen_seed(b: *std.Build) u64 {
    var seed: u64 = 0;
    b.graph.io.random(std.mem.asBytes(&seed));
    return seed;
}

pub fn add_run(
    b: *std.Build,
    kernel: *std.Build.Step.Compile,
    loader: *std.Build.Step.Compile,
    conf: config.Config,
    plat: config.Platform,
) void {
    const run_step = b.step("run", "Run the kernel");
    const uefi = b.option(bool, "uefi", "Boot with UEFI firmware") orelse false;
    const debug = b.option(bool, "debug", "Boot in debug mode") orelse false;
    const numa = b.option(bool, "numa", "Boot in default NUMA mode") orelse false;
    const dst_seed = b.option(u64, "seed", "Seed for DST") orelse gen_seed(b);
    const extra_qemu_args = b.option(
        []const []const u8,
        "qemu-args",
        "Extra arguments to pass to QEMU",
    ) orelse &.{};

    const limine = b.dependency("limine", .{});
    const ovmf = b.dependency("ovmf", .{});
    const iso_out = image.add_iso(b, plat.arch, "myos", kernel, loader, limine);

    const qemu_bin = switch (plat.arch) {
        .x86_64 => "qemu-system-x86_64",
        .aarch64 => "qemu-system-aarch64",
        .riscv64 => "qemu-system-riscv64",
        else => "qemu-system-x86_64",
    };
    const ovmf_fd = switch (plat.arch) {
        .x86_64 => "ovmf-code-x86_64.fd",
        .aarch64 => "ovmf-code-aarch64.fd",
        .riscv64 => "ovmf-code-riscv64.fd",
        else => "ovmf-code-x86_64.fd",
    };

    const qemu = b.addSystemCommand(&.{qemu_bin});

    if (plat.arch != .x86_64 or uefi) {
        qemu.addArg("-drive");
        qemu.addPrefixedFileArg(
            "if=pflash,format=raw,readonly=on,file=",
            ovmf.path(ovmf_fd),
        );
    }

    qemu.addArgs(extra_qemu_args);
    qemu.addArg("-cdrom");
    qemu.addFileArg(iso_out.path);

    if (debug) {
        qemu.addArgs(&.{
            "-d",
            "int",
            //"-s",
            //"-S",
            "-D",
            "qemu.log",
            "-no-reboot",
            "-no-shutdown",
        });
    }

    if (numa) {
        qemu.addArgs(&.{
            "-m",
            "1G",
            "-smp",
            "4",
            "-object",
            "memory-backend-ram,size=512M,id=m0",
            "-object",
            "memory-backend-ram,size=512M,id=m1",
            "-numa",
            "node,nodeid=0,cpus=0-1,memdev=m0",
            "-numa",
            "node,nodeid=1,cpus=2-3,memdev=m1",
        });
    } else {
        qemu.addArgs(&.{ "-m", "1G", "-smp", "4" });
    }

    switch (plat.arch) {
        .x86_64 => {
            if (conf.dst) {
                qemu.addArgs(&.{
                    "-serial",
                    "stdio",
                    "-m",
                    "256M",
                    "-display",
                    "none",
                    "-icount",
                    "shift=7,sleep=off",
                    "-fw_cfg",
                    b.fmt("name=opt/dst-seed,string={d:0>8}", .{dst_seed}),
                    "-seed",
                    b.fmt("{}", .{dst_seed}),
                });
            } else {
                qemu.addArgs(&.{
                    "-serial",
                    "stdio",
                    "-M",
                    "q35",
                    "-m",
                    "1G",
                    "-smp",
                    "4",
                });

                if (!debug and builtin.target.os.tag == .linux and
                    builtin.cpu.arch == .x86_64)
                    qemu.addArgs(&.{ "-enable-kvm", "-cpu", "host,+invtsc" });
            }
        },
        .aarch64 => qemu.addArgs(
            &.{ "-machine", "virt", "-cpu", "cortex-a57", "-device", "ramfb" },
        ),
        .riscv64 => qemu.addArgs(
            &.{ "-machine", "virt", "-m", "1G", "-device", "ramfb" },
        ),
        else => {},
    }

    run_step.dependOn(&qemu.step);
}
