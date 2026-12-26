const std = @import("std");
const builtin = @import("builtin");
const cli = @import("codex_auth").cli;
const fs = @import("codex_auth").core.compat_fs;
const registry = @import("codex_auth").registry;

const ansi = struct {
    const reset = "\x1b[0m";
    const cyan = "\x1b[36m";
    const green = "\x1b[32m";
    const red = "\x1b[31m";
};

fn makeRegistry() registry.Registry {
    return .{
        .schema_version = registry.current_schema_version,
        .active_account_key = null,
        .active_account_activated_at_ms = null,
        .api = registry.defaultApiConfig(),
        .accounts = std.ArrayList(registry.AccountRecord).empty,
    };
}

fn appendAccount(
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
        .created_at = 1,
        .last_used_at = null,
        .last_usage = null,
        .last_usage_at = null,
        .last_local_rollout = null,
    });
}

fn expectHelp(result: cli.types.ParseResult, topic: cli.types.HelpTopic) !void {
    switch (result) {
        .command => |cmd| switch (cmd) {
            .help => |actual| try std.testing.expectEqual(topic, actual),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

fn expectUsageError(result: cli.types.ParseResult, topic: cli.types.HelpTopic, contains: ?[]const u8) !void {
    switch (result) {
        .usage_error => |usage_err| {
            try std.testing.expectEqual(topic, usage_err.topic);
            if (contains) |needle| {
                try std.testing.expect(std.mem.find(u8, usage_err.message, needle) != null);
            }
        },
        else => return error.TestExpectedEqual,
    }
}

fn expectArgv(actual: []const []const u8, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_arg, actual_arg| {
        try std.testing.expectEqualStrings(expected_arg, actual_arg);
    }
}

test "Scenario: Given app launch overrides when parsing then IDs and paths are preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{
        "codex-auth",
        "app",
        "--id",
        "OpenAI.Codex",
        "--codex-cli-path",
        "codex-custom",
        "--codex-home",
        "/mnt/c/Users/Loong/.codext",
        "--platform",
        "win",
        "--std",
    };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .app => |opts| {
                try std.testing.expectEqual(cli.types.AppAction.launch, opts.action);
                try std.testing.expectEqualStrings("OpenAI.Codex", opts.app_id.?);
                try std.testing.expectEqualStrings("codex-custom", opts.codex_cli_path.?);
                try std.testing.expectEqualStrings("/mnt/c/Users/Loong/.codext", opts.codex_home.?);
                try std.testing.expectEqual(cli.types.AppPlatform.win, opts.platform.?);
                try std.testing.expect(opts.inherit_stdio);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given app joined flag values when parsing then options are preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{
        "codex-auth",
        "app",
        "--id=OpenAI.Codex",
        "--codex-cli-path=codex-custom",
        "--codex-home=/mnt/c/Users/Loong/.codext",
        "--platform=mac",
    };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .app => |opts| {
                try std.testing.expectEqualStrings("OpenAI.Codex", opts.app_id.?);
                try std.testing.expectEqualStrings("codex-custom", opts.codex_cli_path.?);
                try std.testing.expectEqualStrings("/mnt/c/Users/Loong/.codext", opts.codex_home.?);
                try std.testing.expectEqual(cli.types.AppPlatform.mac, opts.platform.?);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given app passthrough args when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "app", "--", "--trace" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .app, "`app` does not accept passthrough arguments.");
}

test "Scenario: Given removed app launch subcommand when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "app", "launch" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .app, "unexpected argument `launch` for `app`.");
}

test "Scenario: Given removed app status subcommand when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "app", "status" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .app, "unexpected argument `status` for `app`.");
}

test "Scenario: Given import joined alias when parsing then alias is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "import", "/tmp/auth.json", "--alias=personal" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .import_auth => |opts| try std.testing.expectEqualStrings("personal", opts.alias.?),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given removed app patch subcommand when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "app", "patch", "--platform", "wsl" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .app, "unexpected argument `patch` for `app`.");
}

test "Scenario: Given removed app unpatch subcommand when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "app", "unpatch" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .app, "unexpected argument `unpatch` for `app`.");
}

test "Scenario: Given import path and alias when parsing then import options are preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "import", "/tmp/auth.json", "--alias", "personal" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .import_auth => |opts| {
                try std.testing.expect(opts.auth_path != null);
                try std.testing.expect(std.mem.eql(u8, opts.auth_path.?, "/tmp/auth.json"));
                try std.testing.expect(opts.alias != null);
                try std.testing.expect(std.mem.eql(u8, opts.alias.?, "personal"));
                try std.testing.expect(!opts.purge);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given import purge without path when parsing then purge mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "import", "--purge" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .import_auth => |opts| {
                try std.testing.expect(opts.auth_path == null);
                try std.testing.expect(opts.alias == null);
                try std.testing.expect(opts.purge);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given import cpa without path when parsing then cpa mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "import", "--cpa" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .import_auth => |opts| {
                try std.testing.expect(opts.auth_path == null);
                try std.testing.expect(opts.alias == null);
                try std.testing.expect(!opts.purge);
                try std.testing.expectEqual(cli.types.ImportSource.cpa, opts.source);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given import cpa with purge when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "import", "--cpa", "--purge" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .import_auth, "`--purge`");
}

test "Scenario: Given export directory when parsing then export options are preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "export", "/tmp/codex-backup" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .export_auth => |opts| {
                try std.testing.expect(opts.dest_path != null);
                try std.testing.expectEqualStrings("/tmp/codex-backup", opts.dest_path.?);
                try std.testing.expectEqual(cli.types.ExportFormat.standard, opts.format);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given export cpa without directory when parsing then cpa mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "export", "--cpa" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .export_auth => |opts| {
                try std.testing.expect(opts.dest_path == null);
                try std.testing.expectEqual(cli.types.ExportFormat.cpa, opts.format);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given import unknown short purge flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "import", "-P", "/tmp/auth.json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .import_auth, "unknown flag");
}

test "Scenario: Given import alias without path when parsing then usage error is returned without leaks" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "import", "--alias", "personal" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .import_auth, "requires a path");
}

test "Scenario: Given list with extra args when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "list", "unexpected" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .list, "unexpected argument");
}

test "Scenario: Given list with skip-api flag when parsing then local-only display mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "list", "--skip-api" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .list => |opts| try std.testing.expectEqual(cli.types.ApiMode.skip_api, opts.api_mode),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given list with active flag when parsing then active-only refresh mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "list", "--active" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .list => |opts| try std.testing.expect(opts.active_only),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given list with live flag when parsing then live mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "list", "--live" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .list => |opts| try std.testing.expect(opts.live),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given list with api flag when parsing then forced api mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "list", "--api" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .list => |opts| try std.testing.expectEqual(cli.types.ApiMode.force_api, opts.api_mode),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given list with json flag when parsing then json mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "list", "--skip-api", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .list => |opts| {
                try std.testing.expect(opts.json);
                try std.testing.expectEqual(cli.types.ApiMode.skip_api, opts.api_mode);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given list with live and json flags when parsing then json usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "list", "--live", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .usage_error => |usage_err| {
            try std.testing.expect(usage_err.json);
            try std.testing.expect(std.mem.find(u8, usage_err.message, "`--live` cannot be combined with `--json`") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given login with removed no-login flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "login", "--no-login" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .login, "unknown flag");
}

test "Scenario: Given login with unknown flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "login", "--bad-flag" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .login, "unknown flag");
}

test "Scenario: Given login with device auth flag when parsing then device auth is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "login", "--device-auth" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .login => |opts| try std.testing.expect(opts.device_auth),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given login with duplicate device auth flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "login", "--device-auth", "--device-auth" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .login, "duplicate `--device-auth`");
}

test "Scenario: Given command help selector when parsing then command-specific help is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "help", "list" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectHelp(result, .list);
}

test "Scenario: Given completion shells when parsing then shell is preserved" {
    const gpa = std.testing.allocator;
    const cases = [_]struct {
        shell_name: [:0]const u8,
        shell: cli.types.CompletionShell,
    }{
        .{ .shell_name = "bash", .shell = .bash },
        .{ .shell_name = "zsh", .shell = .zsh },
        .{ .shell_name = "fish", .shell = .fish },
        .{ .shell_name = "pwsh", .shell = .pwsh },
        .{ .shell_name = "powershell", .shell = .pwsh },
    };

    for (cases) |case| {
        const args = [_][:0]const u8{ "codex-auth", "completion", case.shell_name };
        var result = try cli.commands.parseArgs(gpa, &args);
        defer cli.commands.freeParseResult(gpa, &result);

        switch (result) {
            .command => |cmd| switch (cmd) {
                .completion => |shell| try std.testing.expectEqual(case.shell, shell),
                else => return error.TestExpectedEqual,
            },
            else => return error.TestExpectedEqual,
        }
    }
}

test "Scenario: Given completion without shell when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "completion" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .completion, "requires a shell name");
}

test "Scenario: Given unknown completion shell when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "completion", "tcsh" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .completion, "unknown completion shell `tcsh`");
}

test "Scenario: Given help when rendering then login and command help notes are shown" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.help.writeHelp(&aw.writer, false);

    const help = aw.written();
    try std.testing.expect(std.mem.find(u8, help, "Commands:") != null);
    try std.testing.expect(std.mem.find(u8, help, "list [--live|--sort reset] [--active] [--api|--skip-api] [--json]") != null);
    try std.testing.expect(std.mem.find(u8, help, "switch [--live] [--api|--skip-api]") != null);
    try std.testing.expect(std.mem.find(u8, help, "alias set <alias|email|display-number|query> <alias>") != null);
    try std.testing.expect(std.mem.find(u8, help, "completion <bash|zsh|fish|pwsh>") != null);
    try std.testing.expect(std.mem.find(u8, help, "config live --interval <seconds>") != null);
    try std.testing.expect(std.mem.find(u8, help, "auto enable") == null);
}

