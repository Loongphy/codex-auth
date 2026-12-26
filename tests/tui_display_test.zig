const std = @import("std");
const display_rows = @import("codex_auth").tui.display;
const registry = @import("codex_auth").registry;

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

fn appendApiKeyAccount(
    allocator: std.mem.Allocator,
    reg: *registry.Registry,
    account_key: []const u8,
    email: []const u8,
) !void {
    try reg.accounts.append(allocator, .{
        .account_key = try allocator.dupe(u8, account_key),
        .chatgpt_account_id = try allocator.dupe(u8, ""),
        .chatgpt_user_id = try allocator.dupe(u8, "user_api"),
        .email = try allocator.dupe(u8, email),
        .alias = try allocator.dupe(u8, ""),
        .account_name = null,
        .plan = null,
        .auth_mode = .apikey,
        .created_at = 1,
        .last_used_at = null,
        .last_usage = null,
        .last_usage_at = null,
        .last_local_rollout = null,
    });
}

test "Scenario: Given same email with two team accounts and one plus account when building display rows then they are grouped and numbered" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "user@example.com", "", .business);
    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::518a44d9-ba75-4bad-87e5-ae9377042960", "user@example.com", "", .business);
    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::a4021fa5-998b-4774-989f-784fa69c367b", "user@example.com", "", .plus);
    try registry.setActiveAccountKey(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::518a44d9-ba75-4bad-87e5-ae9377042960");

    var rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer rows.deinit(gpa);

    try std.testing.expect(rows.rows.len == 4);
    try std.testing.expect(rows.rows[0].account_index == null);
    try std.testing.expect(std.mem.eql(u8, rows.rows[0].account_cell, "user@example.com"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[1].account_cell, "Business #1"));
    try std.testing.expect(rows.rows[1].is_active);
    try std.testing.expect(std.mem.eql(u8, rows.rows[2].account_cell, "Business #2"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[3].account_cell, "Plus"));
    try std.testing.expect(rows.selectable_row_indices.len == 3);
}

test "Scenario: Given grouped accounts with aliases when building display rows then aliases override numbered plan labels" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "user@example.com", "work", .business);
    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::518a44d9-ba75-4bad-87e5-ae9377042960", "user@example.com", "backup", .business);

    var rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer rows.deinit(gpa);

    try std.testing.expect(rows.rows.len == 3);
    try std.testing.expect(std.mem.eql(u8, rows.rows[1].account_cell, "backup") or std.mem.eql(u8, rows.rows[1].account_cell, "work"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[2].account_cell, "backup") or std.mem.eql(u8, rows.rows[2].account_cell, "work"));
}

test "Scenario: Given grouped accounts with a prolite record when building display rows then labels use Pro 100 wording" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "user@example.com", "", .prolite);
    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::518a44d9-ba75-4bad-87e5-ae9377042960", "user@example.com", "", .business);

    var rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer rows.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 3), rows.rows.len);
    try std.testing.expect(std.mem.eql(u8, rows.rows[0].account_cell, "user@example.com"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[1].account_cell, "Business"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[2].account_cell, "Pro 100"));
}

test "Scenario: Given a grouped account with a fresher usage plan when building display rows then labels and ordering prefer the usage plan" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "user@example.com", "", .plus);
    reg.accounts.items[0].last_usage = .{
        .primary = null,
        .secondary = null,
        .credits = null,
        .plan_type = .business,
    };
    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::518a44d9-ba75-4bad-87e5-ae9377042960", "user@example.com", "", .free);

    var rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer rows.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 3), rows.rows.len);
    try std.testing.expect(std.mem.eql(u8, rows.rows[0].account_cell, "user@example.com"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[1].account_cell, "Business"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[2].account_cell, "Free"));
}

test "Scenario: Given same-email accounts filtered down to one row when building display rows then singleton is decided from the rendered subset" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "user@example.com", "work", .business);
    reg.accounts.items[0].account_name = try gpa.dupe(u8, "Primary Workspace");
    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::a4021fa5-998b-4774-989f-784fa69c367b", "user@example.com", "", .plus);

    var grouped_rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer grouped_rows.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), grouped_rows.rows.len);
    try std.testing.expect(grouped_rows.rows[0].account_index == null);
    try std.testing.expect(std.mem.eql(u8, grouped_rows.rows[0].account_cell, "user@example.com"));

    const indices = [_]usize{0};
    var singleton_rows = try display_rows.buildDisplayRows(gpa, &reg, &indices);
    defer singleton_rows.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), singleton_rows.rows.len);
    try std.testing.expect(singleton_rows.rows[0].account_index != null);
    try std.testing.expect(std.mem.eql(u8, singleton_rows.rows[0].account_cell, "work(Primary Workspace, user@example.com)"));
}

