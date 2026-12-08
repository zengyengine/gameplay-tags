//! Headless gameplay tag registry, bounded tag sets, and deterministic queries.
//!
//! Names are canonical lowercase, dot-separated paths such as `character.state.stunned`.
//! The registry interns each name once and assigns a dense `TagId` for its lifetime. Entities
//! store `TagSet` bitsets and never own names. Persistent data must use names (see
//! `serialization.zig`), because `TagId` values are only meaningful inside one registry.
//!
//! Registration rules:
//! - Registering `a.b.c` also creates the ancestors `a` and `a.b` as implicit tags. Implicit tags
//!   are never retired, so hierarchical queries on an ancestor always resolve.
//! - Each explicit registration is an owner claim. Registering the same name again for the same
//!   owner is idempotent. A different owner adds its own claim to the shared name.
//! - `unregisterOwner` removes that owner's claims. A name whose last explicit claim is removed is
//!   retired: it stays interned so saved data still resolves, but no entity may gain it again.
//!   Registering it again reactivates the same `TagId`.
//! - Names are never freed before `deinit`, so existing `TagId` values never become dangling.

const std = @import("std");

/// Maximum number of interned tags per registry, including implicit ancestors.
pub const max_tags: usize = 512;
/// Maximum number of explicit owner claims per registry.
pub const max_claims: usize = 4096;
/// Maximum byte length of one canonical name, including separators.
pub const max_name_len: usize = 128;
/// Maximum byte length of one dot-separated segment.
pub const max_segment_len: usize = 32;

/// Dense, registry-local tag index. Serialize names, never this value.
pub const TagId = u16;

/// Number of 64-bit words backing a `TagSet`.
pub const tag_words = max_tags / 64;

/// Errors returned by registry, query, and change operations.
pub const TagError = error{
    /// The name is empty, has an empty segment, contains an invalid byte, or is too long.
    InvalidName,
    /// The name is not registered.
    UnknownTag,
    /// The tag was retired and cannot be added to a set.
    RetiredTag,
    /// The same tag appears in both `add` and `remove` of one change batch.
    ConflictingChange,
    /// The registry or claim table has reached its fixed capacity.
    CapacityExceeded,
    OutOfMemory,
};

/// Fixed-size bitset of registry tags. Copying it copies the complete value.
pub const TagSet = struct {
    words: [tag_words]u64 = @splat(0),

    /// Adds `id` to the set.
    pub fn set(self: *TagSet, id: TagId) void {
        self.words[id >> 6] |= bitFor(id);
    }

    /// Removes `id` from the set. Removing an absent tag is a no-op.
    pub fn clear(self: *TagSet, id: TagId) void {
        self.words[id >> 6] &= ~bitFor(id);
    }

    /// Returns true if `id` is in the set.
    pub fn has(self: TagSet, id: TagId) bool {
        return (self.words[id >> 6] & bitFor(id)) != 0;
    }

    /// Returns true if the set contains no tags.
    pub fn isEmpty(self: TagSet) bool {
        for (self.words) |word| if (word != 0) return false;
        return true;
    }

    /// Returns the number of tags in the set.
    pub fn count(self: TagSet) usize {
        var total: usize = 0;
        for (self.words) |word| total += @popCount(word);
        return total;
    }

    /// Returns true if the two sets share at least one tag.
    pub fn intersects(a: TagSet, b: TagSet) bool {
        for (a.words, b.words) |x, y| if (x & y != 0) return true;
        return false;
    }

    /// Returns true if every tag in `other` is also in `self`.
    pub fn containsAll(self: TagSet, other: TagSet) bool {
        for (self.words, other.words) |x, y| if (y & ~x != 0) return false;
        return true;
    }

    /// Adds every tag from `other` to `self`.
    pub fn unite(self: *TagSet, other: TagSet) void {
        for (&self.words, other.words) |*x, y| x.* |= y;
    }

    /// Removes every tag from `other` out of `self`.
    pub fn subtract(self: *TagSet, other: TagSet) void {
        for (&self.words, other.words) |*x, y| x.* &= ~y;
    }

    /// Returns true if both sets contain exactly the same tags.
    pub fn eql(a: TagSet, b: TagSet) bool {
        return std.mem.eql(u64, &a.words, &b.words);
    }

    /// Returns the first set tag with index `>= from`, in ascending `TagId` order.
    pub fn nextSet(self: TagSet, from: usize) ?TagId {
        var index = from;
        while (index < max_tags) {
            const word_index = index >> 6;
            const shift: u6 = @intCast(index & 63);
            const masked = self.words[word_index] & (~@as(u64, 0) << shift);
            if (masked != 0) {
                const position = (word_index << 6) + @as(usize, @ctz(masked));
                return @intCast(position);
            }
            index = (word_index + 1) << 6;
        }
        return null;
    }

    fn bitFor(id: TagId) u64 {
        const shift: u6 = @intCast(id & 63);
        return @as(u64, 1) << shift;
    }
};

