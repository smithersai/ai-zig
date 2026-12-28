const std = @import("std");

/// A JSON value can be a string, number, boolean, object, array, or null.
/// JSON values can be serialized and deserialized using std.json.
pub const JsonValue = union(enum) {
    null,
    bool: bool,
    integer: i64,
    float: f64,
    string: []const u8,
    array: JsonArray,
    object: JsonObject,

    const Self = @This();

    /// Parse a JSON string into a JsonValue using the provided allocator.
    pub fn parse(allocator: std.mem.Allocator, input: []const u8) !Self {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, input, .{});
        defer parsed.deinit();
        return fromStdJson(allocator, parsed.value);
    }

    /// Convert from std.json.Value to our JsonValue type.
    /// Integers beyond i64 become the nearest f64. Numbers beyond the f64 range
    /// return `error.Overflow`.
    pub fn fromStdJson(allocator: std.mem.Allocator, value: std.json.Value) !Self {
        return switch (value) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .integer => |i| .{ .integer = i },
            .float => |f| if (std.math.isFinite(f)) .{ .float = f } else error.Overflow,
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            .array => |arr| blk: {
                const result = try allocator.alloc(JsonValue, arr.items.len);
                var initialized: usize = 0;
                errdefer {
                    for (result[0..initialized]) |*item| {
                        item.deinit(allocator);
                    }
                    allocator.free(result);
                }
                for (arr.items, 0..) |item, i| {
                    result[i] = try fromStdJson(allocator, item);
                    initialized = i + 1;
                }
                break :blk .{ .array = result };
            },
            .object => |obj| blk: {
                var result = JsonObject.init(allocator);
                errdefer {
                    var it = result.iterator();
                    while (it.next()) |entry| {
                        allocator.free(entry.key_ptr.*);
                        var v = entry.value_ptr.*;
                        v.deinit(allocator);
                    }
                    result.deinit();
                }
                var iter = obj.iterator();
                while (iter.next()) |entry| {
                    const key = try allocator.dupe(u8, entry.key_ptr.*);
                    errdefer allocator.free(key);
                    const val = try fromStdJson(allocator, entry.value_ptr.*);
                    errdefer {
                        var v = val;
                        v.deinit(allocator);
                    }
                    try result.put(key, val);
                }
                break :blk .{ .object = result };
            },
            .number_string => |s| blk: {
                // Try parsing as integer first, then float
                if (std.fmt.parseInt(i64, s, 10)) |i| {
                    break :blk .{ .integer = i };
                } else |_| {
                    if (std.fmt.parseFloat(f64, s)) |f| {
                        if (!std.math.isFinite(f)) return error.Overflow;
                        break :blk .{ .float = f };
                    } else |_| {
                        break :blk .{ .string = try allocator.dupe(u8, s) };
                    }
                }
            },
        };
    }

    /// Convert to std.json.Value for serialization.
    pub fn toStdJson(self: Self, allocator: std.mem.Allocator) !std.json.Value {
        return switch (self) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .integer => |i| .{ .integer = i },
            .float => |f| if (std.math.isFinite(f)) .{ .float = f } else .null,
            .string => |s| .{ .string = s },
            .array => |arr| blk: {
                var result = std.json.Array.init(allocator);
                for (arr) |item| {
                    try result.append(try item.toStdJson(allocator));
                }
                break :blk .{ .array = result };
            },
            .object => |obj| blk: {
                var result = std.json.ObjectMap.empty;
                var iter = obj.iterator();
                while (iter.next()) |entry| {
                    try result.put(allocator, entry.key_ptr.*, try entry.value_ptr.toStdJson(allocator));
                }
                break :blk .{ .object = result };
            },
        };
    }

    /// Stringify the JSON value.
    pub fn stringify(self: Self, allocator: std.mem.Allocator) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try self.stringifyTo(&out.writer);
        return out.toOwnedSlice();
    }

    /// Write a JSON-escaped string (with surrounding quotes) to a writer.
    fn writeJsonString(writer: anytype, s: []const u8) !void {
        try writer.writeByte('"');
        for (s) |c| {
            switch (c) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                else => {
                    if (c < 0x20) {
                        try writer.print("\\u{x:0>4}", .{c});
                    } else {
                        try writer.writeByte(c);
                    }
                },
            }
        }
        try writer.writeByte('"');
    }

    /// Write the JSON value to a writer.
    /// Non-finite floats have no JSON form and are written as null, like JSON.stringify.
    pub fn stringifyTo(self: Self, writer: anytype) !void {
        switch (self) {
            .null => try writer.writeAll("null"),
            .bool => |b| try writer.writeAll(if (b) "true" else "false"),
            .integer => |i| try writer.print("{d}", .{i}),
            .float => |f| if (std.math.isFinite(f)) try writer.print("{d}", .{f}) else try writer.writeAll("null"),
            .string => |s| try writeJsonString(writer, s),
            .array => |arr| {
                try writer.writeByte('[');
                for (arr, 0..) |item, i| {
                    if (i > 0) try writer.writeByte(',');
                    try item.stringifyTo(writer);
                }
                try writer.writeByte(']');
            },
            .object => |obj| {
                try writer.writeByte('{');
                var first = true;
                var iter = obj.iterator();
                while (iter.next()) |entry| {
                    if (!first) try writer.writeByte(',');
                    first = false;
                    try writeJsonString(writer, entry.key_ptr.*);
                    try writer.writeByte(':');
                    try entry.value_ptr.stringifyTo(writer);
                }
                try writer.writeByte('}');
            },
        }
    }

    /// Get a value from an object by key.
    pub fn get(self: Self, key: []const u8) ?JsonValue {
        return switch (self) {
            .object => |obj| obj.get(key),
            else => null,
        };
    }

    /// Get a value from an array by index.
    pub fn at(self: Self, index: usize) ?JsonValue {
        return switch (self) {
            .array => |arr| if (index < arr.len) arr[index] else null,
            else => null,
        };
    }

    /// Check if this is a null value.
    pub fn isNull(self: Self) bool {
        return self == .null;
    }

    /// Try to get the value as a string.
    pub fn asString(self: Self) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    /// Try to get the value as a boolean.
    pub fn asBool(self: Self) ?bool {
        return switch (self) {
            .bool => |b| b,
            else => null,
        };
    }

    /// Try to get the value as an integer.
    pub fn asInteger(self: Self) ?i64 {
        return switch (self) {
            .integer => |i| i,
            else => null,
        };
    }

    /// Try to get the value as a float.
    pub fn asFloat(self: Self) ?f64 {
        return switch (self) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
    }

    /// Try to get the value as an array.
    pub fn asArray(self: Self) ?JsonArray {
        return switch (self) {
            .array => |arr| arr,
            else => null,
        };
    }

    /// Try to get the value as an object.
    pub fn asObject(self: Self) ?JsonObject {
        return switch (self) {
            .object => |obj| obj,
            else => null,
        };
    }

    /// Lets `std.json` parse structs that contain a JsonValue. Use an arena: the
    /// intermediate std.json value stays in `allocator`.
    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!Self {
        return fromStdJson(allocator, try std.json.innerParse(std.json.Value, allocator, source, options));
    }

    /// Lets `std.json.parseFromValue` read structs that contain a JsonValue
    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        _: std.json.ParseOptions,
    ) std.json.ParseFromValueError!Self {
        return fromStdJson(allocator, source);
    }

    /// Lets `std.json` write a JsonValue as the JSON it represents
    pub fn jsonStringify(self: Self, writer: anytype) !void {
        switch (self) {
            .null => try writer.write(null),
            .bool => |b| try writer.write(b),
            .integer => |i| try writer.write(i),
            .float => |f| if (std.math.isFinite(f)) try writer.write(f) else try writer.write(null),
            .string => |s| try writer.write(s),
            .array => |arr| {
                try writer.beginArray();
                for (arr) |item| try writer.write(item);
                try writer.endArray();
            },
            .object => |obj| {
                try writer.beginObject();
                var iter = obj.iterator();
                while (iter.next()) |entry| {
                    try writer.objectField(entry.key_ptr.*);
                    try writer.write(entry.value_ptr.*);
                }
                try writer.endObject();
            },
        }
    }

    /// Free all memory associated with this value.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            .array => |arr| {
                for (arr) |*item| {
                    var mutable_item = item.*;
                    mutable_item.deinit(allocator);
                }
                allocator.free(arr);
            },
            .object => |*obj| {
                var iter = obj.iterator();
                while (iter.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    var mutable_value = entry.value_ptr.*;
                    mutable_value.deinit(allocator);
                }
                obj.deinit();
            },
            else => {},
        }
    }

    /// Deep clone a JsonValue.
    pub fn clone(self: Self, allocator: std.mem.Allocator) !Self {
        return switch (self) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .integer => |i| .{ .integer = i },
            .float => |f| .{ .float = f },
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            .array => |arr| blk: {
                const result = try allocator.alloc(JsonValue, arr.len);
                var initialized: usize = 0;
                errdefer {
                    for (result[0..initialized]) |*item| {
                        item.deinit(allocator);
                    }
                    allocator.free(result);
                }
                for (arr, 0..) |item, i| {
                    result[i] = try item.clone(allocator);
                    initialized = i + 1;
                }
                break :blk .{ .array = result };
            },
            .object => |obj| blk: {
                var result = JsonObject.init(allocator);
                errdefer {
                    var it = result.iterator();
                    while (it.next()) |entry| {
                        allocator.free(entry.key_ptr.*);
                        var v = entry.value_ptr.*;
                        v.deinit(allocator);
                    }
                    result.deinit();
                }
                var iter = obj.iterator();
                while (iter.next()) |entry| {
                    const key = try allocator.dupe(u8, entry.key_ptr.*);
                    errdefer allocator.free(key);
                    const val = try entry.value_ptr.clone(allocator);
                    errdefer {
                        var v = val;
                        v.deinit(allocator);
                    }
                    try result.put(key, val);
                }
                break :blk .{ .object = result };
            },
        };
    }
};

