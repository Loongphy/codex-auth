const std = @import("std");
const test_options = @import("test_options");
const app_runtime = @import("codex_auth").core.runtime;
const fs = @import("codex_auth").core.compat_fs;
const builtin = @import("builtin");
const registry = @import("codex_auth").registry;
const fixtures = @import("support/fixtures.zig");
const fake_daemon = @import("support/codex_daemon.zig");

const cli_integration_install_prefix_env = "CODEX_AUTH_CLI_INTEGRATION_INSTALL_PREFIX";
const cli_integration_project_root_env = "CODEX_AUTH_CLI_INTEGRATION_PROJECT_ROOT";

var cli_build_ready = false;
var cli_build_mutex: std.Io.Mutex = .init;

fn getEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    return app_runtime.getEnvMap(allocator);
}

fn getEnvVarOwned(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    return app_runtime.getEnvVarOwned(allocator, name);
}

const SeedAccount = struct {
    email: []const u8,
    alias: []const u8,
};

const future_primary_reset_at: i64 = 4_102_444_800;
const future_secondary_reset_at: i64 = 4_103_049_600;

fn projectRootAlloc(allocator: std.mem.Allocator) ![]u8 {
    const project_root = getEnvVarOwned(allocator, cli_integration_project_root_env) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => null,
        else => return err,
    };
    if (project_root) |path| return path;
    return fs.realpathAlloc(allocator, test_options.project_root);
}

fn runCapture(
    allocator: std.mem.Allocator,
    cwd_path: []const u8,
    env_map: ?*const std.process.Environ.Map,
    argv: []const []const u8,
) !std.process.RunResult {
    const raw_result = std.process.run(std.heap.page_allocator, fs.io(), .{
        .argv = argv,
        .cwd = .{ .path = cwd_path },
        .environ_map = env_map,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.SkipZigTest,
        else => return err,
    };
    defer std.heap.page_allocator.free(raw_result.stdout);
    defer std.heap.page_allocator.free(raw_result.stderr);

    return .{
        .term = raw_result.term,
        .stdout = try allocator.dupe(u8, raw_result.stdout),
        .stderr = try allocator.dupe(u8, raw_result.stderr),
    };
}

fn buildCliBinary(allocator: std.mem.Allocator, project_root: []const u8) !void {
    cli_build_mutex.lockUncancelable(fs.io());
    defer cli_build_mutex.unlock(fs.io());

    if (cli_build_ready) return;

    var env_map = try getEnvMap(allocator);
    defer env_map.deinit();
    const global_cache_dir = if (env_map.get("ZIG_GLOBAL_CACHE_DIR")) |dir|
        try allocator.dupe(u8, dir)
    else
        try fs.path.join(allocator, &[_][]const u8{
            project_root,
            ".zig-cache",
            "cli-integration-global",
        });
    defer allocator.free(global_cache_dir);

    const local_cache_dir = if (env_map.get("ZIG_LOCAL_CACHE_DIR")) |dir|
        try allocator.dupe(u8, dir)
    else
        try fs.path.join(allocator, &[_][]const u8{
            project_root,
            ".zig-cache",
            "cli-integration-local",
        });
    defer allocator.free(local_cache_dir);
    const install_prefix = if (env_map.get(cli_integration_install_prefix_env)) |dir|
        try allocator.dupe(u8, dir)
    else
        try fs.path.join(allocator, &[_][]const u8{ project_root, "zig-out" });
    defer allocator.free(install_prefix);

    try env_map.put("ZIG_GLOBAL_CACHE_DIR", global_cache_dir);
    try env_map.put("ZIG_LOCAL_CACHE_DIR", local_cache_dir);
    try env_map.put(cli_integration_install_prefix_env, install_prefix);

    // Build the child in the same optimize mode as the test binary: hazards
    // that only surface under release codegen (e.g. stack-protector tripping)
    // must not hide behind a Debug child.
    const result = try runCapture(allocator, project_root, &env_map, &[_][]const u8{ test_options.zig_exe, "build", "-p", install_prefix, "-Doptimize=" ++ @tagName(builtin.optimize), "test-helpers" });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code == 0) {
            cli_build_ready = true;
            return;
        },
        else => {},
    }

    std.log.err("zig build stdout:\n{s}", .{result.stdout});
    std.log.err("zig build stderr:\n{s}", .{result.stderr});
    return error.CommandFailed;
}

fn builtCliPathAlloc(allocator: std.mem.Allocator, project_root: []const u8) ![]u8 {
    const exe_name = if (builtin.target.os.tag == .windows) "codex-auth.exe" else "codex-auth";
    const install_prefix = getEnvVarOwned(allocator, cli_integration_install_prefix_env) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => null,
        else => return err,
    };
    defer if (install_prefix) |dir| allocator.free(dir);

    const prefix = install_prefix orelse return fs.path.join(allocator, &[_][]const u8{ project_root, "zig-out", "bin", exe_name });
    return fs.path.join(allocator, &[_][]const u8{ prefix, "bin", exe_name });
}

fn fakeCodexCommandPath() []const u8 {
    return if (builtin.target.os.tag == .windows) "fake-bin/codex.cmd" else "fake-bin/codex";
}

fn fakeCodexPowerShellPath() []const u8 {
    return "fake-bin/codex.ps1";
}

fn fakeCodexBatchPath() []const u8 {
    return "fake-bin/codex.bat";
}

fn fakeCodexExePath() []const u8 {
    return "fake-bin/codex.exe";
}

fn fakeBareWindowsCodexPath() []const u8 {
    return "fake-bin/codex";
}

fn writeFailingFakeCodex(dir: fs.Dir, exit_code: u8) !void {
    var script_buf: [128]u8 = undefined;
    const script = if (builtin.target.os.tag == .windows)
        try std.mem.print(&script_buf, "@echo off\r\n>\"%HOME%\\fake-codex-argv.txt\" echo %*\r\nexit /b {d}\r\n", .{exit_code})
    else
        try std.mem.print(&script_buf, "#!/bin/sh\nprintf '%s\\n' \"$*\" > \"$HOME/fake-codex-argv.txt\"\nexit {d}\n", .{exit_code});
    const sub_path = fakeCodexCommandPath();
    try dir.writeFile(.{ .sub_path = sub_path, .data = script });

    if (builtin.target.os.tag != .windows) {
        var file = try dir.openFile(sub_path, .{ .mode = .read_write });
        defer file.close();
        try file.chmod(0o755);
    }
}

fn writeSuccessfulFakeCodex(dir: fs.Dir) !void {
    const script =
        if (builtin.target.os.tag == .windows)
            "@echo off\r\n" ++
                ">\"%HOME%\\fake-codex-launcher.txt\" echo cmd\r\n" ++
                ">\"%HOME%\\fake-codex-argv.txt\" echo %*\r\n" ++
                ">\"%HOME%\\fake-codex-home.txt\" echo %CODEX_HOME%\r\n" ++
                "set \"CODEX_HOME_DIR=%CODEX_HOME%\"\r\n" ++
                "if \"%CODEX_HOME_DIR%\"==\"\" set \"CODEX_HOME_DIR=%HOME%\\.codex\"\r\n" ++
                "if not exist \"%CODEX_HOME_DIR%\" mkdir \"%CODEX_HOME_DIR%\"\r\n" ++
                "copy /Y \"%HOME%\\fake-auth.json\" \"%CODEX_HOME_DIR%\\auth.json\" >NUL\r\n" ++
                "exit /b 0\r\n"
        else
            "#!/bin/sh\n" ++
                "printf '%s\\n' 'posix' > \"$HOME/fake-codex-launcher.txt\"\n" ++
                "printf '%s\\n' \"$*\" > \"$HOME/fake-codex-argv.txt\"\n" ++
                "printf '%s\\n' \"$CODEX_HOME\" > \"$HOME/fake-codex-home.txt\"\n" ++
                "CODEX_HOME_DIR=\"${CODEX_HOME:-$HOME/.codex}\"\n" ++
                "mkdir -p \"$CODEX_HOME_DIR\"\n" ++
                "cp \"$HOME/fake-auth.json\" \"$CODEX_HOME_DIR/auth.json\"\n" ++
                "exit 0\n";
    const sub_path = fakeCodexCommandPath();
    try dir.writeFile(.{ .sub_path = sub_path, .data = script });

    if (builtin.target.os.tag != .windows) {
        var file = try dir.openFile(sub_path, .{ .mode = .read_write });
        defer file.close();
        try file.chmod(0o755);
    }
}

fn writeStrictExistingCodexHomeFakeCodex(dir: fs.Dir) !void {
    const script =
        if (builtin.target.os.tag == .windows)
            "@echo off\r\n" ++
                ">\"%HOME%\\fake-codex-launcher.txt\" echo cmd\r\n" ++
                ">\"%HOME%\\fake-codex-argv.txt\" echo %*\r\n" ++
                ">\"%HOME%\\fake-codex-home.txt\" echo %CODEX_HOME%\r\n" ++
                "set \"CODEX_HOME_DIR=%CODEX_HOME%\"\r\n" ++
                "if \"%CODEX_HOME_DIR%\"==\"\" set \"CODEX_HOME_DIR=%HOME%\\.codex\"\r\n" ++
                "if not exist \"%CODEX_HOME_DIR%\" exit /b 42\r\n" ++
                "copy /Y \"%HOME%\\fake-auth.json\" \"%CODEX_HOME_DIR%\\auth.json\" >NUL\r\n" ++
                "exit /b 0\r\n"
        else
            "#!/bin/sh\n" ++
                "printf '%s\\n' 'posix' > \"$HOME/fake-codex-launcher.txt\"\n" ++
                "printf '%s\\n' \"$*\" > \"$HOME/fake-codex-argv.txt\"\n" ++
                "printf '%s\\n' \"$CODEX_HOME\" > \"$HOME/fake-codex-home.txt\"\n" ++
                "CODEX_HOME_DIR=\"${CODEX_HOME:-$HOME/.codex}\"\n" ++
                "[ -d \"$CODEX_HOME_DIR\" ] || exit 42\n" ++
                "cp \"$HOME/fake-auth.json\" \"$CODEX_HOME_DIR/auth.json\"\n" ++
                "exit 0\n";
    const sub_path = fakeCodexCommandPath();
    try dir.writeFile(.{ .sub_path = sub_path, .data = script });

    if (builtin.target.os.tag != .windows) {
        var file = try dir.openFile(sub_path, .{ .mode = .read_write });
        defer file.close();
        try file.chmod(0o755);
    }
}

fn writeStrictExistingCodexHomeFakeCodexBatch(dir: fs.Dir) !void {
    if (builtin.target.os.tag != .windows) return;

    const script =
        "@echo off\r\n" ++
        ">\"%HOME%\\fake-codex-launcher.txt\" echo bat\r\n" ++
        ">\"%HOME%\\fake-codex-argv.txt\" echo %*\r\n" ++
        ">\"%HOME%\\fake-codex-home.txt\" echo %CODEX_HOME%\r\n" ++
        "set \"CODEX_HOME_DIR=%CODEX_HOME%\"\r\n" ++
        "if \"%CODEX_HOME_DIR%\"==\"\" set \"CODEX_HOME_DIR=%HOME%\\.codex\"\r\n" ++
        "if not exist \"%CODEX_HOME_DIR%\" exit /b 42\r\n" ++
        "copy /Y \"%HOME%\\fake-auth.json\" \"%CODEX_HOME_DIR%\\auth.json\" >NUL\r\n" ++
        "exit /b 0\r\n";

    try dir.writeFile(.{ .sub_path = fakeCodexBatchPath(), .data = script });
}

fn writeBrokenBareWindowsCodex(dir: fs.Dir) !void {
    if (builtin.target.os.tag != .windows) return;
    try dir.writeFile(.{
        .sub_path = fakeBareWindowsCodexPath(),
        .data = "#!/bin/sh\nexit 99\n",
    });
}

fn writeSuccessfulFakeCodexPowerShellAt(dir: fs.Dir, sub_path: []const u8) !void {
    if (builtin.target.os.tag != .windows) return;

    const script =
        "$homePath = $env:HOME\r\n" ++
        "[System.IO.File]::WriteAllText((Join-Path $homePath 'fake-codex-launcher.txt'), \"ps1`n\")\r\n" ++
        "[System.IO.File]::WriteAllText((Join-Path $homePath 'fake-codex-argv.txt'), (($args -join ' ') + \"`n\"))\r\n" ++
        "[System.IO.File]::WriteAllText((Join-Path $homePath 'fake-codex-home.txt'), ($env:CODEX_HOME + \"`n\"))\r\n" ++
        "$codexHomeDir = $env:CODEX_HOME\r\n" ++
        "if ([string]::IsNullOrEmpty($codexHomeDir)) { $codexHomeDir = Join-Path $homePath '.codex' }\r\n" ++
        "if (-not (Test-Path -LiteralPath $codexHomeDir)) { New-Item -ItemType Directory -Path $codexHomeDir | Out-Null }\r\n" ++
        "Copy-Item -Force (Join-Path $homePath 'fake-auth.json') (Join-Path $codexHomeDir 'auth.json')\r\n";

    try dir.writeFile(.{ .sub_path = sub_path, .data = script });
}

fn writeSuccessfulFakeCodexPowerShell(dir: fs.Dir) !void {
    try writeSuccessfulFakeCodexPowerShellAt(dir, fakeCodexPowerShellPath());
}

fn writeSuccessfulFakeCodexExeAt(
    allocator: std.mem.Allocator,
    dir: fs.Dir,
    project_root: []const u8,
    sub_path: []const u8,
) !void {
    if (builtin.target.os.tag != .windows) return;

    const built_fake_codex = try builtFakeCodexPathAlloc(allocator, project_root);
    defer allocator.free(built_fake_codex);
    const fake_codex_data = try fixtures.readFileAlloc(allocator, built_fake_codex);
    defer allocator.free(fake_codex_data);
    try dir.writeFile(.{ .sub_path = sub_path, .data = fake_codex_data });
}

fn writeSuccessfulFakeCodexExe(
    allocator: std.mem.Allocator,
    dir: fs.Dir,
    project_root: []const u8,
) !void {
    try writeSuccessfulFakeCodexExeAt(allocator, dir, project_root, fakeCodexExePath());
}

fn fakeCurlCommandPath() []const u8 {
    return if (builtin.target.os.tag == .windows) "fake-curl-bin/curl.exe" else "fake-curl-bin/curl";
}

/// Installs a built helper binary under `dir` so it can shadow PATH. Copies
/// instead of reading into memory: these binaries outgrew `readFileAlloc`'s cap.
fn installBuiltBinary(source_path: []const u8, dir: fs.Dir, sub_path: []const u8) !void {
    try fs.cwd().copyFile(source_path, dir, sub_path, .{});
    if (builtin.target.os.tag != .windows) {
        var file = try dir.openFile(sub_path, .{ .mode = .read_write });
        defer file.close();
        try file.chmod(0o755);
    }
}

fn writeFailingFakeCurl(allocator: std.mem.Allocator, dir: fs.Dir, project_root: []const u8) !void {
    try dir.makePath("fake-curl-bin");
    if (builtin.target.os.tag == .windows) {
        const built_fake_curl = try builtFakeCurlFailPathAlloc(allocator, project_root);
        defer allocator.free(built_fake_curl);
        try installBuiltBinary(built_fake_curl, dir, fakeCurlCommandPath());
        return;
    }

    var script_buf: [160]u8 = undefined;
    const script = try std.mem.print(&script_buf, "#!/bin/sh\nexit 1\n", .{});
    const sub_path = fakeCurlCommandPath();
    try dir.writeFile(.{ .sub_path = sub_path, .data = script });

    var file = try dir.openFile(sub_path, .{ .mode = .read_write });
    defer file.close();
    try file.chmod(0o755);
}

fn writeApiKeyFlowFakeCurl(allocator: std.mem.Allocator, dir: fs.Dir, project_root: []const u8) !void {
    try dir.makePath("fake-curl-bin");
    if (builtin.target.os.tag == .windows) {
        const built_fake_curl = try builtFakeCurlPathAlloc(allocator, project_root);
        defer allocator.free(built_fake_curl);
        try installBuiltBinary(built_fake_curl, dir, fakeCurlCommandPath());
        return;
    }

    const me_body = "{\"id\":\"user_api_e2e\",\"email\":\"apikey-flow@example.com\",\"name\":\"API Flow\"}";
    const usage_body = "{\"plan_type\":\"plus\",\"rate_limit\":{\"primary_window\":{\"used_percent\":12,\"limit_window_seconds\":18000,\"reset_at\":4102444800},\"secondary_window\":{\"used_percent\":34,\"limit_window_seconds\":604800,\"reset_at\":4103049600}}}";

    const script = try allocator.print(
        "#!/bin/sh\n" ++
            "config=$(cat)\n" ++
            "case \"$config\" in\n" ++
            "  */v1/me*) printf '%s\\n200' '{s}' ;;\n" ++
            "  *) printf '%s\\n200' '{s}' ;;\n" ++
            "esac\n",
        .{ me_body, usage_body },
    );
    defer allocator.free(script);

    const sub_path = fakeCurlCommandPath();
    try dir.writeFile(.{ .sub_path = sub_path, .data = script });

    var file = try dir.openFile(sub_path, .{ .mode = .read_write });
    defer file.close();
    try file.chmod(0o755);
}

fn builtFakeCurlPathAlloc(allocator: std.mem.Allocator, project_root: []const u8) ![]u8 {
    const exe_name = if (builtin.target.os.tag == .windows) "curl.exe" else "curl";
    const install_prefix = getEnvVarOwned(allocator, cli_integration_install_prefix_env) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => null,
        else => return err,
    };
    defer if (install_prefix) |dir| allocator.free(dir);

    const prefix = install_prefix orelse return fs.path.join(allocator, &[_][]const u8{ project_root, "zig-out", "bin", exe_name });
    return fs.path.join(allocator, &[_][]const u8{ prefix, "bin", exe_name });
}

fn builtFakeCurlFailPathAlloc(allocator: std.mem.Allocator, project_root: []const u8) ![]u8 {
    const exe_name = if (builtin.target.os.tag == .windows) "curl-fail.exe" else "curl-fail";
    const install_prefix = getEnvVarOwned(allocator, cli_integration_install_prefix_env) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => null,
        else => return err,
    };
    defer if (install_prefix) |dir| allocator.free(dir);

    const prefix = install_prefix orelse return fs.path.join(allocator, &[_][]const u8{ project_root, "zig-out", "bin", exe_name });
    return fs.path.join(allocator, &[_][]const u8{ prefix, "bin", exe_name });
}

fn builtFakeCodexPathAlloc(allocator: std.mem.Allocator, project_root: []const u8) ![]u8 {
    const exe_name = if (builtin.target.os.tag == .windows) "fake-codex.exe" else "fake-codex";
    const install_prefix = getEnvVarOwned(allocator, cli_integration_install_prefix_env) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => null,
        else => return err,
    };
    defer if (install_prefix) |dir| allocator.free(dir);

    const prefix = install_prefix orelse return fs.path.join(allocator, &[_][]const u8{ project_root, "zig-out", "bin", exe_name });
    return fs.path.join(allocator, &[_][]const u8{ prefix, "bin", exe_name });
}

fn pathEntryHostsCodexBinary(dir_path: []const u8) bool {
    const names: []const []const u8 = if (builtin.target.os.tag == .windows)
        &.{ "codex.exe", "codex.cmd", "codex.bat", "codex.ps1" }
    else
        &.{"codex"};
    for (names) |name| {
        const candidate = fs.path.join(std.heap.page_allocator, &[_][]const u8{ dir_path, name }) catch continue;
        defer std.heap.page_allocator.free(candidate);
        if (std.Io.Dir.path.isAbsolute(candidate)) {
            std.Io.Dir.accessAbsolute(fs.io(), candidate, .{}) catch continue;
        } else {
            std.Io.Dir.cwd().access(fs.io(), candidate, .{}) catch continue;
        }
        return true;
    }
    return false;
}

/// Prepends the fixture directory to PATH, dropping inherited entries that
/// contain a real `codex` binary. Native wrappers outrank `codex.ps1` during
/// resolution, so a machine that has Codex installed would otherwise shadow
/// the fixture's fake wrappers and launch the real CLI in tests that assert
/// lower-priority launchers.
fn prependPathEntryAlloc(allocator: std.mem.Allocator, entry: []const u8) ![]u8 {
    var env_map = try getEnvMap(allocator);
    defer env_map.deinit();

    const inherited_path = env_map.get("PATH") orelse return allocator.dupe(u8, entry);
    var kept = std.ArrayList(u8).empty;
    defer kept.deinit(allocator);
    var it = std.mem.splitScalar(u8, inherited_path, fs.path.delimiter);
    while (it.next()) |path_entry| {
        if (path_entry.len == 0) continue;
        if (pathEntryHostsCodexBinary(path_entry)) continue;
        if (kept.items.len != 0) try kept.append(allocator, fs.path.delimiter);
        try kept.appendSlice(allocator, path_entry);
    }
    return try allocator.print("{s}{c}{s}", .{ entry, fs.path.delimiter, kept.items });
}

fn runCliWithIsolatedHomeAndPathAndApiKeyCurl(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    home_root: []const u8,
    path_override: []const u8,
    args: []const []const u8,
) !std.process.RunResult {
    const exe_path = try builtCliPathAlloc(allocator, project_root);
    defer allocator.free(exe_path);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe_path);
    try argv.appendSlice(allocator, args);

    var env_map = try getEnvMap(allocator);
    defer env_map.deinit();
    try env_map.put("HOME", home_root);
    try env_map.put("USERPROFILE", home_root);
    _ = env_map.swapRemove("CODEX_HOME");
    try env_map.put("PATH", path_override);
    try env_map.put("CODEX_AUTH_SKIP_SERVICE_RECONCILE", "1");

    return try runCapture(allocator, project_root, &env_map, argv.items);
}