/// Lookup input for `TagRegistry.query`. Names are resolved once when the query is built.
pub const QuerySpec = struct {
    /// Entity must have at least one of these tags. Empty means no constraint.
    any: []const []const u8 = &.{},
    /// Entity must have every one of these tags.
    all: []const []const u8 = &.{},
    /// Entity must have none of these tags.
    none: []const []const u8 = &.{},
    /// When true, a query tag also matches any descendant (for example `character.state` matches
    /// `character.state.stunned`). When false, only the exact tag matches.
    hierarchical: bool = false,
};

/// Resolved query. It contains bitsets only and can be reused for every entity.
pub const Query = struct {
    any: TagSet = .{},
    all: TagSet = .{},
    none: TagSet = .{},
    has_any: bool = false,
    hierarchical: bool = false,
};

/// Batch of tag additions and removals for one entity.
pub const TagChanges = struct {
    add: TagSet = .{},
    remove: TagSet = .{},
};

/// Result of `TagRegistry.applyChanges`. Only real differences are reported.
pub const ChangeResult = struct {
    added: TagSet = .{},
    removed: TagSet = .{},

    /// Returns true if the batch changed the entity's set.
    pub fn changed(self: ChangeResult) bool {
        return !self.added.isEmpty() or !self.removed.isEmpty();
    }
};

const Entry = struct {
    name: []u8,
    /// True once the name has been registered explicitly. Implicit ancestors stay false.
    explicit: bool,
    /// Number of distinct owners currently holding an explicit claim.
    claims: u32,
};

const Claim = struct {
    owner: u64,
    tag: TagId,
};

