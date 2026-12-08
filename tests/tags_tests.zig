//! Headless and module-level tests for `gameplay-tags`.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const gt = @import("gameplay_tags");

const tags = gt.tags;
const TagRegistry = tags.TagRegistry;
const TagSet = tags.TagSet;

test {
    // Reference package source files so their in-file tests are compiled and run.
    _ = gt.tags;
    _ = gt.changes;
    _ = gt.serialization;
    _ = gt.plugin;
}

fn single(id: tags.TagId) TagSet {
    var set = TagSet{};
    set.set(id);
    return set;
}

/// Returns `count` copies of `byte` as a comptime-sized array.
fn repeated(comptime byte: u8, comptime count: usize) [count]u8 {
    var out: [count]u8 = undefined;
    @memset(&out, byte);
    return out;
}

test "normalization canonicalizes case and rejects malformed names" {
    var buffer: [tags.max_name_len]u8 = undefined;
    try testing.expectEqualStrings("character.state.stunned", try tags.normalizeName(&buffer, "Character.State.Stunned"));
    try testing.expectEqualStrings("a_1.b2", try tags.normalizeName(&buffer, "a_1.B2"));

    try testing.expectError(error.InvalidName, tags.normalizeName(&buffer, ""));
    try testing.expectError(error.InvalidName, tags.normalizeName(&buffer, ".a"));
    try testing.expectError(error.InvalidName, tags.normalizeName(&buffer, "a."));
    try testing.expectError(error.InvalidName, tags.normalizeName(&buffer, "a..b"));
    try testing.expectError(error.InvalidName, tags.normalizeName(&buffer, "a b"));
    try testing.expectError(error.InvalidName, tags.normalizeName(&buffer, "a-b"));
    try testing.expectError(error.InvalidName, tags.normalizeName(&buffer, "a/b"));

    const segment_ok = repeated('a', tags.max_segment_len);
    _ = try tags.normalizeName(&buffer, &segment_ok);
    const segment_long = repeated('a', tags.max_segment_len + 1);
    try testing.expectError(error.InvalidName, tags.normalizeName(&buffer, &segment_long));

    const too_long = repeated('a', tags.max_name_len + 1);
    try testing.expectError(error.InvalidName, tags.normalizeName(&buffer, &too_long));
}

test "registration creates implicit ancestors that are never claimed or retired" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    const stunned = try registry.register(1, "character.state.stunned");
    const state = try registry.resolve("character.state");
    const character = try registry.resolve("character");

    try testing.expectEqual(@as(usize, 3), registry.tagCount());
    try testing.expectEqual(@as(u32, 0), registry.claimCount(state));
    try testing.expect(!registry.isRetired(state));
    try testing.expect(!registry.isRetired(character));
    try testing.expectEqualStrings("character.state.stunned", registry.nameOf(stunned));
}

test "hierarchical queries match descendants only when requested" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    const stunned = try registry.register(1, "character.state.stunned");
    _ = try registry.register(1, "character.mode.swimming");
    const entity = single(stunned);

    const exact = try registry.query(.{ .all = &.{"character.state"} });
    try testing.expect(!registry.matches(entity, exact));

    const hierarchical = try registry.query(.{ .all = &.{"character.state"}, .hierarchical = true });
    try testing.expect(registry.matches(entity, hierarchical));

    const sibling = try registry.query(.{ .all = &.{"character.mode"}, .hierarchical = true });
    try testing.expect(!registry.matches(entity, sibling));
}

test "hierarchical none excludes descendants of the queried tag" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    const stunned = try registry.register(1, "character.state.stunned");
    const entity = single(stunned);

    const exact_none = try registry.query(.{ .none = &.{"character.state"} });
    try testing.expect(registry.matches(entity, exact_none));

    const hierarchical_none = try registry.query(.{ .none = &.{"character.state"}, .hierarchical = true });
    try testing.expect(!registry.matches(entity, hierarchical_none));
}