test "Scenario: Given singleton accounts with alias and account name combinations when building display rows then preferred labels render before emails" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-4QmYj7PkN2sLx8AcVbR3TwHd::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "alias-name@example.com", "work", .business);
    reg.accounts.items[0].account_name = try gpa.dupe(u8, "Primary Workspace");
    try appendAccount(gpa, &reg, "user-8LnCq5VzR1mHx9SfKpT4JdWe::518a44d9-ba75-4bad-87e5-ae9377042960", "alias-only@example.com", "backup", .business);
    try appendAccount(gpa, &reg, "user-2RbFk6NsQ8vLp3XtJmW7CyHa::a4021fa5-998b-4774-989f-784fa69c367b", "name-only@example.com", "", .business);
    reg.accounts.items[2].account_name = try gpa.dupe(u8, "Sandbox");
    try appendAccount(gpa, &reg, "user-9TwHs4KmP7xNc2LdVrQ6BjYe::d8f0f19d-7b6f-4db8-b7a8-07b9fbf5774a", "fallback@example.com", "", .business);

    var rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer rows.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 4), rows.rows.len);
    try std.testing.expect(std.mem.eql(u8, rows.rows[0].account_cell, "work(Primary Workspace, alias-name@example.com)"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[1].account_cell, "backup(alias-only@example.com)"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[2].account_cell, "fallback@example.com"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[3].account_cell, "Sandbox(name-only@example.com)"));
}

test "Scenario: Given mixed singleton and grouped accounts when building display rows then singleton rows include preferred labels while grouped rows keep child labels" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-6JpMv8XrT3nLc9QsHbW4DyKa::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "solo@example.com", "solo", .business);
    reg.accounts.items[0].account_name = try gpa.dupe(u8, "Solo Workspace");
    try appendAccount(gpa, &reg, "user-1ZdKr5NtV8mQx3LsHpW7CyFb::518a44d9-ba75-4bad-87e5-ae9377042960", "user@example.com", "work", .business);
    reg.accounts.items[1].account_name = try gpa.dupe(u8, "Primary Workspace");
    try appendAccount(gpa, &reg, "user-1ZdKr5NtV8mQx3LsHpW7CyFb::a4021fa5-998b-4774-989f-784fa69c367b", "user@example.com", "", .plus);

    var rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer rows.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 4), rows.rows.len);
    try std.testing.expect(std.mem.eql(u8, rows.rows[0].account_cell, "solo(Solo Workspace, solo@example.com)"));
    try std.testing.expect(rows.rows[1].account_index == null);
    try std.testing.expect(std.mem.eql(u8, rows.rows[1].account_cell, "user@example.com"));
    // Within the group, rows order alphabetically by their displayed label:
    // the plan fallback "Plus" before the alias "work".
    try std.testing.expect(std.mem.eql(u8, rows.rows[2].account_cell, "Plus"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[3].account_cell, "work(Primary Workspace)"));
}

test "Scenario: Given grouped accounts with account names when building display rows then child labels use the same precedence" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::67fe2bbb-0de6-49a4-b2b3-d1df366d1faf", "user@example.com", "work", .business);
    reg.accounts.items[0].account_name = try gpa.dupe(u8, "Primary Workspace");
    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::518a44d9-ba75-4bad-87e5-ae9377042960", "user@example.com", "", .business);
    reg.accounts.items[1].account_name = try gpa.dupe(u8, "Backup Workspace");
    try appendAccount(gpa, &reg, "user-ESYgcy2QkOGZc0NoxSlFCeVT::a4021fa5-998b-4774-989f-784fa69c367b", "user@example.com", "", .plus);

    var rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer rows.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 4), rows.rows.len);
    // Alphabetical by displayed label: account name "Backup Workspace", then
    // the plan fallback "Plus", then the alias "work".
    try std.testing.expect(std.mem.eql(u8, rows.rows[1].account_cell, "Backup Workspace"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[2].account_cell, "Plus"));
    try std.testing.expect(std.mem.eql(u8, rows.rows[3].account_cell, "work(Primary Workspace)"));
}

test "Scenario: Given a single API key account when building display rows then the row stays as the email" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendApiKeyAccount(gpa, &reg, "apikey::user_api::7f3c1d9a2b4e8c2042ce", "user@example.com");

    var rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer rows.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), rows.rows.len);
    try std.testing.expectEqualStrings("user@example.com", rows.rows[0].account_cell);
}