fn runCliWithIsolatedHome(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    home_root: []const u8,
    args: []const []const u8,
) !std.process.RunResult {
    const exe_path = try builtCliPathAlloc(allocator, project_root);
    defer allocator.free(exe_path);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe_path);
    try argv.appendSlice(allocator, args);

    var env_map = try getEnvMap(allocator);
    defer env_map.deinit();
    try env_map.put("HOME", home_root);
    try env_map.put("USERPROFILE", home_root);
    _ = env_map.swapRemove("CODEX_HOME");
    try env_map.put("CODEX_AUTH_SKIP_SERVICE_RECONCILE", "1");

    return try runCapture(allocator, project_root, &env_map, argv.items);
}

fn runCliWithIsolatedHomeAndCodexHome(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    home_root: []const u8,
    codex_home: []const u8,
    args: []const []const u8,
) !std.process.RunResult {
    const exe_path = try builtCliPathAlloc(allocator, project_root);
    defer allocator.free(exe_path);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe_path);
    try argv.appendSlice(allocator, args);

    var env_map = try getEnvMap(allocator);
    defer env_map.deinit();
    try env_map.put("HOME", home_root);
    try env_map.put("USERPROFILE", home_root);
    try env_map.put("CODEX_HOME", codex_home);
    try env_map.put("CODEX_AUTH_SKIP_SERVICE_RECONCILE", "1");

    return try runCapture(allocator, project_root, &env_map, argv.items);
}

fn runCliWithIsolatedHomeAndCodexHomeAndPath(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    home_root: []const u8,
    codex_home: []const u8,
    path_override: []const u8,
    args: []const []const u8,
) !std.process.RunResult {
    const exe_path = try builtCliPathAlloc(allocator, project_root);
    defer allocator.free(exe_path);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe_path);
    try argv.appendSlice(allocator, args);

    var env_map = try getEnvMap(allocator);
    defer env_map.deinit();
    try env_map.put("HOME", home_root);
    try env_map.put("USERPROFILE", home_root);
    try env_map.put("CODEX_HOME", codex_home);
    try env_map.put("PATH", path_override);
    try env_map.put("CODEX_AUTH_SKIP_SERVICE_RECONCILE", "1");

    return try runCapture(allocator, project_root, &env_map, argv.items);
}

fn runCliWithIsolatedHomeAndPath(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    home_root: []const u8,
    path_override: []const u8,
    args: []const []const u8,
) !std.process.RunResult {
    const exe_path = try builtCliPathAlloc(allocator, project_root);
    defer allocator.free(exe_path);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe_path);
    try argv.appendSlice(allocator, args);

    var env_map = try getEnvMap(allocator);
    defer env_map.deinit();
    try env_map.put("HOME", home_root);
    try env_map.put("USERPROFILE", home_root);
    _ = env_map.swapRemove("CODEX_HOME");
    try env_map.put("PATH", path_override);
    try env_map.put("CODEX_AUTH_SKIP_SERVICE_RECONCILE", "1");

    return try runCapture(allocator, project_root, &env_map, argv.items);
}

fn runCliWithIsolatedHomeAndPathAndStdin(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    home_root: []const u8,
    path_override: []const u8,
    args: []const []const u8,
    stdin_data: []const u8,
) !std.process.RunResult {
    const exe_path = try builtCliPathAlloc(allocator, project_root);
    defer allocator.free(exe_path);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe_path);
    try argv.appendSlice(allocator, args);

    var env_map = try getEnvMap(allocator);
    defer env_map.deinit();
    try env_map.put("HOME", home_root);
    try env_map.put("USERPROFILE", home_root);
    _ = env_map.swapRemove("CODEX_HOME");
    try env_map.put("PATH", path_override);
    try env_map.put("CODEX_AUTH_SKIP_SERVICE_RECONCILE", "1");

    var child = std.process.spawn(fs.io(), .{
        .argv = argv.items,
        .cwd = .{ .path = project_root },
        .environ_map = &env_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.SkipZigTest,
        else => return err,
    };
    defer child.kill(fs.io());

    if (child.stdin) |stdin_pipe| {
        const wrapped_stdin = fs.wrapFile(stdin_pipe);
        wrapped_stdin.writeAll(stdin_data) catch |err| switch (err) {
            error.BrokenPipe => {},
            else => return err,
        };
        wrapped_stdin.close();
        child.stdin = null;
    }

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(allocator, fs.io(), multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    while (multi_reader.fill(64, .none)) |_| {
        if (stdout_reader.buffered().len > 1024 * 1024) return error.StreamTooLong;
        if (stderr_reader.buffered().len > 1024 * 1024) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }

    try multi_reader.checkAnyError();
    const term = try child.wait(fs.io());

    return .{
        .stdout = try multi_reader.toOwnedSlice(0),
        .stderr = try multi_reader.toOwnedSlice(1),
        .term = term,
    };
}

fn runCliWithIsolatedHomeAndStdin(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    home_root: []const u8,
    args: []const []const u8,
    stdin_data: []const u8,
) !std.process.RunResult {
    const exe_path = try builtCliPathAlloc(allocator, project_root);
    defer allocator.free(exe_path);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe_path);
    try argv.appendSlice(allocator, args);

    var env_map = try getEnvMap(allocator);
    defer env_map.deinit();
    try env_map.put("HOME", home_root);
    try env_map.put("USERPROFILE", home_root);
    _ = env_map.swapRemove("CODEX_HOME");
    try env_map.put("CODEX_AUTH_SKIP_SERVICE_RECONCILE", "1");

    var child = std.process.spawn(fs.io(), .{
        .argv = argv.items,
        .cwd = .{ .path = project_root },
        .environ_map = &env_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.SkipZigTest,
        else => return err,
    };
    defer child.kill(fs.io());

    if (child.stdin) |stdin_pipe| {
        const wrapped_stdin = fs.wrapFile(stdin_pipe);
        wrapped_stdin.writeAll(stdin_data) catch |err| switch (err) {
            error.BrokenPipe => {},
            else => return err,
        };
        wrapped_stdin.close();
        child.stdin = null;
    }

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(allocator, fs.io(), multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    while (multi_reader.fill(64, .none)) |_| {
        if (stdout_reader.buffered().len > 1024 * 1024) return error.StreamTooLong;
        if (stderr_reader.buffered().len > 1024 * 1024) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }

    try multi_reader.checkAnyError();
    const term = try child.wait(fs.io());

    return .{
        .stdout = try multi_reader.toOwnedSlice(0),
        .stderr = try multi_reader.toOwnedSlice(1),
        .term = term,
    };
}

fn expectSuccess(result: std.process.RunResult) !void {
    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.TestUnexpectedResult,
    }
}

fn expectFailure(result: std.process.RunResult) !void {
    switch (result.term) {
        .exited => |code| try std.testing.expect(code != 0),
        else => return error.TestUnexpectedResult,
    }
}

fn expectExitCode(result: std.process.RunResult, expected: u8) !void {
    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(expected, code),
        else => return error.TestUnexpectedResult,
    }
}

fn logRunResultIfFailed(label: []const u8, result: std.process.RunResult) void {
    switch (result.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    std.log.err("{s} failed with term {any}\nstdout:\n{s}\nstderr:\n{s}", .{
        label,
        result.term,
        result.stdout,
        result.stderr,
    });
}

fn authJsonPathAlloc(allocator: std.mem.Allocator, home_root: []const u8) ![]u8 {
    return fs.path.join(allocator, &[_][]const u8{ home_root, ".codex", "auth.json" });
}

fn codexHomeAlloc(allocator: std.mem.Allocator, home_root: []const u8) ![]u8 {
    return fs.path.join(allocator, &[_][]const u8{ home_root, ".codex" });
}

fn countAuthBackups(dir: fs.Dir, rel_path: []const u8) !usize {
    var accounts = try dir.openDir(rel_path, .{ .iterate = true });
    defer accounts.close();

    var count: usize = 0;
    var it = accounts.iterate();
    while (try it.next()) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.startsWith(u8, entry.name, "auth.json.bak.")) count += 1;
    }
    return count;
}

fn legacySnapshotNameForEmail(allocator: std.mem.Allocator, email: []const u8) ![]u8 {
    const encoded = try fixtures.b64url(allocator, email);
    defer allocator.free(encoded);
    return try allocator.print("{s}.auth.json", .{encoded});
}

fn seedRegistryWithAccounts(
    allocator: std.mem.Allocator,
    home_root: []const u8,
    active_email: []const u8,
    entries: []const SeedAccount,
) !void {
    const codex_home = try codexHomeAlloc(allocator, home_root);
    defer allocator.free(codex_home);

    var reg = fixtures.makeEmptyRegistry();
    defer reg.deinit(allocator);

    for (entries) |entry| {
        try fixtures.appendAccount(allocator, &reg, entry.email, entry.alias, null);
    }

    const active_key = try fixtures.accountKeyForEmailAlloc(allocator, active_email);
    reg.active_account_key = active_key;
    reg.active_account_activated_at_ms = std.Io.Timestamp.now(app_runtime.io(), .real).toMilliseconds();
    try registry.saveRegistry(allocator, codex_home, &reg);
}

fn seedDaemonSwitchFixture(allocator: std.mem.Allocator, home_root: []const u8, unchanged: bool) ![]u8 {
    try seedRegistryWithAccounts(allocator, home_root, if (unchanged) "beta@example.com" else "alpha@example.com", &.{
        .{ .email = "alpha@example.com", .alias = "alpha" },
        .{ .email = "beta@example.com", .alias = "beta" },
    });
    const home = try codexHomeAlloc(allocator, home_root);
    errdefer allocator.free(home);
    for ([_][]const u8{ "alpha@example.com", "beta@example.com" }) |email| {
        const key = try fixtures.accountKeyForEmailAlloc(allocator, email);
        defer allocator.free(key);
        const path = try registry.accountAuthPath(allocator, home, key);
        defer allocator.free(path);
        const data = try fixtures.authJsonWithEmailPlan(allocator, email, "plus");
        defer allocator.free(data);
        try fs.cwd().writeFile(.{ .sub_path = path, .data = data });
        if (std.mem.eql(u8, email, if (unchanged) "beta@example.com" else "alpha@example.com")) {
            const active = try registry.activeAuthPath(allocator, home);
            defer allocator.free(active);
            try fs.cwd().writeFile(.{ .sub_path = active, .data = data });
        }
    }
    return home;
}

test "Scenario: Given daemon-aware switching then automatic restart preserves selection JSON and restart failures remain visible" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);
    const cases = [_]struct { unchanged: bool = false, no_restart: bool = false, json: bool = false, fail: bool = false, previous: bool = false, attempts: usize = 1 }{
        .{},
        .{ .json = true },
        .{ .unchanged = true },
        .{ .previous = true },
        .{ .unchanged = true, .no_restart = true },
        .{ .no_restart = true },
        .{ .fail = true },
        .{ .fail = true, .json = true, .attempts = 2 },
    };
    for (cases) |case| {
        var tmp = fs.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realpathAlloc(gpa, ".");
        defer gpa.free(root);
        const home = try seedDaemonSwitchFixture(gpa, root, case.unchanged);
        defer gpa.free(home);
        try tmp.dir.makePath("shell-home");
        const shell_home = try tmp.dir.realpathAlloc(gpa, "shell-home");
        defer gpa.free(shell_home);
        var home_dir = try tmp.dir.openDir(".codex", .{});
        defer home_dir.close();
        const beta_key = try fixtures.accountKeyForEmailAlloc(gpa, "beta@example.com");
        defer gpa.free(beta_key);
        if (case.previous) {
            var reg = try registry.loadRegistry(gpa, home);
            defer reg.deinit(gpa);
            reg.previous_active_account_key = try gpa.dupe(u8, beta_key);
            try registry.saveRegistry(gpa, home, &reg);
        }
        const body = try gpa.print(
            "{s}{s}" ++
                "[ \"$3\" = restart ] || exit 91\n" ++
                "grep -F 'access-beta@example.com' \"$CODEX_HOME/auth.json\" >/dev/null || exit 92\n" ++
                "grep -F '\"active_account_key\": \"{s}\"' \"$CODEX_HOME/accounts/registry.json\" >/dev/null || exit 93\n" ++
                "printf '%s\\n' \"$CODEX_HOME\" > \"$CODEX_HOME/restarted-home\"\nexit {d}\n",
            .{ fake_daemon.running, fake_daemon.reload_unsupported, beta_key, @as(u8, if (case.fail) 42 else 0) },
        );
        defer gpa.free(body);
        try fake_daemon.install(home_dir, body);
        for (0..case.attempts) |_| {
            const args: []const []const u8 = if (case.no_restart) &.{ "switch", "beta", "--no-restart-daemon" } else if (case.previous) &.{"-"} else if (case.json) &.{ "switch", "beta", "--json" } else &.{ "switch", "beta" };
            const result = try runCliWithIsolatedHomeAndCodexHome(gpa, project_root, shell_home, home, args);
            defer gpa.free(result.stdout);
            defer gpa.free(result.stderr);
            switch (result.term) {
                .exited => |code| try std.testing.expectEqual(@as(u8, if (case.fail) 1 else 0), code),
                else => return error.TestUnexpectedResult,
            }
            if (case.fail) try std.testing.expect(std.mem.find(u8, result.stderr, "Codex daemon restart failed") != null);
            if (case.no_restart) try std.testing.expect(std.mem.find(u8, result.stderr, "still using the previous credentials") != null);
            if (!case.fail and !case.no_restart) try std.testing.expectEqualStrings("", result.stderr);
            if (case.json) {
                var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
                defer parsed.deinit();
                const doc = parsed.value.object;
                try std.testing.expectEqual(@as(usize, 4), doc.count());
                try std.testing.expectEqualStrings("switch", doc.get("command").?.string);
                try std.testing.expectEqualStrings("beta@example.com", doc.get("switched_to").?.object.get("email").?.string);
                try std.testing.expectEqualStrings(if (case.fail) "restart_failed" else "restarted", doc.get("daemon").?.string);
            }
            var reg = try registry.loadRegistry(gpa, home);
            defer reg.deinit(gpa);
            try std.testing.expectEqualStrings(beta_key, reg.active_account_key.?);
            const actual_auth = try fake_daemon.read(home_dir, "auth.json");
            defer gpa.free(actual_auth);
            const beta_auth = try fixtures.authJsonWithEmailPlan(gpa, "beta@example.com", "plus");
            defer gpa.free(beta_auth);
            try std.testing.expectEqualStrings(beta_auth, actual_auth);
            try std.testing.expectEqual(@as(u32, 4), reg.schema_version);
        }
        const calls = try fake_daemon.read(home_dir, "lifecycle-calls");
        defer gpa.free(calls);
        const expected = if (case.no_restart) "version\nreload-auth\n" else if (case.attempts == 2) "version\nreload-auth\nversion\nrestart\nversion\nreload-auth\nversion\nrestart\n" else "version\nreload-auth\nversion\nrestart\n";
        try std.testing.expectEqualStrings(expected, calls);
        if (!case.no_restart) {
            const forwarded = try fake_daemon.read(home_dir, "restarted-home");
            defer gpa.free(forwarded);
            try std.testing.expectEqualStrings(home, std.mem.trimEnd(u8, forwarded, "\n"));
        }
    }
}

