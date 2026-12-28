const std = @import("std");
pub fn build(b: *std.Build) void {
    // **目标 CPU 默认 baseline**（x86-64 只用最老的 SSE2）。
    //
    // 为什么：`zig build` 不指定 CPU 时 Zig 是按**本机**编的（会带上 AVX/AVX2 等
    // 本机专有指令集），那样的包换到稍老的电脑上会直接 **Illegal instruction** 崩掉。
    // 本项目的发布包必须**开箱即用**，所以默认就锁到最保守的 baseline——
    // Debug / ReleaseFast 一视同仁，你日常跑的就是你要发的东西。
    //
    // 想在本机嗅性能（启用 AVX/AVX2）就自己显式传参，CLI 优先于这里的默认值：
    //   zig build -Doptimize=ReleaseFast -Dcpu=native        // 本机全部特性
    //   zig build -Doptimize=ReleaseFast -Dcpu=x86_64_v3     // 只要 AVX2 那一档（~2013 年后的 CPU）
    // ⚠ 这样编出来的二进制**不能分发**：老 CPU 上会崩。我们**不发布性能版**。
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_model = .baseline },
    });
    const optimize = b.standardOptimizeOption(.{});
    // 发布构建去掉调试信息：`zig build -Doptimize=ReleaseFast -Dstrip=true`（体积约 4MB）
    const strip = b.option(bool, "strip", "Strip debug info (for release distribution)");

    const exe = b.addExecutable(.{
        .name = "SkyNet",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
        }),
    });

    // zigtui
    const zigtui = b.dependency("zigtui", .{ .target = target, .optimize = optimize });
    exe.root_module.addImport("zigtui", zigtui.module("zigtui"));
    // fridge（bundle = true 表示内置编译 SQLite，避免依赖系统库）
    const fridge = b.dependency("fridge", .{ .target = target, .optimize = optimize, .bundle = true });
    exe.root_module.addImport("fridge", fridge.module("fridge"));

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    // 透传 `zig build run -- <args>` 的参数（0.17 移除了 b.args，改用 Run.addPassthruArgs）
    run_cmd.addPassthruArgs();

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);

    // 一步验证两类代码路径：测试（test-only）+ exe 完整编译（exe-only，懒分析才会暴露）。
    // 只编译不安装（exe.step = 编译产物步），不会撞运行中实例的文件锁。
    const check_step = b.step("check", "Run tests and compile the app (covers exe-only paths)");
    check_step.dependOn(&run_exe_tests.step);
    check_step.dependOn(&exe.step);
}