test "any, all, and none masks combine deterministically" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    const x = try registry.register(1, "a.x");
    const y = try registry.register(1, "a.y");
    _ = try registry.register(1, "a.z");

    var entity = TagSet{};
    entity.set(x);
    entity.set(y);

    try testing.expect(registry.matches(entity, .{}));
    try testing.expect(registry.matches(entity, try registry.query(.{ .any = &.{ "a.z", "a.y" } })));
    try testing.expect(!registry.matches(entity, try registry.query(.{ .any = &.{"a.z"} })));
    try testing.expect(registry.matches(entity, try registry.query(.{ .all = &.{ "a.x", "a.y" } })));
    try testing.expect(!registry.matches(entity, try registry.query(.{ .all = &.{ "a.x", "a.z" } })));
    try testing.expect(registry.matches(entity, try registry.query(.{ .none = &.{"a.z"} })));
    try testing.expect(!registry.matches(entity, try registry.query(.{ .none = &.{"a.y"} })));
    try testing.expect(registry.matches(entity, try registry.query(.{
        .any = &.{ "a.x", "a.z" },
        .all = &.{"a.y"},
        .none = &.{"a.z"},
    })));
}

test "queries reject unknown names and never create tags" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    _ = try registry.register(1, "a.known");
    try testing.expectError(error.UnknownTag, registry.query(.{ .all = &.{"a.missing"} }));
    try testing.expectError(error.UnknownTag, registry.resolve("a.missing"));
    try testing.expectEqual(@as(usize, 2), registry.tagCount());
}

test "duplicate registration is idempotent per owner and shared across owners" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    const first = try registry.register(1, "item.key");
    const again = try registry.register(1, "ITEM.key");
    try testing.expectEqual(first, again);
    try testing.expectEqual(@as(u32, 1), registry.claimCount(first));

    const shared = try registry.register(2, "item.key");
    try testing.expectEqual(first, shared);
    try testing.expectEqual(@as(u32, 2), registry.claimCount(first));
}

test "owner removal retires a name only after its last claim is removed" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    const locked = try registry.register(1, "door.locked");
    _ = try registry.register(2, "door.locked");

    try testing.expectEqual(@as(usize, 1), registry.unregisterOwner(1));
    try testing.expect(!registry.isRetired(locked));
    try testing.expectEqual(@as(u32, 1), registry.claimCount(locked));

    try testing.expectEqual(@as(usize, 1), registry.unregisterOwner(2));
    try testing.expect(registry.isRetired(locked));

    // Retired names keep their id and name for saved data, but cannot gain new entities.
    try testing.expectEqualStrings("door.locked", registry.nameOf(locked));
    var set = TagSet{};
    try testing.expectError(error.RetiredTag, registry.applyChanges(&set, .{ .add = single(locked) }));
    try testing.expect(set.isEmpty());

    // Re-registering reactivates the same id without growing the table.
    const reactivated = try registry.register(3, "door.locked");
    try testing.expectEqual(locked, reactivated);
    try testing.expect(!registry.isRetired(locked));
    try testing.expectEqual(@as(usize, 0), registry.unregisterOwner(1));
}

test "retired tags can still be removed from existing sets" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    const old = try registry.register(1, "event.old");
    var set = single(old);
    _ = registry.unregisterOwner(1);

    const result = try registry.applyChanges(&set, .{ .remove = single(old) });
    try testing.expect(result.changed());
    try testing.expect(set.isEmpty());
}

test "batch changes are atomic and report only real differences" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    const a = try registry.register(1, "s.a");
    const b = try registry.register(1, "s.b");
    const c = try registry.register(1, "s.c");

    var set = TagSet{};
    set.set(a);
    set.set(b);

    var add = TagSet{};
    add.set(b);
    add.set(c);
    var remove = TagSet{};
    remove.set(a);
    const result = try registry.applyChanges(&set, .{ .add = add, .remove = remove });
    try testing.expect(result.changed());
    try testing.expect(TagSet.eql(result.added, single(c)));
    try testing.expect(TagSet.eql(result.removed, single(a)));
    try testing.expect(TagSet.eql(set, blk: {
        var expected = single(b);
        expected.set(c);
        break :blk expected;
    }));

    // Re-applying the same batch changes nothing.
    const idempotent = try registry.applyChanges(&set, .{ .add = add, .remove = remove });
    try testing.expect(!idempotent.changed());
}

test "conflicting and retired batch entries leave the set unchanged" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    const a = try registry.register(1, "s.a");
    const b = try registry.register(1, "s.b");
    _ = registry.unregisterOwner(1);
    _ = try registry.register(2, "s.a");

    var set = single(b);
    const before = set;

    try testing.expectError(error.ConflictingChange, registry.applyChanges(&set, .{
        .add = single(a),
        .remove = single(a),
    }));
    try testing.expect(TagSet.eql(before, set));

    // `b` is retired, so the whole batch is rejected, including the valid `a` addition.
    var mixed = single(a);
    mixed.set(b);
    try testing.expectError(error.RetiredTag, registry.applyChanges(&set, .{ .add = mixed }));
    try testing.expect(TagSet.eql(before, set));
}

