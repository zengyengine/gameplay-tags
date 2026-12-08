//! Public facade for the `gameplay-tags` package.
//!
//! Stable namespaced tags with hierarchical queries, bounded bitset storage, owner-based
//! registration, and name-based serialization. The core (`tags`, `changes`, `serialization`) is
//! headless and does not depend on the engine; `plugin` adds the engine module and events.

/// Registry, tag sets, queries, and name normalization.
pub const tags = @import("tags.zig");
/// Buffered change records and event payload encoding.
pub const changes = @import("changes.zig");
/// Save-data encoding through stable names.
pub const serialization = @import("serialization.zig");
/// Engine module, `GameplayTags` component, and change flushing.
pub const plugin = @import("plugin.zig");

pub const TagId = tags.TagId;
pub const TagSet = tags.TagSet;
pub const TagRegistry = tags.TagRegistry;
pub const TagError = tags.TagError;
pub const Query = tags.Query;
pub const QuerySpec = tags.QuerySpec;
pub const TagChanges = tags.TagChanges;
pub const ChangeResult = tags.ChangeResult;
pub const ChangeRecord = changes.ChangeRecord;
pub const ChangeQueue = changes.ChangeQueue;
pub const UnknownPolicy = serialization.UnknownPolicy;
pub const GameplayTags = plugin.GameplayTags;

/// Returns the `engine.Module` for registering `gameplay-tags` with an `engine.App`.
pub const module = plugin.module;

test {
    _ = tags;
    _ = changes;
    _ = serialization;
}
