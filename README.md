# gameplay-tags

Namespaced gameplay tags for Zengy: registration with owners, canonical names, exact and
hierarchical queries, atomic batch changes, change events, and save data through stable names.

The core (`tags`, `changes`, `serialization`) is headless and has no dependency on the engine
beyond the module wrapper. `plugin` adds the engine module, the `GameplayTags` component, and
event flushing.

## Install

Add the package to a managed Zengy project:

Source: <https://github.com/zengyengine/gameplay-tags>, release `v0.1.0`, built for Zengy SDK 0.3.0.

Add the release as a Zig dependency in your `build.zig.zon`:

```zig
.gameplay_tags = .{
    .url = "https://github.com/zengyengine/gameplay-tags/archive/d9e0eb97312d9c3fc6cf0466539203dc67b2c48f.tar.gz",
    .hash = "gameplay_tags-0.1.0-cWqrsu_mAACms3bq0mvyb0HXHocfQAkPNtCJdxr0fque",
},
```

This package is not in the official registry catalog, so `zengy add gameplay-tags` does not find it by name.
The package's `build.zig.zon` pins the SDK by URL and hash; do not change that pin in a consumer.

## Concepts

- **Tag names** are namespaced with dots, for example `character.state.stunned`. Input is
  normalized (case folded and validated) before it is stored. Malformed names are rejected.
- **Registry** (`TagRegistry`, a resource). It owns every registered name, the implicit ancestors
  of each name (registering `state.dead` also creates `state`), and each owner's claim on a name.
- **Owners** are `u64` identifiers chosen by the game or package. Registering the same name twice
  under one owner is idempotent. A name shared by several owners is retired only after the last
  claim is removed. Retired names can still be removed from existing sets but cannot be added.
- **Entity tags** are data. Each entity carries a `GameplayTags` component with a bounded `TagSet`
  bitset. The registry never stores entity handles, so destroying an entity leaves no reference
  behind.
- **Queries** are resolved once from names, then reused for every entity. A query never creates a
  tag: an unknown name is an error.

## Decisions

- Tags live on entities as component data. The registry is a resource. Both are kept separate on
  purpose so the registry stays cheap to copy in a test and never holds entity handles.
- Owner removal retires names only after their last claim is gone, so a shared name is never
  deleted while another owner still uses it.
- Tag sets are fixed-size bitsets, so membership checks and set algebra never allocate.

## Configuration limits

| Limit | Value |
| --- | --- |
| `max_tags` | 512 |
| `max_claims` | 4096 |
| `max_name_len` | 128 |
| `max_segment_len` | 32 |

Adding a registration beyond a limit returns an error and leaves no partial hierarchy.

## Usage

```zig
const gt = @import("gameplay_tags");

var registry = gt.tags.TagRegistry.init(allocator);
defer registry.deinit();

const owner: u64 = 1; // your package or game id
_ = try registry.register(owner, "character.state.stunned");

// Build the query once. `hierarchical` also matches descendants of the query names.
const q = try registry.query(.{
    .any = &.{"character.state"},
    .none = &.{"character.state.dead"},
    .hierarchical = true,
});

var set = gt.tags.TagSet{};
var added = gt.tags.TagSet{};
added.set(try registry.resolve("character.state.stunned"));
const result = try registry.applyChanges(&set, .{ .add = added });
if (registry.matches(set, q)) { /* the entity matches */ }
```

`applyChanges` is atomic: a batch with a conflicting or retired entry changes nothing. The result
reports only the real differences.

### Changes and events

Systems that edit tags push a `ChangeRecord` into the `ChangeQueue` resource. Each record holds the
subject, the added set, and the removed set. Call `gt.plugin.flushChanges(app)` at one boundary per
frame, after the systems that edit tags have run. It posts one `gameplay.tags.changed` event per
real change, in order, and clears the queue. If posting fails partway, the queue is kept, so the
caller decides how to recover.

### Save data

`serialization.encode` writes the set as sorted names joined by commas, so the output does not
depend on registration order. `serialization.decode` takes an `UnknownPolicy`:

- `reject` fails when a name is not registered.
- `retain` keeps unknown names in `Decoded.retained` so they survive a round trip, even when this
  build does not know them.

Malformed names are rejected under either policy.

## Engine module

```zig
try app.registerModule(gt.module());
```

The module registers the `GameplayTags` component and the `TagRegistry` and `ChangeQueue`
resources. Deinit removes them.

## Tests and benchmarks

```sh
zig build test --summary all            # Debug by default
zig build test -Doptimize=ReleaseSafe --summary all
zig build bench                         # always ReleaseFast
```

The benchmark reports nanoseconds per operation for query compilation, `matches` sweeps, and
`applyChanges` batches. A typical run on the development machine (median of 7 rounds, ReleaseFast):

| Operation | Size | ns/op |
| --- | --- | --- |
| Query build | any-mask 1 / 4 / 16 names | ~31 / ~100 / ~390 |
| `matches` per entity | 4 tags per entity, any-mask 4, 32–512 total tags | ~14 |
| `applyChanges` batch | 1 / 8 / 32 tags | ~7 / ~16 / ~46 |

Query compilation grows with the number of names. Membership checks do not depend on the total tag
count, because the set is a fixed bitset. Numbers depend on the machine; rerun `zig build bench`
on your target before relying on them.

## Limitations

- **Reflection is not supported.** The SDK reflection schema has no field type for a bitset or
  list, and `TagSet` is a `[8]u64` value. Saving and loading use `serialization`, which is the
  stable path. Adding reflection requires a generic SDK field type; that is an SDK change, not a
  package change.
- The benchmark uses flat leaf names under one `bench` ancestor so the largest case fits the
  512-tag limit. Deep hierarchies cost more per query and are not benchmarked here.
- Tag events are delivered only when `flushChanges` runs. Nothing is delivered between frames.