/// Owns the interned names, owner claims, and hierarchy index for one tag namespace.
pub const TagRegistry = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// For each tag, the set of tags that are the tag itself or one of its descendants.
    descendants: std.ArrayList(TagSet) = .empty,
    /// Keys borrow `Entry.name`; the registry owns the memory.
    by_name: std.StringHashMapUnmanaged(TagId) = .empty,
    claims: std.ArrayList(Claim) = .empty,

    /// Creates an empty registry that allocates from `allocator`.
    pub fn init(allocator: std.mem.Allocator) TagRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees all names and tables. Existing `TagId` and `TagSet` values become meaningless.
    pub fn deinit(self: *TagRegistry) void {
        for (self.entries.items) |entry| self.allocator.free(entry.name);
        self.entries.deinit(self.allocator);
        self.descendants.deinit(self.allocator);
        self.by_name.deinit(self.allocator);
        self.claims.deinit(self.allocator);
        self.* = undefined;
    }

    /// Normalizes `raw` and registers it for `owner`, creating any missing ancestors.
    ///
    /// Returns the existing id when `owner` already holds a claim on the name. On any error the
    /// registry is unchanged. `owner` 0 is a valid owner, so use a nonzero id for real packages.
    pub fn register(self: *TagRegistry, owner: u64, raw_name: []const u8) TagError!TagId {
        var buffer: [max_name_len]u8 = undefined;
        const name = try normalizeName(&buffer, raw_name);
        if (self.by_name.get(name)) |existing| return self.claimExisting(owner, existing);
        return self.registerNew(owner, name);
    }

    /// Returns the id for `raw_name` regardless of retirement. Never creates a tag.
    pub fn resolve(self: *const TagRegistry, raw_name: []const u8) TagError!TagId {
        var buffer: [max_name_len]u8 = undefined;
        const name = try normalizeName(&buffer, raw_name);
        return self.by_name.get(name) orelse error.UnknownTag;
    }

    /// Returns the canonical name of `id`. `id` must come from this registry.
    pub fn nameOf(self: *const TagRegistry, id: TagId) []const u8 {
        return self.entries.items[id].name;
    }

    /// Returns true if `id` is retired: explicitly registered before, with no owner claims left.
    pub fn isRetired(self: *const TagRegistry, id: TagId) bool {
        const entry = self.entries.items[id];
        return entry.explicit and entry.claims == 0;
    }

    /// Returns how many distinct owners currently hold a claim on `id`.
    pub fn claimCount(self: *const TagRegistry, id: TagId) u32 {
        return self.entries.items[id].claims;
    }

    /// Returns the number of interned tags, including implicit ancestors and retired names.
    pub fn tagCount(self: *const TagRegistry) usize {
        return self.entries.items.len;
    }

    /// Removes every claim held by `owner`. Names with no remaining explicit claims are retired.
    /// Returns the number of claims removed. Retired names are never freed.
    pub fn unregisterOwner(self: *TagRegistry, owner: u64) usize {
        var removed: usize = 0;
        var index = self.claims.items.len;
        while (index > 0) {
            index -= 1;
            const claim = self.claims.items[index];
            if (claim.owner != owner) continue;
            const entry = &self.entries.items[claim.tag];
            entry.claims -= 1;
            _ = self.claims.orderedRemove(index);
            removed += 1;
        }
        return removed;
    }

    /// Builds a reusable query from names. Every name must already be registered; a retired name
    /// is still accepted so entities can be checked for it during migration.
    pub fn query(self: *const TagRegistry, spec: QuerySpec) TagError!Query {
        var result = Query{ .hierarchical = spec.hierarchical, .has_any = spec.any.len > 0 };
        for (spec.any) |name| result.any.set(try self.resolve(name));
        for (spec.all) |name| result.all.set(try self.resolve(name));
        for (spec.none) |name| result.none.set(try self.resolve(name));
        return result;
    }

    /// Returns true if `entity` satisfies `q`. Evaluation is pure and allocation-free.
    pub fn matches(self: *const TagRegistry, entity: TagSet, q: Query) bool {
        if (q.has_any and !self.anyMatches(entity, q)) return false;
        var required = q.all.nextSet(0);
        while (required) |id| : (required = q.all.nextSet(@as(usize, id) + 1)) {
            if (!self.tagMatches(entity, id, q.hierarchical)) return false;
        }
        var excluded = q.none.nextSet(0);
        while (excluded) |id| : (excluded = q.none.nextSet(@as(usize, id) + 1)) {
            if (self.tagMatches(entity, id, q.hierarchical)) return false;
        }
        return true;
    }

    /// Validates and applies a batch to `set` atomically. Retired tags cannot be added, and a
    /// tag in both `add` and `remove` is rejected. On error `set` is unchanged.
    pub fn applyChanges(self: *const TagRegistry, set: *TagSet, changes: TagChanges) TagError!ChangeResult {
        for (changes.add.words, changes.remove.words) |add_word, remove_word| {
            if (add_word & remove_word != 0) return error.ConflictingChange;
        }
        var pending = changes.add.nextSet(0);
        while (pending) |id| : (pending = changes.add.nextSet(@as(usize, id) + 1)) {
            if (self.isRetired(id)) return error.RetiredTag;
        }

        var result = ChangeResult{};
        result.added = changes.add;
        result.added.subtract(set.*);
        result.removed = intersection(set.*, changes.remove);
        set.subtract(changes.remove);
        set.unite(changes.add);
        return result;
    }

    fn anyMatches(self: *const TagRegistry, entity: TagSet, q: Query) bool {
        var candidate = q.any.nextSet(0);
        while (candidate) |id| : (candidate = q.any.nextSet(@as(usize, id) + 1)) {
            if (self.tagMatches(entity, id, q.hierarchical)) return true;
        }
        return false;
    }

    fn tagMatches(self: *const TagRegistry, entity: TagSet, id: TagId, hierarchical: bool) bool {
        if (!hierarchical) return entity.has(id);
        return TagSet.intersects(entity, self.descendants.items[id]);
    }

    fn claimExisting(self: *TagRegistry, owner: u64, id: TagId) TagError!TagId {
        if (self.hasClaim(owner, id)) return id;
        if (self.claims.items.len >= max_claims) return error.CapacityExceeded;
        try self.claims.append(self.allocator, .{ .owner = owner, .tag = id });
        const entry = &self.entries.items[id];
        entry.explicit = true;
        entry.claims += 1;
        return id;
    }

    fn registerNew(self: *TagRegistry, owner: u64, name: []const u8) TagError!TagId {
        if (self.claims.items.len >= max_claims) return error.CapacityExceeded;

        var missing: usize = 0;
        var start: usize = 0;
        while (true) {
            const end = prefixEnd(name, start);
            if (!self.by_name.contains(name[0..end])) missing += 1;
            if (end == name.len) break;
            start = end + 1;
        }
        if (self.entries.items.len + missing > max_tags) return error.CapacityExceeded;

        const first_new = self.entries.items.len;
        errdefer self.rollbackFrom(first_new);

        // The leaf is absent (checked by `register`), so it is always created here.
        var leaf: TagId = undefined;
        start = 0;
        while (true) {
            const end = prefixEnd(name, start);
            const is_leaf = end == name.len;
            if (!self.by_name.contains(name[0..end])) {
                const id = try self.appendEntry(name[0..end], is_leaf);
                if (is_leaf) leaf = id;
            }
            if (is_leaf) break;
            start = end + 1;
        }

        try self.claims.append(self.allocator, .{ .owner = owner, .tag = leaf });
        self.entries.items[leaf].claims += 1;

        // Commit point: no allocation below this line. Index every new tag under each ancestor.
        var created = first_new;
        while (created < self.entries.items.len) : (created += 1) {
            const created_name = self.entries.items[created].name;
            var ancestor_end = prefixEnd(created_name, 0);
            while (ancestor_end < created_name.len) : (ancestor_end = prefixEnd(created_name, ancestor_end + 1)) {
                const ancestor = self.by_name.get(created_name[0..ancestor_end]).?;
                self.descendants.items[ancestor].set(@intCast(created));
            }
        }
        return leaf;
    }

    fn appendEntry(self: *TagRegistry, prefix: []const u8, explicit: bool) TagError!TagId {
        const id: TagId = @intCast(self.entries.items.len);
        const owned = try self.allocator.dupe(u8, prefix);
        errdefer self.allocator.free(owned);
        try self.entries.append(self.allocator, .{ .name = owned, .explicit = explicit, .claims = 0 });
        errdefer _ = self.entries.pop();
        try self.descendants.append(self.allocator, .{});
        errdefer _ = self.descendants.pop();
        try self.by_name.put(self.allocator, owned, id);
        self.descendants.items[id].set(id);
        return id;
    }

    fn rollbackFrom(self: *TagRegistry, first: usize) void {
        while (self.entries.items.len > first) {
            const entry = self.entries.pop().?;
            _ = self.by_name.remove(entry.name);
            _ = self.descendants.pop();
            self.allocator.free(entry.name);
        }
    }

    fn hasClaim(self: *const TagRegistry, owner: u64, id: TagId) bool {
        for (self.claims.items) |claim| {
            if (claim.owner == owner and claim.tag == id) return true;
        }
        return false;
    }
};