test "Scenario: Given a reload-capable daemon then a plain switch applies credentials without restarting" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);
    const cases = [_]struct { body: []const u8, fragment: ?[]const u8 }{
        .{ .body = fake_daemon.reload_changed, .fragment = null },
        .{ .body = fake_daemon.reload_busy, .fragment = "Codex daemon reload deferred while a turn is running. Run `codex app-server daemon restart` to apply now." },
    };
    for (cases) |case| {
        var tmp = fs.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realpathAlloc(gpa, ".");
        defer gpa.free(root);
        const home = try seedDaemonSwitchFixture(gpa, root, false);
        defer gpa.free(home);
        try tmp.dir.makePath("shell-home");
        const shell_home = try tmp.dir.realpathAlloc(gpa, "shell-home");
        defer gpa.free(shell_home);
        var home_dir = try tmp.dir.openDir(".codex", .{});
        defer home_dir.close();
        try fake_daemon.install(home_dir, case.body);
        const result = try runCliWithIsolatedHomeAndCodexHome(gpa, project_root, shell_home, home, &.{ "switch", "beta" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try expectSuccess(result);
        if (case.fragment) |fragment| {
            try std.testing.expect(std.mem.find(u8, result.stderr, fragment) != null);
        } else {
            try std.testing.expectEqualStrings("", result.stderr);
        }
        const calls = try fake_daemon.read(home_dir, "lifecycle-calls");
        defer gpa.free(calls);
        try std.testing.expectEqualStrings("version\nreload-auth\n", calls);
        try std.testing.expectError(error.FileNotFound, home_dir.openFile("restarted-home", .{}));
    }
}

test "Scenario: Given no managed executable then daemon restart resolves relative PATH entries but never the current directory" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);
    const exe = try builtCliPathAlloc(gpa, project_root);
    defer gpa.free(exe);
    for ([_][]const u8{ "./fallback", "" }) |path| {
        var tmp = fs.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realpathAlloc(gpa, ".");
        defer gpa.free(root);
        const home = try seedDaemonSwitchFixture(gpa, root, false);
        defer gpa.free(home);
        var dir = try tmp.dir.openDir(".codex", .{});
        defer dir.close();
        try fake_daemon.install(dir, fake_daemon.succeed);
        try tmp.dir.makePath("fallback");
        try tmp.dir.rename(".codex/packages/app-server-daemon/current/bin/codex", if (path.len == 0) "codex" else "fallback/codex");
        var env = try getEnvMap(gpa);
        defer env.deinit();
        try env.put("HOME", root);
        try env.put("USERPROFILE", root);
        try env.put("CODEX_HOME", home);
        try env.put("PATH", path);
        try env.put("CODEX_AUTH_SKIP_SERVICE_RECONCILE", "1");
        const result = try runCapture(gpa, root, &env, &.{ exe, "switch", "beta" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try expectSuccess(result);
        if (path.len == 0) {
            // An empty PATH segment would resolve `codex` relative to the
            // working directory; the resolver must refuse that implicit
            // search path. The control socket still exists, so the switch
            // reports the daemon state as unconfirmed rather than absent —
            // but no lifecycle helper may ever run.
            try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Could not confirm Codex daemon status") != null);
            try std.testing.expectError(error.FileNotFound, fake_daemon.read(dir, "lifecycle-calls"));
            try std.testing.expectError(error.FileNotFound, dir.openFile("restarted-home", .{}));
            continue;
        }
        try std.testing.expectEqualStrings("", result.stderr);
        const calls = try fake_daemon.read(dir, "lifecycle-calls");
        defer gpa.free(calls);
        try std.testing.expectEqualStrings("version\nreload-auth\nversion\nrestart\n", calls);
        const forwarded = try fake_daemon.read(dir, "restarted-home");
        defer gpa.free(forwarded);
        try std.testing.expectEqualStrings(home, std.mem.trimEnd(u8, forwarded, "\n"));
    }
}

test "Scenario: Given a non-executable codex first in PATH then daemon restart uses the next executable" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const home = try seedDaemonSwitchFixture(gpa, root, false);
    defer gpa.free(home);
    var dir = try tmp.dir.openDir(".codex", .{});
    defer dir.close();
    try fake_daemon.install(dir, fake_daemon.succeed);
    try tmp.dir.makePath("fallback");
    try tmp.dir.rename(".codex/packages/app-server-daemon/current/bin/codex", "fallback/codex");
    try tmp.dir.makePath("decoy");
    try tmp.dir.writeFile(.{ .sub_path = "decoy/codex", .data = "not executable" });
    {
        var file = try tmp.dir.openFile("decoy/codex", .{ .mode = .read_write });
        defer file.close();
        try file.chmod(0o600);
    }
    const decoy = try tmp.dir.realpathAlloc(gpa, "decoy");
    defer gpa.free(decoy);
    const fallback = try tmp.dir.realpathAlloc(gpa, "fallback");
    defer gpa.free(fallback);
    const path = try gpa.print("{s}:{s}", .{ decoy, fallback });
    defer gpa.free(path);
    const result = try runCliWithIsolatedHomeAndCodexHomeAndPath(gpa, project_root, root, home, path, &.{ "switch", "beta" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try expectSuccess(result);
    try std.testing.expectEqualStrings("", result.stderr);
    const calls = try fake_daemon.read(dir, "lifecycle-calls");
    defer gpa.free(calls);
    try std.testing.expectEqualStrings("version\nreload-auth\nversion\nrestart\n", calls);
    const forwarded = try fake_daemon.read(dir, "restarted-home");
    defer gpa.free(forwarded);
    try std.testing.expectEqualStrings(home, std.mem.trimEnd(u8, forwarded, "\n"));
}

test "Scenario: Given absent or indeterminate daemons then switching never starts one" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);
    for ([_]bool{ false, true }) |stale| {
        var tmp = fs.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realpathAlloc(gpa, ".");
        defer gpa.free(root);
        const home = try seedDaemonSwitchFixture(gpa, root, false);
        defer gpa.free(home);
        var dir = try tmp.dir.openDir(".codex", .{});
        defer dir.close();
        if (stale) try fake_daemon.install(dir, "exit 1\n");
        const result = try runCliWithIsolatedHomeAndCodexHome(gpa, project_root, root, home, &.{ "switch", "beta", "--json" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try expectSuccess(result);
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("switch", parsed.value.object.get("command").?.string);
        try std.testing.expectEqualStrings(if (stale) "unknown" else "not_running", parsed.value.object.get("daemon").?.string);
        if (stale) {
            try std.testing.expect(std.mem.find(u8, result.stderr, "Could not confirm Codex daemon status") != null);
            const calls = try fake_daemon.read(dir, "lifecycle-calls");
            defer gpa.free(calls);
            try std.testing.expectEqualStrings("version\n", calls);
        } else {
            try std.testing.expectError(error.FileNotFound, dir.openFile("lifecycle-calls", .{}));
        }
    }
}

test "Scenario: Given failed account selection then daemon lifecycle commands are not invoked" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const home = try seedDaemonSwitchFixture(gpa, root, false);
    defer gpa.free(home);
    var dir = try tmp.dir.openDir(".codex", .{});
    defer dir.close();
    try fake_daemon.install(dir, fake_daemon.succeed);
    const result = try runCliWithIsolatedHomeAndCodexHome(gpa, project_root, root, home, &.{ "switch", "missing", "--json" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try expectFailure(result);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("account_not_found", parsed.value.object.get("error").?.object.get("code").?.string);
    try std.testing.expectError(error.FileNotFound, dir.openFile("lifecycle-calls", .{}));
}

fn makeUsageSnapshot(primary_used_percent: f64, secondary_used_percent: f64) registry.RateLimitSnapshot {
    return .{
        .primary = .{
            .used_percent = primary_used_percent,
            .window_minutes = 300,
            .resets_at = future_primary_reset_at,
        },
        .secondary = .{
            .used_percent = secondary_used_percent,
            .window_minutes = 10080,
            .resets_at = future_secondary_reset_at,
        },
        .credits = null,
        .plan_type = .pro,
    };
}

fn setStoredUsageSnapshotForAccount(
    allocator: std.mem.Allocator,
    home_root: []const u8,
    email: []const u8,
    snapshot: registry.RateLimitSnapshot,
    last_usage_at: i64,
    active_account_activated_at_ms: i64,
) !void {
    const codex_home = try codexHomeAlloc(allocator, home_root);
    defer allocator.free(codex_home);

    var reg = try registry.loadRegistry(allocator, codex_home);
    defer reg.deinit(allocator);

    const account_key = try fixtures.accountKeyForEmailAlloc(allocator, email);
    defer allocator.free(account_key);
    registry.updateUsage(allocator, &reg, account_key, snapshot);
    const idx = registry.findAccountIndexByAccountKey(&reg, account_key) orelse return error.TestExpectedEqual;
    reg.accounts.items[idx].last_usage_at = last_usage_at;
    reg.active_account_activated_at_ms = active_account_activated_at_ms;
    try registry.saveRegistry(allocator, codex_home, &reg);
}

fn writeLocalRolloutUsage(
    dir: fs.Dir,
    rel_path: []const u8,
    primary_used_percent: f64,
    secondary_used_percent: f64,
) !void {
    const contents = try std.testing.allocator.print(
        "{{\"timestamp\":\"2025-01-01T00:00:00Z\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"token_count\",\"rate_limits\":{{\"primary\":{{\"used_percent\":{d:.1},\"window_minutes\":300,\"resets_at\":{d}}},\"secondary\":{{\"used_percent\":{d:.1},\"window_minutes\":10080,\"resets_at\":{d}}},\"plan_type\":\"pro\"}}}}}}\n",
        .{
            primary_used_percent,
            future_primary_reset_at,
            secondary_used_percent,
            future_secondary_reset_at,
        },
    );
    defer std.testing.allocator.free(contents);
    try dir.writeFile(.{ .sub_path = rel_path, .data = contents });
}

fn appendCustomAccount(
    allocator: std.mem.Allocator,
    reg: *registry.Registry,
    record_key: []const u8,
    email: []const u8,
    alias: []const u8,
    plan: registry.PlanType,
) !void {
    const sep = std.mem.findLast(u8, record_key, "::") orelse return error.InvalidRecordKey;
    const chatgpt_user_id = record_key[0..sep];
    const chatgpt_account_id = record_key[sep + 2 ..];
    try reg.accounts.append(allocator, .{
        .account_key = try allocator.dupe(u8, record_key),
        .chatgpt_account_id = try allocator.dupe(u8, chatgpt_account_id),
        .chatgpt_user_id = try allocator.dupe(u8, chatgpt_user_id),
        .email = try allocator.dupe(u8, email),
        .alias = try allocator.dupe(u8, alias),
        .account_name = null,
        .plan = plan,
        .auth_mode = .chatgpt,
        .created_at = std.Io.Timestamp.now(app_runtime.io(), .real).toSeconds(),
        .last_used_at = null,
        .last_usage = null,
        .last_usage_at = null,
        .last_local_rollout = null,
    });
}

test "Scenario: Given device auth login when running login then it forwards the flag and imports the current account" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    try tmp.dir.makePath("fake-bin");

    const expected_email = "device-auth@example.com";
    const fake_auth = try fixtures.authJsonWithEmailPlan(gpa, expected_email, "plus");
    defer gpa.free(fake_auth);
    try tmp.dir.writeFile(.{ .sub_path = "fake-auth.json", .data = fake_auth });
    try writeSuccessfulFakeCodex(tmp.dir);

    const fake_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-bin" });
    defer gpa.free(fake_bin_path);
    const path_override = try prependPathEntryAlloc(gpa, fake_bin_path);
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "login", "--device-auth" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    const argv_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-codex-argv.txt" });
    defer gpa.free(argv_path);
    const argv_data = try fixtures.readFileAlloc(gpa, argv_path);
    defer gpa.free(argv_data);
    try std.testing.expect(std.mem.find(u8, argv_data, "login --device-auth") != null);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const fake_codex_home_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-codex-home.txt" });
    defer gpa.free(fake_codex_home_path);
    const fake_codex_home_data = try fixtures.readFileAlloc(gpa, fake_codex_home_path);
    defer gpa.free(fake_codex_home_data);
    const fake_codex_home = std.mem.trim(u8, fake_codex_home_data, " \r\n");
    try std.testing.expect(!std.mem.eql(u8, fake_codex_home, codex_home));
    try std.testing.expect(std.mem.find(u8, fake_codex_home, "login-") != null);
    try std.testing.expectError(error.FileNotFound, fs.cwd().access(fake_codex_home, .{}));

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].email, expected_email));

    const expected_account_key = try fixtures.accountKeyForEmailAlloc(gpa, expected_email);
    defer gpa.free(expected_account_key);
    try std.testing.expect(std.mem.eql(u8, loaded.active_account_key.?, expected_account_key));

    const snapshot_path = try registry.accountAuthPath(gpa, codex_home, expected_account_key);
    defer gpa.free(snapshot_path);
    const snapshot_data = try fixtures.readFileAlloc(gpa, snapshot_path);
    defer gpa.free(snapshot_data);
    try std.testing.expectEqualStrings(fake_auth, snapshot_data);

    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);
    const active_auth = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(active_auth);
    try std.testing.expectEqualStrings(fake_auth, active_auth);
}

test "Scenario: Given strict codex login when running login then scratch CODEX_HOME exists before launch" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    try tmp.dir.makePath("fake-bin");

    const expected_email = "strict-login@example.com";
    const fake_auth = try fixtures.authJsonWithEmailPlan(gpa, expected_email, "plus");
    defer gpa.free(fake_auth);
    try tmp.dir.writeFile(.{ .sub_path = "fake-auth.json", .data = fake_auth });
    try writeStrictExistingCodexHomeFakeCodex(tmp.dir);

    const fake_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-bin" });
    defer gpa.free(fake_bin_path);
    const path_override = try prependPathEntryAlloc(gpa, fake_bin_path);
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "login", "--device-auth" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const fake_codex_home_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-codex-home.txt" });
    defer gpa.free(fake_codex_home_path);
    const fake_codex_home_data = try fixtures.readFileAlloc(gpa, fake_codex_home_path);
    defer gpa.free(fake_codex_home_data);
    const fake_codex_home = std.mem.trim(u8, fake_codex_home_data, " \r\n");
    try std.testing.expect(!std.mem.eql(u8, fake_codex_home, codex_home));
    try std.testing.expect(std.mem.find(u8, fake_codex_home, "login-") != null);
    try std.testing.expectError(error.FileNotFound, fs.cwd().access(fake_codex_home, .{}));

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].email, expected_email));
}

test "Scenario: Given npm-style Windows codex wrappers when running login then the bare script is ignored and codex.cmd is launched" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    try tmp.dir.makePath("fake-bin");

    const expected_email = "windows-cmd@example.com";
    const fake_auth = try fixtures.authJsonWithEmailPlan(gpa, expected_email, "plus");
    defer gpa.free(fake_auth);
    try tmp.dir.writeFile(.{ .sub_path = "fake-auth.json", .data = fake_auth });
    try writeBrokenBareWindowsCodex(tmp.dir);
    try writeStrictExistingCodexHomeFakeCodex(tmp.dir);

    const fake_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-bin" });
    defer gpa.free(fake_bin_path);
    const path_override = try prependPathEntryAlloc(gpa, fake_bin_path);
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "login", "--device-auth" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);

    const launcher_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-codex-launcher.txt" });
    defer gpa.free(launcher_path);
    const launcher_data = try fixtures.readFileAlloc(gpa, launcher_path);
    defer gpa.free(launcher_data);
    try std.testing.expectEqualStrings("cmd", std.mem.trim(u8, launcher_data, " \r\n"));
}

test "Scenario: Given only a Windows batch codex wrapper when running login then codex.bat is launched" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    try tmp.dir.makePath("fake-bin");

    const expected_email = "windows-bat@example.com";
    const fake_auth = try fixtures.authJsonWithEmailPlan(gpa, expected_email, "plus");
    defer gpa.free(fake_auth);
    try tmp.dir.writeFile(.{ .sub_path = "fake-auth.json", .data = fake_auth });
    try writeBrokenBareWindowsCodex(tmp.dir);
    try writeStrictExistingCodexHomeFakeCodexBatch(tmp.dir);

    const fake_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-bin" });
    defer gpa.free(fake_bin_path);
    const path_override = try prependPathEntryAlloc(gpa, fake_bin_path);
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "login", "--device-auth" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);

    const launcher_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-codex-launcher.txt" });
    defer gpa.free(launcher_path);
    const launcher_data = try fixtures.readFileAlloc(gpa, launcher_path);
    defer gpa.free(launcher_data);
    try std.testing.expectEqualStrings("bat", std.mem.trim(u8, launcher_data, " \r\n"));
}

test "Scenario: Given only a PowerShell Windows codex wrapper when running login then codex.ps1 is launched" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    try tmp.dir.makePath("fake-bin");

    const expected_email = "windows-ps1@example.com";
    const fake_auth = try fixtures.authJsonWithEmailPlan(gpa, expected_email, "plus");
    defer gpa.free(fake_auth);
    try tmp.dir.writeFile(.{ .sub_path = "fake-auth.json", .data = fake_auth });
    try writeBrokenBareWindowsCodex(tmp.dir);
    try writeSuccessfulFakeCodexPowerShell(tmp.dir);

    const fake_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-bin" });
    defer gpa.free(fake_bin_path);
    const path_override = try prependPathEntryAlloc(gpa, fake_bin_path);
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "login", "--device-auth" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);

    const launcher_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-codex-launcher.txt" });
    defer gpa.free(launcher_path);
    const launcher_data = try fixtures.readFileAlloc(gpa, launcher_path);
    defer gpa.free(launcher_data);
    try std.testing.expectEqualStrings("ps1", std.mem.trim(u8, launcher_data, " \r\n"));
}

test "Scenario: Given a winget-style Windows codex launcher when running login then codex.exe is launched" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    try tmp.dir.makePath("fake-bin");

    const expected_email = "windows-exe@example.com";
    const fake_auth = try fixtures.authJsonWithEmailPlan(gpa, expected_email, "plus");
    defer gpa.free(fake_auth);
    try tmp.dir.writeFile(.{ .sub_path = "fake-auth.json", .data = fake_auth });
    try writeSuccessfulFakeCodexExe(gpa, tmp.dir, project_root);

    const fake_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-bin" });
    defer gpa.free(fake_bin_path);
    const path_override = try prependPathEntryAlloc(gpa, fake_bin_path);
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "login", "--device-auth" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);

    const launcher_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-codex-launcher.txt" });
    defer gpa.free(launcher_path);
    const launcher_data = try fixtures.readFileAlloc(gpa, launcher_path);
    defer gpa.free(launcher_data);
    try std.testing.expectEqualStrings("exe", std.mem.trim(u8, launcher_data, " \r\n"));
}

test "Scenario: Given an earlier PowerShell launcher and a later exe launcher when running login then ps1 stays a global fallback" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    try tmp.dir.makePath("ps1-bin");
    try tmp.dir.makePath("exe-bin");

    const expected_email = "windows-ps1-first@example.com";
    const fake_auth = try fixtures.authJsonWithEmailPlan(gpa, expected_email, "plus");
    defer gpa.free(fake_auth);
    try tmp.dir.writeFile(.{ .sub_path = "fake-auth.json", .data = fake_auth });
    try tmp.dir.writeFile(.{ .sub_path = "ps1-bin/codex", .data = "#!/bin/sh\nexit 99\n" });

    try writeSuccessfulFakeCodexPowerShellAt(tmp.dir, "ps1-bin/codex.ps1");
    try writeSuccessfulFakeCodexExeAt(gpa, tmp.dir, project_root, "exe-bin/codex.exe");

    const ps1_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "ps1-bin" });
    defer gpa.free(ps1_bin_path);
    const exe_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "exe-bin" });
    defer gpa.free(exe_bin_path);
    const exe_then_inherited_path = try prependPathEntryAlloc(gpa, exe_bin_path);
    defer gpa.free(exe_then_inherited_path);
    const path_override = try gpa.print("{s}{c}{s}", .{
        ps1_bin_path,
        fs.path.delimiter,
        exe_then_inherited_path,
    });
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "login", "--device-auth" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);

    const launcher_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-codex-launcher.txt" });
    defer gpa.free(launcher_path);
    const launcher_data = try fixtures.readFileAlloc(gpa, launcher_path);
    defer gpa.free(launcher_data);
    try std.testing.expectEqualStrings("exe", std.mem.trim(u8, launcher_data, " \r\n"));
}

test "Scenario: Given refreshed active auth before login when running login then old account snapshot is synced first" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex/accounts");
    try tmp.dir.makePath("fake-bin");

    const old_email = "old-active@example.com";
    const stale_old_auth = try fixtures.authJsonWithEmailPlan(gpa, old_email, "plus");
    defer gpa.free(stale_old_auth);
    const fresh_old_auth = try std.mem.replaceOwned(u8, gpa, stale_old_auth, "access-old-active@example.com", "fresh-old-active-token");
    defer gpa.free(fresh_old_auth);

    const old_key = try fixtures.accountKeyForEmailAlloc(gpa, old_email);
    defer gpa.free(old_key);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const old_snapshot_path = try registry.accountAuthPath(gpa, codex_home, old_key);
    defer gpa.free(old_snapshot_path);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = fresh_old_auth });
    try fs.cwd().writeFile(.{ .sub_path = old_snapshot_path, .data = stale_old_auth });

    var reg = fixtures.makeEmptyRegistry();
    defer reg.deinit(gpa);
    try fixtures.appendAccount(gpa, &reg, old_email, "old", .plus);
    reg.active_account_key = try gpa.dupe(u8, old_key);
    reg.active_account_activated_at_ms = std.Io.Timestamp.now(app_runtime.io(), .real).toMilliseconds();
    try registry.saveRegistry(gpa, codex_home, &reg);

    const new_email = "new-login@example.com";
    const new_auth = try fixtures.authJsonWithEmailPlan(gpa, new_email, "team");
    defer gpa.free(new_auth);
    try tmp.dir.writeFile(.{ .sub_path = "fake-auth.json", .data = new_auth });
    try writeSuccessfulFakeCodex(tmp.dir);

    const fake_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-bin" });
    defer gpa.free(fake_bin_path);
    const path_override = try prependPathEntryAlloc(gpa, fake_bin_path);
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "login", "--device-auth" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);

    const synced_old_snapshot = try fixtures.readFileAlloc(gpa, old_snapshot_path);
    defer gpa.free(synced_old_snapshot);
    try std.testing.expectEqualStrings(fresh_old_auth, synced_old_snapshot);
}

test "Scenario: Given CODEX_HOME override when running login then it stores auth state under the override root" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath("custom-codex");
    try tmp.dir.makePath("fake-bin");

    const custom_codex_home = try tmp.dir.realpathAlloc(gpa, "custom-codex");
    defer gpa.free(custom_codex_home);

    const expected_email = "override@example.com";
    const fake_auth = try fixtures.authJsonWithEmailPlan(gpa, expected_email, "plus");
    defer gpa.free(fake_auth);
    try tmp.dir.writeFile(.{ .sub_path = "fake-auth.json", .data = fake_auth });
    try writeSuccessfulFakeCodex(tmp.dir);

    const fake_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-bin" });
    defer gpa.free(fake_bin_path);
    const path_override = try prependPathEntryAlloc(gpa, fake_bin_path);
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndCodexHomeAndPath(
        gpa,
        project_root,
        home_root,
        custom_codex_home,
        path_override,
        &[_][]const u8{ "login", "--device-auth" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);

    const custom_auth_path = try registry.activeAuthPath(gpa, custom_codex_home);
    defer gpa.free(custom_auth_path);
    try fs.cwd().access(custom_auth_path, .{});

    const fake_codex_home_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-codex-home.txt" });
    defer gpa.free(fake_codex_home_path);
    const fake_codex_home_data = try fixtures.readFileAlloc(gpa, fake_codex_home_path);
    defer gpa.free(fake_codex_home_data);
    const fake_codex_home = std.mem.trim(u8, fake_codex_home_data, " \r\n");
    try std.testing.expect(!std.mem.eql(u8, fake_codex_home, custom_codex_home));
    try std.testing.expect(std.mem.find(u8, fake_codex_home, "login-") != null);

    const default_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(default_auth_path);
    try std.testing.expectError(error.FileNotFound, fs.cwd().access(default_auth_path, .{}));

    var loaded = try registry.loadRegistry(gpa, custom_codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].email, expected_email));
}

test "Scenario: Given failed device auth login with existing auth json when running login then it forwards the flag and does not mutate the registry" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    try tmp.dir.makePath("fake-bin");

    const existing_auth = try fixtures.authJsonWithEmailPlan(gpa, "existing@example.com", "plus");
    defer gpa.free(existing_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = existing_auth });
    try writeFailingFakeCodex(tmp.dir, 9);

    const fake_bin_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-bin" });
    defer gpa.free(fake_bin_path);
    const path_override = try prependPathEntryAlloc(gpa, fake_bin_path);
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "login", "--device-auth" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    const argv_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "fake-codex-argv.txt" });
    defer gpa.free(argv_path);
    const argv_data = try fixtures.readFileAlloc(gpa, argv_path);
    defer gpa.free(argv_data);
    try std.testing.expect(std.mem.find(u8, argv_data, "login --device-auth") != null);

    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(".codex/accounts/registry.json", .{}));

    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);
    const active_auth = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(active_auth);
    try std.testing.expectEqualStrings(existing_auth, active_auth);
}

// This simulates first-time use on v0.2 when ~/.codex/auth.json already exists
// but ~/.codex/accounts has not been created yet.
test "Scenario: Given first-time use on v0.2 with an existing auth.json and no accounts directory when list runs then cli auto-imports and stays usable" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    try writeFailingFakeCurl(gpa, tmp.dir, project_root);
    const fake_curl_dir = try tmp.dir.realpathAlloc(gpa, "fake-curl-bin");
    defer gpa.free(fake_curl_dir);
    const path_override = try prependPathEntryAlloc(gpa, fake_curl_dir);
    defer gpa.free(path_override);

    const email = "fresh@example.com";
    const auth_json = try fixtures.authJsonWithEmailPlan(gpa, email, "plus");
    defer gpa.free(auth_json);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = auth_json });

    const result = try runCliWithIsolatedHomeAndPath(gpa, project_root, home_root, path_override, &[_][]const u8{"list"});
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, email) != null);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].email, email));

    const expected_account_id = try fixtures.accountKeyForEmailAlloc(gpa, email);
    defer gpa.free(expected_account_id);
    try std.testing.expect(std.mem.eql(u8, loaded.active_account_key.?, expected_account_id));

    const snapshot_path = try registry.accountAuthPath(gpa, codex_home, expected_account_id);
    defer gpa.free(snapshot_path);
    const snapshot_data = try fixtures.readFileAlloc(gpa, snapshot_path);
    defer gpa.free(snapshot_data);

    const auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(auth_path);
    const active_data = try fixtures.readFileAlloc(gpa, auth_path);
    defer gpa.free(active_data);
    try std.testing.expect(std.mem.eql(u8, snapshot_data, active_data));
}