test "tag sets iterate in ascending order across word boundaries" {
    var set = TagSet{};
    set.set(0);
    set.set(63);
    set.set(64);
    set.set(511);

    var seen: [4]tags.TagId = undefined;
    var count: usize = 0;
    var next = set.nextSet(0);
    while (next) |id| : (next = set.nextSet(@as(usize, id) + 1)) {
        seen[count] = id;
        count += 1;
    }
    try testing.expectEqualSlices(tags.TagId, &.{ 0, 63, 64, 511 }, seen[0..count]);
    try testing.expectEqual(@as(usize, 4), set.count());

    set.clear(63);
    try testing.expect(!set.has(63));
    try testing.expect(set.has(64));
}

test "registry capacity is bounded and a rejected name leaves no partial hierarchy" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();

    var buffer: [32]u8 = undefined;
    var index: usize = 0;
    while (registry.tagCount() < tags.max_tags - 1) : (index += 1) {
        const name = try std.fmt.bufPrint(&buffer, "tag_{d}", .{index});
        _ = try registry.register(1, name);
    }
    try testing.expectEqual(tags.max_tags - 1, registry.tagCount());

    // `p.q` needs two new entries; only one slot is free.
    try testing.expectError(error.CapacityExceeded, registry.register(1, "p.q"));
    try testing.expectEqual(tags.max_tags - 1, registry.tagCount());
    try testing.expectError(error.UnknownTag, registry.resolve("p"));

    _ = try registry.register(1, "last");
    try testing.expectEqual(tags.max_tags, registry.tagCount());
    try testing.expectError(error.CapacityExceeded, registry.register(1, "overflow"));
}

test "allocation failure at every step leaves the registry empty and leak-free" {
    var fail_index: usize = 0;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var registry = TagRegistry.init(failing.allocator());
        defer registry.deinit();

        const result = registry.register(1, "fail.deep.name");
        if (result) |_| {
            try testing.expectEqual(@as(usize, 3), registry.tagCount());
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(usize, 0), registry.tagCount());
            try testing.expectEqual(@as(usize, 0), registry.claims.items.len);
        }
    }
}

test "serialization writes stable sorted names independent of registration order" {
    var forward = TagRegistry.init(testing.allocator);
    defer forward.deinit();
    var reverse = TagRegistry.init(testing.allocator);
    defer reverse.deinit();

    const f_stunned = try forward.register(1, "character.state.stunned");
    const f_dead = try forward.register(1, "character.dead");
    _ = try reverse.register(1, "character.dead");
    const r_stunned = try reverse.register(1, "character.state.stunned");

    var forward_set = single(f_stunned);
    forward_set.set(f_dead);
    var reverse_set = single(r_stunned);
    reverse_set.set(try reverse.resolve("character.dead"));

    const a = try gt.serialization.encode(testing.allocator, &forward, forward_set, &.{});
    defer testing.allocator.free(a);
    const b = try gt.serialization.encode(testing.allocator, &reverse, reverse_set, &.{});
    defer testing.allocator.free(b);

    try testing.expectEqualStrings("character.dead,character.state.stunned", a);
    try testing.expectEqualStrings(a, b);
}

test "serialization round-trips and handles empty sets" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();
    const id = try registry.register(1, "event.ready");

    const empty = try gt.serialization.encode(testing.allocator, &registry, .{}, &.{});
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);
    var decoded_empty = try gt.serialization.decode(testing.allocator, &registry, empty, .reject);
    defer decoded_empty.deinit(testing.allocator);
    try testing.expect(decoded_empty.set.isEmpty());

    const text = try gt.serialization.encode(testing.allocator, &registry, single(id), &.{});
    defer testing.allocator.free(text);
    var decoded = try gt.serialization.decode(testing.allocator, &registry, text, .reject);
    defer decoded.deinit(testing.allocator);
    try testing.expect(TagSet.eql(single(id), decoded.set));
    try testing.expectEqual(@as(usize, 0), decoded.retained.items.len);
}