test "Scenario: Given simple command help when rendering then examples are omitted" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.help.writeCommandHelp(&aw.writer, false, .list);

    const help = aw.written();
    try std.testing.expect(std.mem.find(u8, help, "codex-auth list") != null);
    try std.testing.expect(std.mem.find(u8, help, "List available accounts.") != null);
    try std.testing.expect(std.mem.find(u8, help, "Usage:\n  codex-auth list [--live|--sort reset] [--active] [--api|--skip-api] [--json]\n") != null);
    try std.testing.expect(std.mem.find(u8, help, "Options:\n  --live") != null);
    try std.testing.expect(std.mem.find(u8, help, "--active     Refresh only the active account before rendering.") != null);
    try std.testing.expect(std.mem.find(u8, help, "--skip-api   Load usage and account data from local data only (may be inaccurate).") != null);
    try std.testing.expect(std.mem.find(u8, help, "Examples:") == null);
}

test "Scenario: Given command help with color when rendering then section titles use header style" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.help.writeCommandHelp(&aw.writer, true, .switch_account);

    const help = aw.written();
    try std.testing.expect(std.mem.find(u8, help, ansi.cyan ++ "Usage:" ++ ansi.reset ++ "\n") != null);
    try std.testing.expect(std.mem.find(u8, help, ansi.cyan ++ "Examples:" ++ ansi.reset ++ "\n") != null);
}

test "Scenario: Given complex command help when rendering then examples are shown" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.help.writeCommandHelp(&aw.writer, false, .import_auth);

    const help = aw.written();
    try std.testing.expect(std.mem.find(u8, help, "codex-auth import") != null);
    try std.testing.expect(std.mem.find(u8, help, "Usage:\n  codex-auth import <path> [--alias <alias>]") != null);
    try std.testing.expect(std.mem.find(u8, help, "Options:\n  <path>") != null);
    try std.testing.expect(std.mem.find(u8, help, "Uses `~/.cli-proxy-api` when omitted.") != null);
    try std.testing.expect(std.mem.find(u8, help, "--purge [<path>] Rebuild `registry.json` from auth files.") != null);
    try std.testing.expect(std.mem.find(u8, help, "Examples:\n  codex-auth import /path/to/auth.json --alias personal\n") != null);
}

test "Scenario: Given switch command help when rendering then target forms and multi-match behavior are shown" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.help.writeCommandHelp(&aw.writer, false, .switch_account);

    const help = aw.written();
    try std.testing.expect(std.mem.find(u8, help, "codex-auth switch <alias|email|display-number|query>") != null);
    try std.testing.expect(std.mem.find(u8, help, "codex-auth switch personal") != null);
    try std.testing.expect(std.mem.find(u8, help, "codex-auth switch john@example.com") != null);
    try std.testing.expect(std.mem.find(u8, help, "codex-auth switch 02") != null);
    try std.testing.expect(std.mem.find(u8, help, "codex-auth switch work") != null);
    try std.testing.expect(std.mem.find(u8, help, "Options:\n  --live       Open the live switch UI.") != null);
    try std.testing.expect(std.mem.find(u8, help, "Switch directly when the target resolves to one account.") != null);
    try std.testing.expect(std.mem.find(u8, help, "If a target is ambiguous") == null);
    try std.testing.expect(std.mem.find(u8, help, "--no-restart-daemon") != null);
    try std.testing.expect(std.mem.find(u8, help, "daemon issues never change the exit code") != null);
}

test "Scenario: Given no-restart opt-out on one-shot switch forms then parser preserves the request" {
    const gpa = std.testing.allocator;
    const cases = [_][]const [:0]const u8{
        &.{ "codex-auth", "switch", "beta", "--no-restart-daemon" },
        &.{ "codex-auth", "switch", "--no-restart-daemon", "beta", "--json" },
        &.{ "codex-auth", "switch", "--skip-api", "--no-restart-daemon" },
        &.{ "codex-auth", "switch", "--api", "--no-restart-daemon" },
        &.{ "codex-auth", "switch", "--live", "--no-restart-daemon" },
    };
    for (cases) |args| {
        var result = try cli.commands.parseArgs(gpa, args);
        defer cli.commands.freeParseResult(gpa, &result);
        switch (result) {
            .command => |cmd| switch (cmd) {
                .switch_account => |opts| try std.testing.expect(opts.no_restart_daemon),
                else => return error.TestExpectedEqual,
            },
            else => return error.TestExpectedEqual,
        }
    }
}

test "Scenario: Given removed or duplicate daemon flags then parser rejects them" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { args: []const [:0]const u8, message: []const u8 }{
        .{ .args = &.{ "codex-auth", "switch", "beta", "--restart-daemon" }, .message = "`--restart-daemon` was removed" },
        .{ .args = &.{ "codex-auth", "switch", "beta", "--restart-daemon=yes" }, .message = "`--restart-daemon` was removed" },
        .{ .args = &.{ "codex-auth", "switch", "beta", "--no-restart-daemon", "--no-restart-daemon", "--json" }, .message = "duplicate `--no-restart-daemon`" },
    };
    for (cases) |case| {
        var result = try cli.commands.parseArgs(gpa, case.args);
        defer cli.commands.freeParseResult(gpa, &result);
        try expectUsageError(result, .switch_account, case.message);
    }
}

test "Scenario: Given not_running reloaded or restarted daemon outcome then diagnostic stays silent" {
    const gpa = std.testing.allocator;
    const Outcome = @import("codex_auth").workflows.codex_daemon.Outcome;
    for ([_]Outcome{ .not_running, .reloaded, .restarted }) |outcome| {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try cli.output.writeCodexDaemonDiagnosticTo(&aw.writer, outcome);
        try std.testing.expectEqualStrings("", aw.written());
    }
}

test "Scenario: Given deferred unapplied or failed daemon outcome then diagnostic is concise and actionable" {
    const gpa = std.testing.allocator;
    const Outcome = @import("codex_auth").workflows.codex_daemon.Outcome;
    const cases = [_]struct { outcome: Outcome, expected: []const u8 }{
        .{ .outcome = .deferred, .expected = "Codex daemon reload deferred while a turn is running. Run `codex app-server daemon restart` to apply now.\n" },
        .{ .outcome = .running, .expected = "Codex daemon is still using the previous credentials; run `codex app-server daemon restart` to apply.\n" },
        .{ .outcome = .unknown, .expected = "Could not confirm Codex daemon status.\n" },
        .{ .outcome = .reload_failed, .expected = "Codex daemon auth reload failed.\n" },
        .{ .outcome = .restart_failed, .expected = "Codex daemon restart failed.\n" },
        .{ .outcome = .timed_out, .expected = "Codex daemon restart timed out after 120 seconds.\n" },
        .{ .outcome = .unsupported, .expected = "Automatic Codex daemon coordination is unsupported on this platform.\n" },
    };
    for (cases) |case| {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try cli.output.writeCodexDaemonDiagnosticTo(&aw.writer, case.outcome);
        const written = aw.written();
        try std.testing.expectEqualStrings(case.expected, written);
        try std.testing.expect(std.mem.find(u8, written, "Account files switched successfully") == null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "\n"));
    }
}

test "Scenario: Given remove command help when rendering then options explain live API all and target forms" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.help.writeCommandHelp(&aw.writer, false, .remove_account);

    const help = aw.written();
    try std.testing.expect(std.mem.find(u8, help, "Options:\n  --live       Open the live remove UI.") != null);
    try std.testing.expect(std.mem.find(u8, help, "--api        Load usage and account data from APIs.") != null);
    try std.testing.expect(std.mem.find(u8, help, "--all        Remove every stored account.") != null);
    try std.testing.expect(std.mem.find(u8, help, "Remove one or more matching accounts.") != null);
}

test "Scenario: Given alias command help when rendering then set and clear examples are shown" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.help.writeCommandHelp(&aw.writer, false, .alias);

    const help = aw.written();
    try std.testing.expect(std.mem.find(u8, help, "codex-auth alias set <alias|email|display-number|query> <alias>") != null);
    try std.testing.expect(std.mem.find(u8, help, "codex-auth alias clear <alias|email|display-number|query>") != null);
    try std.testing.expect(std.mem.find(u8, help, "codex-auth alias set 02 work") != null);
    try std.testing.expect(std.mem.find(u8, help, "New aliases cannot be empty or only digits.") != null);
}

test "Scenario: Given config help when rendering then live mode is explained" {
    const gpa = std.testing.allocator;
    var config_aw: std.Io.Writer.Allocating = .init(gpa);
    defer config_aw.deinit();

    try cli.help.writeCommandHelp(&config_aw.writer, false, .config);

    const config_help = config_aw.written();
    try std.testing.expect(std.mem.find(u8, config_help, "codex-auth config live --interval <seconds>") != null);
    try std.testing.expect(std.mem.find(u8, config_help, "live --interval <seconds>\n                    Set the live TUI refresh interval from 5 to 3600 seconds.") != null);
    try std.testing.expect(std.mem.find(u8, config_help, "codex-auth config live --interval 60") != null);
    try std.testing.expect(std.mem.find(u8, config_help, "auto") == null);
}

