const std = @import("std");
const builtin = @import("builtin");
const Build = std.Build;

pub fn build(b: *Build) !void {
    var query: std.Target.Query = .{
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_arch = .x86_64,
        .ofmt = .elf,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.ivybridge },
    };

    const Feature = std.Target.x86.Feature;
    query.cpu_features_add.addFeature(@backingInt(Feature.soft_float));

    for ([_]Feature{
        // zig fmt: off
        .mmx, .x87,
        .sse, .sse2, .sse3, .ssse3, .sse4_1, .sse4_2, .sse4a,
        .avx, .avx2, .avx512f, .f16c, .fma, .fma4, .xop,
        .aes, .pclmul, .sha, .vaes, .vpclmulqdq, .gfni,
        // zig fmt: on
    }) |f| {
        query.cpu_features_sub.addFeature(@backingInt(f));
    }

    const optimize = b.standardOptimizeOption(.{});
    const target = b.resolveTargetQuery(query);

    try addBuildStep(b, optimize, target);
    try addRunStep(b);
}

fn addBuildStep(b: *Build, optimize: std.lang.Optimize, target: Build.ResolvedTarget) !void {
    const io = b.graph.io;
    const alloc = b.allocator;
    const build_root = b.fmt("{f}", .{b.root});

    const strace = b.option(bool, "strace", "kernel: log syscalls (default false)") orelse false;
    const max_cpus = b.option(u32, "max-cpus", "kernel: maximum supported cores (default 64)") orelse 64;

    const grub_dir = b.graph.environ_map.get("GRUB_DIR") orelse "/usr/lib/grub/";
    const grub_i386_pc = b.fmt("{s}/i386-pc/", .{grub_dir});

    const debug_info = switch (optimize) {
        .Debug, .ReleaseSafe => true,
        .ReleaseFast, .ReleaseSmall => false,
    };

    const abi = b.createModule(.{
        .root_source_file = b.path("abi/abi.zig"),
    });

    const lib = b.createModule(.{
        .root_source_file = b.path("user/lib/lib.zig"),
        .imports = &.{.{
            .name = "abi",
            .module = abi,
        }},
    });

    const shared = b.createModule(.{
        .root_source_file = b.path("shared/shared.zig"),
        .imports = &.{.{
            .name = "abi",
            .module = abi,
        }},
    });

    const kernel_compile = b.addObject(.{
        .name = "kernel.elf",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("kernel/main.zig"),
            .target = target,
            .optimize = optimize,
            .code_model = .kernel,
            .single_threaded = max_cpus == 1,
            .strip = !debug_info,
            .omit_frame_pointer = !debug_info,
            .red_zone = false,
            .imports = &.{
                .{ .name = "abi", .module = abi },
                .{ .name = "shared", .module = shared },
            },
        }),
    });
    kernel_compile.bundle_compiler_rt = true;

    const ap_trampoline_compile = b.addSystemCommand(&.{"nasm"});
    ap_trampoline_compile.addFileArg(b.path("kernel/arch/x86_64/ap_trampoline.asm"));
    const ap_trampoline = ap_trampoline_compile.addPrefixedOutputFileArg("-o", "ap_trampoline.bin");
    kernel_compile.root_module.addAnonymousImport("ap_trampoline", .{ .root_source_file = ap_trampoline });

    const user_target = b.resolveTargetQuery(.{
        .os_tag = .other,
        .abi = .none,
        .cpu_arch = .x86_64,
        .ofmt = .elf,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
    });

    const init = b.addExecutable(.{
        .name = "init",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("user/init.zig"),
            .target = user_target,
            .optimize = optimize,
            .pic = false,
            .strip = !debug_info,
            .omit_frame_pointer = !debug_info,
            .imports = &.{
                .{ .name = "lib", .module = lib },
                .{ .name = "abi", .module = abi },
                .{ .name = "shared", .module = shared },
            },
        }),
    });

    const serial = b.addExecutable(.{
        .name = "serial",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("user/serial.zig"),
            .target = user_target,
            .optimize = optimize,
            .pic = false,
            .strip = !debug_info,
            .omit_frame_pointer = !debug_info,
            .imports = &.{
                .{ .name = "lib", .module = lib },
                .{ .name = "shared", .module = shared },
            },
        }),
    });

    const pata = b.addExecutable(.{
        .name = "pata",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("user/pata.zig"),
            .target = user_target,
            .optimize = optimize,
            .pic = false,
            .strip = !debug_info,
            .omit_frame_pointer = !debug_info,
            .imports = &.{
                .{ .name = "lib", .module = lib },
                .{ .name = "shared", .module = shared },
            },
        }),
    });

    const initrd_dir = b.addWriteFiles();
    _ = initrd_dir.addCopyFile(init.getEmittedBin(), "init");
    _ = initrd_dir.addCopyFile(serial.getEmittedBin(), "serial");
    _ = initrd_dir.addCopyFile(pata.getEmittedBin(), "pata");

    const initrd_tar = b.addSystemCommand(&.{
        "tar",
        "--format=ustar",
        "--sort=name",
        "--mtime=@0",
        "--owner=0",
        "--group=0",
        "--numeric-owner",
        "-cf",
    });
    const initrd = initrd_tar.addOutputFileArg("initrd.tar");
    initrd_tar.addArg("-C");
    initrd_tar.addDirectoryArg(initrd_dir.getDirectory());
    initrd_tar.addArg(".");

    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = initrd_dir.getDirectory(),
        .install_dir = .{ .custom = "" },
        .install_subdir = "initrd",
    }).step);

    const options = b.addOptions();
    options.addOption([]const u8, "build_root", build_root);
    options.addOption(bool, "single_core", max_cpus == 1);
    options.addOption(u32, "max_cpus", max_cpus);
    options.addOption(bool, "strace", strace);
    kernel_compile.root_module.addOptions("options", options);

    const link = b.addSystemCommand(&.{
        // zig fmt: off
        "ld",
        "-n",
        "--gc-sections",
        "-z", "noexecstack",
        "-T",
        // zig fmt: on
    });
    link.addFileArg(b.path("build/x86_64/linker.ld"));
    switch (debug_info) {
        true => link.addArg("-g"),
        false => link.addArg("-s"),
    }

    link.addArg("-o");
    const kernel = link.addOutputFileArg("kernel.elf");
    link.addFileArg(kernel_compile.getEmittedBin());

    for ([_][]const u8{
        "kernel/arch/x86_64/boot/header.asm",
        "kernel/arch/x86_64/boot/boot32.asm",
        "kernel/arch/x86_64/boot/boot64.asm",
    }) |path| {
        try linkAsm(b, link, path);
    }

    const kernel_install = b.addInstallFile(kernel, "kernel.elf");
    b.getInstallStep().dependOn(&kernel_install.step);

    const multiboot_check = b.addSystemCommand(&.{ "grub-file", "--is-x86-multiboot2" });
    multiboot_check.addFileArg(kernel);

    const tar = b.addSystemCommand(&.{
        "tar",
        "--format=ustar",
        "--sort=name",
        "--mtime=@0",
        "--owner=0",
        "--group=0",
        "--numeric-owner",
        "-cf",
    });
    const src_tar = tar.addOutputFileArg("kernel_src.tar");
    tar.addArgs(&.{ "-C", build_root, "kernel" });

    b.dependOnDirectoryContents(b.path("kernel"));
    var src_dir = try b.root.openDir(io, "kernel", .{ .iterate = true });
    defer src_dir.close(io);

    var src_iter = try src_dir.walk(alloc);
    defer src_iter.deinit();
    while (try src_iter.next(io)) |entry| {
        switch (entry.kind) {
            .file => tar.addFileInput(b.path(b.pathJoin(&.{ "kernel", entry.path }))),
            .directory => b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ "kernel", entry.path }))),
            else => continue,
        }
    }

    const root = b.addWriteFiles();
    _ = root.addCopyDirectory(b.path("build/x86_64/disk/"), "", .{});
    _ = root.addCopyFile(kernel, "boot/kernel.elf");
    _ = root.addCopyFile(initrd, "boot/initrd.tar");
    if (debug_info)
        _ = root.addCopyFile(src_tar, "boot/kernel_src.tar");
    root.step.dependOn(&multiboot_check.step);

    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = root.getDirectory(),
        .install_dir = .{ .custom = "" },
        .install_subdir = "root",
    }).step);

    const mk_fs_img = b.addSystemCommand(&.{ "mkfs.ext2", "-q", "-d" });
    mk_fs_img.addDirectoryArg(root.getDirectory());
    const fs_img = mk_fs_img.addOutputFileArg("fs.img");
    mk_fs_img.addArg("31M");

    const mk_core_img = b.addSystemCommand(&.{
        // zig fmt: off
        "grub-mkimage",
        "-O", "i386-pc",
        "-d", grub_i386_pc,
        "-p", "(hd0,msdos1)/boot/grub",
        "biosdisk", "part_msdos", "ext2", "normal", "multiboot2", "boot", "serial",
        "-o"
        // zig fmt: on
    });
    const core_img = mk_core_img.addOutputFileArg("core.img");

    const mk_disk = b.addSystemCommand(&.{"sh"});
    mk_disk.addFileArg(b.path("build/x86_64/mk-disk.sh"));
    mk_disk.addFileArg(.{ .cwd_relative = b.fmt("{s}/boot.img", .{grub_i386_pc}) });
    mk_disk.addFileArg(core_img);
    mk_disk.addFileArg(fs_img);
    const disk_img = mk_disk.addOutputFileArg("disk.img");

    const disk_install = b.addInstallFile(disk_img, "disk.img");
    b.getInstallStep().dependOn(&disk_install.step);
}