// This simulates a real v0.1.x -> v0.2 upgrade:
// the old email-keyed registry and snapshot exist under ~/.codex/accounts before the new binary runs.
test "Scenario: Given upgrade from v0.1.x to v0.2 with legacy accounts data when list runs then cli migrates registry and keeps account usable" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex/accounts");
    try writeFailingFakeCurl(gpa, tmp.dir, project_root);
    const fake_curl_dir = try tmp.dir.realpathAlloc(gpa, "fake-curl-bin");
    defer gpa.free(fake_curl_dir);
    const path_override = try prependPathEntryAlloc(gpa, fake_curl_dir);
    defer gpa.free(path_override);

    const email = "legacy@example.com";
    const auth_json = try fixtures.authJsonWithEmailPlan(gpa, email, "team");
    defer gpa.free(auth_json);

    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = auth_json });

    const legacy_name = try legacySnapshotNameForEmail(gpa, email);
    defer gpa.free(legacy_name);
    const legacy_rel = try fs.path.join(gpa, &[_][]const u8{ ".codex", "accounts", legacy_name });
    defer gpa.free(legacy_rel);
    try tmp.dir.writeFile(.{ .sub_path = legacy_rel, .data = auth_json });

    try tmp.dir.writeFile(.{
        .sub_path = ".codex/accounts/registry.json",
        .data =
        \\{
        \\  "version": 2,
        \\  "active_email": "legacy@example.com",
        \\  "accounts": [
        \\    {
        \\      "email": "legacy@example.com",
        \\      "alias": "legacy",
        \\      "plan": "team",
        \\      "auth_mode": "chatgpt",
        \\      "created_at": 1,
        \\      "last_used_at": 2,
        \\      "last_usage_at": 3
        \\    }
        \\  ]
        \\}
        ,
    });

    const result = try runCliWithIsolatedHomeAndPath(gpa, project_root, home_root, path_override, &[_][]const u8{"list"});
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(
        std.mem.find(u8, result.stdout, email) != null or
            std.mem.find(u8, result.stdout, "legacy") != null,
    );

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(u32, registry.current_schema_version), loaded.schema_version);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key != null);

    const expected_account_id = try fixtures.accountKeyForEmailAlloc(gpa, email);
    defer gpa.free(expected_account_id);
    try std.testing.expect(std.mem.eql(u8, loaded.active_account_key.?, expected_account_id));
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].account_key, expected_account_id));

    const migrated_path = try registry.accountAuthPath(gpa, codex_home, expected_account_id);
    defer gpa.free(migrated_path);
    var migrated = try fs.cwd().openFile(migrated_path, .{});
    migrated.close();
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(legacy_rel, .{}));
}

test "Scenario: Given repeated single-file import when running import then first import reports imported and second reports updated" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath("imports");

    const rel_path = "imports/token_ryan.taylor.alpha@email.com.json";
    const auth_json = try fixtures.authJsonWithEmailPlan(gpa, "ryan.taylor.alpha@email.com", "plus");
    defer gpa.free(auth_json);
    try tmp.dir.writeFile(.{ .sub_path = rel_path, .data = auth_json });

    const import_path = try fs.path.join(gpa, &[_][]const u8{ home_root, rel_path });
    defer gpa.free(import_path);

    const first = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", import_path });
    defer gpa.free(first.stdout);
    defer gpa.free(first.stderr);
    try expectSuccess(first);
    try std.testing.expectEqualStrings("  imported  token_ryan.taylor.alpha@email.com.json\n", first.stdout);
    try std.testing.expectEqualStrings("", first.stderr);

    const second = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", import_path });
    defer gpa.free(second.stdout);
    defer gpa.free(second.stderr);
    try expectSuccess(second);
    try std.testing.expectEqualStrings("  updated   token_ryan.taylor.alpha@email.com.json\n", second.stdout);
    try std.testing.expectEqualStrings("", second.stderr);
}

test "Scenario: Given API key import when listing with api refresh then stale snapshots do not render MissingAuth" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath("imports");
    try writeApiKeyFlowFakeCurl(gpa, tmp.dir, project_root);

    const fake_curl_dir = try tmp.dir.realpathAlloc(gpa, "fake-curl-bin");
    defer gpa.free(fake_curl_dir);
    const path_override = try prependPathEntryAlloc(gpa, fake_curl_dir);
    defer gpa.free(path_override);

    const api_key = "sk-e2e-api-key-flow";
    try tmp.dir.writeFile(.{
        .sub_path = "imports/api-key.json",
        .data = "{\"OPENAI_API_KEY\":\"sk-e2e-api-key-flow\"}",
    });
    const import_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "imports", "api-key.json" });
    defer gpa.free(import_path);

    const import_result = try runCliWithIsolatedHomeAndPathAndApiKeyCurl(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "import", import_path },
    );
    defer gpa.free(import_result.stdout);
    defer gpa.free(import_result.stderr);

    logRunResultIfFailed("api key import", import_result);
    try expectSuccess(import_result);
    try std.testing.expect(std.mem.find(u8, import_result.stdout, "imported") != null);
    try std.testing.expect(std.mem.find(u8, import_result.stdout, "api-key") != null);
    try std.testing.expectEqualStrings("", import_result.stderr);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expectEqual(registry.AuthMode.apikey, loaded.accounts.items[0].auth_mode.?);
    try std.testing.expectEqualStrings("apikey-flow@example.com", loaded.accounts.items[0].email);
    const api_account_key = try gpa.dupe(u8, loaded.accounts.items[0].account_key);
    defer gpa.free(api_account_key);

    const api_snapshot_path = try registry.accountAuthPath(gpa, codex_home, api_account_key);
    defer gpa.free(api_snapshot_path);
    const api_snapshot = try fixtures.readFileAlloc(gpa, api_snapshot_path);
    defer gpa.free(api_snapshot);
    try std.testing.expect(std.mem.find(u8, api_snapshot, api_key) != null);

    const registry_path = try fs.path.join(gpa, &[_][]const u8{ codex_home, "accounts", "registry.json" });
    defer gpa.free(registry_path);
    const registry_data = try fixtures.readFileAlloc(gpa, registry_path);
    defer gpa.free(registry_data);
    try std.testing.expect(std.mem.find(u8, registry_data, api_key) == null);

    registry.updateUsage(gpa, &loaded, api_account_key, makeUsageSnapshot(88, 66));
    const api_idx = registry.findAccountIndexByAccountKey(&loaded, api_account_key) orelse return error.TestExpectedEqual;
    loaded.accounts.items[api_idx].last_usage_at = 1;

    const chatgpt_email = "chatgpt-flow@example.com";
    try fixtures.appendAccount(gpa, &loaded, chatgpt_email, "chatgpt", .plus);
    const chatgpt_key = try fixtures.accountKeyForEmailAlloc(gpa, chatgpt_email);
    defer gpa.free(chatgpt_key);
    const chatgpt_snapshot_path = try registry.accountAuthPath(gpa, codex_home, chatgpt_key);
    defer gpa.free(chatgpt_snapshot_path);
    const chatgpt_auth = try fixtures.authJsonWithEmailPlan(gpa, chatgpt_email, "plus");
    defer gpa.free(chatgpt_auth);
    try registry.ensureAccountsDir(gpa, codex_home);
    try fs.cwd().writeFile(.{ .sub_path = chatgpt_snapshot_path, .data = chatgpt_auth });
    try registry.saveRegistry(gpa, codex_home, &loaded);

    const first_list = try runCliWithIsolatedHomeAndPathAndApiKeyCurl(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "list", "--api" },
    );
    defer gpa.free(first_list.stdout);
    defer gpa.free(first_list.stderr);

    logRunResultIfFailed("api key list before stale snapshot", first_list);
    try expectSuccess(first_list);
    try std.testing.expect(std.mem.find(u8, first_list.stdout, "apikey-flow@example.com") != null);
    try std.testing.expect(std.mem.find(u8, first_list.stdout, "chatgpt-flow@example.com") != null);
    try std.testing.expect(std.mem.find(u8, first_list.stdout, "API_KEY") != null);
    try std.testing.expect(std.mem.find(u8, first_list.stdout, "MissingAuth") == null);
    try std.testing.expectEqualStrings("", first_list.stderr);

    var refreshed = try registry.loadRegistry(gpa, codex_home);
    defer refreshed.deinit(gpa);
    const refreshed_api_idx = registry.findAccountIndexByAccountKey(&refreshed, api_account_key) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(f64, 88), refreshed.accounts.items[refreshed_api_idx].last_usage.?.primary.?.used_percent);
    try std.testing.expectEqual(@as(f64, 66), refreshed.accounts.items[refreshed_api_idx].last_usage.?.secondary.?.used_percent);
    const chatgpt_idx = registry.findAccountIndexByAccountKey(&refreshed, chatgpt_key) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(f64, 12), refreshed.accounts.items[chatgpt_idx].last_usage.?.primary.?.used_percent);
    try std.testing.expectEqual(@as(f64, 34), refreshed.accounts.items[chatgpt_idx].last_usage.?.secondary.?.used_percent);

    try fs.cwd().writeFile(.{ .sub_path = api_snapshot_path, .data = "{}" });

    const second_list = try runCliWithIsolatedHomeAndPathAndApiKeyCurl(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "list", "--api" },
    );
    defer gpa.free(second_list.stdout);
    defer gpa.free(second_list.stderr);

    logRunResultIfFailed("api key list after stale snapshot", second_list);
    try expectSuccess(second_list);
    try std.testing.expect(std.mem.find(u8, second_list.stdout, "apikey-flow@example.com") != null);
    try std.testing.expect(std.mem.find(u8, second_list.stdout, "API_KEY") != null);
    try std.testing.expect(std.mem.find(u8, second_list.stdout, "MissingAuth") == null);
    try std.testing.expectEqualStrings("", second_list.stderr);

    var refreshed_again = try registry.loadRegistry(gpa, codex_home);
    defer refreshed_again.deinit(gpa);
    const refreshed_again_api_idx = registry.findAccountIndexByAccountKey(&refreshed_again, api_account_key) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(f64, 88), refreshed_again.accounts.items[refreshed_again_api_idx].last_usage.?.primary.?.used_percent);
    try std.testing.expectEqual(@as(f64, 66), refreshed_again.accounts.items[refreshed_again_api_idx].last_usage.?.secondary.?.used_percent);
}

test "Scenario: Given single-file import missing email when running import then it exits non-zero after reporting the skipped file" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath("imports");

    const rel_path = "imports/token_bob.wilson.alpha@email.com.json";
    const auth_json = try fixtures.authJsonWithoutEmail(gpa);
    defer gpa.free(auth_json);
    try tmp.dir.writeFile(.{ .sub_path = rel_path, .data = auth_json });

    const import_path = try fs.path.join(gpa, &[_][]const u8{ home_root, rel_path });
    defer gpa.free(import_path);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", import_path });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("Import Summary: 0 imported, 1 skipped\n", result.stdout);
    const expected_stderr = try gpa.print(
        "  skipped   token_bob.wilson.alpha@email.com.json: MissingEmail\n",
        .{},
    );
    defer gpa.free(expected_stderr);
    try std.testing.expect(std.mem.find(u8, result.stderr, expected_stderr) != null);
}

test "Scenario: Given purge with no recoverable active auth when running import then it activates the first rebuilt account and backs up auth json" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex/accounts");

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const zed_auth = try fixtures.authJsonWithEmailPlan(gpa, "zed@example.com", "team");
    defer gpa.free(zed_auth);
    const zed_key = try fixtures.accountKeyForEmailAlloc(gpa, "zed@example.com");
    defer gpa.free(zed_key);
    const zed_snapshot_path = try registry.accountAuthPath(gpa, codex_home, zed_key);
    defer gpa.free(zed_snapshot_path);
    try fs.cwd().writeFile(.{ .sub_path = zed_snapshot_path, .data = zed_auth });

    const alpha_auth = try fixtures.authJsonWithEmailPlan(gpa, "alpha@example.com", "plus");
    defer gpa.free(alpha_auth);
    const alpha_key = try fixtures.accountKeyForEmailAlloc(gpa, "alpha@example.com");
    defer gpa.free(alpha_key);
    const alpha_snapshot_path = try registry.accountAuthPath(gpa, codex_home, alpha_key);
    defer gpa.free(alpha_snapshot_path);
    try fs.cwd().writeFile(.{ .sub_path = alpha_snapshot_path, .data = alpha_auth });

    const stale_auth = "{\"broken\":true}";
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = stale_auth });

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", "--purge" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Import Summary: 2 imported, 0 updated, 0 skipped (total 2 files)\n") != null);
    try std.testing.expectEqualStrings("", result.stderr);

    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);
    const active_auth = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(active_auth);
    try std.testing.expectEqualStrings(alpha_auth, active_auth);

    try std.testing.expectEqual(@as(usize, 1), try countAuthBackups(tmp.dir, ".codex/accounts"));

    var backup_name: ?[]u8 = null;
    defer if (backup_name) |name| gpa.free(name);

    var accounts = try tmp.dir.openDir(".codex/accounts", .{ .iterate = true });
    defer accounts.close();
    var it = accounts.iterate();
    while (try it.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, "auth.json.bak.")) continue;
        backup_name = try gpa.dupe(u8, entry.name);
        break;
    }
    try std.testing.expect(backup_name != null);

    const backup_rel = try fs.path.join(gpa, &[_][]const u8{ ".codex", "accounts", backup_name.? });
    defer gpa.free(backup_rel);
    var backup_file = try tmp.dir.openFile(backup_rel, .{});
    defer backup_file.close();
    const backup_contents = try backup_file.readToEndAlloc(gpa, 10 * 1024 * 1024);
    defer gpa.free(backup_contents);
    try std.testing.expectEqualStrings(stale_auth, backup_contents);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(std.mem.eql(u8, loaded.active_account_key.?, alpha_key));
}

test "Scenario: Given directory import with new updated and invalid files when running import then stdout and stderr split the report" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath("imports");

    const existing_rel = "imports/token_jane.smith.alpha@email.com.json";
    const existing_auth = try fixtures.authJsonWithEmailPlan(gpa, "jane.smith.alpha@email.com", "team");
    defer gpa.free(existing_auth);
    try tmp.dir.writeFile(.{ .sub_path = existing_rel, .data = existing_auth });

    const existing_path = try fs.path.join(gpa, &[_][]const u8{ home_root, existing_rel });
    defer gpa.free(existing_path);

    const seed_result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", existing_path });
    defer gpa.free(seed_result.stdout);
    defer gpa.free(seed_result.stderr);
    try expectSuccess(seed_result);

    const ryan_auth = try fixtures.authJsonWithEmailPlan(gpa, "ryan.taylor.alpha@email.com", "plus");
    defer gpa.free(ryan_auth);
    try tmp.dir.writeFile(.{ .sub_path = "imports/token_ryan.taylor.alpha@email.com.json", .data = ryan_auth });

    const john_auth = try fixtures.authJsonWithEmailPlan(gpa, "john.doe.alpha@email.com", "pro");
    defer gpa.free(john_auth);
    try tmp.dir.writeFile(.{ .sub_path = "imports/token_john.doe.alpha@email.com.json", .data = john_auth });

    const extra_auth = try fixtures.authJsonWithEmailPlan(gpa, "mike.roe.alpha@email.com", "business");
    defer gpa.free(extra_auth);
    try tmp.dir.writeFile(.{ .sub_path = "imports/token_mike.roe.alpha@email.com.json", .data = extra_auth });

    const missing_email = try fixtures.authJsonWithoutEmail(gpa);
    defer gpa.free(missing_email);
    try tmp.dir.writeFile(.{ .sub_path = "imports/token_bob.wilson.alpha@email.com.json", .data = missing_email });

    const missing_user_id =
        "{\"tokens\":{\"access_token\":\"access-missing-user\",\"account_id\":\"67000000-0000-4000-8000-000000000001\",\"id_token\":\"eyJhbGciOiJub25lIiwidHlwIjoiSldUIn0.eyJlbWFpbCI6ImFsaWNlLmJyb3duLmFscGhhQGVtYWlsLmNvbSIsImh0dHBzOi8vYXBpLm9wZW5haS5jb20vYXV0aCI6eyJjaGF0Z3B0X2FjY291bnRfaWQiOiI2NzAwMDAwMC0wMDAwLTQwMDAtODAwMC0wMDAwMDAwMDAwMDEiLCJjaGF0Z3B0X3BsYW5fdHlwZSI6InBybyJ9fQ.sig\"}}";
    try tmp.dir.writeFile(.{ .sub_path = "imports/token_alice.brown.alpha@email.com.json", .data = missing_user_id });

    try tmp.dir.writeFile(.{ .sub_path = "imports/token_invalid.json", .data = "{not-json}" });

    const imports_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "imports" });
    defer gpa.free(imports_path);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", imports_path });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    const expected_stdout = try gpa.print(
        "Scanning {s}...\n" ++
            "  updated   token_jane.smith.alpha@email.com.json\n" ++
            "  imported  token_john.doe.alpha@email.com.json\n" ++
            "  imported  token_mike.roe.alpha@email.com.json\n" ++
            "  imported  token_ryan.taylor.alpha@email.com.json\n" ++
            "Import Summary: 3 imported, 1 updated, 3 skipped (total 7 files)\n",
        .{imports_path},
    );
    defer gpa.free(expected_stdout);
    try std.testing.expectEqualStrings(expected_stdout, result.stdout);
    const expected_stderr = try gpa.print(
        "  skipped   token_alice.brown.alpha@email.com.json: MissingChatgptUserId\n" ++
            "  skipped   token_bob.wilson.alpha@email.com.json: MissingEmail\n" ++
            "  skipped   token_invalid.json: InvalidJSON\n",
        .{},
    );
    defer gpa.free(expected_stderr);
    try std.testing.expectEqualStrings(expected_stderr, result.stderr);
}

test "Scenario: Given directory import with regular files and array files when running import then array items are grouped" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath("imports");

    const another_auth = try fixtures.authJsonWithEmailPlan(gpa, "another@example.com", "plus");
    defer gpa.free(another_auth);
    try tmp.dir.writeFile(.{ .sub_path = "imports/another_token_file.json", .data = another_auth });

    const one_auth = try fixtures.authJsonWithEmailPlan(gpa, "one@example.com", "team");
    defer gpa.free(one_auth);
    try tmp.dir.writeFile(.{ .sub_path = "imports/one_token_file.json", .data = one_auth });

    try tmp.dir.writeFile(.{ .sub_path = "imports/token_malformed.json", .data = "{not-json}" });

    const first_array_auth = try fixtures.authJsonWithEmailPlan(gpa, "erin.array@example.com", "plus");
    defer gpa.free(first_array_auth);
    const second_array_auth = try fixtures.authJsonWithEmailPlan(gpa, "frank.array@example.com", "team");
    defer gpa.free(second_array_auth);
    const array_auth = try gpa.print("[{s},{s}]", .{ first_array_auth, second_array_auth });
    defer gpa.free(array_auth);
    try tmp.dir.writeFile(.{ .sub_path = "imports/tokens_array.json", .data = array_auth });

    const mixed_valid_auth = try fixtures.authJsonWithEmailPlan(gpa, "grace.array@example.com", "pro");
    defer gpa.free(mixed_valid_auth);
    const mixed_invalid_auth = try fixtures.authJsonWithoutEmail(gpa);
    defer gpa.free(mixed_invalid_auth);
    const mixed_array_auth = try gpa.print("[{s},{s}]", .{ mixed_valid_auth, mixed_invalid_auth });
    defer gpa.free(mixed_array_auth);
    try tmp.dir.writeFile(.{ .sub_path = "imports/tokens_array_mixed.json", .data = mixed_array_auth });

    try tmp.dir.writeFile(.{ .sub_path = "imports/tokens_empty_array.json", .data = "[]" });

    const imports_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "imports" });
    defer gpa.free(imports_path);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", imports_path });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    const expected_stdout = try gpa.print(
        "Scanning {s}...\n" ++
            "  imported  another_token_file.json\n" ++
            "  imported  one_token_file.json\n" ++
            "tokens_array.json:\n" ++
            "  [1] imported  erin.array@example.com\n" ++
            "  [2] imported  frank.array@example.com\n" ++
            "tokens_array_mixed.json:\n" ++
            "  [1] imported  grace.array@example.com\n" ++
            "  [2] skipped   MissingEmail\n" ++
            "Import Summary: 5 imported, 0 updated, 2 skipped (total 6 files)\n",
        .{imports_path},
    );
    defer gpa.free(expected_stdout);
    try std.testing.expectEqualStrings(expected_stdout, result.stdout);
    try std.testing.expectEqualStrings(
        "  skipped   token_malformed.json: InvalidJSON\n",
        result.stderr,
    );
}

test "Scenario: Given directory import with an empty json file when running import then it is skipped as malformed and valid imports still persist" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath("imports");

    const valid_auth = try fixtures.authJsonWithEmailPlan(gpa, "still-imported@example.com", "plus");
    defer gpa.free(valid_auth);
    try tmp.dir.writeFile(.{ .sub_path = "imports/valid.json", .data = valid_auth });
    try tmp.dir.writeFile(.{ .sub_path = "imports/empty.json", .data = "" });

    const imports_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "imports" });
    defer gpa.free(imports_path);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", imports_path });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    const expected_stdout = try gpa.print(
        "Scanning {s}...\n" ++
            "  imported  valid.json\n" ++
            "Import Summary: 1 imported, 0 updated, 1 skipped (total 2 files)\n",
        .{imports_path},
    );
    defer gpa.free(expected_stdout);
    try std.testing.expectEqualStrings(expected_stdout, result.stdout);
    const expected_stderr = try gpa.print("  skipped   empty.json: InvalidJSON\n", .{});
    defer gpa.free(expected_stderr);
    try std.testing.expectEqualStrings(expected_stderr, result.stderr);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].email, "still-imported@example.com"));
}

test "Scenario: Given directory import with a broken symlink when running import then it skips that entry and still imports valid files" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath("imports");

    const valid_auth = try fixtures.authJsonWithEmailPlan(gpa, "symlink-survivor@example.com", "plus");
    defer gpa.free(valid_auth);
    try tmp.dir.writeFile(.{ .sub_path = "imports/valid.json", .data = valid_auth });
    try tmp.dir.symLink("missing.json", "imports/broken.json", .{});

    const imports_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "imports" });
    defer gpa.free(imports_path);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", imports_path });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    const expected_stdout = try gpa.print(
        "Scanning {s}...\n" ++
            "  imported  valid.json\n" ++
            "Import Summary: 1 imported, 0 updated, 1 skipped (total 2 files)\n",
        .{imports_path},
    );
    defer gpa.free(expected_stdout);
    try std.testing.expectEqualStrings(expected_stdout, result.stdout);
    const expected_stderr = try gpa.print("  skipped   broken.json: FileNotFound\n", .{});
    defer gpa.free(expected_stderr);
    try std.testing.expectEqualStrings(expected_stderr, result.stderr);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].email, "symlink-survivor@example.com"));
}