/// A JSON object is a map from strings to JSON values.
pub const JsonObject = std.StringHashMap(JsonValue);

/// A JSON array is a slice of JSON values.
pub const JsonArray = []const JsonValue;

/// Helper to create a JsonValue from a Zig value.
/// Strings are borrowed, not copied.
pub fn jsonValue(value: anytype) JsonValue {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .null => .null,
        .bool => .{ .bool = value },
        .int, .comptime_int => .{ .integer = @intCast(value) },
        .float, .comptime_float => .{ .float = @floatCast(value) },
        .pointer => |ptr| {
            const is_string = comptime switch (ptr.size) {
                .slice => ptr.child == u8,
                .one => switch (@typeInfo(ptr.child)) {
                    .array => |arr| arr.child == u8,
                    else => false,
                },
                else => false,
            };
            if (is_string) {
                return .{ .string = value };
            }
            @compileError("Unsupported pointer type for jsonValue");
        },
        else => @compileError("Unsupported type for jsonValue: " ++ @typeName(T)),
    };
}

test "JsonValue parse and stringify" {
    const allocator = std.testing.allocator;

    const json_str =
        \\{"name":"test","count":42,"active":true,"tags":["a","b"]}
    ;

    var value = try JsonValue.parse(allocator, json_str);
    defer value.deinit(allocator);

    try std.testing.expectEqualStrings("test", value.get("name").?.asString().?);
    try std.testing.expectEqual(@as(i64, 42), value.get("count").?.asInteger().?);
    try std.testing.expectEqual(true, value.get("active").?.asBool().?);

    const tags = value.get("tags").?.asArray().?;
    try std.testing.expectEqual(@as(usize, 2), tags.len);
}

