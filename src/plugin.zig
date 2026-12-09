//! Engine module registration for `gameplay-tags`.
//!
//! `module()` registers the `GameplayTags` component and two resources: `TagRegistry` and
//! `ChangeQueue`. Entities carry only their `TagSet`; the registry never stores entity handles,
//! so destroying an entity leaves no stale reference behind.

const std = @import("std");
const engine = @import("engine");
const tags = @import("tags.zig");
const changes = @import("changes.zig");

/// Module id declared in the engine module descriptor.
pub const module_id = "gameplay.tags";
/// Event name posted by `flushChanges`. Payload: `changes.encodePayload` bytes.
pub const changed_event_name = "gameplay.tags.changed";

/// Entity component holding the bounded tag set. The set is plain data and serializes by name
/// through `serialization.zig`.
pub const GameplayTags = struct {
    set: tags.TagSet = .{},
};

/// Errors specific to module lifecycle and event delivery.
pub const PluginError = error{
    /// The module's resources are already present in the app.
    AlreadyRegistered,
    /// `flushChanges` was called before the module built successfully.
    NotRegistered,
};

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.contains(tags.TagRegistry) or app.resources.contains(changes.ChangeQueue)) {
        return PluginError.AlreadyRegistered;
    }
    _ = try app.registerComponent(GameplayTags);

    var registry = tags.TagRegistry.init(app.allocator);
    app.resources.insert(tags.TagRegistry, registry) catch |err| {
        registry.deinit();
        return err;
    };
    errdefer _ = app.resources.remove(tags.TagRegistry);

    var queue = changes.ChangeQueue.init(app.allocator);
    app.resources.insert(changes.ChangeQueue, queue) catch |err| {
        queue.deinit();
        return err;
    };
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.resources.remove(changes.ChangeQueue);
    _ = app.resources.remove(tags.TagRegistry);
}

/// Posts every queued change as a `gameplay.tags.changed` event, then clears the queue.
///
/// Call this at one documented boundary per frame, after the systems that edit tags have run
/// (for example, the end of a fixed-update step). Events posted before an error are kept by the
/// event bus, and the queue is not cleared, so the caller decides how to recover.
/// Returns the number of events posted.
pub fn flushChanges(app: *engine.App) !usize {
    const queue = app.resources.get(changes.ChangeQueue) orelse return PluginError.NotRegistered;
    var posted: usize = 0;
    for (queue.records.items) |record| {
        const payload = changes.encodePayload(record);
        try app.events.post(.{
            .name = changed_event_name,
            .payload = &payload,
            .entity_handle = record.subject,
        });
        posted += 1;
    }
    queue.clear();
    return posted;
}

/// Returns the `engine.Module` descriptor for `gameplay-tags`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = module_id,
            .version = "0.1.1",
            .provides_capabilities = &.{"gameplay.tags/1"},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}
