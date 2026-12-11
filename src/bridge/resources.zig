const std = @import("std");
const mcp_types = @import("../mcp/types.zig");
const Workspace = @import("../state/workspace.zig").Workspace;
const uri_util = @import("../types/uri.zig");

/// MCP resources: the documents an assistant should be able to read without a
/// shell, a network fetch, or a guess at a file name.
///
/// Two kinds:
///   `zig://practices/<name>`  curated, version-pinned checklists that ship with
///                             the server (distilled from the frameworks' own
///                             best-practice docs — see `practices/`).
///   `zig://workspace/<rel>`   the workspace's own convention docs, listed only
///                             when the file exists. They stay owned by the
///                             project, so nothing here duplicates them.
///
/// `resources/read` accepts only the URIs `listResources` can produce: the
/// workspace half is an allowlist, not a path resolver, so a crafted URI cannot
/// walk out of the workspace.

pub const Error = error{
    /// The URI is not one this server publishes.
    UnknownResource,
    /// The URI is published in principle, but the file is not there (or is
    /// larger than `max_doc_bytes`).
    ResourceNotFound,
    OutOfMemory,
};

const Practice = struct {
    uri: []const u8,
    name: []const u8,
    description: []const u8,
    body: []const u8,
};

const practices = [_]Practice{
    .{
        .uri = "zig://practices/zmodu",
        .name = "zmodu practices",
        .description = "Distilled zmodu rules: comptime route catalog vs runtime scope, auth path A + RFC 7807, outbound HttpClient timeouts, CSPRNG, PGSSLMODE, Redis IPv4-literal host, Zig 0.17/0.18 API moves, doctor/cron-lock/preflight.",
        .body = @embedFile("practices/zmodu.md"),
    },
    .{
        .uri = "zig://practices/zent",
        .name = "zent practices",
        .description = "Distilled zent rules: pick the API by query shape, one page / one release mechanism, raw SQL is unscoped (zent.scope), borrowed row values, rows_affected_known before the count, Decimal for money, pool production options.",
        .body = @embedFile("practices/zent.md"),
    },
};

const workspace_prefix = "zig://workspace/";

/// Workspace-owned docs worth surfacing. Keep this list short: it is an
/// allowlist, and every entry is a file a project may legitimately not have.
///
/// `uri` is spelled out rather than formatted at runtime so every field of a
/// listed `Resource` is static — the only thing a caller has to release is the
/// slice itself, and no entry can be freed by mistake.
const ConventionDoc = struct {
    rel: []const u8,
    uri: []const u8,
};

const convention_docs = [_]ConventionDoc{
    .{ .rel = "AGENTS.md", .uri = workspace_prefix ++ "AGENTS.md" },
    .{ .rel = "CLAUDE.md", .uri = workspace_prefix ++ "CLAUDE.md" },
    .{ .rel = "docs/BEST_PRACTICES.md", .uri = workspace_prefix ++ "docs/BEST_PRACTICES.md" },
    .{ .rel = "docs/UPGRADING.md", .uri = workspace_prefix ++ "docs/UPGRADING.md" },
};

/// Cap on a workspace doc read. Convention docs are prose; anything larger is
/// not one, and an MCP response should not carry it.
pub const max_doc_bytes: usize = 256 * 1024;

fn findConventionDoc(uri: []const u8) ?ConventionDoc {
    for (convention_docs) |doc| {
        if (std.mem.eql(u8, doc.uri, uri)) return doc;
    }
    return null;
}

/// Read a workspace-relative doc. Caller owns the returned text.
fn readWorkspaceDoc(allocator: std.mem.Allocator, io: std.Io, workspace: *const Workspace, rel: []const u8) Error![]u8 {
    const abs = uri_util.resolvePath(allocator, workspace.root_path, rel) catch return Error.OutOfMemory;
    defer allocator.free(abs);
    return std.Io.Dir.cwd().readFileAlloc(io, abs, allocator, std.Io.Limit.limited(max_doc_bytes)) catch
        return Error.ResourceNotFound;
}

