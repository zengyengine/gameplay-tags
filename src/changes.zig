//! Buffered tag change records for deterministic event delivery.
//!
//! Systems apply tag batches during their normal mutation stage and push one `ChangeRecord` per
//! real change. `plugin.flushChanges` converts the queued records into `gameplay.tags.changed`
//! events at the scheduler boundary the application chooses.

const std = @import("std");
const tags = @import("tags.zig");

/// Length in bytes of an encoded change payload: the subject plus two tag bitsets.
pub const payload_len: usize = 8 + 2 * tags.tag_words * 8;

/// One tag change for one subject. `subject` is an opaque 64-bit id, usually an entity handle.
pub const ChangeRecord = struct {
    subject: u64,
    added: tags.TagSet,
    removed: tags.TagSet,
};

/// Growable queue of change records owned by the caller's allocator.
pub const ChangeQueue = struct {
    allocator: std.mem.Allocator,
    records: std.ArrayList(ChangeRecord) = .empty,

    /// Creates an empty queue.
    pub fn init(allocator: std.mem.Allocator) ChangeQueue {
        return .{ .allocator = allocator };
    }

    /// Releases queued records.
    pub fn deinit(self: *ChangeQueue) void {
        self.records.deinit(self.allocator);
        self.* = undefined;
    }

    /// Appends `record`. Empty changes are dropped, so every queued record represents a real edit.
    pub fn push(self: *ChangeQueue, record: ChangeRecord) !void {
        if (record.added.isEmpty() and record.removed.isEmpty()) return;
        try self.records.append(self.allocator, record);
    }

    /// Removes all queued records without delivering them.
    pub fn clear(self: *ChangeQueue) void {
        self.records.clearRetainingCapacity();
    }

    /// Returns the number of queued records.
    pub fn len(self: *const ChangeQueue) usize {
        return self.records.items.len;
    }
};

/// Encodes `record` as a fixed little-endian payload suitable for an event envelope.
pub fn encodePayload(record: ChangeRecord) [payload_len]u8 {
    var out: [payload_len]u8 = undefined;
    std.mem.writeInt(u64, out[0..8], record.subject, .little);
    var offset: usize = 8;
    for (record.added.words) |word| {
        std.mem.writeInt(u64, out[offset..][0..8], word, .little);
        offset += 8;
    }
    for (record.removed.words) |word| {
        std.mem.writeInt(u64, out[offset..][0..8], word, .little);
        offset += 8;
    }
    return out;
}

/// Decodes a payload produced by `encodePayload`. Returns null when the length does not match.
pub fn decodePayload(bytes: []const u8) ?ChangeRecord {
    if (bytes.len != payload_len) return null;
    var record = ChangeRecord{
        .subject = std.mem.readInt(u64, bytes[0..8], .little),
        .added = .{},
        .removed = .{},
    };
    var offset: usize = 8;
    for (&record.added.words) |*word| {
        word.* = std.mem.readInt(u64, bytes[offset..][0..8], .little);
        offset += 8;
    }
    for (&record.removed.words) |*word| {
        word.* = std.mem.readInt(u64, bytes[offset..][0..8], .little);
        offset += 8;
    }
    return record;
}

test "change payload round-trips subject and both sets" {
    var record = ChangeRecord{ .subject = 0x0102_0304_0506_0708, .added = .{}, .removed = .{} };
    record.added.set(0);
    record.added.set(511);
    record.removed.set(64);
    const encoded = encodePayload(record);
    const decoded = decodePayload(&encoded).?;
    try std.testing.expectEqual(record.subject, decoded.subject);
    try std.testing.expect(tags.TagSet.eql(record.added, decoded.added));
    try std.testing.expect(tags.TagSet.eql(record.removed, decoded.removed));
    try std.testing.expect(decodePayload(encoded[0 .. payload_len - 1]) == null);
}
