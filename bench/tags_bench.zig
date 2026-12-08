//! Benchmarks for `gameplay-tags`. Run with `zig build bench` from the package root.
//!
//! Always built in ReleaseFast regardless of `-Doptimize`, so the numbers are comparable between
//! machines and runs. Each case reports nanoseconds per operation (median of several rounds).
//!
//! Dimensions measured:
//!   - registered tag cardinality: 32, 128, 512 (the package maximum)
//!   - query size: 1, 4, 16 names in the `any` mask
//!   - entity count for `matches` sweeps: 1000, 10000
//!   - batch size for `applyChanges`: 1, 8, 32 changes

const std = @import("std");
const tags = @import("gameplay_tags");

const Registry = tags.TagRegistry;
const TagSet = tags.TagSet;

const rounds: usize = 7;

/// Monotonic stopwatch over the awake clock. Zig 0.17 moved clocks behind `std.Io`, so this uses
/// the single-threaded Io instance; no concurrency is involved.
const Stopwatch = struct {
    start_ns: i96,

    fn begin() Stopwatch {
        return .{ .start_ns = now() };
    }

    fn read(self: Stopwatch) u64 {
        return @intCast(now() - self.start_ns);
    }

    fn now() i96 {
        const io = std.Io.Threaded.global_single_threaded.io();
        return std.Io.Clock.awake.now(io).nanoseconds;
    }
};

fn median(samples: []u64) u64 {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return samples[samples.len / 2];
}

fn report(label: []const u8, ns_per_op: f64) void {
    std.debug.print("{s:<58} {d:>12.1} ns/op\n", .{ label, ns_per_op });
}

/// Builds a registry whose total tag count is `cardinality` (the `bench` ancestor plus
/// `cardinality - 1` leaves `bench.tN`). Leaves stay flat so the largest case fits the package
/// maximum of 512 tags; hierarchical queries still exercise the descendant check per tag.
fn buildRegistry(allocator: std.mem.Allocator, cardinality: usize) !Registry {
    var registry = Registry.init(allocator);
    errdefer registry.deinit();
    var name_buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < cardinality - 1) : (i += 1) {
        const name = try std.fmt.bufPrint(&name_buf, "bench.t{d}", .{i});
        _ = try registry.register(1, name);
    }
    std.debug.assert(registry.tagCount() == cardinality);
    return registry;
}

/// Median nanoseconds to build a resolved query with `query_size` names in the `any` mask.
fn benchQueryBuild(allocator: std.mem.Allocator, cardinality: usize, query_size: usize) !f64 {
    var registry = try buildRegistry(allocator, cardinality);
    defer registry.deinit();

    var names_storage: [16][]const u8 = undefined;
    var name_buf: [16][64]u8 = undefined;
    for (0..query_size) |k| {
        const index = (k * 7) % (cardinality - 1);
        names_storage[k] = try std.fmt.bufPrint(&name_buf[k], "bench.t{d}", .{index});
    }
    const spec = tags.QuerySpec{ .any = names_storage[0..query_size], .hierarchical = true };

    const iterations: usize = 20_000;
    var samples: [rounds]u64 = undefined;
    var sink: u64 = 0;
    for (&samples) |*sample| {
        var timer = Stopwatch.begin();
        for (0..iterations) |_| {
            const q = try registry.query(spec);
            sink +%= @intFromBool(q.has_any);
        }
        sample.* = timer.read() / iterations;
    }
    std.mem.doNotOptimizeAway(sink);
    return @floatFromInt(median(&samples));
}