fn linkAsm(b: *Build, link: *Build.Step.Run, path: []const u8) !void {
    const compile = b.addSystemCommand(&.{ "nasm", "-f", "elf64" });
    compile.addFileArg(b.path(path));
    const obj = compile.addPrefixedOutputFileArg("-o", b.fmt("{s}.o", .{std.mem.cutScalarLast(u8, path, '/').?[1]}));
    link.addFileArg(obj);
}

fn addRunStep(b: *Build) !void {
    const vga = b.option(bool, "vga", "qemu: add vga framebuffer (default false)") orelse false;
    const serial = b.option(bool, "serial", "qemu: add serial device (default true)") orelse true;
    const mem = b.option([]const u8, "mem", "qemu: memory allocated to vm (default 32mb)") orelse "32M";
    const int_log = b.option(bool, "int-log", "qemu: log interrupts and cpu resets (default false)") orelse false;
    const kvm = b.option(bool, "kvm", "qemu: use kvm (default true unless int-log)") orelse !int_log;
    const cpus = b.option(u32, "cpus", "qemu: number of cores to use (default 8)") orelse 8;
    const gdb = b.option(bool, "gdb", "qemu: use gdb (default false)") orelse false;

    const run_step = b.step("run", "Run the iso in qemu");
    const run = b.addSystemCommand(&.{
        // zig fmt: off
        "qemu-system-x86_64",
        "-machine", "q35,sata=off",
        "-cpu", "IvyBridge-IBRS",
        "-nodefaults",
        // "-D", "qemu.log",
        "--no-reboot",
        "--no-shutdown",
        "-m", mem,
        "-smp", b.fmt("{}", .{cpus}),
        "-device", "intel-iommu",

        "-device", "piix3-ide,addr=1f.2",
        "-drive", "if=none,file=disk.img,format=raw,id=disk0",
        "-device", "ide-hd,drive=disk0",
        // zig fmt: on
    });
    run.setCwd(.{ .relative = .{ .base = .install_prefix } });

    if (gdb) run.addArgs(&.{ "-s", "-S" });
    if (kvm) run.addArgs(&.{ "-accel", "kvm" });
    run.addArgs(&.{ "-accel", "tcg" });

    if (int_log) run.addArgs(&.{ "-d", "int,cpu_reset" });
    if (vga) {
        run.addArgs(&.{ "-display", "gtk", "-vga", "std" });
    } else {
        run.addArgs(&.{ "-display", "none" });
    }

    if (serial) if (vga) {
        run.addArgs(&.{ "-serial", "vc" });
    } else {
        run.addArgs(&.{ "-serial", "mon:stdio" });
    };

    run.step.dependOn(b.getInstallStep());
    run_step.dependOn(&run.step);
}
