const std = @import("std");
const jsonschema = @import("jsonschema");
const Value = std.json.Value;

const Error = error{ OutOfMemory, InvalidSchema };

fn matches(allocator: std.mem.Allocator, schema: Value, value: Value) Error!bool {
    return jsonschema.isValid(allocator, &schema, &value, .{ .max_depth = 128 }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidSchema,
    };
}

/// Reject unsupported and malformed constraints before sending a request.
/// The same validator checks both the schema and the final model output.
pub fn checkSchema(allocator: std.mem.Allocator, schema: Value) Error!void {
    const profile = std.json.parseFromSlice(Value, allocator, @embedFile("schema-profile.json"), .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // Static, tested schema profile.
    };
    defer profile.deinit();
    if (!try matches(allocator, profile.value, schema)) return error.InvalidSchema;
}

pub fn checkOutput(allocator: std.mem.Allocator, schema: Value, value: Value) (Error || error{ValidationError})!void {
    if (!try matches(allocator, schema, value)) return error.ValidationError;
}