test "Scenario: Given completion help when rendering then shell install flows are explained" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.help.writeCommandHelp(&aw.writer, false, .completion);

    const help = aw.written();
    try std.testing.expect(std.mem.find(u8, help, "codex-auth completion bash") != null);
    try std.testing.expect(std.mem.find(u8, help, "codex-auth completion zsh") != null);
    try std.testing.expect(std.mem.find(u8, help, "codex-auth completion fish") != null);
    try std.testing.expect(std.mem.find(u8, help, "bash   Print Bash completion commands to stdout.") != null);
    try std.testing.expect(std.mem.find(u8, help, "zsh    Print Zsh completion commands to stdout.") != null);
    try std.testing.expect(std.mem.find(u8, help, "fish   Print Fish completion commands to stdout.") != null);
    try std.testing.expect(std.mem.find(u8, help, "~/.local/share/bash-completion/completions/codex-auth") != null);
    try std.testing.expect(std.mem.find(u8, help, "~/.zsh/completions/_codex-auth") != null);
    try std.testing.expect(std.mem.find(u8, help, "~/.config/fish/completions/codex-auth.fish") != null);
    try std.testing.expect(std.mem.find(u8, help, "source ~/.config/fish/completions/codex-auth.fish") != null);
}

test "Scenario: Given __complete with raw words when parsing then args are preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "__complete", "switch", "" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .complete_request => |opts| {
                try std.testing.expectEqual(@as(usize, 2), opts.args.len);
                try std.testing.expectEqualStrings("switch", opts.args[0]);
                try std.testing.expectEqualStrings("", opts.args[1]);
                try std.testing.expect(opts.descriptions);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given __completeNoDesc when parsing then descriptions are disabled" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "__completeNoDesc", "sw" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .complete_request => |opts| {
                try std.testing.expectEqual(@as(usize, 1), opts.args.len);
                try std.testing.expectEqualStrings("sw", opts.args[0]);
                try std.testing.expect(!opts.descriptions);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given __complete without words when parsing then args are empty" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "__complete" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .complete_request => |opts| try std.testing.expectEqual(@as(usize, 0), opts.args.len),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given bash completion when rendering then the script is a __complete trampoline" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeCompletion(&aw.writer, .bash);

    const script = aw.written();
    try std.testing.expect(std.mem.find(u8, script, "_codex_auth_complete()") != null);
    try std.testing.expect(std.mem.find(u8, script, "codex-auth __completeNoDesc \"${argv[@]}\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "complete -F _codex_auth_complete codex-auth") != null);
    try std.testing.expect(std.mem.find(u8, script, "COMP_WORDS") != null);
    try std.testing.expect(std.mem.find(u8, script, "compopt -o default") != null);
    try std.testing.expect(std.mem.find(u8, script, "compopt -o nosort") != null);
    try std.testing.expect(std.mem.find(u8, script, "compgen -d -- \"$dpath\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "dpre=\"${dpath%%=*}=\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "dkeep=\"${dpath%\"$btail\"}\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "while IFS= read -r cand") != null);
    try std.testing.expect(std.mem.find(u8, script, "compopt -o filenames") != null);
    try std.testing.expect(std.mem.find(u8, script, "for cand in \"${cands[@]}\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "printf -v cand '%q' \"${cand#\"$before\"}\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "join_next=1") != null);
    try std.testing.expect(std.mem.find(u8, script, "buf\" == *[:=]") == null);
}

test "Scenario: Given zsh completion when rendering then the script is a __complete trampoline" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeCompletion(&aw.writer, .zsh);

    const script = aw.written();
    try std.testing.expect(std.mem.find(u8, script, "#compdef codex-auth") != null);
    try std.testing.expect(std.mem.find(u8, script, "codex-auth __complete \"${argv[@]}\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "compdef _codex-auth codex-auth") != null);
    try std.testing.expect(std.mem.find(u8, script, "\"${(@)words[2,CURRENT]}\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "_describe -V \"command\" pairs") != null);
    try std.testing.expect(std.mem.find(u8, script, "_describe \"command\" pairs") != null);
    try std.testing.expect(std.mem.find(u8, script, "compadd") == null);
    try std.testing.expect(std.mem.find(u8, script, "_files -/") != null);
    try std.testing.expect(std.mem.find(u8, script, "compset -P '*='") != null);
}

test "Scenario: Given fish completion when rendering then the script is a __complete trampoline" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeCompletion(&aw.writer, .fish);

    const script = aw.written();
    try std.testing.expect(std.mem.find(u8, script, "complete -c codex-auth -e") != null);
    try std.testing.expect(std.mem.find(u8, script, "commandline -opc") != null);
    try std.testing.expect(std.mem.find(u8, script, "commandline -ct") != null);
    try std.testing.expect(std.mem.find(u8, script, "codex-auth __complete $tokens") != null);
    try std.testing.expect(std.mem.find(u8, script, "set -a tokens \"$cur\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "$tokens[-1]\" != \"$cur") == null);
    try std.testing.expect(std.mem.find(u8, script, "__fish_complete_path") != null);
    try std.testing.expect(std.mem.find(u8, script, "__fish_complete_directories") != null);
    try std.testing.expect(std.mem.find(u8, script, "complete -c codex-auth -f -a '(__fish_codex_auth_complete)'") != null);
}

test "Scenario: Given pwsh completion when rendering then the script is a __complete trampoline" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeCompletion(&aw.writer, .pwsh);

    const script = aw.written();
    try std.testing.expect(std.mem.find(u8, script, "function __codex_auth_complete") != null);
    try std.testing.expect(std.mem.find(u8, script, "codex-auth __complete @words") != null);
    try std.testing.expect(std.mem.find(u8, script, "CompletionResult") != null);
    try std.testing.expect(std.mem.find(u8, script, "Register-ArgumentCompleter -Native -CommandName 'codex-auth'") != null);
    try std.testing.expect(std.mem.find(u8, script, "Register-ArgumentCompleter -CommandName 'codex-auth' -ScriptBlock") != null);
    try std.testing.expect(std.mem.find(u8, script, "Get-ChildItem") != null);
    try std.testing.expect(std.mem.find(u8, script, "Where-Object { $_.Extent.StartOffset -lt $cursorPosition }") != null);
    try std.testing.expect(std.mem.find(u8, script, "$text -replace \"'\", \"''\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "GetDirectoryName($pathWord)") != null);
    try std.testing.expect(std.mem.find(u8, script, "$flagPrefix = $Matches[1]") != null);
    try std.testing.expect(std.mem.find(u8, script, "$words[-1] = '\"\"'") != null);
    try std.testing.expect(std.mem.find(u8, script, "$line -match '^:(\\d+)$'") != null);
    try std.testing.expect(std.mem.find(u8, script, "$dirPart -match '[\\\\/]$'") != null);
    try std.testing.expect(std.mem.find(u8, script, "$PSVersionTable.PSVersion.Major -lt 7") != null);
}

test "Scenario: Given scanned import report when rendering then stdout and stderr match the import format" {
    const gpa = std.testing.allocator;
    var stdout_aw: std.Io.Writer.Allocating = .init(gpa);
    defer stdout_aw.deinit();
    var stderr_aw: std.Io.Writer.Allocating = .init(gpa);
    defer stderr_aw.deinit();

    var report = registry.ImportReport.init(.scanned);
    defer report.deinit(gpa);
    report.source_label = try gpa.dupe(u8, "./tokens/");
    try report.addEvent(gpa, "token_ryan.taylor.alpha@email.com.json", .imported, null);
    try report.addEvent(gpa, "token_jane.smith.alpha@email.com.json", .updated, null);
    try report.addEvent(gpa, "token_invalid.json", .skipped, "InvalidJSON");

    try cli.output.writeImportReport(&stdout_aw.writer, &stderr_aw.writer, &report);

    const expected_stdout = try gpa.print(
        "Scanning ./tokens/...\n" ++
            "  imported  token_ryan.taylor.alpha@email.com.json\n" ++
            "  updated   token_jane.smith.alpha@email.com.json\n" ++
            "Import Summary: 1 imported, 1 updated, 1 skipped (total 3 files)\n",
        .{},
    );
    defer gpa.free(expected_stdout);
    try std.testing.expectEqualStrings(expected_stdout, stdout_aw.written());

    const expected_stderr = try gpa.print(
        "  skipped   token_invalid.json: InvalidJSON\n",
        .{},
    );
    defer gpa.free(expected_stderr);
    try std.testing.expectEqualStrings(expected_stderr, stderr_aw.written());
}

test "Scenario: Given single-file skipped import report when rendering then summary stays concise" {
    const gpa = std.testing.allocator;
    var stdout_aw: std.Io.Writer.Allocating = .init(gpa);
    defer stdout_aw.deinit();
    var stderr_aw: std.Io.Writer.Allocating = .init(gpa);
    defer stderr_aw.deinit();

    var report = registry.ImportReport.init(.single_file);
    defer report.deinit(gpa);
    try report.addEvent(gpa, "token_bob.wilson.alpha@email.com.json", .skipped, "MissingEmail");

    try cli.output.writeImportReport(&stdout_aw.writer, &stderr_aw.writer, &report);

    try std.testing.expectEqualStrings(
        "Import Summary: 0 imported, 1 skipped\n",
        stdout_aw.written(),
    );
    const expected_stderr = try gpa.print(
        "  skipped   token_bob.wilson.alpha@email.com.json: MissingEmail\n",
        .{},
    );
    defer gpa.free(expected_stderr);
    try std.testing.expectEqualStrings(expected_stderr, stderr_aw.written());
}

test "Scenario: Given array import report when rendering then items are grouped under the filename" {
    const gpa = std.testing.allocator;
    var stdout_aw: std.Io.Writer.Allocating = .init(gpa);
    defer stdout_aw.deinit();
    var stderr_aw: std.Io.Writer.Allocating = .init(gpa);
    defer stderr_aw.deinit();

    var report = registry.ImportReport.init(.scanned);
    defer report.deinit(gpa);
    report.source_label = try gpa.dupe(u8, "./tokens/");
    try report.addEvent(gpa, "one_token_file.json", .imported, null);
    try report.addItemEvent(gpa, "tokens_array.json", 1, .imported, null, "frank@example.com");
    try report.addItemEvent(gpa, "tokens_array.json", 2, .skipped, "MissingEmail", null);
    try report.addEvent(gpa, "another_token_file.json", .updated, null);

    try cli.output.writeImportReport(&stdout_aw.writer, &stderr_aw.writer, &report);

    try std.testing.expectEqualStrings(
        "Scanning ./tokens/...\n" ++
            "  imported  one_token_file.json\n" ++
            "tokens_array.json:\n" ++
            "  [1] imported  frank@example.com\n" ++
            "  [2] skipped   MissingEmail\n" ++
            "  updated   another_token_file.json\n" ++
            "Import Summary: 2 imported, 1 updated, 1 skipped (total 3 files)\n",
        stdout_aw.written(),
    );
    try std.testing.expectEqualStrings("", stderr_aw.written());
}

test "Scenario: Given color import report when rendering then success and errors use ANSI colors without markers" {
    const gpa = std.testing.allocator;
    var stdout_aw: std.Io.Writer.Allocating = .init(gpa);
    defer stdout_aw.deinit();
    var stderr_aw: std.Io.Writer.Allocating = .init(gpa);
    defer stderr_aw.deinit();

    var report = registry.ImportReport.init(.scanned);
    defer report.deinit(gpa);
    report.source_label = try gpa.dupe(u8, "./tokens/");
    try report.addEvent(gpa, "token_carol.three@example.com.json", .updated, null);
    try report.addEvent(gpa, "token_invalid.json", .skipped, "InvalidJSON");

    try cli.output.writeImportReportWithColor(&stdout_aw.writer, &stderr_aw.writer, &report, true, true);

    try std.testing.expect(std.mem.find(u8, stdout_aw.written(), ansi.green ++ "  updated   token_carol.three@example.com.json") != null);
    try std.testing.expect(std.mem.find(u8, stderr_aw.written(), ansi.red ++ "  skipped   token_invalid.json: InvalidJSON") != null);
    try std.testing.expect(std.mem.find(u8, stdout_aw.written(), "✓") == null);
    try std.testing.expect(std.mem.find(u8, stderr_aw.written(), "✗") == null);
}

test "Scenario: Given removed top-level auto command when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "auto", "enable" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .top_level, "unknown command `auto`");
}

test "Scenario: Given removed config api section when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "config", "api", "status" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .config, "unknown config section `api`");
}

test "Scenario: Given config live interval when parsing then interval is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "config", "live", "--interval", "30" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .config => |opts| switch (opts) {
                .live => |live_opts| try std.testing.expectEqual(@as(u16, 30), live_opts.interval_seconds),
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given config live joined interval when parsing then interval is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "config", "live", "--interval=30" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .config => |opts| switch (opts) {
                .live => |live_opts| try std.testing.expectEqual(@as(u16, 30), live_opts.interval_seconds),
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given config live invalid interval when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "config", "live", "--interval", "4" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .config, "`--interval` must be an integer from 5 to 3600 seconds.");
}

test "Scenario: Given config live unknown flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "config", "live", "--refresh", "30" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .config, "unknown flag `--refresh` for `config live`.");
}

test "Scenario: Given alias set when parsing then selector and alias are preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "alias", "set", "john@example.com", "work" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .alias => |opts| switch (opts) {
                .set => |set_opts| {
                    try std.testing.expectEqualStrings("john@example.com", set_opts.selector);
                    try std.testing.expectEqualStrings("work", set_opts.alias);
                },
                else => return error.TestExpectedEqual,
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given alias clear when parsing then selector is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "alias", "clear", "work" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .alias => |opts| switch (opts) {
                .clear => |clear_opts| try std.testing.expectEqualStrings("work", clear_opts.selector),
                else => return error.TestExpectedEqual,
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given alias set missing value when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "alias", "set", "work" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .alias, "`alias set` requires a selector and alias.");
}

test "Scenario: Given alias unknown subcommand when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "alias", "rename", "work", "personal" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .alias, "unknown alias subcommand `rename`");
}