test "Scenario: Given cpa directory in default location when running import cpa then it imports from ~/.cli-proxy-api" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".cli-proxy-api");

    const first = try fixtures.cpaJsonWithEmailPlan(gpa, "default-cpa@example.com", "plus");
    defer gpa.free(first);
    const second = try fixtures.cpaJsonWithEmailPlan(gpa, "second-cpa@example.com", "team");
    defer gpa.free(second);
    const missing_refresh = try fixtures.cpaJsonWithoutRefreshToken(gpa, "skip-cpa@example.com", "pro");
    defer gpa.free(missing_refresh);
    try tmp.dir.writeFile(.{ .sub_path = ".cli-proxy-api/first.json", .data = first });
    try tmp.dir.writeFile(.{ .sub_path = ".cli-proxy-api/second.json", .data = second });
    try tmp.dir.writeFile(.{ .sub_path = ".cli-proxy-api/no-refresh.json", .data = missing_refresh });

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", "--cpa" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    const expected_stdout = try gpa.print(
        "Scanning ~/.cli-proxy-api...\n" ++
            "  imported  first.json\n" ++
            "  imported  no-refresh.json\n" ++
            "  imported  second.json\n" ++
            "Import Summary: 3 imported, 0 updated, 0 skipped (total 3 files)\n",
        .{},
    );
    defer gpa.free(expected_stdout);
    try std.testing.expectEqualStrings(expected_stdout, result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), loaded.accounts.items.len);
}

test "Scenario: Given missing default cpa directory when running import cpa then it fails" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", "--cpa" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
}

test "Scenario: Given cpa file import when running import cpa then it stores a standard auth snapshot" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath("imports");

    const cpa_json = try fixtures.cpaJsonWithEmailPlan(gpa, "single-file-cpa@example.com", "business");
    defer gpa.free(cpa_json);
    try tmp.dir.writeFile(.{ .sub_path = "imports/cpa.json", .data = cpa_json });

    const import_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "imports", "cpa.json" });
    defer gpa.free(import_path);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "import", "--cpa", import_path, "--alias", "personal" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("  imported  cpa.json\n", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const account_key = try fixtures.accountKeyForEmailAlloc(gpa, "single-file-cpa@example.com");
    defer gpa.free(account_key);
    const snapshot_path = try registry.accountAuthPath(gpa, codex_home, account_key);
    defer gpa.free(snapshot_path);
    const snapshot_data = try fixtures.readFileAlloc(gpa, snapshot_path);
    defer gpa.free(snapshot_data);
    try std.testing.expect(std.mem.find(u8, snapshot_data, "\"tokens\": {") != null);
    try std.testing.expect(std.mem.find(u8, snapshot_data, "\"refresh_token\": \"refresh-single-file-cpa@example.com\"") != null);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].alias, "personal"));
}

test "Scenario: Given default api usage when rendering help then skip-api note stays in stdout" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{});
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "codex-auth") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Usage API:") == null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Account API:") == null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "API-backed refresh is the default") != null);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "Scenario: Given switch query with a direct local match when running switch then it does not require api refresh executables" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const active_snapshot_path = try registry.accountAuthPath(gpa, codex_home, active_key);
    defer gpa.free(active_snapshot_path);
    const backup_snapshot_path = try registry.accountAuthPath(gpa, codex_home, backup_key);
    defer gpa.free(backup_snapshot_path);

    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "active@example.com", "team");
    defer gpa.free(active_auth);
    const backup_auth = try fixtures.authJsonWithEmailPlan(gpa, "backup@example.com", "plus");
    defer gpa.free(backup_auth);

    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = active_snapshot_path, .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = backup_snapshot_path, .data = backup_auth });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "switch", "backup@" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("Switched to backup(backup@example.com)\n", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    const auth_after = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(auth_after);
    try std.testing.expectEqualStrings(backup_auth, auth_after);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(loaded.previous_active_account_key != null);
    try std.testing.expect(std.mem.eql(u8, loaded.active_account_key.?, backup_key));
    try std.testing.expect(std.mem.eql(u8, loaded.previous_active_account_key.?, active_key));
}

test "Scenario: Given previous account exists when running top-level dash then it switches back and forth" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const active_snapshot_path = try registry.accountAuthPath(gpa, codex_home, active_key);
    defer gpa.free(active_snapshot_path);
    const backup_snapshot_path = try registry.accountAuthPath(gpa, codex_home, backup_key);
    defer gpa.free(backup_snapshot_path);

    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "active@example.com", "team");
    defer gpa.free(active_auth);
    const backup_auth = try fixtures.authJsonWithEmailPlan(gpa, "backup@example.com", "plus");
    defer gpa.free(backup_auth);

    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = active_snapshot_path, .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = backup_snapshot_path, .data = backup_auth });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const switch_result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "switch", "backup@" },
    );
    defer gpa.free(switch_result.stdout);
    defer gpa.free(switch_result.stderr);
    try expectSuccess(switch_result);

    const dash_result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{"-"},
    );
    defer gpa.free(dash_result.stdout);
    defer gpa.free(dash_result.stderr);
    try expectSuccess(dash_result);
    try std.testing.expectEqualStrings("Switched to active(active@example.com)\n", dash_result.stdout);
    try std.testing.expectEqualStrings("", dash_result.stderr);

    const auth_after_dash = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(auth_after_dash);
    try std.testing.expectEqualStrings(active_auth, auth_after_dash);

    var loaded_after_dash = try registry.loadRegistry(gpa, codex_home);
    defer loaded_after_dash.deinit(gpa);
    try std.testing.expect(loaded_after_dash.active_account_key != null);
    try std.testing.expect(loaded_after_dash.previous_active_account_key != null);
    try std.testing.expectEqualStrings(active_key, loaded_after_dash.active_account_key.?);
    try std.testing.expectEqualStrings(backup_key, loaded_after_dash.previous_active_account_key.?);

    const switch_dash_result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "-", "--json" },
    );
    defer gpa.free(switch_dash_result.stdout);
    defer gpa.free(switch_dash_result.stderr);
    try expectSuccess(switch_dash_result);
    var parsed_dash = try std.json.parseFromSlice(std.json.Value, gpa, switch_dash_result.stdout, .{});
    defer parsed_dash.deinit();
    try std.testing.expectEqualStrings("switch", parsed_dash.value.object.get("command").?.string);
    try std.testing.expectEqualStrings("backup@example.com", parsed_dash.value.object.get("switched_to").?.object.get("email").?.string);

    const auth_after_switch_dash = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(auth_after_switch_dash);
    try std.testing.expectEqualStrings(backup_auth, auth_after_switch_dash);
}

test "Scenario: Given no previous account when running dash then it fails cleanly" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
    });

    const result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{"-"},
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings("error: no previous account to switch to.\n", result.stderr);
}

test "Scenario: Given previous is active after remove when running dash then it fails cleanly" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "previous@example.com", .alias = "previous" },
        .{ .email = "active@example.com", .alias = "active" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const previous_key = try fixtures.accountKeyForEmailAlloc(gpa, "previous@example.com");
    defer gpa.free(previous_key);
    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const previous_snapshot_path = try registry.accountAuthPath(gpa, codex_home, previous_key);
    defer gpa.free(previous_snapshot_path);
    const active_snapshot_path = try registry.accountAuthPath(gpa, codex_home, active_key);
    defer gpa.free(active_snapshot_path);

    const previous_auth = try fixtures.authJsonWithEmailPlan(gpa, "previous@example.com", "plus");
    defer gpa.free(previous_auth);
    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "active@example.com", "pro");
    defer gpa.free(active_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = previous_snapshot_path, .data = previous_auth });
    try fs.cwd().writeFile(.{ .sub_path = active_snapshot_path, .data = active_auth });

    var seeded = try registry.loadRegistry(gpa, codex_home);
    defer seeded.deinit(gpa);
    try registry.setActiveAccountKey(gpa, &seeded, previous_key);
    try registry.setActiveAccountKey(gpa, &seeded, active_key);
    try registry.saveRegistry(gpa, codex_home, &seeded);

    const remove_result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "active@" }, "");
    defer gpa.free(remove_result.stdout);
    defer gpa.free(remove_result.stderr);
    try expectSuccess(remove_result);

    const dash_result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{"-"});
    defer gpa.free(dash_result.stdout);
    defer gpa.free(dash_result.stderr);
    try expectFailure(dash_result);
    try std.testing.expectEqualStrings("", dash_result.stdout);
    try std.testing.expectEqualStrings("error: no previous account to switch to.\n", dash_result.stderr);

    const active_auth_after = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(active_auth_after);
    try std.testing.expectEqualStrings(previous_auth, active_auth_after);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(loaded.previous_active_account_key != null);
    try std.testing.expectEqualStrings(previous_key, loaded.active_account_key.?);
    try std.testing.expectEqualStrings(previous_key, loaded.previous_active_account_key.?);
}

test "Scenario: Given missing previous account when running dash then it fails cleanly" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var reg = try registry.loadRegistry(gpa, codex_home);
    defer reg.deinit(gpa);
    reg.previous_active_account_key = try fixtures.accountKeyForEmailAlloc(gpa, "removed@example.com");
    try registry.saveRegistry(gpa, codex_home, &reg);

    const result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{"-"},
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings("error: previous account is no longer available.\n", result.stderr);
}

test "Scenario: Given alias set with a direct local match when running alias then registry alias is updated" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "alias", "set", "backup@", "work" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("Updated alias for backup@example.com: backup -> work\n", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const idx = registry.findAccountIndexByAccountKey(&loaded, backup_key) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("work", loaded.accounts.items[idx].alias);
}

test "Scenario: Given alias clear with display number when running alias then registry alias is removed" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "alias", "clear", "02" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("Cleared alias for backup@example.com: backup\n", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const idx = registry.findAccountIndexByAccountKey(&loaded, backup_key) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("", loaded.accounts.items[idx].alias);
}

test "Scenario: Given alias set with duplicate alias when running alias then it fails without changing registry" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "alias", "set", "backup@", "ACTIVE" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "alias 'ACTIVE' is already used by active@example.com.") != null);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const idx = registry.findAccountIndexByAccountKey(&loaded, backup_key) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("backup", loaded.accounts.items[idx].alias);
}

test "Scenario: Given alias set with an uncompletable or key-colliding alias when running alias then it fails without changing registry" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const dash_result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "alias", "set", "backup@", "-x" },
    );
    defer gpa.free(dash_result.stdout);
    defer gpa.free(dash_result.stderr);
    try expectFailure(dash_result);
    try std.testing.expectEqualStrings("", dash_result.stdout);
    try std.testing.expect(std.mem.find(u8, dash_result.stderr, "alias cannot start with '-'") != null);

    const colon_result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "alias", "set", "backup@", ":x" },
    );
    defer gpa.free(colon_result.stdout);
    defer gpa.free(colon_result.stderr);
    try expectFailure(colon_result);
    try std.testing.expect(std.mem.find(u8, colon_result.stderr, "alias cannot start with ':'") != null);

    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const key_result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "alias", "set", "backup@", active_key },
    );
    defer gpa.free(key_result.stdout);
    defer gpa.free(key_result.stderr);
    try expectFailure(key_result);
    try std.testing.expect(std.mem.find(u8, key_result.stderr, "alias cannot equal another account's key") != null);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const idx = registry.findAccountIndexByAccountKey(&loaded, backup_key) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("backup", loaded.accounts.items[idx].alias);
}

test "Scenario: Given switch query with multiple matches when running switch then it asks for one account and switches only that account" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "team-a" },
        .{ .email = "beta@example.com", .alias = "team-b" },
        .{ .email = "solo@example.com", .alias = "solo" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const alpha_key = try fixtures.accountKeyForEmailAlloc(gpa, "alpha@example.com");
    defer gpa.free(alpha_key);
    const beta_key = try fixtures.accountKeyForEmailAlloc(gpa, "beta@example.com");
    defer gpa.free(beta_key);
    const alpha_snapshot_path = try registry.accountAuthPath(gpa, codex_home, alpha_key);
    defer gpa.free(alpha_snapshot_path);
    const beta_snapshot_path = try registry.accountAuthPath(gpa, codex_home, beta_key);
    defer gpa.free(beta_snapshot_path);

    const alpha_auth = try fixtures.authJsonWithEmailPlan(gpa, "alpha@example.com", "team");
    defer gpa.free(alpha_auth);
    const beta_auth = try fixtures.authJsonWithEmailPlan(gpa, "beta@example.com", "plus");
    defer gpa.free(beta_auth);

    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = alpha_auth });
    try fs.cwd().writeFile(.{ .sub_path = alpha_snapshot_path, .data = alpha_auth });
    try fs.cwd().writeFile(.{ .sub_path = beta_snapshot_path, .data = beta_auth });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    if (builtin.target.os.tag != .windows) {
        var daemon_dir = try tmp.dir.openDir(".codex", .{});
        defer daemon_dir.close();
        try fake_daemon.install(daemon_dir, fake_daemon.succeed);
    }

    const result = try runCliWithIsolatedHomeAndPathAndStdin(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "switch", "team" },
        "2\n",
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Select account to activate:") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "alpha@example.com") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "beta@example.com") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "solo@example.com") == null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Switched to team-b(beta@example.com)") != null);
    try std.testing.expectEqualStrings("", result.stderr);

    const auth_after = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(auth_after);
    try std.testing.expectEqualStrings(beta_auth, auth_after);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(std.mem.eql(u8, loaded.active_account_key.?, beta_key));
    if (builtin.target.os.tag != .windows) {
        const calls_path = try fs.path.join(gpa, &.{ codex_home, "lifecycle-calls" });
        defer gpa.free(calls_path);
        const calls = try fixtures.readFileAlloc(gpa, calls_path);
        defer gpa.free(calls);
        try std.testing.expectEqualStrings("version\nreload-auth\nversion\nrestart\n", calls);
    }
}

test "Scenario: Given switch query with no matches when running switch then it explains accepted target forms" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "switch", "missing" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings(
        "error: no switch target matches 'missing'.\n" ++
            "hint: Switch accepts one target: alias, email, display number, or partial query.\n",
        result.stderr,
    );
    try std.testing.expect(std.mem.find(u8, result.stderr, "AccountNotFound") == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "main.zig") == null);
}

test "Scenario: Given list default mode when running list then it requires api refresh executables" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "alpha" },
    });
    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{"list"},
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expect(std.mem.find(u8, result.stderr, "curl is required") != null);
}

test "Scenario: Given list with skip-api when running list then it does not require api refresh executables" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "alpha" },
        .{ .email = "beta@example.com", .alias = "beta" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "list", "--skip-api" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "ACCOUNT") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "alpha@example.com") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "beta@example.com") != null);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "Scenario: Given list json with skip-api when running list then stdout is one JSON document" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "alpha" },
        .{ .email = "beta@example.com", .alias = "beta" },
    });
    var cached_usage = makeUsageSnapshot(25.0, 40.0);
    cached_usage.plan_type = .business;
    cached_usage.credits = .{
        .has_credits = false,
        .unlimited = false,
        .balance = null,
    };
    try setStoredUsageSnapshotForAccount(gpa, home_root, "alpha@example.com", cached_usage, 123, 0);

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "list", "--skip-api", "--json" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("", result.stderr);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), root.get("schema_version").?.integer);
    try std.testing.expectEqualStrings("list", root.get("command").?.string);
    try std.testing.expectEqual(@as(usize, 2), root.get("accounts").?.array.items.len);
    try std.testing.expectEqualStrings("alpha@example.com", root.get("accounts").?.array.items[0].object.get("email").?.string);
    const active_account = root.get("accounts").?.array.items[0].object;
    try std.testing.expectEqualStrings("business", active_account.get("plan").?.string);
    const active_usage = active_account.get("usage").?.object;
    try std.testing.expectEqualStrings("cache", active_usage.get("source").?.string);
    try std.testing.expectEqual(@as(i64, 123), active_usage.get("updated_at").?.integer);
    try std.testing.expectEqual(@as(i64, 25), active_usage.get("primary").?.object.get("used_percent").?.integer);
    const credits = active_usage.get("credits").?.object;
    try std.testing.expect(!credits.get("has_credits").?.bool);
    try std.testing.expect(!credits.get("unlimited").?.bool);
    try std.testing.expect(credits.get("balance").? == .null);
    try std.testing.expect(active_usage.get("refresh").?.object.get("requested").?.bool);
    try std.testing.expectEqualStrings("local", active_usage.get("refresh").?.object.get("method").?.string);
    try std.testing.expectEqualStrings("no_data", active_usage.get("refresh").?.object.get("status").?.string);
    try std.testing.expect(root.get("warnings") == null);
}

test "Scenario: Given backend Team and Business plans when listing json then the CLI returns final product plans" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "alpha" },
    });

    const team_auth = try fixtures.authJsonWithEmailPlan(gpa, "alpha@example.com", "team");
    defer gpa.free(team_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = team_auth });

    const team_result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "list", "--skip-api", "--json" },
    );
    defer gpa.free(team_result.stdout);
    defer gpa.free(team_result.stderr);
    try expectSuccess(team_result);
    try std.testing.expectEqualStrings("", team_result.stderr);

    var team_parsed = try std.json.parseFromSlice(std.json.Value, gpa, team_result.stdout, .{});
    defer team_parsed.deinit();
    try std.testing.expectEqualStrings(
        "business",
        team_parsed.value.object.get("accounts").?.array.items[0].object.get("plan").?.string,
    );

    const business_auth = try fixtures.authJsonWithEmailPlan(gpa, "alpha@example.com", "business");
    defer gpa.free(business_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = business_auth });

    const business_result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "list", "--skip-api", "--json" },
    );
    defer gpa.free(business_result.stdout);
    defer gpa.free(business_result.stderr);
    try expectSuccess(business_result);
    try std.testing.expectEqualStrings("", business_result.stderr);

    var business_parsed = try std.json.parseFromSlice(std.json.Value, gpa, business_result.stdout, .{});
    defer business_parsed.deinit();
    try std.testing.expectEqualStrings(
        "enterprise",
        business_parsed.value.object.get("accounts").?.array.items[0].object.get("plan").?.string,
    );
}

test "Scenario: Given cached usage when an API refresh fails then list json keeps the snapshot and reports refresh metadata" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "alpha" },
    });
    var cached_usage = makeUsageSnapshot(37.0, 52.0);
    cached_usage.plan_type = .enterprise;
    cached_usage.credits = .{
        .has_credits = false,
        .unlimited = false,
        .balance = null,
    };
    try setStoredUsageSnapshotForAccount(gpa, home_root, "alpha@example.com", cached_usage, 456, 0);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const account_key = try fixtures.accountKeyForEmailAlloc(gpa, "alpha@example.com");
    defer gpa.free(account_key);
    const account_auth_path = try registry.accountAuthPath(gpa, codex_home, account_key);
    defer gpa.free(account_auth_path);
    const account_auth = try fixtures.authJsonWithEmailPlan(gpa, "alpha@example.com", "business");
    defer gpa.free(account_auth);
    try fs.cwd().writeFile(.{ .sub_path = account_auth_path, .data = account_auth });

    try writeFailingFakeCurl(gpa, tmp.dir, project_root);
    const fake_curl_dir = try tmp.dir.realpathAlloc(gpa, "fake-curl-bin");
    defer gpa.free(fake_curl_dir);
    const path_override = try prependPathEntryAlloc(gpa, fake_curl_dir);
    defer gpa.free(path_override);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        path_override,
        &[_][]const u8{ "list", "--active", "--json" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stderr, "usage refresh failed for alpha@example.com: RequestFailed") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expect(root.get("warnings") == null);
    const account = root.get("accounts").?.array.items[0].object;
    try std.testing.expectEqualStrings("enterprise", account.get("plan").?.string);
    const usage = account.get("usage").?.object;
    try std.testing.expectEqualStrings("cache", usage.get("source").?.string);
    try std.testing.expectEqual(@as(i64, 456), usage.get("updated_at").?.integer);
    try std.testing.expectEqual(@as(i64, 37), usage.get("primary").?.object.get("used_percent").?.integer);
    try std.testing.expect(!usage.get("credits").?.object.get("has_credits").?.bool);
    const refresh = usage.get("refresh").?.object;
    try std.testing.expect(refresh.get("requested").?.bool);
    try std.testing.expectEqualStrings("api", refresh.get("method").?.string);
    try std.testing.expectEqualStrings("error", refresh.get("status").?.string);
    try std.testing.expect(refresh.get("http_status").? == .null);
    try std.testing.expectEqualStrings("RequestFailed", refresh.get("error_code").?.string);
}

test "Scenario: Given list json with missing CODEX_HOME when running list then stdout is a JSON registry error" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    const missing_codex_home = try fs.path.join(gpa, &[_][]const u8{ home_root, "missing-codex-home" });
    defer gpa.free(missing_codex_home);

    const result = try runCliWithIsolatedHomeAndCodexHome(
        gpa,
        project_root,
        home_root,
        missing_codex_home,
        &[_][]const u8{ "list", "--json" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 1), code),
        else => return error.TestUnexpectedResult,
    }

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("registry_error", err.get("code").?.string);
}

test "Scenario: Given switch json query when running switch then active account changes and JSON is emitted" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "alpha" },
        .{ .email = "beta@example.com", .alias = "beta" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const alpha_key = try fixtures.accountKeyForEmailAlloc(gpa, "alpha@example.com");
    defer gpa.free(alpha_key);
    const beta_key = try fixtures.accountKeyForEmailAlloc(gpa, "beta@example.com");
    defer gpa.free(beta_key);
    const alpha_path = try registry.accountAuthPath(gpa, codex_home, alpha_key);
    defer gpa.free(alpha_path);
    const beta_path = try registry.accountAuthPath(gpa, codex_home, beta_key);
    defer gpa.free(beta_path);
    const alpha_auth = try fixtures.authJsonWithEmailPlan(gpa, "alpha@example.com", "pro");
    defer gpa.free(alpha_auth);
    const beta_auth = try fixtures.authJsonWithEmailPlan(gpa, "beta@example.com", "pro");
    defer gpa.free(beta_auth);
    try fs.cwd().writeFile(.{ .sub_path = alpha_path, .data = alpha_auth });
    try fs.cwd().writeFile(.{ .sub_path = beta_path, .data = beta_auth });
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = alpha_auth });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "switch", "beta", "--json" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("", result.stderr);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("switch", root.get("command").?.string);
    try std.testing.expectEqualStrings("beta@example.com", root.get("switched_to").?.object.get("email").?.string);
    try std.testing.expect(root.get("previous_active_account_key") == null);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqualStrings(beta_key, loaded.active_account_key.?);
}