test "JsonValue stringifyTo escapes object keys" {
    const allocator = std.testing.allocator;
    var obj = JsonObject.init(allocator);
    defer obj.deinit();

    try obj.put("normal", .{ .integer = 1 });
    try obj.put("has\"quote", .{ .integer = 2 });
    try obj.put("has\\backslash", .{ .integer = 3 });

    const value = JsonValue{ .object = obj };
    const result = try value.stringify(allocator);
    defer allocator.free(result);

    // Keys with special chars must be escaped
    try std.testing.expect(std.mem.indexOf(u8, result, "has\\\"quote") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "has\\\\backslash") != null);
}

test "JsonValue rejects numbers outside the f64 range" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.Overflow, JsonValue.parse(allocator, "1e999"));
    try std.testing.expectError(error.Overflow, JsonValue.parse(allocator, "[\"a\",-1e999]"));
}

test "JsonValue writes non-finite floats as null" {
    const allocator = std.testing.allocator;
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |f| {
        const value = JsonValue{ .float = f };
        const direct = try value.stringify(allocator);
        defer allocator.free(direct);
        try std.testing.expectEqualStrings("null", direct);

        const via_std = try std.json.Stringify.valueAlloc(allocator, value, .{});
        defer allocator.free(via_std);
        try std.testing.expectEqualStrings("null", via_std);

        try std.testing.expect((try value.toStdJson(allocator)) == .null);
    }
}

test "jsonValue accepts string slices and literals" {
    try std.testing.expectEqualStrings("x", jsonValue(@as([]const u8, "x")).asString().?);
    try std.testing.expectEqualStrings("literal", jsonValue("literal").asString().?);
}

test "JsonValue null and primitives" {
    try std.testing.expect(JsonValue.null == .null);
    try std.testing.expectEqual(true, (JsonValue{ .bool = true }).asBool().?);
    try std.testing.expectEqual(@as(i64, 123), (JsonValue{ .integer = 123 }).asInteger().?);
}

test "JsonValue round-trips inside a std.json struct" {
    const Call = struct { name: []const u8, input: JsonValue };
    const text = "{\"name\":\"add\",\"input\":{\"terms\":[1,2.5,null,true,\"x\"]}}";
    const parsed = try std.json.parseFromSlice(Call, std.testing.allocator, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(1, parsed.value.input.get("terms").?.at(0).?.asInteger().?);

    const written = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{});
    defer std.testing.allocator.free(written);
    try std.testing.expectEqualStrings(text, written);
}

test "JsonValue rejects numeric overflow without losing nearby finite values or quoted text" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "1e10000", "-1e10000", "[1,{\"value\":1e309}]" }) |input| {
        try std.testing.expectError(error.Overflow, JsonValue.parse(allocator, input));
    }

    var finite = try JsonValue.parse(allocator, "1e308");
    defer finite.deinit(allocator);
    try std.testing.expectEqual(@as(f64, 1e308), finite.float);
    var quoted = try JsonValue.parse(allocator, "\"1e10000\"");
    defer quoted.deinit(allocator);
    try std.testing.expectEqualStrings("1e10000", quoted.string);
}