test "Scenario: Given migrate when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "migrate" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .top_level, "unknown command `migrate`");
}

test "Scenario: Given clean when parsing then clean command is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "clean" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .clean => {},
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given clean background when parsing then background target is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "clean", "background" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .clean => |opts| try std.testing.expectEqual(cli.types.CleanTarget.background, opts.target),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given codex login access denied when rendering then plain English retry hint is included" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.output.writeCodexLoginLaunchFailureHintTo(&aw.writer, "AccessDenied", false);

    const hint = aw.written();
    try std.testing.expect(std.mem.find(u8, hint, "failed to launch the `codex login` process.") != null);
    try std.testing.expect(std.mem.find(u8, hint, "Try running `codex login` manually, then retry your command.") != null);
    try std.testing.expect(std.mem.find(u8, hint, "AccessDenied") == null);
}

test "Scenario: Given codex login client missing when rendering then detection hint is included" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.output.writeCodexLoginLaunchFailureHintTo(&aw.writer, "FileNotFound", false);

    const hint = aw.written();
    try std.testing.expect(std.mem.find(u8, hint, "the `codex` executable was not found in your PATH.") != null);
    try std.testing.expect(std.mem.find(u8, hint, "Ensure the Codex CLI is installed and available in your environment.") != null);
}

test "Scenario: Given PowerShell is missing for the codex ps1 launcher when rendering then the hint names PowerShell" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.output.writeCodexLoginLaunchFailureHintTo(&aw.writer, "PowerShellNotFound", false);

    const hint = aw.written();
    try std.testing.expect(std.mem.find(u8, hint, "the `codex.ps1` launcher requires PowerShell") != null);
    try std.testing.expect(std.mem.find(u8, hint, "Install PowerShell, or use a Codex CLI installation that provides `codex.exe`, `codex.cmd`, or `codex.bat`, then retry your command.") != null);
    try std.testing.expect(std.mem.find(u8, hint, "the `codex` executable was not found in your PATH.") == null);
}

test "Scenario: Given login help when rendering then device auth usage is included" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.help.writeCommandHelp(&aw.writer, false, .login);

    const help = aw.written();
    try std.testing.expect(std.mem.find(u8, help, "codex-auth login --device-auth") != null);
    try std.testing.expect(std.mem.find(u8, help, "Options:\n  --device-auth   Run `codex login --device-auth` before adding the account.") != null);
}

test "Scenario: Given login options when building codex argv then device auth is forwarded" {
    try expectArgv(cli.login.codexLoginArgs(.{}), &[_][]const u8{ "codex", "login" });
    try expectArgv(cli.login.codexLoginArgs(.{ .device_auth = true }), &[_][]const u8{ "codex", "login", "--device-auth" });
}

test "Scenario: Given winget and npm Windows launchers when resolving then PATH entry order is preserved" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("winget-bin");
    try tmp.dir.makePath("npm-bin");
    try tmp.dir.writeFile(.{ .sub_path = "winget-bin/codex.exe", .data = "" });
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex", .data = "#!/bin/sh\nexit 1\n" });
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex.cmd", .data = "@echo off\r\nexit /b 0\r\n" });
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex.bat", .data = "@echo off\r\nexit /b 0\r\n" });
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex.ps1", .data = "exit 0\n" });
    const root_dir = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root_dir);
    const winget_dir = try std.Io.Dir.path.join(gpa, &[_][]const u8{ root_dir, "winget-bin" });
    defer gpa.free(winget_dir);
    const npm_dir = try std.Io.Dir.path.join(gpa, &[_][]const u8{ root_dir, "npm-bin" });
    defer gpa.free(npm_dir);

    var exe_first = (try cli.login.resolveWindowsCodexPathEntriesAlloc(gpa, &[_][]const u8{ winget_dir, npm_dir })) orelse return error.TestUnexpectedResult;
    defer exe_first.deinit(gpa);
    try std.testing.expectEqual(cli.login.WindowsCodexPathKind.exe, exe_first.kind);
    try std.testing.expect(std.mem.endsWith(u8, exe_first.path, "codex.exe"));

    var cmd_first = (try cli.login.resolveWindowsCodexPathEntriesAlloc(gpa, &[_][]const u8{ npm_dir, winget_dir })) orelse return error.TestUnexpectedResult;
    defer cmd_first.deinit(gpa);
    try std.testing.expectEqual(cli.login.WindowsCodexPathKind.cmd, cmd_first.kind);
    try std.testing.expect(std.mem.endsWith(u8, cmd_first.path, "codex.cmd"));
}

test "Scenario: Given exe cmd bat and ps1 in one Windows directory when resolving then the fixed launcher priority wins" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("mixed-bin");
    try tmp.dir.writeFile(.{ .sub_path = "mixed-bin/codex.exe", .data = "" });
    try tmp.dir.writeFile(.{ .sub_path = "mixed-bin/codex.cmd", .data = "@echo off\r\nexit /b 0\r\n" });
    try tmp.dir.writeFile(.{ .sub_path = "mixed-bin/codex.bat", .data = "@echo off\r\nexit /b 0\r\n" });
    try tmp.dir.writeFile(.{ .sub_path = "mixed-bin/codex.ps1", .data = "exit 0\n" });
    const root_dir = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root_dir);
    const mixed_dir = try std.Io.Dir.path.join(gpa, &[_][]const u8{ root_dir, "mixed-bin" });
    defer gpa.free(mixed_dir);

    var resolved = (try cli.login.resolveWindowsCodexPathEntriesAlloc(gpa, &[_][]const u8{mixed_dir})) orelse return error.TestUnexpectedResult;
    defer resolved.deinit(gpa);
    try std.testing.expectEqual(cli.login.WindowsCodexPathKind.exe, resolved.kind);
    try std.testing.expect(std.mem.endsWith(u8, resolved.path, "codex.exe"));
}