test "Scenario: Given switch json ambiguous query when running switch then candidates are returned" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "team" },
        .{ .email = "beta@example.com", .alias = "team" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "switch", "team", "--json" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stderr);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("ambiguous_query", err.get("code").?.string);
    try std.testing.expectEqual(@as(usize, 2), err.get("candidates").?.array.items.len);
}

test "Scenario: Given switch query with api flag when running switch then it returns a usage error" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "switch", "--api", "02" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "does not support `--live`, `--api`, or `--skip-api`") != null);
}

test "Scenario: Given switch query with skip-api flag when running switch then it returns a usage error" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "switch", "--skip-api", "02" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "does not support `--live`, `--api`, or `--skip-api`") != null);
}

test "Scenario: Given switch without api flags when running interactively then it requires api refresh executables by default" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPathAndStdin(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{"switch"},
        "2\n",
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expect(std.mem.find(u8, result.stderr, "curl is required") != null);
}

test "Scenario: Given switch with skip-api when running interactively then it does not require api refresh executables" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });
    try setStoredUsageSnapshotForAccount(
        gpa,
        home_root,
        "active@example.com",
        makeUsageSnapshot(25.0, 40.0),
        1,
        0,
    );

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const active_snapshot_path = try registry.accountAuthPath(gpa, codex_home, active_key);
    defer gpa.free(active_snapshot_path);
    const backup_snapshot_path = try registry.accountAuthPath(gpa, codex_home, backup_key);
    defer gpa.free(backup_snapshot_path);

    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "active@example.com", "team");
    defer gpa.free(active_auth);
    const backup_auth = try fixtures.authJsonWithEmailPlan(gpa, "backup@example.com", "plus");
    defer gpa.free(backup_auth);

    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = active_snapshot_path, .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = backup_snapshot_path, .data = backup_auth });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPathAndStdin(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "switch", "--skip-api" },
        "2\n",
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Select account to activate:") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Switched to backup(backup@example.com)") != null);
    try std.testing.expectEqualStrings("", result.stderr);

    const auth_after = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(auth_after);
    try std.testing.expectEqualStrings(backup_auth, auth_after);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(std.mem.eql(u8, loaded.active_account_key.?, backup_key));
}

test "Scenario: Given remove query with one match when running remove then it deletes immediately and prints a summary" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "keeper@example.com", &[_]SeedAccount{
        .{ .email = "robot09@example.com", .alias = "" },
        .{ .email = "keeper@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const removed_account_key = try fixtures.accountKeyForEmailAlloc(gpa, "robot09@example.com");
    defer gpa.free(removed_account_key);
    const keeper_account_key = try fixtures.accountKeyForEmailAlloc(gpa, "keeper@example.com");
    defer gpa.free(keeper_account_key);

    const removed_snapshot_path = try registry.accountAuthPath(gpa, codex_home, removed_account_key);
    defer gpa.free(removed_snapshot_path);
    const keeper_snapshot_path = try registry.accountAuthPath(gpa, codex_home, keeper_account_key);
    defer gpa.free(keeper_snapshot_path);

    const removed_auth = try fixtures.authJsonWithEmailPlan(gpa, "robot09@example.com", "plus");
    defer gpa.free(removed_auth);
    const keeper_auth = try fixtures.authJsonWithEmailPlan(gpa, "keeper@example.com", "team");
    defer gpa.free(keeper_auth);

    try fs.cwd().writeFile(.{ .sub_path = removed_snapshot_path, .data = removed_auth });
    try fs.cwd().writeFile(.{ .sub_path = keeper_snapshot_path, .data = keeper_auth });
    try tmp.dir.writeFile(.{ .sub_path = ".codex/accounts/auth.json.bak.20260320-010101", .data = removed_auth });
    try tmp.dir.writeFile(.{ .sub_path = ".codex/accounts/auth.json.bak.20260320-020202", .data = removed_auth });
    try tmp.dir.writeFile(.{ .sub_path = ".codex/accounts/auth.json.bak.20260320-030303", .data = keeper_auth });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "09" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings(
        "Removed 1 account(s): robot09@example.com\n",
        result.stdout,
    );
    try std.testing.expectEqualStrings("", result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].email, "keeper@example.com"));
    try std.testing.expectError(error.FileNotFound, fs.cwd().openFile(removed_snapshot_path, .{}));
    var keeper_snapshot = try fs.cwd().openFile(keeper_snapshot_path, .{});
    keeper_snapshot.close();
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(".codex/accounts/auth.json.bak.20260320-010101", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(".codex/accounts/auth.json.bak.20260320-020202", .{}));
    var keeper_backup = try tmp.dir.openFile(".codex/accounts/auth.json.bak.20260320-030303", .{});
    keeper_backup.close();
}

test "Scenario: Given remove with account key selector when running remove then it deletes the matching account" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "keeper@example.com", &[_]SeedAccount{
        .{ .email = "robot09@example.com", .alias = "" },
        .{ .email = "keeper@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const removed_account_key = try fixtures.accountKeyForEmailAlloc(gpa, "robot09@example.com");
    defer gpa.free(removed_account_key);

    const result = try runCliWithIsolatedHomeAndStdin(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "remove", removed_account_key },
        "",
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "robot09@example.com") != null);
    try std.testing.expectEqualStrings("", result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].email, "keeper@example.com"));
}

test "Scenario: Given remove with multiple selectors when running remove then it deletes all selected accounts" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "beta@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
        .{ .email = "keeper@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const result = try runCliWithIsolatedHomeAndStdin(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "remove", "01", "keeper@example.com" },
        "",
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings(
        "Removed 2 account(s): alpha@example.com, keeper@example.com\n",
        result.stdout,
    );
    try std.testing.expectEqualStrings("", result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(std.mem.eql(u8, loaded.accounts.items[0].email, "beta@example.com"));
}

test "Scenario: Given remove query with api flag when running remove then it returns a usage error" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "remove", "--api", "01" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "`remove <alias|email|display-number|query>...` and `remove --all` do not support") != null);
}

test "Scenario: Given remove query with skip-api flag when running remove then it returns a usage error" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPath(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "remove", "--skip-api", "01" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "`remove <alias|email|display-number|query>...` and `remove --all` do not support") != null);
}

test "Scenario: Given interactive remove with api flag when running remove then it requires api refresh executables" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPathAndStdin(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "remove", "--api" },
        "2\n",
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "curl is required") != null);
}

test "Scenario: Given remove without api flags when running remove then it requires api refresh executables by default" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPathAndStdin(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{"remove"},
        "2\n",
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "curl is required") != null);
}

test "Scenario: Given remove without selectors in default mode when running remove then it requires api refresh executables" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });
    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPathAndStdin(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{"remove"},
        "2\n",
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "curl is required") != null);
}

test "Scenario: Given remove with skip-api when running remove then it does not require api refresh executables" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });

    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const result = try runCliWithIsolatedHomeAndPathAndStdin(
        gpa,
        project_root,
        home_root,
        empty_path,
        &[_][]const u8{ "remove", "--skip-api" },
        "2\n",
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Select accounts to delete:") != null);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "Scenario: Given active account removal with a replacement when running remove then it does not recreate a backup for the deleted auth" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "" },
        .{ .email = "backup@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const active_snapshot_path = try registry.accountAuthPath(gpa, codex_home, active_key);
    defer gpa.free(active_snapshot_path);
    const backup_snapshot_path = try registry.accountAuthPath(gpa, codex_home, backup_key);
    defer gpa.free(backup_snapshot_path);

    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "active@example.com", "pro");
    defer gpa.free(active_auth);
    const backup_auth = try fixtures.authJsonWithEmailPlan(gpa, "backup@example.com", "plus");
    defer gpa.free(backup_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = active_snapshot_path, .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = backup_snapshot_path, .data = backup_auth });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "active@" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("Removed 1 account(s): active@example.com\n", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    const replaced_auth = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(replaced_auth);
    try std.testing.expectEqualStrings(backup_auth, replaced_auth);
    try std.testing.expectError(error.FileNotFound, fs.cwd().openFile(active_snapshot_path, .{}));
    try std.testing.expectEqual(@as(usize, 0), try countAuthBackups(tmp.dir, ".codex/accounts"));
}

test "Scenario: Given active account removal with a replacement when running remove then previous account is preserved" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "previous@example.com", .alias = "previous" },
        .{ .email = "active@example.com", .alias = "active" },
        .{ .email = "backup@example.com", .alias = "backup" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const previous_key = try fixtures.accountKeyForEmailAlloc(gpa, "previous@example.com");
    defer gpa.free(previous_key);
    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);

    const previous_snapshot_path = try registry.accountAuthPath(gpa, codex_home, previous_key);
    defer gpa.free(previous_snapshot_path);
    const active_snapshot_path = try registry.accountAuthPath(gpa, codex_home, active_key);
    defer gpa.free(active_snapshot_path);
    const backup_snapshot_path = try registry.accountAuthPath(gpa, codex_home, backup_key);
    defer gpa.free(backup_snapshot_path);

    const previous_auth = try fixtures.authJsonWithEmailPlan(gpa, "previous@example.com", "pro");
    defer gpa.free(previous_auth);
    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "active@example.com", "plus");
    defer gpa.free(active_auth);
    const backup_auth = try fixtures.authJsonWithEmailPlan(gpa, "backup@example.com", "team");
    defer gpa.free(backup_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = previous_snapshot_path, .data = previous_auth });
    try fs.cwd().writeFile(.{ .sub_path = active_snapshot_path, .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = backup_snapshot_path, .data = backup_auth });

    var seeded = try registry.loadRegistry(gpa, codex_home);
    defer seeded.deinit(gpa);
    try registry.setActiveAccountKey(gpa, &seeded, previous_key);
    try registry.setActiveAccountKey(gpa, &seeded, active_key);
    registry.updateUsage(gpa, &seeded, backup_key, makeUsageSnapshot(10.0, 10.0));
    try registry.saveRegistry(gpa, codex_home, &seeded);

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "active@" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("Removed 1 account(s): active(active@example.com)\n", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    const replaced_auth = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(replaced_auth);
    try std.testing.expectEqualStrings(backup_auth, replaced_auth);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(loaded.previous_active_account_key != null);
    try std.testing.expectEqualStrings(backup_key, loaded.active_account_key.?);
    try std.testing.expectEqualStrings(previous_key, loaded.previous_active_account_key.?);
}

test "Scenario: Given active account removal with missing auth json when running remove then replacement auth is recreated" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "" },
        .{ .email = "backup@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const active_snapshot_path = try registry.accountAuthPath(gpa, codex_home, active_key);
    defer gpa.free(active_snapshot_path);
    const backup_snapshot_path = try registry.accountAuthPath(gpa, codex_home, backup_key);
    defer gpa.free(backup_snapshot_path);

    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "active@example.com", "pro");
    defer gpa.free(active_auth);
    const backup_auth = try fixtures.authJsonWithEmailPlan(gpa, "backup@example.com", "plus");
    defer gpa.free(backup_auth);
    try fs.cwd().writeFile(.{ .sub_path = active_snapshot_path, .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = backup_snapshot_path, .data = backup_auth });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "active@" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("Removed 1 account(s): active@example.com\n", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    const recreated_auth = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(recreated_auth);
    try std.testing.expectEqualStrings(backup_auth, recreated_auth);
}

test "Scenario: Given missing auth json and no valid active key when running remove then replacement auth is recreated" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "" },
        .{ .email = "backup@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const active_snapshot_path = try registry.accountAuthPath(gpa, codex_home, active_key);
    defer gpa.free(active_snapshot_path);
    const backup_snapshot_path = try registry.accountAuthPath(gpa, codex_home, backup_key);
    defer gpa.free(backup_snapshot_path);

    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "active@example.com", "pro");
    defer gpa.free(active_auth);
    const backup_auth = try fixtures.authJsonWithEmailPlan(gpa, "backup@example.com", "plus");
    defer gpa.free(backup_auth);
    try fs.cwd().writeFile(.{ .sub_path = active_snapshot_path, .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = backup_snapshot_path, .data = backup_auth });

    var reg = try registry.loadRegistry(gpa, codex_home);
    defer reg.deinit(gpa);
    if (reg.active_account_key) |key| {
        gpa.free(key);
        reg.active_account_key = null;
    }
    reg.active_account_activated_at_ms = null;
    try registry.saveRegistry(gpa, codex_home, &reg);

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "active@" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("Removed 1 account(s): active@example.com\n", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    const recreated_auth = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(recreated_auth);
    try std.testing.expectEqualStrings(backup_auth, recreated_auth);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(std.mem.eql(u8, loaded.active_account_key.?, backup_key));
}

test "Scenario: Given auth json already points at another registry account when removing it then later sync does not recreate that deleted account" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });
    try writeFailingFakeCurl(gpa, tmp.dir, project_root);
    const fake_curl_dir = try tmp.dir.realpathAlloc(gpa, "fake-curl-bin");
    defer gpa.free(fake_curl_dir);
    const path_override = try prependPathEntryAlloc(gpa, fake_curl_dir);
    defer gpa.free(path_override);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const alpha_key = try fixtures.accountKeyForEmailAlloc(gpa, "alpha@example.com");
    defer gpa.free(alpha_key);
    const beta_key = try fixtures.accountKeyForEmailAlloc(gpa, "beta@example.com");
    defer gpa.free(beta_key);
    const alpha_snapshot_path = try registry.accountAuthPath(gpa, codex_home, alpha_key);
    defer gpa.free(alpha_snapshot_path);
    const beta_snapshot_path = try registry.accountAuthPath(gpa, codex_home, beta_key);
    defer gpa.free(beta_snapshot_path);

    const alpha_auth = try fixtures.authJsonWithEmailPlan(gpa, "alpha@example.com", "team");
    defer gpa.free(alpha_auth);
    const beta_auth = try fixtures.authJsonWithEmailPlan(gpa, "beta@example.com", "plus");
    defer gpa.free(beta_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = beta_auth });
    try fs.cwd().writeFile(.{ .sub_path = alpha_snapshot_path, .data = alpha_auth });
    try fs.cwd().writeFile(.{ .sub_path = beta_snapshot_path, .data = beta_auth });

    const remove_result = try runCliWithIsolatedHomeAndPath(gpa, project_root, home_root, path_override, &[_][]const u8{ "remove", "beta@" });
    defer gpa.free(remove_result.stdout);
    defer gpa.free(remove_result.stderr);

    try expectSuccess(remove_result);
    try std.testing.expectEqualStrings("Removed 1 account(s): beta@example.com\n", remove_result.stdout);
    try std.testing.expectEqualStrings("", remove_result.stderr);

    const auth_after_remove = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(auth_after_remove);
    try std.testing.expectEqualStrings(alpha_auth, auth_after_remove);

    var loaded_after_remove = try registry.loadRegistry(gpa, codex_home);
    defer loaded_after_remove.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded_after_remove.accounts.items.len);
    try std.testing.expect(std.mem.eql(u8, loaded_after_remove.accounts.items[0].email, "alpha@example.com"));
    try std.testing.expect(loaded_after_remove.active_account_key != null);
    try std.testing.expect(std.mem.eql(u8, loaded_after_remove.active_account_key.?, alpha_key));

    const list_result = try runCliWithIsolatedHomeAndPath(gpa, project_root, home_root, path_override, &[_][]const u8{"list"});
    defer gpa.free(list_result.stdout);
    defer gpa.free(list_result.stderr);

    try expectSuccess(list_result);
    try std.testing.expect(std.mem.find(u8, list_result.stdout, "alpha@example.com") != null);
    try std.testing.expect(std.mem.find(u8, list_result.stdout, "beta@example.com") == null);

    var loaded_after_list = try registry.loadRegistry(gpa, codex_home);
    defer loaded_after_list.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded_after_list.accounts.items.len);
    try std.testing.expect(std.mem.eql(u8, loaded_after_list.accounts.items[0].email, "alpha@example.com"));
}

test "Scenario: Given remove query with no matches when running remove then it exits cleanly with one stderr line" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "keeper@example.com", &[_]SeedAccount{
        .{ .email = "keeper@example.com", .alias = "" },
    });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "tmp2" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings(
        "error: no account matches 'tmp2'.\n" ++
            "hint: Remove accepts one or more aliases, emails, display numbers, or partial queries.\n",
        result.stderr,
    );
    try std.testing.expect(std.mem.find(u8, result.stderr, "AccountNotFound") == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "main.zig") == null);
}

test "Scenario: Given multiple remove queries with no matches when running remove then it reports all missing selectors together" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "keeper@example.com", &[_]SeedAccount{
        .{ .email = "keeper@example.com", .alias = "" },
    });

    const result = try runCliWithIsolatedHomeAndStdin(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "remove", "112222", "222222" },
        "",
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings(
        "error: no account matches: 112222, 222222.\n" ++
            "hint: Remove accepts one or more aliases, emails, display numbers, or partial queries.\n",
        result.stderr,
    );
    try std.testing.expect(std.mem.find(u8, result.stderr, "AccountNotFound") == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "main.zig") == null);
}

test "Scenario: Given non-tty remove with invalid selection input when running remove then it fails without deleting accounts" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "keeper@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "keeper@example.com", .alias = "" },
    });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{"remove"}, "{\"id\":1}\n");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Select accounts to delete:\n\n") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Enter account numbers (comma/space separated, empty to cancel): ") != null);
    try std.testing.expectEqualStrings(
        "error: invalid remove selection input.\n" ++
            "hint: Use numbers separated by commas or spaces, for example `1 2` or `1,2`.\n",
        result.stderr,
    );

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), loaded.accounts.items.len);
}

test "Scenario: Given remove query with multiple matches in non-tty mode when running remove then it fails without reading piped stdin" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "keeper@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "team-a" },
        .{ .email = "beta@example.com", .alias = "team-b" },
        .{ .email = "keeper@example.com", .alias = "" },
    });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "team" }, "y\n");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings(
        "Matched multiple accounts:\n" ++
            "- team-a(alpha@example.com)\n" ++
            "- team-b(beta@example.com)\n" ++
            "error: multiple accounts match the query in non-interactive mode.\n" ++
            "hint: Refine the query to match one account, or run the command in a TTY.\n",
        result.stderr,
    );

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), loaded.accounts.items.len);
}

test "Scenario: Given remove fuzzy selector with multiple matches when running remove then it reports every matched account before deleting" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "keeper@example.com", &[_]SeedAccount{
        .{ .email = "west@example.com", .alias = "ops-west" },
        .{ .email = "east@example.com", .alias = "ops-east" },
        .{ .email = "keeper@example.com", .alias = "keeper" },
    });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "ops" }, "y\n");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings(
        "Matched multiple accounts:\n" ++
            "- ops-east(east@example.com)\n" ++
            "- ops-west(west@example.com)\n" ++
            "error: multiple accounts match the query in non-interactive mode.\n" ++
            "hint: Refine the query to match one account, or run the command in a TTY.\n",
        result.stderr,
    );

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), loaded.accounts.items.len);
}

test "Scenario: Given remove query with duplicate-email accounts when running remove then confirmation output keeps list-style identity" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var reg = fixtures.makeEmptyRegistry();
    defer reg.deinit(gpa);
    try appendCustomAccount(gpa, &reg, "user-a::acct-work", "alice@example.com", "work", .business);
    try appendCustomAccount(gpa, &reg, "user-b::acct-personal", "alice@example.com", "personal", .plus);
    reg.active_account_key = try gpa.dupe(u8, "user-a::acct-work");
    reg.active_account_activated_at_ms = std.Io.Timestamp.now(app_runtime.io(), .real).toMilliseconds();
    try registry.saveRegistry(gpa, codex_home, &reg);

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "alice@" }, "y\n");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings(
        "Matched multiple accounts:\n" ++
            "- alice@example.com / personal\n" ++
            "- alice@example.com / work\n" ++
            "error: multiple accounts match the query in non-interactive mode.\n" ++
            "hint: Refine the query to match one account, or run the command in a TTY.\n",
        result.stderr,
    );
}

test "Scenario: Given remove query deletes the final active account when running remove then active auth is deleted too" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "solo@example.com", &[_]SeedAccount{
        .{ .email = "solo@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);
    const account_key = try fixtures.accountKeyForEmailAlloc(gpa, "solo@example.com");
    defer gpa.free(account_key);
    const snapshot_path = try registry.accountAuthPath(gpa, codex_home, account_key);
    defer gpa.free(snapshot_path);

    const solo_auth = try fixtures.authJsonWithEmailPlan(gpa, "solo@example.com", "pro");
    defer gpa.free(solo_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = solo_auth });
    try fs.cwd().writeFile(.{ .sub_path = snapshot_path, .data = solo_auth });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "solo" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings(
        "Removed 1 account(s): solo@example.com\n",
        result.stdout,
    );
    try std.testing.expectEqualStrings("", result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key == null);
    try std.testing.expectError(error.FileNotFound, fs.cwd().openFile(active_auth_path, .{}));
    try std.testing.expectError(error.FileNotFound, fs.cwd().openFile(snapshot_path, .{}));
}