/// List every resource this server can serve right now.
///
/// Every field is static; the caller frees the returned slice and nothing else.
pub fn listResources(allocator: std.mem.Allocator, io: std.Io, workspace: *const Workspace) ![]mcp_types.Resource {
    var out: std.ArrayList(mcp_types.Resource) = .empty;
    errdefer out.deinit(allocator);

    for (practices) |p| {
        try out.append(allocator, .{
            .uri = p.uri,
            .name = p.name,
            .description = p.description,
            .mimeType = "text/markdown",
        });
    }

    for (convention_docs) |doc| {
        // Listed only when it is really there: a resource that answers
        // `ResourceNotFound` on read is worse than one that is absent, because
        // the client already believed it existed.
        const text = readWorkspaceDoc(allocator, io, workspace, doc.rel) catch continue;
        defer allocator.free(text);

        try out.append(allocator, .{
            .uri = doc.uri,
            .name = doc.rel,
            .description = "Workspace convention doc (project-owned; read it before changing code in this repo).",
            .mimeType = if (std.mem.endsWith(u8, doc.rel, ".md")) "text/markdown" else "text/plain",
        });
    }

    return out.toOwnedSlice(allocator);
}

/// Read one resource.
///
/// `text` is always owned by `allocator` — a practice body is copied out of the
/// binary, so the caller has exactly one release to make and never has to know
/// which kind of resource it read.
pub fn readResource(allocator: std.mem.Allocator, io: std.Io, workspace: *const Workspace, uri: []const u8) Error!mcp_types.ResourceContent {
    for (practices) |p| {
        if (std.mem.eql(u8, p.uri, uri)) {
            const body = allocator.dupe(u8, p.body) catch return Error.OutOfMemory;
            return .{ .uri = p.uri, .mimeType = "text/markdown", .text = body };
        }
    }

    // Allowlist, not a path join: `../` and absolute paths never resolve.
    const doc = findConventionDoc(uri) orelse return Error.UnknownResource;
    const text = try readWorkspaceDoc(allocator, io, workspace, doc.rel);
    return .{
        .uri = doc.uri,
        .mimeType = if (std.mem.endsWith(u8, doc.rel, ".md")) "text/markdown" else "text/plain",
        .text = text,
    };
}

// ── Tests ──

const testing = @import("../testing.zig");

test "practices are listed with a markdown mime type" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.init(allocator, "/tmp");
    defer workspace.deinit();

    const list = try listResources(allocator, testing.io(), &workspace);
    defer allocator.free(list);

    var seen: usize = 0;
    for (list) |r| {
        if (!std.mem.startsWith(u8, r.uri, "zig://practices/")) continue;
        seen += 1;
        try std.testing.expectEqualStrings("text/markdown", r.mimeType.?);
        try std.testing.expect(r.description.?.len > 0);
    }
    try std.testing.expectEqual(practices.len, seen);
}

test "a practice reads back as its embedded markdown" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.init(allocator, "/tmp");
    defer workspace.deinit();

    const content = try readResource(allocator, testing.io(), &workspace, "zig://practices/zent");
    defer allocator.free(content.text.?);
    try std.testing.expectEqualStrings("zig://practices/zent", content.uri);
    try std.testing.expectEqualStrings("text/markdown", content.mimeType.?);
    // The body is the file, not a stub: the memory contract is the section a
    // reader must not miss.
    try std.testing.expect(std.mem.indexOf(u8, content.text.?, "one release mechanism") != null);
}

test "unknown and traversing uris are refused" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.init(allocator, "/tmp");
    defer workspace.deinit();

    try std.testing.expectError(Error.UnknownResource, readResource(allocator, testing.io(), &workspace, "zig://practices/nope"));
    try std.testing.expectError(Error.UnknownResource, readResource(allocator, testing.io(), &workspace, "zig://workspace/../../etc/passwd"));
    try std.testing.expectError(Error.UnknownResource, readResource(allocator, testing.io(), &workspace, "zig://workspace/src/main.zig"));
    try std.testing.expectError(Error.UnknownResource, readResource(allocator, testing.io(), &workspace, "file:///etc/passwd"));
}