/// Median nanoseconds per entity for a `matches` sweep over `entity_count` entities.
fn benchMatchesSweep(allocator: std.mem.Allocator, cardinality: usize, query_size: usize, entity_count: usize) !f64 {
    var registry = try buildRegistry(allocator, cardinality);
    defer registry.deinit();

    const entities = try allocator.alloc(TagSet, entity_count);
    defer allocator.free(entities);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    for (entities) |*entity| {
        var set = TagSet{};
        for (0..4) |_| set.set(@intCast(prng.random().uintLessThan(usize, cardinality)));
        entity.* = set;
    }

    var names_storage: [16][]const u8 = undefined;
    var name_buf: [16][64]u8 = undefined;
    for (0..query_size) |k| {
        const index = (k * 7) % (cardinality - 1);
        names_storage[k] = try std.fmt.bufPrint(&name_buf[k], "bench.t{d}", .{index});
    }
    const q = try registry.query(.{ .any = names_storage[0..query_size], .hierarchical = true });

    var samples: [rounds]u64 = undefined;
    var hits: u64 = 0;
    for (&samples) |*sample| {
        hits = 0;
        var timer = Stopwatch.begin();
        for (entities) |entity| {
            if (registry.matches(entity, q)) hits += 1;
        }
        sample.* = timer.read();
    }
    std.mem.doNotOptimizeAway(hits);
    return @as(f64, @floatFromInt(median(&samples))) / @as(f64, @floatFromInt(entity_count));
}

/// Median nanoseconds for one atomic `applyChanges` batch touching `batch_size` tags.
/// Each iteration applies an add batch and then a remove batch of the same tags, so the entity
/// set returns to its start state and every batch does real work. The result is per batch.
fn benchBatch(allocator: std.mem.Allocator, cardinality: usize, batch_size: usize) !f64 {
    var registry = try buildRegistry(allocator, cardinality);
    defer registry.deinit();

    var batch = TagSet{};
    var name_buf: [64]u8 = undefined;
    for (0..batch_size) |k| {
        const name = try std.fmt.bufPrint(&name_buf, "bench.t{d}", .{k});
        batch.set(try registry.resolve(name));
    }

    const iterations: usize = 5_000;
    var samples: [rounds]u64 = undefined;
    var set = TagSet{};
    for (&samples) |*sample| {
        var timer = Stopwatch.begin();
        for (0..iterations) |_| {
            _ = try registry.applyChanges(&set, .{ .add = batch });
            _ = try registry.applyChanges(&set, .{ .remove = batch });
        }
        sample.* = timer.read() / (iterations * 2);
    }
    std.mem.doNotOptimizeAway(set.count());
    return @floatFromInt(median(&samples));
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    std.debug.print("gameplay-tags benchmark (ReleaseFast, median of {d} rounds)\n\n", .{rounds});

    std.debug.print("query build, any-mask size x cardinality\n", .{});
    for ([_]usize{ 32, 128, 512 }) |cardinality| {
        for ([_]usize{ 1, 4, 16 }) |query_size| {
            var label: [80]u8 = undefined;
            const text = try std.fmt.bufPrint(&label, "  cardinality {d:>3}, query size {d:>2}", .{ cardinality, query_size });
            report(text, try benchQueryBuild(allocator, cardinality, query_size));
        }
    }

    std.debug.print("\nmatches sweep per entity (4 tags each), cardinality x entities\n", .{});
    for ([_]usize{ 32, 128, 512 }) |cardinality| {
        for ([_]usize{ 1000, 10000 }) |entity_count| {
            var label: [80]u8 = undefined;
            const text = try std.fmt.bufPrint(&label, "  cardinality {d:>3}, entities {d:>5}, query size 4", .{ cardinality, entity_count });
            report(text, try benchMatchesSweep(allocator, cardinality, 4, entity_count));
        }
    }

    std.debug.print("\napplyChanges batch (adds and removes of distinct tags)\n", .{});
    for ([_]usize{ 1, 8, 32 }) |batch_size| {
        var label: [80]u8 = undefined;
        const text = try std.fmt.bufPrint(&label, "  batch of {d:>2} adds and {d:>2} removes, cardinality 512", .{ batch_size, batch_size });
        report(text, try benchBatch(allocator, 512, batch_size));
    }
}