test "Scenario: Given only a batch Windows launcher when resolving then bat is used before ps1" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("npm-bin");
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex", .data = "#!/bin/sh\nexit 1\n" });
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex.bat", .data = "@echo off\r\nexit /b 0\r\n" });
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex.ps1", .data = "exit 0\n" });

    const root_dir = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root_dir);
    const npm_dir = try std.Io.Dir.path.join(gpa, &[_][]const u8{ root_dir, "npm-bin" });
    defer gpa.free(npm_dir);

    var resolved = (try cli.login.resolveWindowsCodexPathEntriesAlloc(gpa, &[_][]const u8{npm_dir})) orelse return error.TestUnexpectedResult;
    defer resolved.deinit(gpa);
    try std.testing.expectEqual(cli.login.WindowsCodexPathKind.bat, resolved.kind);
    try std.testing.expect(std.mem.endsWith(u8, resolved.path, "codex.bat"));
}

test "Scenario: Given only the bare npm shell launcher on Windows when resolving then it is ignored" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("npm-bin");
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex", .data = "#!/bin/sh\nexit 1\n" });

    const root_dir = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root_dir);
    const npm_dir = try std.Io.Dir.path.join(gpa, &[_][]const u8{ root_dir, "npm-bin" });
    defer gpa.free(npm_dir);

    try std.testing.expect((try cli.login.resolveWindowsCodexPathEntriesAlloc(gpa, &[_][]const u8{npm_dir})) == null);
}

test "Scenario: Given an earlier PowerShell launcher and a later native Windows launcher when resolving then ps1 stays a global fallback" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("npm-bin");
    try tmp.dir.makePath("winget-bin");
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex", .data = "#!/bin/sh\nexit 1\n" });
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex.ps1", .data = "exit 0\n" });
    try tmp.dir.writeFile(.{ .sub_path = "winget-bin/codex.exe", .data = "" });

    const root_dir = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root_dir);
    const npm_dir = try std.Io.Dir.path.join(gpa, &[_][]const u8{ root_dir, "npm-bin" });
    defer gpa.free(npm_dir);
    const winget_dir = try std.Io.Dir.path.join(gpa, &[_][]const u8{ root_dir, "winget-bin" });
    defer gpa.free(winget_dir);

    var resolved = (try cli.login.resolveWindowsCodexPathEntriesAlloc(gpa, &[_][]const u8{ npm_dir, winget_dir })) orelse return error.TestUnexpectedResult;
    defer resolved.deinit(gpa);

    try std.testing.expectEqual(cli.login.WindowsCodexPathKind.exe, resolved.kind);
    try std.testing.expect(std.mem.endsWith(u8, resolved.path, "codex.exe"));
}

test "Scenario: Given only PowerShell Windows launcher when resolving then ps1 is used after cmd is absent" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("npm-bin");
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex", .data = "#!/bin/sh\nexit 1\n" });
    try tmp.dir.writeFile(.{ .sub_path = "npm-bin/codex.ps1", .data = "exit 0\n" });

    const root_dir = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root_dir);
    const npm_dir = try std.Io.Dir.path.join(gpa, &[_][]const u8{ root_dir, "npm-bin" });
    defer gpa.free(npm_dir);

    var resolved = (try cli.login.resolveWindowsCodexPathEntriesAlloc(gpa, &[_][]const u8{npm_dir})) orelse return error.TestUnexpectedResult;
    defer resolved.deinit(gpa);
    try std.testing.expectEqual(cli.login.WindowsCodexPathKind.ps1, resolved.kind);
    try std.testing.expect(std.mem.endsWith(u8, resolved.path, "codex.ps1"));
}

test "Scenario: Given retryable Windows build and spawn failures when selecting the final hint then build failure beats generic FileNotFound" {
    const failure = cli.login.finalRetryableWindowsCodexLaunchFailure(
        error.FileNotFound,
        .powershell_not_found,
    ) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqualStrings("PowerShellNotFound", failure.hint_name);
    try std.testing.expect(failure.err == error.PowerShellNotFound);
}

test "Scenario: Given retryable Windows build and spawn failures when selecting the final hint then non-generic spawn failure still wins" {
    const failure = cli.login.finalRetryableWindowsCodexLaunchFailure(
        error.AccessDenied,
        .powershell_not_found,
    ) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqualStrings("AccessDenied", failure.hint_name);
    try std.testing.expect(failure.err == error.AccessDenied);
}

test "Scenario: Given switch with positional query when parsing then non-interactive target is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "user@example.com" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .switch_account => |opts| {
                switch (opts.target) {
                    .query => |query| try std.testing.expectEqualStrings("user@example.com", query),
                    else => return error.TestExpectedEqual,
                }
                try std.testing.expectEqual(cli.types.ApiMode.default, opts.api_mode);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given top-level dash when parsing then previous switch is selected" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "-" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .switch_account => |opts| {
                try std.testing.expectEqual(cli.types.SwitchTarget.previous, opts.target);
                try std.testing.expectEqual(cli.types.ApiMode.default, opts.api_mode);
                try std.testing.expect(!opts.live);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given top-level dash with switch flags when parsing then the shortcut accepts one-shot flags" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { args: []const [:0]const u8, json: bool = false, no_restart: bool = false }{
        .{ .args = &.{ "codex-auth", "-", "--json" }, .json = true },
        .{ .args = &.{ "codex-auth", "-", "--no-restart-daemon" }, .no_restart = true },
        .{ .args = &.{ "codex-auth", "-", "--json", "--no-restart-daemon" }, .json = true, .no_restart = true },
    };
    for (cases) |case| {
        var result = try cli.commands.parseArgs(gpa, case.args);
        defer cli.commands.freeParseResult(gpa, &result);
        switch (result) {
            .command => |cmd| switch (cmd) {
                .switch_account => |opts| {
                    try std.testing.expectEqual(cli.types.SwitchTarget.previous, opts.target);
                    try std.testing.expectEqual(case.json, opts.json);
                    try std.testing.expectEqual(case.no_restart, opts.no_restart_daemon);
                },
                else => return error.TestExpectedEqual,
            },
            else => return error.TestExpectedEqual,
        }
    }
}

test "Scenario: Given top-level dash with picker-mode flags when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const cases = [_][]const [:0]const u8{
        &.{ "codex-auth", "-", "--api" },
        &.{ "codex-auth", "-", "--skip-api" },
        &.{ "codex-auth", "-", "--live" },
    };
    for (cases) |args| {
        var result = try cli.commands.parseArgs(gpa, args);
        defer cli.commands.freeParseResult(gpa, &result);
        try expectUsageError(result, .switch_account, "does not support `--live`, `--api`, or `--skip-api`");
    }
}

test "Scenario: Given top-level dash with extra arguments when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "-", "beta" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "unexpected argument after `-`");
}

test "Scenario: Given switch dash when parsing then it is read as a query selector" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "-" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .switch_account => |opts| switch (opts.target) {
                .query => |query| try std.testing.expectEqualStrings("-", query),
                else => return error.TestExpectedEqual,
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given switch json query when parsing then query target and json mode are preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "user@example.com", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .switch_account => |opts| {
                try std.testing.expect(opts.json);
                switch (opts.target) {
                    .query => |query| try std.testing.expectEqualStrings("user@example.com", query),
                    else => return error.TestExpectedEqual,
                }
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given switch dash with json when parsing then dash is a query with json mode" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "-", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .switch_account => |opts| {
                try std.testing.expect(opts.json);
                switch (opts.target) {
                    .query => |query| try std.testing.expectEqualStrings("-", query),
                    else => return error.TestExpectedEqual,
                }
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given switch previous flag with json when parsing then the unsupported flag is rejected" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--previous", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .usage_error => |usage_err| {
            try std.testing.expect(usage_err.json);
            try std.testing.expect(std.mem.find(u8, usage_err.message, "unknown flag `--previous`") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given switch json without target when parsing then json usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .usage_error => |usage_err| {
            try std.testing.expect(usage_err.json);
            try std.testing.expect(std.mem.find(u8, usage_err.message, "requires an explicit account query") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given switch query with skip-api flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--skip-api", "02" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "does not support");
}

test "Scenario: Given switch interactive with live flag when parsing then live mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--live" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .switch_account => |opts| {
                try std.testing.expect(opts.live);
                try std.testing.expectEqual(cli.types.SwitchTarget.picker, opts.target);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given switch with removed auto flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--live", "--auto" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "unknown flag `--auto`");
}

test "Scenario: Given switch with removed auto flag without live when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--auto" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "unknown flag `--auto`");
}

test "Scenario: Given switch query with live flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--live", "02" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "does not support");
}

test "Scenario: Given switch interactive with skip-api flag when parsing then skip-api mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--skip-api" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .switch_account => |opts| {
                try std.testing.expectEqual(cli.types.SwitchTarget.picker, opts.target);
                try std.testing.expectEqual(cli.types.ApiMode.skip_api, opts.api_mode);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given switch interactive with api flag when parsing then api mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--api" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .switch_account => |opts| {
                try std.testing.expectEqual(cli.types.SwitchTarget.picker, opts.target);
                try std.testing.expectEqual(cli.types.ApiMode.force_api, opts.api_mode);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given switch query with api flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--api", "02" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "does not support");
}

test "Scenario: Given switch dash with api flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--api", "-" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "does not support `--live`, `--api`, or `--skip-api`");
}

test "Scenario: Given switch dash with live flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--live", "-" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "does not support `--live`, `--api`, or `--skip-api`");
}

test "Scenario: Given switch dash with skip-api flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--skip-api", "-" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "does not support `--live`, `--api`, or `--skip-api`");
}

test "Scenario: Given switch query with removed auto flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--live", "--auto", "02" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "unknown flag `--auto`");
}

