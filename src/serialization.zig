//! Save-data encoding for tag sets through stable names.
//!
//! Format: canonical names sorted by byte order and joined with `,`. An empty set encodes as an
//! empty string. Runtime `TagId` values never appear in the output, so saves survive registration
//! order changes.
//!
//! Unknown names (not registered, or retired) are handled by an explicit policy:
//! - `.reject` fails the decode with `error.UnknownTag`, so the caller sees the mismatch.
//! - `.retain` keeps the names in `Decoded.retained`. They are not added to the set, but
//!   `encode` writes them back, so saves from a newer build do not lose data on a round trip.

const std = @import("std");
const tags = @import("tags.zig");

/// How `decode` treats names the registry does not currently accept.
pub const UnknownPolicy = enum { reject, retain };

/// Result of `decode`. Call `deinit` to free retained names.
pub const Decoded = struct {
    set: tags.TagSet = .{},
    retained: std.ArrayList([]u8) = .empty,

    /// Frees retained names and the list storage.
    pub fn deinit(self: *Decoded, allocator: std.mem.Allocator) void {
        for (self.retained.items) |name| allocator.free(name);
        self.retained.deinit(allocator);
        self.* = .{};
    }
};

/// Encodes `set` plus `retained` names in canonical order. Caller frees the result.
pub fn encode(
    allocator: std.mem.Allocator,
    registry: *const tags.TagRegistry,
    set: tags.TagSet,
    retained: []const []const u8,
) ![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    var id = set.nextSet(0);
    while (id) |tag| : (id = set.nextSet(@as(usize, tag) + 1)) {
        try names.append(allocator, registry.nameOf(tag));
    }
    for (retained) |name| try names.append(allocator, name);
    std.mem.sort([]const u8, names.items, {}, lessThan);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (names.items, 0..) |name, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, name);
    }
    return out.toOwnedSlice(allocator);
}

/// Decodes `text` with the given unknown-name policy. Names must be canonical or valid
/// (`TagError.InvalidName` for malformed segments under either policy).
pub fn decode(
    allocator: std.mem.Allocator,
    registry: *const tags.TagRegistry,
    text: []const u8,
    policy: UnknownPolicy,
) (tags.TagError || std.mem.Allocator.Error)!Decoded {
    var result = Decoded{};
    errdefer result.deinit(allocator);
    if (text.len == 0) return result;

    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |raw| {
        var buffer: [tags.max_name_len]u8 = undefined;
        const name = try tags.normalizeName(&buffer, raw);
        if (registry.by_name.get(name)) |id| {
            if (!registry.isRetired(id)) {
                result.set.set(id);
                continue;
            }
        }
        if (policy == .reject) return error.UnknownTag;
        if (containsName(result.retained.items, name)) continue;
        const owned = try allocator.dupe(u8, name);
        errdefer allocator.free(owned);
        try result.retained.append(allocator, owned);
    }
    return result;
}

fn containsName(names: []const []u8, needle: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, needle)) return true;
    }
    return false;
}

fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}
