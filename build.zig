const std = @import("std");
const config = @import("build/config.zig");
const image = @import("build/image.zig");
const run = @import("build/run.zig");
const zonfig = @import("zonfig");

fn sys(comptime p: []const u8) []const u8 {
    return "src/sys/" ++ p;
}

pub fn build(b: *std.Build) void {
    const zonfig_dep = b.dependency("zonfig", .{});

    zonfig.addConfigStep(b, zonfig_dep, "config.zig.zon", ".config.zig.zon");

    b.dependOnFileMetadata(b.path(".config.zig.zon"));

    // Parse the config or fail if file is not present
    const cfg = config.parse_config(b) catch |err| {
        b.getInstallStep().dependOn(
            &b.addFail(b.fmt("Failed to parse config, have you run `zig build config`? (Error: {any})", .{err})).step,
        );

        return;
    };

    // Get the target platform
    const plat = config.get_platform(cfg) catch {
        b.getInstallStep().dependOn(
            &b.addFail("Invalid platform (this should not happen!)").step,
        );
        return;
    };

    const optimize = b.standardOptimizeOption(.{});

    const config_module = zonfig.createConfigModule(
        b,
        zonfig_dep,
        "config.zig.zon",
        ".config.zig.zon",
    );

    const rtl_module = b.createModule(.{
        .root_source_file = b.path("src/rtl/root.zig"),
        .optimize = optimize,
    });

    rtl_module.addImport("rtl", rtl_module);

    const arch = switch (plat.arch) {
        .x86_64 => "amd64",
        else => @tagName(plat.arch),
    };

    const arch_module = b.createModule(.{
        .root_source_file = b.path(b.fmt("src/arch/{s}/root.zig", .{arch})),
        .optimize = optimize,
        .imports = &.{
            .{ .name = "config", .module = config_module },
            .{ .name = "rtl", .module = rtl_module },
        },
    });

    const boot_info_module = b.createModule(.{
        .root_source_file = b.path("src/loader/info.zig"),
        .optimize = optimize,
        .imports = &.{
            .{ .name = "arch", .module = arch_module },
        },
    });

    const firmware_module = b.createModule(.{
        .root_source_file = b.path("src/firmware/root.zig"),
        .optimize = optimize,
        .imports = &.{
            .{ .name = "rtl", .module = rtl_module },
            .{ .name = "arch", .module = arch_module },
        },
    });

    const imports = [_]std.Build.Module.Import{
        .{ .name = "arch", .module = arch_module },
        .{ .name = "rtl", .module = rtl_module },
        .{ .name = "config", .module = config_module },
        .{ .name = "firmware", .module = firmware_module },
        .{ .name = "boot_info", .module = boot_info_module },
    };

    for (imports) |import| {
        configure_module(import.module, plat.arch);
    }

    const kernel = add_kernel(b, plat, optimize, &imports);
    const loader = add_loader(b, plat, optimize, &imports);

    // This ends up being faster than @embedFile with an anonymous import.
    const kernel_copy = b.addWriteFiles();
    _ = kernel_copy.addCopyFile(kernel.getEmittedBin(), "kernel.bin");

    loader.root_module.addAssemblyFile(b.path("src/loader/kernel_blob.s"));
    loader.root_module.addIncludePath(kernel_copy.getDirectory());

    b.installArtifact(loader);
    b.installArtifact(kernel);

    if (false) {
        const docs_module = b.createModule(.{
            .root_source_file = b.path(sys("root.zig")),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "config", .module = config_module },
                .{ .name = "rtl", .module = rtl_module },
                .{ .name = "arch", .module = arch_module },
                .{ .name = "firmware", .module = firmware_module },
            },
        });

        const docs_obj = b.addObject(.{
            .name = "kernel_docs",
            .root_module = docs_module,
        });

        const install_docs = b.addInstallDirectory(.{
            .source_dir = docs_obj.getEmittedDocs(),
            .install_dir = .prefix,
            .install_subdir = "docs",
        });

        const docs_step = b.step("docs", "Generate and install documentation");
        docs_step.dependOn(&install_docs.step);
    }

    // zig build iso
    const iso_step = b.step("iso", "Build the ISO image");
    const result = image.add_iso(
        b,
        plat.arch,
        "myos",
        kernel,
        loader,
        b.dependency("limine", .{}),
    );

    iso_step.dependOn(result.step);

    // zig build run
    run.add_run(b, kernel, loader, cfg, plat);

    // zig build test
    const rtl_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/rtl/root.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });

    rtl_tests.root_module.addImport("rtl", rtl_tests.root_module);

    const run_tests = b.addRunArtifact(rtl_tests);
    const test_step = b.step("test", "Run tests");

    test_step.dependOn(&run_tests.step);
}