test "Scenario: Given non-tty stdin when running interactive remove then it falls back to the numbered selector" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "keeper@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "keeper@example.com", .alias = "" },
    });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{"remove"}, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Select accounts to delete:\n\n") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Enter account numbers (comma/space separated, empty to cancel): ") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "\x1b[2J\x1b[H") == null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Keys: ↑/↓ or j/k move") == null);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "Scenario: Given remove all when running remove then it clears all accounts and deletes active auth" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);
    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "alpha@example.com", "pro");
    defer gpa.free(active_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = active_auth });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "--all" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Removed 2 account(s): ") != null);
    try std.testing.expectEqualStrings("", result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key == null);
    try std.testing.expectError(error.FileNotFound, fs.cwd().openFile(active_auth_path, .{}));
}

test "Scenario: Given remove json selector then invalid flag when running remove then it exits with JSON usage error" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "remove", "alpha", "--bad", "--json" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 2), code),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqualStrings("", result.stderr);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("usage", err.get("code").?.string);
    try std.testing.expect(std.mem.find(u8, err.get("message").?.string, "unknown flag `--bad`") != null);
}

test "Scenario: Given ambiguous and missing remove selectors in json mode then every resolution is returned and nothing is deleted" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "keeper@example.com", &[_]SeedAccount{
        .{ .email = "west@example.com", .alias = "ops-west" },
        .{ .email = "east@example.com", .alias = "ops-east" },
        .{ .email = "keeper@example.com", .alias = "keeper" },
    });

    const result = try runCliWithIsolatedHome(
        gpa,
        project_root,
        home_root,
        &[_][]const u8{ "remove", "ops", "missing", "--json" },
    );
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stderr);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("selector_resolution_failed", err.get("code").?.string);
    const resolutions = err.get("resolutions").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), resolutions.len);
    try std.testing.expectEqualStrings("ops", resolutions[0].object.get("selector").?.string);
    try std.testing.expectEqualStrings("ambiguous", resolutions[0].object.get("status").?.string);
    try std.testing.expect(resolutions[0].object.get("account_key").? == .null);
    try std.testing.expectEqual(@as(usize, 2), resolutions[0].object.get("candidates").?.array.items.len);
    try std.testing.expectEqualStrings("missing", resolutions[1].object.get("selector").?.string);
    try std.testing.expectEqualStrings("not_found", resolutions[1].object.get("status").?.string);
    try std.testing.expect(resolutions[1].object.get("account_key").? == .null);
    try std.testing.expectEqual(@as(usize, 0), resolutions[1].object.get("candidates").?.array.items.len);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), loaded.accounts.items.len);
    const keeper_key = try fixtures.accountKeyForEmailAlloc(gpa, "keeper@example.com");
    defer gpa.free(keeper_key);
    try std.testing.expectEqualStrings(keeper_key, loaded.active_account_key.?);
}

test "Scenario: Given remove all json when running remove then removed accounts are returned" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "alpha" },
        .{ .email = "beta@example.com", .alias = "beta" },
    });

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "remove", "--all", "--json" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("", result.stderr);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("remove", root.get("command").?.string);
    try std.testing.expectEqual(@as(usize, 2), root.get("removed").?.array.items.len);
    try std.testing.expect(root.get("new_active_account_key").? == .null);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), loaded.accounts.items.len);
}

test "Scenario: Given remove all with malformed auth json when running remove then registry is cleared but auth json is preserved" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = "{\"broken\":true}" });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "--all" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Removed 2 account(s): ") != null);
    try std.testing.expectEqualStrings("warning: auth.json missing email; skipping sync\n", result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key == null);

    const auth_after = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(auth_after);
    try std.testing.expectEqualStrings("{\"broken\":true}", auth_after);
}

test "Scenario: Given remove all with tracked auth json and no active key when running remove then auth json is deleted too" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);
    const alpha_auth = try fixtures.authJsonWithEmailPlan(gpa, "alpha@example.com", "pro");
    defer gpa.free(alpha_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = alpha_auth });

    var reg = try registry.loadRegistry(gpa, codex_home);
    defer reg.deinit(gpa);
    if (reg.active_account_key) |key| {
        gpa.free(key);
        reg.active_account_key = null;
    }
    reg.active_account_activated_at_ms = null;
    try registry.saveRegistry(gpa, codex_home, &reg);

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "--all" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Removed 2 account(s): ") != null);
    try std.testing.expectEqualStrings("", result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key == null);
    try std.testing.expectError(error.FileNotFound, fs.cwd().openFile(active_auth_path, .{}));
}

test "Scenario: Given remove all with tracked auth json and stale active key when running remove then auth json is deleted too" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "" },
        .{ .email = "beta@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);
    const alpha_auth = try fixtures.authJsonWithEmailPlan(gpa, "alpha@example.com", "pro");
    defer gpa.free(alpha_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = alpha_auth });

    var reg = try registry.loadRegistry(gpa, codex_home);
    defer reg.deinit(gpa);
    if (reg.active_account_key) |key| {
        gpa.free(key);
    }
    reg.active_account_key = try gpa.dupe(u8, "user-stale::acct-stale");
    reg.active_account_activated_at_ms = std.Io.Timestamp.now(app_runtime.io(), .real).toMilliseconds();
    try registry.saveRegistry(gpa, codex_home, &reg);

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "--all" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Removed 2 account(s): ") != null);
    try std.testing.expectEqualStrings("", result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key == null);
    try std.testing.expectError(error.FileNotFound, fs.cwd().openFile(active_auth_path, .{}));
}

test "Scenario: Given unsynced active auth when removing the active registry account then auth json is preserved" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "" },
        .{ .email = "backup@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const active_snapshot_path = try registry.accountAuthPath(gpa, codex_home, active_key);
    defer gpa.free(active_snapshot_path);
    const backup_snapshot_path = try registry.accountAuthPath(gpa, codex_home, backup_key);
    defer gpa.free(backup_snapshot_path);

    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "active@example.com", "pro");
    defer gpa.free(active_auth);
    const backup_auth = try fixtures.authJsonWithEmailPlan(gpa, "backup@example.com", "plus");
    defer gpa.free(backup_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = "{\"broken\":true}" });
    try fs.cwd().writeFile(.{ .sub_path = active_snapshot_path, .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = backup_snapshot_path, .data = backup_auth });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "active@" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("Removed 1 account(s): active@example.com\n", result.stdout);
    try std.testing.expectEqualStrings("warning: auth.json missing email; skipping sync\n", result.stderr);

    const auth_after = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(auth_after);
    try std.testing.expectEqualStrings("{\"broken\":true}", auth_after);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(std.mem.eql(u8, loaded.active_account_key.?, backup_key));
}

test "Scenario: Given parseable auth without email for the active account when removing it then auth json is preserved" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "active@example.com", &[_]SeedAccount{
        .{ .email = "active@example.com", .alias = "" },
        .{ .email = "backup@example.com", .alias = "" },
    });

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const active_auth_path = try authJsonPathAlloc(gpa, home_root);
    defer gpa.free(active_auth_path);

    const active_key = try fixtures.accountKeyForEmailAlloc(gpa, "active@example.com");
    defer gpa.free(active_key);
    const backup_key = try fixtures.accountKeyForEmailAlloc(gpa, "backup@example.com");
    defer gpa.free(backup_key);
    const active_snapshot_path = try registry.accountAuthPath(gpa, codex_home, active_key);
    defer gpa.free(active_snapshot_path);
    const backup_snapshot_path = try registry.accountAuthPath(gpa, codex_home, backup_key);
    defer gpa.free(backup_snapshot_path);

    const missing_email_auth = try fixtures.authJsonWithoutEmailForEmail(gpa, "active@example.com", "pro");
    defer gpa.free(missing_email_auth);
    const active_auth = try fixtures.authJsonWithEmailPlan(gpa, "active@example.com", "pro");
    defer gpa.free(active_auth);
    const backup_auth = try fixtures.authJsonWithEmailPlan(gpa, "backup@example.com", "plus");
    defer gpa.free(backup_auth);
    try tmp.dir.writeFile(.{ .sub_path = ".codex/auth.json", .data = missing_email_auth });
    try fs.cwd().writeFile(.{ .sub_path = active_snapshot_path, .data = active_auth });
    try fs.cwd().writeFile(.{ .sub_path = backup_snapshot_path, .data = backup_auth });

    const result = try runCliWithIsolatedHomeAndStdin(gpa, project_root, home_root, &[_][]const u8{ "remove", "active@" }, "");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expectEqualStrings("Removed 1 account(s): active@example.com\n", result.stdout);
    try std.testing.expectEqualStrings("warning: auth.json missing email; skipping sync\n", result.stderr);

    const auth_after = try fixtures.readFileAlloc(gpa, active_auth_path);
    defer gpa.free(auth_after);
    try std.testing.expectEqualStrings(missing_email_auth, auth_after);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), loaded.accounts.items.len);
    try std.testing.expect(loaded.active_account_key != null);
    try std.testing.expect(std.mem.eql(u8, loaded.active_account_key.?, backup_key));
}

test "Scenario: Given config live interval when running command then registry stores the interval" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const config_result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "config", "live", "--interval", "45" });
    defer gpa.free(config_result.stdout);
    defer gpa.free(config_result.stderr);
    try expectSuccess(config_result);
    try std.testing.expectEqualStrings("Live refresh interval: 45s\n", config_result.stdout);
    try std.testing.expectEqualStrings("", config_result.stderr);

    var loaded = try registry.loadRegistry(gpa, codex_home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 45), loaded.live.interval_seconds);

    const registry_path = try registry.registryPath(gpa, codex_home);
    defer gpa.free(registry_path);
    const data = try fixtures.readFileAlloc(gpa, registry_path);
    defer gpa.free(data);
    try std.testing.expect(std.mem.find(u8, data, "\"interval_seconds\": 45") != null);
    try std.testing.expect(std.mem.find(u8, data, "\"live\"") == null);
}

test "Scenario: Given default api usage when listing accounts then no warning is printed" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{"list"});
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "ACCOUNT") != null);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "Scenario: Given unsupported native host when launching app then command fails before launch plan" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .macos) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{
        "app",
        "--id",
        "OpenAI.Codex",
        "--codex-home",
        codex_home,
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "app launch is supported only from the Windows or macOS codex-auth executable.\n") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "Environment Configuration") == null);
}

test "Scenario: Given unsupported native host when launching app then managed CLI is not downloaded" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .macos) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    try tmp.dir.makePath(".codex");
    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);

    const result = try runCliWithIsolatedHomeAndCodexHome(gpa, project_root, home_root, codex_home, &[_][]const u8{
        "app",
        "--id",
        "OpenAI.Codex",
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "app launch is supported only from the Windows or macOS codex-auth executable.\n") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "Environment Configuration") == null);

    var codex_home_dir = try tmp.dir.openDir(".codex", .{});
    defer codex_home_dir.close();
    try std.testing.expectError(error.FileNotFound, codex_home_dir.access("codext-cli", .{}));
}

test "Scenario: Given unsupported native host with missing explicit codex CLI path then host rejection happens first" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .macos) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);
    const missing_cli_path = try fs.path.join(gpa, &[_][]const u8{ home_root, "missing-codex" });
    defer gpa.free(missing_cli_path);

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{
        "app",
        "--id",
        "OpenAI.Codex",
        "--codex-cli-path",
        missing_cli_path,
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "app launch is supported only from the Windows or macOS codex-auth executable.\n") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "ERROR: --codex-cli-path: Path does not exist\n") == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, missing_cli_path) == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "Environment Configuration") == null);
}

fn seedResetCreditsFixture(allocator: std.mem.Allocator, home_root: []const u8, email: []const u8) !void {
    try seedRegistryWithAccounts(allocator, home_root, email, &.{
        .{ .email = email, .alias = "reset" },
    });
    const home = try codexHomeAlloc(allocator, home_root);
    defer allocator.free(home);

    var reg = try registry.loadRegistry(allocator, home);
    defer reg.deinit(allocator);
    const key = try fixtures.accountKeyForEmailAlloc(allocator, email);
    defer allocator.free(key);
    const idx = registry.findAccountIndexByAccountKey(&reg, key) orelse return error.TestUnexpectedResult;

    const cards = try allocator.alloc(registry.ResetCreditCard, 2);
    cards[0] = .{
        .id = try allocator.dupe(u8, "credit-later"),
        .status = try allocator.dupe(u8, "available"),
        .expires_at = try allocator.dupe(u8, "2027-01-01T00:00:00Z"),
        .title = try allocator.dupe(u8, "Later card"),
    };
    cards[1] = .{
        .id = try allocator.dupe(u8, "credit-soon"),
        .status = try allocator.dupe(u8, "available"),
        .expires_at = try allocator.dupe(u8, "2026-11-01T00:00:00Z"),
        .title = try allocator.dupe(u8, "Full reset (Weekly + 5 hr)"),
    };
    reg.accounts.items[idx].last_usage = .{
        .primary = null,
        .secondary = null,
        .credits = null,
        .reset_credits = 2,
        .reset_credit = cards,
        .plan_type = .plus,
    };
    try registry.saveRegistry(allocator, home, &reg);
}

/// Runs the CLI with the built mock backend (`tests/fake_curl.zig`) installed as
/// `curl` on PATH and pointed at `<tmp>/fixtures`, so the reset tests and the dev
/// demo scripts drive the same mock.
fn runCliWithMockBackend(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    home_root: []const u8,
    tmp_dir: fs.Dir,
    scenario: []const u8,
    args: []const []const u8,
) !std.process.RunResult {
    const exe_path = try builtCliPathAlloc(allocator, project_root);
    defer allocator.free(exe_path);
    const built_curl = try builtFakeCurlPathAlloc(allocator, project_root);
    defer allocator.free(built_curl);

    try tmp_dir.makePath("mock-bin");
    try tmp_dir.makePath("fixtures");
    const curl_sub_path = if (builtin.target.os.tag == .windows) "mock-bin/curl.exe" else "mock-bin/curl";
    try installBuiltBinary(built_curl, tmp_dir, curl_sub_path);

    const mock_bin = try tmp_dir.realpathAlloc(allocator, "mock-bin");
    defer allocator.free(mock_bin);
    const path_override = try prependPathEntryAlloc(allocator, mock_bin);
    defer allocator.free(path_override);
    const fixture_dir = try tmp_dir.realpathAlloc(allocator, "fixtures");
    defer allocator.free(fixture_dir);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe_path);
    try argv.appendSlice(allocator, args);

    var env_map = try getEnvMap(allocator);
    defer env_map.deinit();
    try env_map.put("HOME", home_root);
    try env_map.put("USERPROFILE", home_root);
    _ = env_map.swapRemove("CODEX_HOME");
    try env_map.put("PATH", path_override);
    try env_map.put("CODEX_AUTH_SKIP_SERVICE_RECONCILE", "1");
    try env_map.put("CODEX_AUTH_FAKE_CURL_DIR", fixture_dir);
    try env_map.put("CODEX_AUTH_FAKE_CURL_SCENARIO", scenario);

    return try runCapture(allocator, project_root, &env_map, argv.items);
}

fn isUuidV4(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |ch, index| {
        if (index == 8 or index == 13 or index == 18 or index == 23) {
            if (ch != '-') return false;
            continue;
        }
        const hex = (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f');
        if (!hex) return false;
    }
    if (text[14] != '4') return false;
    return switch (text[19]) {
        '8', '9', 'a', 'b' => true,
        else => false,
    };
}

fn loggedValueAfter(log: []const u8, needle: []const u8) ?[]const u8 {
    const start = (std.mem.find(u8, log, needle) orelse return null) + needle.len;
    const end = std.mem.findScalarPos(u8, log, start, '"') orelse return null;
    return log[start..end];
}

/// Asserts the consume request the mock logged: the endpoint, a UUID v4
/// idempotency key, the chosen credit, and no credential.
fn expectConsumeRequestLogged(allocator: std.mem.Allocator, tmp_dir: fs.Dir, credit_id: []const u8) !void {
    const log_path = try tmp_dir.realpathAlloc(allocator, "fixtures/requests.log");
    defer allocator.free(log_path);
    const log = try fixtures.readFileAlloc(allocator, log_path);
    defer allocator.free(log);

    try std.testing.expect(std.mem.find(u8, log, "POST https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume") != null);
    const redeem_key = loggedValueAfter(log, "\"redeem_request_id\":\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(isUuidV4(redeem_key));
    const logged_credit = loggedValueAfter(log, "\"credit_id\":\"") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(credit_id, logged_credit);
    // The mock logs request bodies, so a leaked credential would show up here.
    try std.testing.expect(std.mem.find(u8, log, "Bearer") == null);
    try std.testing.expect(std.mem.find(u8, log, "access-") == null);
}

/// Runs `reset <email>` against a two-card fixture with the mock backend
/// answering `scenario`. The caller owns the returned stdout and stderr.
fn runResetScenario(
    gpa: std.mem.Allocator,
    scenario: []const u8,
    email: []const u8,
) !std.process.RunResult {
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedResetCreditsFixture(gpa, home_root, email);
    try writeResetCreditsAuthFile(gpa, home_root, email);
    return runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, scenario, &[_][]const u8{ "reset", email });
}

fn writeResetCreditsAuthFile(allocator: std.mem.Allocator, home_root: []const u8, email: []const u8) !void {
    const home = try codexHomeAlloc(allocator, home_root);
    defer allocator.free(home);
    const key = try fixtures.accountKeyForEmailAlloc(allocator, email);
    defer allocator.free(key);
    const path = try registry.accountAuthPath(allocator, home, key);
    defer allocator.free(path);
    const data = try fixtures.authJsonWithEmailPlan(allocator, email, "plus");
    defer allocator.free(data);
    try fs.cwd().writeFile(.{ .sub_path = path, .data = data });
}

test "Scenario: Given reset credits when running reset then it consumes the soonest-expiring card and lists the rest" {
    const gpa = std.testing.allocator;
    const result = try runResetScenario(gpa, "ok", "reset-user@example.com");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    logRunResultIfFailed("reset", result);
    try expectSuccess(result);
    // printResetSummary picks its separator from the platform glyphs.
    const left_marker = if (builtin.target.os.tag == .windows) ", 1 left (next exp " else "\u{00b7} 1 left (next exp ";
    try std.testing.expect(std.mem.find(u8, result.stdout, "reset credit redeemed") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, left_marker) != null);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "Scenario: Given an already redeemed credit when running reset then it still exits zero" {
    const gpa = std.testing.allocator;
    const result = try runResetScenario(gpa, "already_redeemed", "already-reset@example.com");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    logRunResultIfFailed("reset already_redeemed", result);
    try expectExitCode(result, 0);
    // printResetSummary picks its separator from the platform glyphs.
    const left_marker = if (builtin.target.os.tag == .windows) ", 1 left (next exp " else "\u{00b7} 1 left (next exp ";
    try std.testing.expect(std.mem.find(u8, result.stdout, "reset credit already redeemed") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, left_marker) != null);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "Scenario: Given a spent credit when running reset then it asks for a refresh and fails" {
    const gpa = std.testing.allocator;
    const result = try runResetScenario(gpa, "no_credit", "gone-reset@example.com");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectExitCode(result, 1);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.find(u8, result.stderr, "reset credit is no longer available; run `codex-auth list --api` to refresh.") != null);
}

test "Scenario: Given nothing to reset when running reset then it reports usage and fails" {
    const gpa = std.testing.allocator;
    const result = try runResetScenario(gpa, "nothing_to_reset", "noop-reset@example.com");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectExitCode(result, 1);
    try std.testing.expect(std.mem.find(u8, result.stderr, "usage does not need a reset right now.") != null);
}

test "Scenario: Given a failing consume request when running reset then it reports the HTTP status" {
    const gpa = std.testing.allocator;
    const result = try runResetScenario(gpa, "http500", "http500-reset@example.com");
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectExitCode(result, 1);
    try std.testing.expect(std.mem.find(u8, result.stderr, "reset failed (HTTP 500).") != null);
}

test "Scenario: Given a redeem when reading the mock request log then it carries a UUID v4 key and no credential" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const email = "logged-reset@example.com";
    try seedResetCreditsFixture(gpa, home_root, email);
    try writeResetCreditsAuthFile(gpa, home_root, email);

    const result = try runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, "ok", &[_][]const u8{ "reset", email });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    logRunResultIfFailed("reset request log", result);
    try expectSuccess(result);
    try expectConsumeRequestLogged(gpa, tmp.dir, "credit-soon");
}

test "Scenario: Given no available reset credits when running reset then it reports and fails" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const email = "empty-reset@example.com";
    try seedRegistryWithAccounts(gpa, home_root, email, &.{
        .{ .email = email, .alias = "empty" },
    });

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "reset", email });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectFailure(result);
    try std.testing.expect(std.mem.find(u8, result.stderr, "no available reset credits") != null);
}

test "Scenario: Given reset credits when running reset json then the success document reports the consume" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const email = "json-reset@example.com";
    try seedResetCreditsFixture(gpa, home_root, email);
    try writeResetCreditsAuthFile(gpa, home_root, email);

    const result = try runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, "ok", &[_][]const u8{ "reset", email, "--json" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    logRunResultIfFailed("reset --json", result);
    try expectSuccess(result);
    try std.testing.expectEqualStrings("", result.stderr);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), root.get("schema_version").?.integer);
    try std.testing.expectEqualStrings("reset", root.get("command").?.string);
    try std.testing.expectEqualStrings(email, root.get("redeemed").?.object.get("email").?.string);
    try std.testing.expectEqualStrings("reset", root.get("outcome").?.string);
    try std.testing.expectEqual(@as(i64, 1), root.get("remaining_credits").?.integer);
    try std.testing.expectEqualStrings("2027-01-01T00:00:00Z", root.get("next_expires_at").?.string);
    try expectConsumeRequestLogged(gpa, tmp.dir, "credit-soon");
}