test "Scenario: Given switch with duplicate target when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "a@example.com", "b@example.com" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "unexpected extra query");
}

test "Scenario: Given switch with unexpected flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "switch", "--email", "a@example.com" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .switch_account, "unknown flag");
}

test "Scenario: Given remove with positional query when parsing then selector mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "user@example.com" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .remove_account => |opts| {
                try std.testing.expectEqual(@as(usize, 1), opts.selectors.len);
                try std.testing.expect(std.mem.eql(u8, opts.selectors[0], "user@example.com"));
                try std.testing.expect(!opts.all);
                try std.testing.expectEqual(cli.types.ApiMode.default, opts.api_mode);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given remove with all flag when parsing then all mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--all" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .remove_account => |opts| {
                try std.testing.expectEqual(@as(usize, 0), opts.selectors.len);
                try std.testing.expect(opts.all);
                try std.testing.expectEqual(cli.types.ApiMode.default, opts.api_mode);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given remove all with json flag when parsing then all and json modes are preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--all", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .remove_account => |opts| {
                try std.testing.expect(opts.all);
                try std.testing.expect(opts.json);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given remove json without selector when parsing then json usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .usage_error => |usage_err| {
            try std.testing.expect(usage_err.json);
            try std.testing.expect(std.mem.find(u8, usage_err.message, "requires selectors or `--all`") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given remove selector then invalid json flag when parsing then selector is released" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "alpha", "--bad", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .usage_error => |usage_err| {
            try std.testing.expect(usage_err.json);
            try std.testing.expect(std.mem.find(u8, usage_err.message, "unknown flag `--bad`") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given remove with multiple selectors when parsing then all selectors are preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "01", "b@example.com", "03" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .remove_account => |opts| {
                try std.testing.expectEqual(@as(usize, 3), opts.selectors.len);
                try std.testing.expect(std.mem.eql(u8, opts.selectors[0], "01"));
                try std.testing.expect(std.mem.eql(u8, opts.selectors[1], "b@example.com"));
                try std.testing.expect(std.mem.eql(u8, opts.selectors[2], "03"));
                try std.testing.expect(!opts.all);
                try std.testing.expectEqual(cli.types.ApiMode.default, opts.api_mode);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given interactive remove with skip-api flag when parsing then skip-api mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--skip-api" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .remove_account => |opts| {
                try std.testing.expectEqual(cli.types.ApiMode.skip_api, opts.api_mode);
                try std.testing.expect(!opts.live);
                try std.testing.expectEqual(@as(usize, 0), opts.selectors.len);
                try std.testing.expect(!opts.all);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given interactive remove with live flag when parsing then live mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--live" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .remove_account => |opts| {
                try std.testing.expect(opts.live);
                try std.testing.expectEqual(@as(usize, 0), opts.selectors.len);
                try std.testing.expect(!opts.all);
                try std.testing.expectEqual(cli.types.ApiMode.default, opts.api_mode);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given interactive remove with api flag when parsing then api mode is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--api" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .remove_account => |opts| {
                try std.testing.expectEqual(cli.types.ApiMode.force_api, opts.api_mode);
                try std.testing.expect(!opts.live);
                try std.testing.expectEqual(@as(usize, 0), opts.selectors.len);
                try std.testing.expect(!opts.all);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given remove query with skip-api flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--skip-api", "01" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .remove_account, "do not support `--live`, `--api`, or `--skip-api`");
}

test "Scenario: Given remove query with live flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--live", "01" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .remove_account, "do not support");
}

test "Scenario: Given remove query with api flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--api", "work" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .remove_account, "do not support `--live`, `--api`, or `--skip-api`");
}

test "Scenario: Given remove all with api flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--api", "--all" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .remove_account, "do not support `--live`, `--api`, or `--skip-api`");
}

test "Scenario: Given remove with unexpected flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--email" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .remove_account, "unknown flag");
}

test "Scenario: Given remove with all and query when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "remove", "--all", "a@example.com" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .remove_account, "cannot combine `--all`");
}

test "Scenario: Given multiple removed accounts when rendering summary then emails are joined on one line" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const emails = [_][]const u8{ "alpha@example.com", "beta@example.com" };

    try cli.output.writeRemoveSummaryTo(&aw.writer, &emails);

    try std.testing.expectEqualStrings(
        "Removed 2 account(s): alpha@example.com, beta@example.com\n",
        aw.written(),
    );
}

test "Scenario: Given multiple matched accounts when rendering confirmation then the prompt lists each email" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const emails = [_][]const u8{ "alpha@example.com", "beta@example.com" };

    try cli.output.writeRemoveConfirmationTo(&aw.writer, &emails);

    try std.testing.expectEqualStrings(
        "Matched multiple accounts:\n" ++
            "- alpha@example.com\n" ++
            "- beta@example.com\n" ++
            "Confirm delete? [y/N]: ",
        aw.written(),
    );
}

test "Scenario: Given singleton aliases from different emails when building remove labels then each label keeps email context" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "work", .business);
    try appendAccount(gpa, &reg, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", "beta@example.com", "work", .business);

    const indices = [_]usize{ 0, 1 };
    var labels = try cli.output.buildRemoveLabels(gpa, &reg, &indices);
    defer {
        for (labels.items) |label| gpa.free(@constCast(label));
        labels.deinit(gpa);
    }

    try std.testing.expectEqual(@as(usize, 2), labels.items.len);
    try std.testing.expectEqualStrings("work(alpha@example.com)", labels.items[0]);
    try std.testing.expectEqualStrings("work(beta@example.com)", labels.items[1]);
}

test "Scenario: Given singleton account names from different emails when building remove labels then each label keeps email context" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "", .business);
    reg.accounts.items[0].account_name = try gpa.dupe(u8, "Workspace");
    try appendAccount(gpa, &reg, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", "beta@example.com", "", .business);
    reg.accounts.items[1].account_name = try gpa.dupe(u8, "Workspace");

    const indices = [_]usize{ 0, 1 };
    var labels = try cli.output.buildRemoveLabels(gpa, &reg, &indices);
    defer {
        for (labels.items) |label| gpa.free(@constCast(label));
        labels.deinit(gpa);
    }

    try std.testing.expectEqual(@as(usize, 2), labels.items.len);
    try std.testing.expectEqualStrings("Workspace(alpha@example.com)", labels.items[0]);
    try std.testing.expectEqualStrings("Workspace(beta@example.com)", labels.items[1]);
}

test "Scenario: Given selector environment when deciding switch or remove UI then only non-tty streams use the numbered selector" {
    try std.testing.expect(cli.picker.shouldUseNumberedSwitchSelector(false, false, true));
    try std.testing.expect(cli.picker.shouldUseNumberedSwitchSelector(false, true, false));
    try std.testing.expect(!cli.picker.shouldUseNumberedSwitchSelector(false, true, true));
    try std.testing.expect(!cli.picker.shouldUseNumberedSwitchSelector(true, true, true));

    try std.testing.expect(cli.picker.shouldUseNumberedRemoveSelector(false, false, true));
    try std.testing.expect(cli.picker.shouldUseNumberedRemoveSelector(false, true, false));
    try std.testing.expect(!cli.picker.shouldUseNumberedRemoveSelector(false, true, true));
    try std.testing.expect(!cli.picker.shouldUseNumberedRemoveSelector(true, true, true));
}

test "Scenario: Given stored accounts when completing an account selector then one selector hint is emitted per account" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "work", .business);
    try appendAccount(gpa, &reg, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", "beta@example.com", "", .plus);
    try registry.saveRegistry(gpa, codex_home, &reg);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeAccountCandidates(&aw.writer, gpa, codex_home, "", true);

    const out = aw.written();
    try std.testing.expect(std.mem.find(u8, out, "work\twork(alpha@example.com)\n") != null);
    try std.testing.expect(std.mem.find(u8, out, "beta@example.com\tbeta@example.com\n") != null);
    try std.testing.expect(std.mem.find(u8, out, "alpha@example.com\t") == null);
    try std.testing.expect(std.mem.find(u8, out, "01:") == null);
}

test "Scenario: Given stored accounts when completing with a prefix then only matching candidates are emitted" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "work", .business);
    try appendAccount(gpa, &reg, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", "beta@example.com", "", .plus);
    try registry.saveRegistry(gpa, codex_home, &reg);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeAccountCandidates(&aw.writer, gpa, codex_home, "wo", true);

    try std.testing.expectEqualStrings("work\twork(alpha@example.com)\n", aw.written());
}

test "Scenario: Given grouped accounts sharing an email when completing an account selector then the hints fall back to account keys" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "same@example.com", "", .business);
    try appendAccount(gpa, &reg, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", "same@example.com", "", .plus);
    try registry.saveRegistry(gpa, codex_home, &reg);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeAccountCandidates(&aw.writer, gpa, codex_home, "", true);

    const out = aw.written();
    try std.testing.expect(std.mem.find(u8, out, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "same@example.com\t") == null);
    try std.testing.expect(std.mem.find(u8, out, "01:") == null);
}