/// Validates `raw` and writes its canonical form (lowercase) into `buffer`.
///
/// Accepted bytes are ASCII letters, digits, and `_`, separated by single dots. Each segment is
/// 1 to `max_segment_len` bytes. Uppercase input is folded to lowercase.
pub fn normalizeName(buffer: *[max_name_len]u8, raw: []const u8) TagError![]const u8 {
    if (raw.len == 0 or raw.len > max_name_len) return error.InvalidName;
    var length: usize = 0;
    var segment_len: usize = 0;
    for (raw) |byte| {
        if (byte == '.') {
            if (segment_len == 0) return error.InvalidName;
            segment_len = 0;
        } else {
            const folded = std.ascii.toLower(byte);
            const valid = (folded >= 'a' and folded <= 'z') or (folded >= '0' and folded <= '9') or folded == '_';
            if (!valid) return error.InvalidName;
            segment_len += 1;
            if (segment_len > max_segment_len) return error.InvalidName;
        }
        buffer[length] = if (byte == '.') '.' else std.ascii.toLower(byte);
        length += 1;
    }
    if (segment_len == 0) return error.InvalidName;
    return buffer[0..length];
}

fn prefixEnd(name: []const u8, start: usize) usize {
    return std.mem.indexOfScalarPos(u8, name, start, '.') orelse name.len;
}

fn intersection(a: TagSet, b: TagSet) TagSet {
    var result = TagSet{};
    for (&result.words, a.words, b.words) |*out, x, y| out.* = x & y;
    return result;
}