test "Scenario: Given two API key accounts for one email when building display rows then child labels are masked fingerprints" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendApiKeyAccount(gpa, &reg, "apikey::user_api::7f3c1d9a2b4e8c2042ce", "user@example.com");
    try appendApiKeyAccount(gpa, &reg, "apikey::user_api::12345abcdeffedc67890", "user@example.com");

    var rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer rows.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 3), rows.rows.len);
    try std.testing.expectEqualStrings("user@example.com", rows.rows[0].account_cell);
    try std.testing.expectEqualStrings("sk-12345***7890", rows.rows[1].account_cell);
    try std.testing.expectEqualStrings("sk-7f3c1***42ce", rows.rows[2].account_cell);
}

test "Scenario: Given a grouped apikey account with an account name when building display rows then ordering follows the displayed fingerprint" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    // The apikey row displays its masked fingerprint ahead of the account
    // name, so the sort must key on that fingerprint too: "MMM" sorts before
    // "sk-zzzaa***abbb" even though the hidden name "AAA" sorts before both.
    try appendApiKeyAccount(gpa, &reg, "apikey::user_api::zzzaaabbbcc", "user@example.com");
    reg.accounts.items[0].account_name = try gpa.dupe(u8, "AAA");
    try appendAccount(gpa, &reg, "user-b::acct-b", "user@example.com", "", .business);
    reg.accounts.items[1].account_name = try gpa.dupe(u8, "MMM");

    var rows = try display_rows.buildDisplayRows(gpa, &reg, null);
    defer rows.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 3), rows.rows.len);
    try std.testing.expectEqualStrings("user@example.com", rows.rows[0].account_cell);
    try std.testing.expectEqualStrings("MMM", rows.rows[1].account_cell);
    try std.testing.expectEqualStrings("sk-zzzaa***bbcc", rows.rows[2].account_cell);
}

test "list reset sort keeps account numbers while ordering upcoming resets" {
    const gpa = std.testing.allocator;
    var reg = makeRegistry();
    defer reg.deinit(gpa);

    try appendAccount(gpa, &reg, "user-a::acct-a", "a@example.com", "late", .plus);
    try appendAccount(gpa, &reg, "user-a::acct-b", "a@example.com", "soon", .business);
    try appendAccount(gpa, &reg, "user-b::acct-c", "b@example.com", "tie", .plus);
    try appendAccount(gpa, &reg, "user-c::acct-d", "c@example.com", "missing", .plus);
    try appendAccount(gpa, &reg, "user-d::acct-e", "d@example.com", "elapsed", .plus);
    reg.accounts.items[0].last_usage = .{
        .primary = .{ .used_percent = 50, .window_minutes = 300, .resets_at = 200 },
        .secondary = null,
        .credits = null,
        .plan_type = null,
    };
    reg.accounts.items[1].last_usage = .{
        .primary = .{ .used_percent = 40, .window_minutes = 300, .resets_at = 300 },
        .secondary = .{ .used_percent = 60, .window_minutes = 10080, .resets_at = 120 },
        .credits = null,
        .plan_type = null,
    };
    reg.accounts.items[2].last_usage = .{
        .primary = .{ .used_percent = 90, .window_minutes = 10080, .resets_at = 120 },
        .secondary = null,
        .credits = null,
        .plan_type = null,
    };
    reg.accounts.items[4].last_usage = .{
        .primary = .{ .used_percent = 80, .window_minutes = 300, .resets_at = 100 },
        .secondary = null,
        .credits = null,
        .plan_type = null,
    };

    var display = try display_rows.buildDisplayRowsWithOrder(gpa, &reg, null, .{ .reset = 100 });
    defer display.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 5), display.rows.len);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4 }, display.selectable_row_indices);
    for (display.rows, [_]usize{ 2, 3, 1, 4, 5 }) |row, expected_number| {
        try std.testing.expectEqual(expected_number, row.number);
        try std.testing.expectEqual(@as(u8, 0), row.depth);
    }
    try std.testing.expectEqualStrings("soon (a@example.com)", display.rows[0].account_cell);
    try std.testing.expectEqualStrings("late (a@example.com)", display.rows[2].account_cell);

    const results = @import("codex_auth").workflows.results;
    var result = try results.buildListResultWithOrder(gpa, &reg, null, .{ .reset = 100 });
    defer result.deinit(gpa);
    try std.testing.expectEqual(display.rows.len, result.accounts.len);
    for (result.accounts, display.rows) |account, row| {
        try std.testing.expectEqual(row.number, account.number);
        try std.testing.expectEqualStrings(reg.accounts.items[row.account_index.?].account_key, account.account_key);
    }
}