test "Scenario: Given a colon-containing alias when completing an account selector then it stays the hint of its own account" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "", .business);
    try appendAccount(gpa, &reg, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", "beta@example.com", "01:alpha@example.com", .plus);
    try registry.saveRegistry(gpa, codex_home, &reg);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeAccountCandidates(&aw.writer, gpa, codex_home, "", true);

    const out = aw.written();
    try std.testing.expect(std.mem.find(u8, out, "alpha@example.com\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "01:alpha@example.com\t") != null);
}

test "Scenario: Given a flag-like alias when completing an account selector then the hint falls back to a safe label" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "--all", .business);
    try appendAccount(gpa, &reg, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", "shared@example.com", "-n", .plus);
    try appendAccount(gpa, &reg, "user-3KxBq7TzR5mNp9SfLpT8JdEe::a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d", "shared@example.com", "", .plus);
    try appendAccount(gpa, &reg, "user-6MnDq9WzR7mPx5SfLqT2JdFf::b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e", "colon@example.com", ":work", .plus);
    try appendAccount(gpa, &reg, "user-9OpEq1XzR8mQy6SfLrT6JdGg::c3d4e5f6-a7b8-4c9d-0e1f-2a3b4c5d6e7f", "ctrl@example.com", "wo\trk", .plus);
    try appendAccount(gpa, &reg, "user-2QaFs3YzR9mRz7SfLsT8JdHh::d4e5f6a7-b8c9-4d0e-1f2a-3b4c5d6e7f8a", "num@example.com", "9", .plus);
    try registry.saveRegistry(gpa, codex_home, &reg);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeAccountCandidates(&aw.writer, gpa, codex_home, "", true);

    const out = aw.written();
    try std.testing.expect(std.mem.find(u8, out, "alpha@example.com\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "colon@example.com\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "ctrl@example.com\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "num@example.com\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "\n9\t") == null);
    try std.testing.expect(std.mem.find(u8, out, "--all\t") == null);
    try std.testing.expect(std.mem.find(u8, out, "-n\t") == null);
    try std.testing.expect(std.mem.find(u8, out, ":work\t") == null);
    try std.testing.expect(std.mem.find(u8, out, "shared@example.com\t") == null);
    try std.testing.expect(std.mem.find(u8, out, "wo\trk") == null);
}

test "Scenario: Given an alias spelling another account key when completing an account selector then the hint falls back" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", .business);
    try appendAccount(gpa, &reg, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", "beta@example.com", "", .plus);
    try registry.saveRegistry(gpa, codex_home, &reg);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeAccountCandidates(&aw.writer, gpa, codex_home, "", true);

    const out = aw.written();
    try std.testing.expect(std.mem.find(u8, out, "alpha@example.com\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "beta@example.com\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960\t") == null);
}

test "Scenario: Given shared-email accounts with unique aliases when completing an account selector then the hints carry the aliases" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "same@example.com", "work", .business);
    try appendAccount(gpa, &reg, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", "same@example.com", "play", .plus);
    try registry.saveRegistry(gpa, codex_home, &reg);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try cli.completion.writeAccountCandidates(&aw.writer, gpa, codex_home, "", true);

    const out = aw.written();
    try std.testing.expect(std.mem.find(u8, out, "work\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "play\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "same@example.com\t") == null);
    try std.testing.expect(std.mem.find(u8, out, "01:") == null);
}

fn completeResponse(gpa: std.mem.Allocator, codex_home: []const u8, args: []const []const u8) ![]u8 {
    return completeResponseMode(gpa, codex_home, args, true);
}

fn completeResponseNoDesc(gpa: std.mem.Allocator, codex_home: []const u8, args: []const []const u8) ![]u8 {
    return completeResponseMode(gpa, codex_home, args, false);
}

fn completeResponseMode(gpa: std.mem.Allocator, codex_home: []const u8, args: []const []const u8, descriptions: bool) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try cli.completion.writeCompleteResponse(&aw.writer, gpa, codex_home, args, descriptions);
    return gpa.dupe(u8, aw.written());
}

test "Scenario: Given a partial command word when completing then matching command names are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{"sw"};
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings("switch\tSwitch the active account\n:36\n", out);
}

test "Scenario: Given a flag prefix inside switch when completing then flags are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "switch", "-" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expect(std.mem.find(u8, out, "--live\tOpen the live switch UI") != null);
    try std.testing.expect(std.mem.find(u8, out, "--json\tEmit one machine-readable JSON document for non-interactive switch") != null);
    try std.testing.expect(std.mem.find(u8, out, "-\tSwitch to the previous active account") == null);
    try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
}

test "Scenario: Given a switch selector position when completing then account candidates and the nofile directive are emitted" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);
    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "work", .business);
    try registry.saveRegistry(gpa, codex_home, &reg);

    const args = [_][]const u8{ "switch", "" };
    const out = try completeResponse(gpa, codex_home, &args);
    defer gpa.free(out);

    try std.testing.expect(std.mem.find(u8, out, "work\twork(alpha@example.com)") != null);
    try std.testing.expect(std.mem.find(u8, out, "01:") == null);
    try std.testing.expect(std.mem.find(u8, out, "-\t") == null);
    try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
}

test "Scenario: Given a remove selector position when completing then account candidates repeat" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);
    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "", .business);
    try registry.saveRegistry(gpa, codex_home, &reg);

    const args = [_][]const u8{ "remove", "alpha@example.com", "" };
    const out = try completeResponse(gpa, codex_home, &args);
    defer gpa.free(out);

    try std.testing.expect(std.mem.find(u8, out, "alpha@example.com") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
}

test "Scenario: Given an alias set selector when completing then account candidates are emitted" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);
    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "", .business);
    try registry.saveRegistry(gpa, codex_home, &reg);

    const args = [_][]const u8{ "alias", "set", "" };
    const out = try completeResponse(gpa, codex_home, &args);
    defer gpa.free(out);

    try std.testing.expect(std.mem.find(u8, out, "alpha@example.com\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "01:") == null);
    try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
}

test "Scenario: Given an alias set alias position when completing then no candidates are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "alias", "set", "alpha", "" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings(":36\n", out);
}

test "Scenario: Given an import path position when completing then file completion is allowed" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "import", "" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expect(std.mem.find(u8, out, "--alias\t") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, ":0\n"));
}

test "Scenario: Given an app platform flag value when completing then choices are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "app", "--platform", "w" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings("win\twin\nwsl\twsl\n:36\n", out);
}

test "Scenario: Given an empty joined choices flag when completing then the choices stay pending" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "app", "--platform=", "" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings("win\twin\nwsl\twsl\nmac\tmac\n:36\n", out);
}

test "Scenario: Given an empty joined freeform flag when completing then the flag is consumed" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "import", "--alias=", "" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expect(std.mem.find(u8, out, "--alias\t") == null);
    try std.testing.expect(std.mem.endsWith(u8, out, ":0\n"));
}

test "Scenario: Given conflicting flags when completing then rejected combinations are suppressed" {
    const gpa = std.testing.allocator;

    {
        const args = [_][]const u8{ "switch", "work", "--l" };
        const out = try completeResponse(gpa, "/nonexistent", &args);
        defer gpa.free(out);
        try std.testing.expect(std.mem.find(u8, out, "--live") == null);
    }
    {
        const args = [_][]const u8{ "switch", "--api", "--s" };
        const out = try completeResponse(gpa, "/nonexistent", &args);
        defer gpa.free(out);
        try std.testing.expect(std.mem.find(u8, out, "--skip-api") == null);
    }
    {
        const args = [_][]const u8{ "switch", "--api", "wo" };
        const out = try completeResponse(gpa, "/nonexistent", &args);
        defer gpa.free(out);
        try std.testing.expect(std.mem.find(u8, out, "work") == null);
    }
    {
        const args = [_][]const u8{ "switch", "--json", "-" };
        const out = try completeResponse(gpa, "/nonexistent", &args);
        defer gpa.free(out);
        try std.testing.expect(std.mem.find(u8, out, "-\t") == null);
    }
    {
        // A bare `-` is a positional selector, so `switch - --j` may offer `--json`.
        const args = [_][]const u8{ "switch", "-", "--j" };
        const out = try completeResponse(gpa, "/nonexistent", &args);
        defer gpa.free(out);
        try std.testing.expect(std.mem.find(u8, out, "--json\t") != null);
    }
    {
        // The PowerShell <7.2 empty-word sentinel normalizes to an empty prefix.
        const args = [_][]const u8{ "switch", "\"\"" };
        const out = try completeResponse(gpa, "/nonexistent", &args);
        defer gpa.free(out);
        const empty_args = [_][]const u8{ "switch", "" };
        const empty_out = try completeResponse(gpa, "/nonexistent", &empty_args);
        defer gpa.free(empty_out);
        try std.testing.expectEqualStrings(empty_out, out);
    }
    {
        const args = [_][]const u8{ "remove", "--all", "" };
        const out = try completeResponse(gpa, "/nonexistent", &args);
        defer gpa.free(out);
        try std.testing.expect(std.mem.find(u8, out, "--json\t") != null);
        try std.testing.expect(std.mem.find(u8, out, "--all\t") == null);
        try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
    }
    {
        const args = [_][]const u8{ "remove", "--all", "--l" };
        const out = try completeResponse(gpa, "/nonexistent", &args);
        defer gpa.free(out);
        try std.testing.expect(std.mem.find(u8, out, "--live") == null);
    }
    {
        const args = [_][]const u8{ "remove", "work", "--a" };
        const out = try completeResponse(gpa, "/nonexistent", &args);
        defer gpa.free(out);
        try std.testing.expect(std.mem.find(u8, out, "--all") == null);
        try std.testing.expect(std.mem.find(u8, out, "--api") == null);
    }
}

test "Scenario: Given an inline flag value when completing then joined candidates are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "app", "--platform=w" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings("--platform=win\twin\n--platform=wsl\twsl\n:36\n", out);
}

test "Scenario: Given a duplicate joined flag value when completing then no candidates are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "app", "--platform", "win", "--platform=w" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings(":36\n", out);
}

test "Scenario: Given a freeform flag value when completing then no candidates are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "import", "--alias", "" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings(":36\n", out);
}

test "Scenario: Given an unknown command word when completing then no candidates are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "bogus", "" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings(":36\n", out);
}

test "Scenario: Given a help topic position when completing then command names are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "help", "al" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings("alias\tSet or clear account aliases\n:36\n", out);
}