fn query_for_platform(plat: config.Platform) std.Target.Query {
    var q: std.Target.Query = .{
        .cpu_arch = plat.arch,
        .os_tag = plat.os,
        .abi = .none,
        .cpu_model = .baseline,
    };

    switch (plat.arch) {
        .x86_64 => {
            const f = std.Target.Cpu.Feature.FeatureSetFns(
                std.Target.x86.Feature,
            );
            q.abi = .sf;
            q.cpu_features_sub = f.featureSet(&.{ .mmx, .sse, .sse2 });
        },
        .aarch64 => {
            const f = std.Target.Cpu.Feature.FeatureSetFns(
                std.Target.aarch64.Feature,
            );
            q.cpu_features_sub = f.featureSet(&.{ .fp_armv8, .neon });
        },
        .riscv64 => {},
        else => {},
    }

    return q;
}

fn configure_module(m: *std.Build.Module, arch: std.Target.Cpu.Arch) void {
    m.pic = false;
    m.strip = false;
    m.stack_check = false;
    m.stack_protector = false;
    m.unwind_tables = .none;
    m.omit_frame_pointer = false;

    m.code_model = switch (arch) {
        .x86_64 => .kernel,
        .riscv64 => .medium,
        else => .large,
    };

    if (arch == .x86_64) {
        m.red_zone = false;
    }
}

fn add_kernel(
    b: *std.Build,
    plat: config.Platform,
    optimize: std.builtin.OptimizeMode,
    imports: []const std.Build.Module.Import,
) *std.Build.Step.Compile {
    const target = b.resolveTargetQuery(query_for_platform(plat));

    const name = b.fmt("kernel-{s}", .{@tagName(plat.arch)});

    const kernel = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(sys("root.zig")),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });

    kernel.link_gc_sections = false;

    kernel.use_llvm = true;
    kernel.use_lld = true;

    kernel.linkage = .static;
    kernel.pie = false;

    configure_module(kernel.root_module, plat.arch);

    kernel.entry = .{ .symbol_name = "kmain" };

    switch (plat.arch) {
        .x86_64 => {
            const asm_files = .{
                "kern/amd64/locore.s",
                "platform/pc/ap.s",
            };

            inline for (asm_files) |f| {
                kernel.root_module.addAssemblyFile(b.path(sys(f)));
            }
        },
        .riscv64 => {
            kernel.root_module.addAssemblyFile(
                b.path(sys("kern/riscv64/locore.s")),
            );
        },
        else => {},
    }

    kernel.linker_script = b.path(
        b.fmt("build/linker-scripts/kernel/{s}.lds", .{@tagName(plat.arch)}),
    );

    return kernel;
}

fn add_loader(
    b: *std.Build,
    plat: config.Platform,
    optimize: std.builtin.OptimizeMode,
    imports: []const std.Build.Module.Import,
) *std.Build.Step.Compile {
    const target = b.resolveTargetQuery(query_for_platform(plat));

    const name = b.fmt(
        "zag-image-{s}-{s}",
        .{ @tagName(plat.arch), @tagName(plat.bootloader) },
    );

    const loader = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/loader/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });

    switch (plat.arch) {
        .x86_64 => {
            loader.root_module.addAssemblyFile(
                b.path("src/loader/amd64/jump.s"),
            );

            loader.root_module.addAssemblyFile(
                b.path("src/loader/amd64/pvh_entry.S"),
            );
        },

        .riscv64 => loader.root_module.addAssemblyFile(
            b.path("src/loader/riscv64/jump.s"),
        ),
        else => {},
    }

    loader.use_llvm = true;
    loader.use_lld = true;

    loader.entry = .{ .symbol_name = "loader_entry" };

    loader.linkage = .static;
    loader.pie = false;

    configure_module(loader.root_module, plat.arch);

    loader.linker_script = b.path(
        b.fmt("build/linker-scripts/loader/{s}.lds", .{@tagName(plat.arch)}),
    );

    return loader;
}
