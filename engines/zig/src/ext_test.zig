//! Tests of spec Version 0.62 (extension entries) that no vector reaches:
//! the checks of Encode, and ruling 17 (a field's failure is reported before
//! an entry's). `zig build module-test` runs them from engines/zig.

const std = @import("std");
const gt = @import("main.zig");
const Engine = gt.Engine;
const Entity = gt.Entity;

const pack = "conformance-ext-xml-carry";

fn load(a: std.mem.Allocator) !Engine {
    var engine = Engine.init(a);
    _ = try engine.loadPacksOnly("../../packs", "../../model", &.{pack});
    return engine;
}

fn entry(a: std.mem.Allocator, unit: []const u8) !Entity {
    var en = Entity.init(a);
    try en.put("ext_key", .{ .str = "operator_lat" });
    try en.put("ext_type", .{ .str = "float" });
    try en.put("ext_float", .{ .float = 1.5 });
    try en.put("ext_unit", .{ .str = unit });
    try en.put("ext_source", .{ .str = "remote-id/system/0:16:32" });
    try en.put("ext_producer", .{ .str = "remote-id@1.0.0" });
    return en;
}

fn withEntries(a: std.mem.Allocator, lat: gt.MV, items: []Entity) !Entity {
    var e = Entity.init(a);
    try e.put("uid", .{ .str = "u1" });
    try e.put("lat", lat);
    try e.putList("extensions", items);
    return e;
}

test "0.62 Encode: a valid entry is written in member order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = try load(a);
    var items = [_]Entity{try entry(a, "deg")};
    const e = try withEntries(a, .{ .float = 2.5 }, &items);
    const out = try engine.encode(pack, &e);
    try std.testing.expect(std.mem.indexOf(u8, out, "<entry key=\"operator_lat\" type=\"float\" value=\"1.5\" unit=\"deg\" source=\"remote-id/system/0:16:32\" producer=\"remote-id@1.0.0\"/>") != null);
}

test "0.62 ruling 17: a field's transform-encode is reported before an entry's extension-invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = try load(a);
    // an empty unit is extension-invalid (ruling 9)
    var items = [_]Entity{try entry(a, "")};
    const bad_field = try withEntries(a, .{ .str = "not a number" }, &items);
    try std.testing.expectError(error.@"transform-encode", engine.encode(pack, &bad_field));
    const good_field = try withEntries(a, .{ .float = 2.5 }, &items);
    try std.testing.expectError(error.@"extension-invalid", engine.encode(pack, &good_field));
}

test "0.62 Encode: entries checked by the rules of Decode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = try load(a);
    // ruling 5: ext_type names a value key that is absent, another is present
    var wrong_type = try entry(a, "deg");
    try wrong_type.put("ext_type", .{ .str = "int" });
    // ruling 9: a key other than the eight
    var extra = try entry(a, "deg");
    try extra.put("ext_other", .{ .str = "x" });
    // a text value over 256 bytes
    var long = Entity.init(a);
    try long.put("ext_key", .{ .str = "note" });
    try long.put("ext_type", .{ .str = "text" });
    try long.put("ext_text", .{ .str = "x" ** 257 });
    try long.put("ext_source", .{ .str = "s/a" });
    try long.put("ext_producer", .{ .str = "s@1" });
    const cases = [_]struct { en: Entity, err: anyerror }{
        .{ .en = wrong_type, .err = error.@"extension-invalid" },
        .{ .en = extra, .err = error.@"extension-invalid" },
        .{ .en = long, .err = error.@"extension-too-large" },
    };
    for (cases) |c| {
        var items = [_]Entity{c.en};
        const e = try withEntries(a, .{ .float = 2.5 }, &items);
        try std.testing.expectError(c.err, engine.encode(pack, &e));
    }
    // a 17th entry
    var many: [17]Entity = undefined;
    for (&many) |*m| m.* = try entry(a, "deg");
    const e17 = try withEntries(a, .{ .float = 2.5 }, &many);
    try std.testing.expectError(error.@"extension-too-large", engine.encode(pack, &e17));
    many[16] = try entry(a, "deg");
    const e16 = try withEntries(a, .{ .float = 2.5 }, many[0..16]);
    _ = try engine.encode(pack, &e16);
}