test "Scenario: Given a config live position when completing then its flags are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "config", "live", "--interval", "" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings(":36\n", out);
}

test "Scenario: Given no-desc mode when completing then candidates carry no description column" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{"sw"};
    const out = try completeResponseNoDesc(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings("switch\n:36\n", out);
}

test "Scenario: Given no-desc mode when completing account selectors then values and directive match desc mode" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);
    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "work", .business);
    try registry.saveRegistry(gpa, codex_home, &reg);

    const args = [_][]const u8{ "switch", "" };
    const out = try completeResponseNoDesc(gpa, codex_home, &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings("work\n:36\n", out);
}

test "Scenario: Given a partial reset word when completing then the reset command is emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{"res"};
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings("reset\tUse the available reset credit that expires first\n:36\n", out);
}

test "Scenario: Given a reset selector position when completing then account candidates and the nofile directive are emitted" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    var reg = makeRegistry();
    defer reg.deinit(gpa);
    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alpha@example.com", "work", .business);
    try registry.saveRegistry(gpa, codex_home, &reg);

    const args = [_][]const u8{ "reset", "" };
    const out = try completeResponse(gpa, codex_home, &args);
    defer gpa.free(out);

    try std.testing.expect(std.mem.find(u8, out, "work\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "01:") == null);
    try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
}

test "Scenario: Given a dash prefix inside switch when completing then the no-restart flag is emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "switch", "--n" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings("--no-restart-daemon\tAttempt in-place daemon reload; never restart\n:36\n", out);
}

test "Scenario: Given a flag prefix after the top-level dash when completing then one-shot flags are emitted" {
    const gpa = std.testing.allocator;
    const args = [_][]const u8{ "-", "--" };
    const out = try completeResponse(gpa, "/nonexistent", &args);
    defer gpa.free(out);

    try std.testing.expect(std.mem.find(u8, out, "--json\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "--no-restart-daemon\t") != null);
    try std.testing.expect(std.mem.find(u8, out, "--live") == null);
    try std.testing.expect(std.mem.endsWith(u8, out, ":36\n"));
}

test "Scenario: Given a missing registry when completing an account selector then only the directive is emitted" {
    const gpa = std.testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const codex_home = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(codex_home);

    const args = [_][]const u8{ "switch", "" };
    const out = try completeResponse(gpa, codex_home, &args);
    defer gpa.free(out);

    try std.testing.expectEqualStrings(":36\n", out);
}

test "Scenario: Given a reset selector when parsing then the selector is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "work@example.com" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .reset_credits => |opts| try std.testing.expectEqualStrings("work@example.com", opts.selector),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given reset without a selector when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .reset_credits, "requires an account selector");
}

test "Scenario: Given reset with a leading dash selector when parsing then it is read as a selector" {
    const gpa = std.testing.allocator;
    // A bare `-` is a positional like any other selector word; resolution
    // reports the no-match error downstream.
    const args = [_][:0]const u8{ "codex-auth", "reset", "-" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .reset_credits => |opts| try std.testing.expectEqualStrings("-", opts.selector),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given reset with extra args when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "one@example.com", "two@example.com" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .reset_credits, "unexpected extra argument");
}

test "Scenario: Given reset help when parsing then the reset credits topic is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "--help" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectHelp(result, .reset_credits);
}

test "Scenario: Given reset with json flag when parsing then the flag is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "work@example.com", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .reset_credits => |opts| {
                try std.testing.expectEqualStrings("work@example.com", opts.selector);
                try std.testing.expect(opts.json);
                try std.testing.expect(opts.credit == null);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given reset with a credit flag when parsing then the card id is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "work@example.com", "--credit", "credit-123" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .reset_credits => |opts| try std.testing.expectEqualStrings("credit-123", opts.credit.?),
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given reset with an inline credit flag when parsing then the card id is preserved" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "work@example.com", "--credit=credit-123", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .command => |cmd| switch (cmd) {
            .reset_credits => |opts| {
                try std.testing.expectEqualStrings("credit-123", opts.credit.?);
                try std.testing.expect(opts.json);
            },
            else => return error.TestExpectedEqual,
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given reset with a missing credit value when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "work@example.com", "--credit" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .reset_credits, "missing value for `--credit`");
}

test "Scenario: Given reset with a flag in the credit position when parsing then json usage error is returned" {
    const gpa = std.testing.allocator;
    // `--json` after `--credit` is the forgotten value, not the card id; the
    // automation caller keeps the JSON error contract.
    const args = [_][:0]const u8{ "codex-auth", "reset", "work@example.com", "--credit", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .usage_error => |usage_err| {
            try std.testing.expect(usage_err.json);
            try std.testing.expect(std.mem.find(u8, usage_err.message, "missing value for `--credit`") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given reset with duplicate credit flags when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "work@example.com", "--credit", "a", "--credit=b" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .reset_credits, "duplicate `--credit`");
}

test "Scenario: Given reset with duplicate json flags when parsing then json usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "work@example.com", "--json", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .usage_error => |usage_err| {
            try std.testing.expect(usage_err.json);
            try std.testing.expect(std.mem.find(u8, usage_err.message, "duplicate `--json`") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "Scenario: Given reset with an unknown flag when parsing then usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "work@example.com", "--bogus" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    try expectUsageError(result, .reset_credits, "unknown flag `--bogus`");
}

test "Scenario: Given reset json without a selector when parsing then json usage error is returned" {
    const gpa = std.testing.allocator;
    const args = [_][:0]const u8{ "codex-auth", "reset", "--json" };
    var result = try cli.commands.parseArgs(gpa, &args);
    defer cli.commands.freeParseResult(gpa, &result);

    switch (result) {
        .usage_error => |usage_err| {
            try std.testing.expect(usage_err.json);
            try std.testing.expect(std.mem.find(u8, usage_err.message, "requires an account selector") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "reset summary line matches the documented examples on both platforms" {
    const gpa = std.testing.allocator;

    const used = try cli.output.resetSummaryLineAlloc(gpa, false, 1, "01-01 08:00", false);
    defer gpa.free(used);
    try std.testing.expectEqualStrings("reset credit redeemed \u{00b7} 1 left (next exp 01-01 08:00)", used);

    const used_windows = try cli.output.resetSummaryLineAlloc(gpa, false, 1, "01-01 08:00", true);
    defer gpa.free(used_windows);
    try std.testing.expectEqualStrings("reset credit redeemed, 1 left (next exp 01-01 08:00)", used_windows);
    for (used_windows) |byte| try std.testing.expect(byte < 0x80);

    const already = try cli.output.resetSummaryLineAlloc(gpa, true, 0, null, true);
    defer gpa.free(already);
    try std.testing.expectEqualStrings("reset credit already redeemed, none left", already);

    const none_left = try cli.output.resetSummaryLineAlloc(gpa, false, 0, null, false);
    defer gpa.free(none_left);
    try std.testing.expectEqualStrings("reset credit redeemed \u{00b7} none left", none_left);

    // A remaining card without an expiry says so instead of printing a blank.
    const undated = try cli.output.resetSummaryLineAlloc(gpa, false, 2, null, false);
    defer gpa.free(undated);
    try std.testing.expectEqualStrings("reset credit redeemed \u{00b7} 2 left (no expiry)", undated);
}

test "list reset sort accepts the joined value offered by completion" {
    const gpa = std.testing.allocator;
    const out = try completeResponse(gpa, "/nonexistent", &.{ "list", "--sort=re" });
    defer gpa.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "--sort=reset\t"));

    var valid = try cli.commands.parseArgs(gpa, &.{ "codex-auth", "list", "--sort=reset", "--json" });
    defer cli.commands.freeParseResult(gpa, &valid);
    try std.testing.expect(valid == .command);
    try std.testing.expect(valid.command.list.sort_by_reset);
    try std.testing.expect(valid.command.list.json);

    var empty = try cli.commands.parseArgs(gpa, &.{ "codex-auth", "list", "--sort=", "reset" });
    defer cli.commands.freeParseResult(gpa, &empty);
    try expectUsageError(empty, .list, "requires the value");

    var mixed = try cli.commands.parseArgs(gpa, &.{ "codex-auth", "list", "--sort", "reset", "--sort=reset" });
    defer cli.commands.freeParseResult(gpa, &mixed);
    try expectUsageError(mixed, .list, "duplicate");
}

test "list reset sort accepts JSON and rejects invalid combinations" {
    const gpa = std.testing.allocator;
    var valid = try cli.commands.parseArgs(gpa, &.{ "codex-auth", "list", "--sort", "reset", "--json" });
    defer cli.commands.freeParseResult(gpa, &valid);
    try std.testing.expect(valid.command.list.sort_by_reset);
    try std.testing.expect(valid.command.list.json);

    var missing = try cli.commands.parseArgs(gpa, &.{ "codex-auth", "list", "--sort" });
    defer cli.commands.freeParseResult(gpa, &missing);
    try expectUsageError(missing, .list, "requires the value");

    var unknown = try cli.commands.parseArgs(gpa, &.{ "codex-auth", "list", "--sort", "unknown" });
    defer cli.commands.freeParseResult(gpa, &unknown);
    try expectUsageError(unknown, .list, "requires the value");

    var live = try cli.commands.parseArgs(gpa, &.{ "codex-auth", "list", "--live", "--sort", "reset" });
    defer cli.commands.freeParseResult(gpa, &live);
    try expectUsageError(live, .list, "cannot be combined");

    var duplicate = try cli.commands.parseArgs(gpa, &.{ "codex-auth", "list", "--sort", "reset", "--sort", "reset" });
    defer cli.commands.freeParseResult(gpa, &duplicate);
    try expectUsageError(duplicate, .list, "duplicate");
}