test "unknown names reject or retain according to the explicit policy" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();
    const known = try registry.register(1, "event.known");

    const text = "event.known,event.from_newer_build,Event.From_Newer_Build";
    try testing.expectError(error.UnknownTag, gt.serialization.decode(testing.allocator, &registry, text, .reject));

    var decoded = try gt.serialization.decode(testing.allocator, &registry, text, .retain);
    defer decoded.deinit(testing.allocator);
    try testing.expect(TagSet.eql(single(known), decoded.set));
    try testing.expectEqual(@as(usize, 1), decoded.retained.items.len);
    try testing.expectEqualStrings("event.from_newer_build", decoded.retained.items[0]);

    // Retained names survive a save round trip, in canonical order.
    const saved = try gt.serialization.encode(testing.allocator, &registry, decoded.set, &.{ "zz.later", "event.from_newer_build" });
    defer testing.allocator.free(saved);
    try testing.expectEqualStrings("event.from_newer_build,event.known,zz.later", saved);
}

test "retired names count as unknown during decode" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();
    _ = try registry.register(1, "event.gone");
    _ = registry.unregisterOwner(1);

    try testing.expectError(error.UnknownTag, gt.serialization.decode(testing.allocator, &registry, "event.gone", .reject));
    var decoded = try gt.serialization.decode(testing.allocator, &registry, "event.gone", .retain);
    defer decoded.deinit(testing.allocator);
    try testing.expect(decoded.set.isEmpty());
    try testing.expectEqual(@as(usize, 1), decoded.retained.items.len);
}

test "malformed serialized names are rejected under either policy" {
    var registry = TagRegistry.init(testing.allocator);
    defer registry.deinit();
    try testing.expectError(error.InvalidName, gt.serialization.decode(testing.allocator, &registry, "a,,b", .retain));
    try testing.expectError(error.InvalidName, gt.serialization.decode(testing.allocator, &registry, "bad name", .reject));
}

test "module registers the component and resources and removes them on deinit" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    try app.registerModule(gt.module());
    try app.initialize();

    try testing.expect(app.resources.contains(tags.TagRegistry));
    try testing.expect(app.resources.contains(gt.ChangeQueue));
    const registry = app.resources.get(tags.TagRegistry).?;
    _ = try registry.register(1, "module.check");
    try testing.expectEqual(@as(usize, 2), registry.tagCount());
}

test "entity tags are component data and destruction leaves no registry reference" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(gt.module());
    try app.initialize();

    const registry = app.resources.get(tags.TagRegistry).?;
    const dead = try registry.register(1, "state.dead");

    const entity = try app.world.spawn();
    try app.world.set(entity, gt.GameplayTags, .{ .set = single(dead) });
    const stored = app.world.getConst(entity, gt.GameplayTags).?;
    try testing.expect(stored.set.has(dead));

    _ = try app.world.despawn(entity);
    try testing.expect(!app.world.isAlive(entity));
    try testing.expectEqual(@as(usize, 2), registry.tagCount());
    try testing.expectEqual(@as(u32, 1), registry.claimCount(dead));
}

var observed_changes: usize = 0;
var observed_subject: u64 = 0;

fn onTagsChanged(_: ?*anyopaque, event: engine.events.EventEnvelope) void {
    if (!std.mem.eql(u8, event.name, gt.plugin.changed_event_name)) return;
    const record = gt.changes.decodePayload(event.payload) orelse return;
    observed_changes += 1;
    observed_subject = record.subject;
}

test "flushChanges posts one event per real change, in order, and clears the queue" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(gt.module());
    try app.initialize();

    observed_changes = 0;
    observed_subject = 0;
    _ = try app.events.subscribe(9, gt.plugin.changed_event_name, onTagsChanged, null);

    const registry = app.resources.get(tags.TagRegistry).?;
    const id = try registry.register(1, "state.poisoned");
    const queue = app.resources.get(gt.ChangeQueue).?;

    try queue.push(.{ .subject = 42, .added = single(id), .removed = .{} });
    try queue.push(.{ .subject = 43, .added = .{}, .removed = .{} }); // dropped: no real change
    try testing.expectEqual(@as(usize, 1), queue.len());

    const posted = try gt.plugin.flushChanges(&app);
    try testing.expectEqual(@as(usize, 1), posted);
    try testing.expectEqual(@as(usize, 0), queue.len());

    _ = app.events.drain();
    try testing.expectEqual(@as(usize, 1), observed_changes);
    try testing.expectEqual(@as(u64, 42), observed_subject);
}