test "Scenario: Given a named credit when running reset json then that card is consumed and the next expiry shifts" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const email = "json-credit-reset@example.com";
    try seedResetCreditsFixture(gpa, home_root, email);
    try writeResetCreditsAuthFile(gpa, home_root, email);

    const result = try runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, "ok", &[_][]const u8{ "reset", email, "--credit", "credit-later", "--json" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    logRunResultIfFailed("reset --credit --json", result);
    try expectSuccess(result);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("reset", root.get("command").?.string);
    try std.testing.expectEqualStrings("reset", root.get("outcome").?.string);
    try std.testing.expectEqual(@as(i64, 1), root.get("remaining_credits").?.integer);
    try std.testing.expectEqualStrings("2026-11-01T00:00:00Z", root.get("next_expires_at").?.string);
    try expectConsumeRequestLogged(gpa, tmp.dir, "credit-later");
}

test "Scenario: Given a named credit when running reset then the named card is consumed" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const email = "named-credit-reset@example.com";
    try seedResetCreditsFixture(gpa, home_root, email);
    try writeResetCreditsAuthFile(gpa, home_root, email);

    const result = try runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, "ok", &[_][]const u8{ "reset", email, "--credit=credit-later" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    logRunResultIfFailed("reset --credit", result);
    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "reset credit redeemed") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "1 left (next exp ") != null);
    try expectConsumeRequestLogged(gpa, tmp.dir, "credit-later");
}

test "Scenario: Given an unknown credit id when running reset json then reset_credit_not_found is returned" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const email = "unknown-credit-reset@example.com";
    try seedResetCreditsFixture(gpa, home_root, email);
    try writeResetCreditsAuthFile(gpa, home_root, email);

    const result = try runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, "ok", &[_][]const u8{ "reset", email, "--credit", "credit-gone", "--json" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectExitCode(result, 1);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("reset_credit_not_found", err.get("code").?.string);
}

test "Scenario: Given a missing account when running reset json then account_not_found is returned" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "present@example.com", &.{
        .{ .email = "present@example.com", .alias = "present" },
    });

    const result = try runCliWithIsolatedHome(gpa, project_root, home_root, &[_][]const u8{ "reset", "missing@example.com", "--json" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectExitCode(result, 1);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("account_not_found", err.get("code").?.string);
}

test "Scenario: Given a spent credit when running reset json then no_reset_credit is returned" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const email = "json-gone-reset@example.com";
    try seedResetCreditsFixture(gpa, home_root, email);
    try writeResetCreditsAuthFile(gpa, home_root, email);

    const result = try runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, "no_credit", &[_][]const u8{ "reset", email, "--json" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try expectExitCode(result, 1);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer parsed.deinit();
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("no_reset_credit", err.get("code").?.string);
}

fn writeMockFixtureNamed(
    gpa: std.mem.Allocator,
    tmp_dir: fs.Dir,
    comptime name_fmt: []const u8,
    args: anytype,
    data: []const u8,
) !void {
    const sub_path = try gpa.print("fixtures/" ++ name_fmt, args);
    defer gpa.free(sub_path);
    try tmp_dir.makePath("fixtures");
    try tmp_dir.writeFile(.{ .sub_path = sub_path, .data = data });
}

fn mockUsageBodyAlloc(gpa: std.mem.Allocator, primary_used: u32, secondary_used: u32, available: u32) ![]u8 {
    // Written with a writer instead of one format string: the JSON braces would
    // otherwise all need doubling, which is easy to get wrong.
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"plan_type\":\"plus\",\"rate_limit\":{\"primary_window\":{\"used_percent\":");
    try w.print("{d}", .{primary_used});
    try w.writeAll(",\"limit_window_seconds\":18000,\"reset_at\":4102444800},\"secondary_window\":{\"used_percent\":");
    try w.print("{d}", .{secondary_used});
    try w.writeAll(",\"limit_window_seconds\":604800,\"reset_at\":4103049600}},\"rate_limit_reset_credits\":{\"available_count\":");
    try w.print("{d}", .{available});
    try w.writeAll("}}");
    const copy = try gpa.dupe(u8, out.written());
    out.deinit();
    return copy;
}

fn mockCreditsBodyAlloc(gpa: std.mem.Allocator, cards_json: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("{\"credits\":");
    try out.writer.writeAll(cards_json);
    try out.writer.writeAll("}");
    const copy = try gpa.dupe(u8, out.written());
    out.deinit();
    return copy;
}

test "Scenario: Given one account whose usage refresh fails when listing with api then only that row reports it" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const healthy = "healthy@example.com";
    const failing = "failing@example.com";
    try seedRegistryWithAccounts(gpa, home_root, healthy, &.{
        .{ .email = healthy, .alias = "healthy" },
        .{ .email = failing, .alias = "failing" },
    });
    try writeResetCreditsAuthFile(gpa, home_root, healthy);
    try writeResetCreditsAuthFile(gpa, home_root, failing);

    const healthy_id = try fixtures.chatgptAccountIdForEmailAlloc(gpa, healthy);
    defer gpa.free(healthy_id);
    const failing_id = try fixtures.chatgptAccountIdForEmailAlloc(gpa, failing);
    defer gpa.free(failing_id);

    const healthy_body = try mockUsageBodyAlloc(gpa, 20, 40, 2);
    defer gpa.free(healthy_body);
    try writeMockFixtureNamed(gpa, tmp.dir, "usage-{s}.json", .{healthy_id}, healthy_body);

    // The failing account answers HTTP 500, so its row must carry the status
    // while the healthy row keeps its own refreshed values.
    const failing_body = try mockUsageBodyAlloc(gpa, 90, 95, 1);
    defer gpa.free(failing_body);
    try writeMockFixtureNamed(gpa, tmp.dir, "usage-{s}.json", .{failing_id}, failing_body);
    try writeMockFixtureNamed(gpa, tmp.dir, "usage-{s}.status", .{failing_id}, "500");

    const result = try runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, "ok", &[_][]const u8{ "list", "--api" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    logRunResultIfFailed("list --api mixed batch", result);
    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "healthy") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "80%") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "60%") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "500") != null);
    // The healthy account's card summary survived the other account's failure.
    try std.testing.expect(std.mem.find(u8, result.stdout, "90%") == null);
}

test "Scenario: Given refreshed reset credits when listing json then the cards and count are exposed" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const email = "json-reset@example.com";
    try seedRegistryWithAccounts(gpa, home_root, email, &.{
        .{ .email = email, .alias = "json" },
    });
    try writeResetCreditsAuthFile(gpa, home_root, email);

    const account_id = try fixtures.chatgptAccountIdForEmailAlloc(gpa, email);
    defer gpa.free(account_id);
    const usage_body = try mockUsageBodyAlloc(gpa, 50, 25, 2);
    defer gpa.free(usage_body);
    try writeMockFixtureNamed(gpa, tmp.dir, "usage-{s}.json", .{account_id}, usage_body);
    const credits_body = try mockCreditsBodyAlloc(
        gpa,
        "[{\"id\":\"credit-soon\",\"status\":\"available\",\"expires_at\":\"2026-11-01T00:00:00Z\",\"title\":\"Full reset (Weekly + 5 hr)\"}," ++
            "{\"id\":\"credit-spent\",\"status\":\"consumed\",\"expires_at\":\"2026-10-01T00:00:00Z\",\"title\":\"Used card\"}]",
    );
    defer gpa.free(credits_body);
    try writeMockFixtureNamed(gpa, tmp.dir, "credits-{s}.json", .{account_id}, credits_body);

    const result = try runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, "ok", &[_][]const u8{ "list", "--json" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    logRunResultIfFailed("list --json reset credits", result);
    try expectSuccess(result);
    try std.testing.expect(std.mem.find(u8, result.stdout, "\"reset_credits\":2") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "credit-soon") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "Full reset (Weekly + 5 hr)") != null);
    // The spent card stays in the payload so callers can see why the count differs.
    try std.testing.expect(std.mem.find(u8, result.stdout, "credit-spent") != null);
}

test "Scenario: Given a redeemed credit when the next api refresh runs then the registry reconciles" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    const email = "reconcile@example.com";
    try seedResetCreditsFixture(gpa, home_root, email);
    try writeResetCreditsAuthFile(gpa, home_root, email);

    const account_id = try fixtures.chatgptAccountIdForEmailAlloc(gpa, email);
    defer gpa.free(account_id);
    const usage_body = try mockUsageBodyAlloc(gpa, 92, 61, 2);
    defer gpa.free(usage_body);
    try writeMockFixtureNamed(gpa, tmp.dir, "usage-{s}.json", .{account_id}, usage_body);
    const after_usage = try mockUsageBodyAlloc(gpa, 4, 2, 1);
    defer gpa.free(after_usage);
    try writeMockFixtureNamed(gpa, tmp.dir, "after-consume-usage-{s}.json", .{account_id}, after_usage);
    const credits_body = try mockCreditsBodyAlloc(
        gpa,
        "[{\"id\":\"credit-soon\",\"status\":\"available\",\"expires_at\":\"2026-11-01T00:00:00Z\",\"title\":\"Full reset (Weekly + 5 hr)\"}," ++
            "{\"id\":\"credit-later\",\"status\":\"available\",\"expires_at\":\"2027-01-01T00:00:00Z\",\"title\":\"Later card\"}]",
    );
    defer gpa.free(credits_body);
    try writeMockFixtureNamed(gpa, tmp.dir, "credits-{s}.json", .{account_id}, credits_body);
    const after_credits = try mockCreditsBodyAlloc(
        gpa,
        "[{\"id\":\"credit-soon\",\"status\":\"consumed\",\"expires_at\":\"2026-11-01T00:00:00Z\",\"title\":\"Full reset (Weekly + 5 hr)\"}," ++
            "{\"id\":\"credit-later\",\"status\":\"available\",\"expires_at\":\"2027-01-01T00:00:00Z\",\"title\":\"Later card\"}]",
    );
    defer gpa.free(after_credits);
    try writeMockFixtureNamed(gpa, tmp.dir, "after-consume-credits-{s}.json", .{account_id}, after_credits);

    // `reset` must not rewrite the registry: the consumed card is still stored.
    const redeemed = try runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, "ok", &[_][]const u8{ "reset", email });
    defer gpa.free(redeemed.stdout);
    defer gpa.free(redeemed.stderr);
    logRunResultIfFailed("reset before reconcile", redeemed);
    try expectSuccess(redeemed);

    const codex_home = try codexHomeAlloc(gpa, home_root);
    defer gpa.free(codex_home);
    const registry_path = try fs.path.join(gpa, &[_][]const u8{ codex_home, "accounts", "registry.json" });
    defer gpa.free(registry_path);
    const before = try fixtures.readFileAlloc(gpa, registry_path);
    defer gpa.free(before);
    try std.testing.expect(std.mem.find(u8, before, "credit-soon") != null);
    try std.testing.expect(std.mem.find(u8, before, "consumed") == null);

    // The documented reconciliation happens on the next api refresh.
    const refreshed = try runCliWithMockBackend(gpa, project_root, home_root, tmp.dir, "ok", &[_][]const u8{ "list", "--api" });
    defer gpa.free(refreshed.stdout);
    defer gpa.free(refreshed.stderr);
    logRunResultIfFailed("list --api reconcile", refreshed);
    try expectSuccess(refreshed);

    // The refreshed snapshot now records the redeemed card as consumed and keeps
    // the surviving one, and the table shows the reset usage.
    const after = try fixtures.readFileAlloc(gpa, registry_path);
    defer gpa.free(after);
    try std.testing.expect(std.mem.find(u8, after, "consumed") != null);
    try std.testing.expect(std.mem.find(u8, after, "credit-later") != null);
    try std.testing.expect(std.mem.find(u8, refreshed.stdout, "96%") != null);
}

test "Scenario: consecutive CLI runs keep earlier output when stdout is a file" {
    // Regression for redirected stdout: the two child processes share one file
    // description, so a positional writer would rewind to offset 0 and erase
    // the first process's output. Streaming stdout must append both lines.
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home);
    const exe_path = try builtCliPathAlloc(gpa, project_root);
    defer gpa.free(exe_path);
    const output_path = try fs.path.join(gpa, &[_][]const u8{ home, "version.log" });
    defer gpa.free(output_path);

    // The children open this path through shell redirection; keep no handle
    // open so Windows share-mode checks cannot reject their create.
    (try tmp.dir.createFile("version.log", .{})).close();

    var env_map = try getEnvMap(gpa);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("USERPROFILE", home);
    try env_map.put("CODEX_HOME", home);
    try env_map.put("CODEX_AUTH_SKIP_SERVICE_RECONCILE", "1");

    // Go through a real shell `>>` redirect: std.process.spawn's `.file`
    // stdio reopens the handle into a fresh file object on Windows, so a
    // nonzero inherited offset cannot be passed to the child there. A
    // shell performs the append redirection itself and gives the child a
    // handle already positioned at the end, which is the scenario the
    // streaming writer must honor.
    if (builtin.target.os.tag == .windows) {
        // `cmd /c` quote-parses its own argv badly, so put the redirections
        // in a batch file where the text is taken verbatim.
        const script = try gpa.print("@\"{s}\" --version >> \"{s}\"\r\n@\"{s}\" --version >> \"{s}\"\r\n", .{ exe_path, output_path, exe_path, output_path });
        defer gpa.free(script);
        try tmp.dir.writeFile(.{ .sub_path = "append-run.cmd", .data = script });
        var child = try std.process.spawn(fs.io(), .{
            .argv = &[_][]const u8{ "cmd.exe", "/d", "/c", "append-run.cmd" },
            // A `.dir` cwd becomes a `\\?\`-prefixed path that cmd.exe cannot
            // use as its working directory; pass the resolved path instead.
            .cwd = .{ .path = home },
            .environ_map = &env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const term = try child.wait(fs.io());
        switch (term) {
            .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
            else => return error.TestUnexpectedResult,
        }
    } else {
        for (0..2) |_| {
            const command = try gpa.print("\"{s}\" --version >> \"{s}\"", .{ exe_path, output_path });
            defer gpa.free(command);
            var child = try std.process.spawn(fs.io(), .{
                .argv = &[_][]const u8{ "sh", "-c", command },
                .cwd = .{ .path = project_root },
                .environ_map = &env_map,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            });
            const term = try child.wait(fs.io());
            switch (term) {
                .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
                else => return error.TestUnexpectedResult,
            }
        }
    }

    const contents = try fixtures.readFileAlloc(gpa, output_path);
    defer gpa.free(contents);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, contents, "codex-auth "));
}

fn runCompleteEndpoint(
    gpa: std.mem.Allocator,
    project_root: []const u8,
    home_root: []const u8,
    path_override: []const u8,
    words: []const []const u8,
) ![]u8 {
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "__complete");
    try argv.appendSlice(gpa, words);

    const result = try runCliWithIsolatedHomeAndPath(gpa, project_root, home_root, path_override, argv.items);
    defer gpa.free(result.stderr);
    logRunResultIfFailed("__complete", result);
    try expectSuccess(result);
    return result.stdout;
}

test "Scenario: Given seeded accounts when running __complete through the CLI then context-aware candidates and directives are emitted" {
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "work" },
        .{ .email = "beta@example.com", .alias = "" },
    });
    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    {
        const out = try runCompleteEndpoint(gpa, project_root, home_root, empty_path, &[_][]const u8{"sw"});
        defer gpa.free(out);
        try std.testing.expectEqualStrings("switch\tSwitch the active account\n:36\n", out);
    }
    {
        const out = try runCompleteEndpoint(gpa, project_root, home_root, empty_path, &[_][]const u8{ "switch", "" });
        defer gpa.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "work\t") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "beta@example.com\t") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "01:") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "-\t") == null);
        try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
    }
    {
        const out = try runCompleteEndpoint(gpa, project_root, home_root, empty_path, &[_][]const u8{ "switch", "-" });
        defer gpa.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "--live\t") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "--json\t") != null);
        try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
    }
    {
        const out = try runCompleteEndpoint(gpa, project_root, home_root, empty_path, &[_][]const u8{ "alias", "" });
        defer gpa.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "set\t") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "clear\t") != null);
        try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
    }
    {
        const out = try runCompleteEndpoint(gpa, project_root, home_root, empty_path, &[_][]const u8{ "alias", "set", "" });
        defer gpa.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "work\t") != null);
        try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
    }
    {
        const out = try runCompleteEndpoint(gpa, project_root, home_root, empty_path, &[_][]const u8{ "alias", "set", "work", "" });
        defer gpa.free(out);
        try std.testing.expectEqualStrings(":36\n", out);
    }
    {
        const out = try runCompleteEndpoint(gpa, project_root, home_root, empty_path, &[_][]const u8{ "import", "" });
        defer gpa.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "--alias\t") != null);
        try std.testing.expect(std.mem.endsWith(u8, out, ":0\n"));
    }
    {
        const out = try runCompleteEndpoint(gpa, project_root, home_root, empty_path, &[_][]const u8{ "app", "--platform", "w" });
        defer gpa.free(out);
        try std.testing.expectEqualStrings("win\twin\nwsl\twsl\n:36\n", out);
    }
    {
        const out = try runCompleteEndpoint(gpa, project_root, home_root, empty_path, &[_][]const u8{ "bogus", "" });
        defer gpa.free(out);
        try std.testing.expectEqualStrings(":36\n", out);
    }
}

test "Scenario: Given the bash trampoline when simulating COMP_WORDS then COMPREPLY reflects the protocol" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const project_root = try projectRootAlloc(gpa);
    defer gpa.free(project_root);
    try buildCliBinary(gpa, project_root);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const home_root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(home_root);

    try seedRegistryWithAccounts(gpa, home_root, "alpha@example.com", &[_]SeedAccount{
        .{ .email = "alpha@example.com", .alias = "work" },
        .{ .email = "beta@example.com", .alias = "" },
        .{ .email = "demo@example.com", .alias = "01:demo" },
    });
    try tmp.dir.makePath("empty-bin");
    const empty_path = try tmp.dir.realpathAlloc(gpa, "empty-bin");
    defer gpa.free(empty_path);

    const generated = try runCliWithIsolatedHomeAndPath(gpa, project_root, home_root, empty_path, &[_][]const u8{ "completion", "bash" });
    defer gpa.free(generated.stdout);
    defer gpa.free(generated.stderr);
    try expectSuccess(generated);
    try tmp.dir.writeFile(.{ .sub_path = "completion.bash", .data = generated.stdout });
    const script_path = try tmp.dir.realpathAlloc(gpa, "completion.bash");
    defer gpa.free(script_path);

    const exe_path = try builtCliPathAlloc(gpa, project_root);
    defer gpa.free(exe_path);
    const bin_dir = std.Io.Dir.path.dirname(exe_path) orelse return error.TestUnexpectedResult;

    const driver = try std.fmt.allocPrint(gpa,
        \\export PATH="{s}:$PATH"
        \\source "{s}"
        \\COMP_WORDS=(codex-auth sw); COMP_CWORD=1; _codex_auth_complete; printf '<%s>' "${{COMPREPLY[@]}}"; echo
        \\COMP_WORDS=(codex-auth switch ""); COMP_CWORD=2; _codex_auth_complete; printf '<%s>' "${{COMPREPLY[@]}}"; echo
        \\COMP_WORDS=(codex-auth switch 01 : d); COMP_CWORD=4; _codex_auth_complete; printf '<%s>' "${{COMPREPLY[@]}}"; echo
        \\COMP_WORDS=(codex-auth app --platform = w); COMP_CWORD=4; _codex_auth_complete; printf '<%s>' "${{COMPREPLY[@]}}"; echo
        \\COMP_WORDS=(codex-auth remove work: b); COMP_CWORD=3; _codex_auth_complete; printf '<%s>' "${{COMPREPLY[@]}}"; echo
        \\COMP_WORDS=(codex-auth alias ""); COMP_CWORD=2; _codex_auth_complete; printf '<%s>' "${{COMPREPLY[@]}}"; echo
    , .{ bin_dir, script_path });
    defer gpa.free(driver);

    var env_map = try getEnvMap(gpa);
    defer env_map.deinit();
    try env_map.put("HOME", home_root);
    try env_map.put("USERPROFILE", home_root);
    _ = env_map.swapRemove("CODEX_HOME");

    const result = runCapture(gpa, project_root, &env_map, &[_][]const u8{ "bash", "-c", driver }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code == 127) return error.SkipZigTest,
        else => {},
    }
    logRunResultIfFailed("bash completion driver", result);
    try expectSuccess(result);

    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    const line_root = lines.next() orelse return error.TestExpectedEqual;
    const line_switch = lines.next() orelse return error.TestExpectedEqual;
    const line_colon = lines.next() orelse return error.TestExpectedEqual;
    const line_platform = lines.next() orelse return error.TestExpectedEqual;
    const line_separgs = lines.next() orelse return error.TestExpectedEqual;
    const line_alias = lines.next() orelse return error.TestExpectedEqual;

    try std.testing.expectEqualStrings("<switch>", line_root);
    try std.testing.expect(std.mem.indexOf(u8, line_switch, "<work>") != null);
    try std.testing.expect(std.mem.indexOf(u8, line_switch, "<beta@example.com>") != null);
    try std.testing.expect(std.mem.indexOf(u8, line_switch, "<01:demo>") != null);
    try std.testing.expect(std.mem.indexOf(u8, line_switch, "<->") == null);
    try std.testing.expect(std.mem.indexOf(u8, line_switch, "<alpha@example.com>") == null);
    try std.testing.expectEqualStrings("<demo>", line_colon);
    try std.testing.expectEqualStrings("<win><wsl>", line_platform);
    try std.testing.expect(std.mem.indexOf(u8, line_separgs, "<beta@example.com>") != null);
    try std.testing.expect(std.mem.indexOf(u8, line_alias, "<set>") != null);
    try std.testing.expect(std.mem.indexOf(u8, line_alias, "<clear>") != null);
}
