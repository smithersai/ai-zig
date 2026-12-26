const std = @import("std");
const image = @import("provider").image_model;
const shared = @import("provider").shared;
const provider_utils = @import("provider-utils");

const config_mod = @import("google-config.zig");
const options_mod = @import("google-generative-ai-options.zig");
const response_types = @import("google-generative-ai-response.zig");

/// Google Generative AI Image Model
pub const GoogleGenerativeAIImageModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    settings: options_mod.GoogleGenerativeAIImageSettings,
    config: config_mod.GoogleGenerativeAIConfig,

    /// Default maximum images per call
    pub const default_max_images_per_call: u32 = 4;

    /// Create a new Google Generative AI image model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        settings: options_mod.GoogleGenerativeAIImageSettings,
        config: config_mod.GoogleGenerativeAIConfig,
    ) Self {
        return .{
            .allocator = allocator,
            .model_id = model_id,
            .settings = settings,
            .config = config,
        };
    }

    /// Get the model ID
    pub fn getModelId(self: *const Self) []const u8 {
        return self.model_id;
    }

    /// Get the provider name
    pub fn getProvider(self: *const Self) []const u8 {
        return self.config.provider;
    }

    /// Get the maximum images per call
    pub fn getMaxImagesPerCall(
        self: *const Self,
        callback: *const fn (?*anyopaque, ?u32) void,
        ctx: ?*anyopaque,
    ) void {
        const max = self.settings.max_images_per_call orelse default_max_images_per_call;
        callback(ctx, max);
    }

    /// Generate images
    pub fn doGenerate(
        self: *const Self,
        call_options: image.ImageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, image.ImageModelV3.GenerateResult) void,
        callback_context: ?*anyopaque,
    ) void {
        const provider_options: ?options_mod.GoogleGenerativeAIImageProviderOptions = null;
        // Use arena for request processing
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const request_allocator = arena.allocator();

        var warnings = std.ArrayList(shared.SharedV3Warning).empty;

        // Check for unsupported features
        if (call_options.files != null and call_options.files.?.len > 0) {
            callback(callback_context, .{ .failure = error.ImageEditingNotSupported });
            return;
        }

        if (call_options.mask != null) {
            callback(callback_context, .{ .failure = error.ImageEditingNotSupported });
            return;
        }

        if (call_options.size != null) {
            warnings.append(result_allocator, shared.SharedV3Warning.unsupportedFeature("size", "size option not supported, use aspectRatio instead")) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            };
        }

        if (call_options.seed != null) {
            warnings.append(result_allocator, shared.SharedV3Warning.unsupportedFeature("seed", "seed option not supported through this provider")) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            };
        }

        // Build URL
        const url = std.fmt.allocPrint(
            request_allocator,
            "{s}/models/{s}:predict",
            .{ self.config.base_url, self.model_id },
        ) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        // Build request body
        var body = std.json.ObjectMap.empty;

        // Instances
        var instances = std.json.Array.init(request_allocator);
        var instance = std.json.ObjectMap.empty;
        const prompt = call_options.prompt orelse {
            callback(callback_context, .{ .failure = error.MissingPrompt });
            return;
        };
        instance.put(request_allocator, "prompt", .{ .string = prompt }) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };
        instances.append(.{ .object = instance }) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };
        body.put(request_allocator, "instances", .{ .array = instances }) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        // Parameters
        var parameters = std.json.ObjectMap.empty;
        const sample_count = provider_utils.safeCast(i64, call_options.n) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };
        parameters.put(request_allocator, "sampleCount", .{ .integer = sample_count }) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        if (call_options.aspect_ratio) |ar| {
            const ratio = ar.format(request_allocator) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            };
            parameters.put(request_allocator, "aspectRatio", .{ .string = ratio }) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            };
        }

        // Add provider options
        if (provider_options) |opts| {
            if (opts.person_generation) |pg| {
                parameters.put(request_allocator, "personGeneration", .{ .string = pg.toString() }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }
            if (opts.aspect_ratio) |ar| {
                parameters.put(request_allocator, "aspectRatio", .{ .string = ar.toString() }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }
        }

        body.put(request_allocator, "parameters", .{ .object = parameters }) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        const response_body = self.config.postJson(request_allocator, url, .{ .object = body }, call_options.headers, call_options.error_diagnostic) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        // Parse response
        const parsed = response_types.GooglePredictResponse.fromJson(request_allocator, response_body) catch {
            callback(callback_context, .{ .failure = error.InvalidResponse });
            return;
        };
        const response = parsed.value;

        // Extract images from response
        var images_list = std.ArrayList([]const u8).empty;
        if (response.predictions) |predictions| {
            for (predictions) |pred| {
                if (pred.bytesBase64Encoded) |b64| {
                    const b64_copy = result_allocator.dupe(u8, b64) catch |err| {
                        callback(callback_context, .{ .failure = err });
                        return;
                    };
                    images_list.append(result_allocator, b64_copy) catch |err| {
                        callback(callback_context, .{ .failure = err });
                        return;
                    };
                }
            }
        }

        const result = image.ImageModelV3.GenerateSuccess{
            .images = .{ .base64 = images_list.toOwnedSlice(result_allocator) catch &[_][]const u8{} },
            .warnings = warnings.toOwnedSlice(result_allocator) catch &[_]shared.SharedV3Warning{},
            .response = .{
                .timestamp = @import("provider").wallMillis(),
                .model_id = self.model_id,
            },
        };

        callback(callback_context, .{ .success = result });
    }

    /// Convert to ImageModelV3 interface
    pub fn asImageModel(self: *Self) image.ImageModelV3 {
        return image.asImageModel(Self, self);
    }
};

test "GoogleGenerativeAIImageModel init" {
    const allocator = std.testing.allocator;

    var model = GoogleGenerativeAIImageModel.init(
        allocator,
        "imagen-4.0-generate-001",
        .{},
        .{},
    );

    try std.testing.expectEqualStrings("imagen-4.0-generate-001", model.getModelId());
    try std.testing.expectEqualStrings("google.generative-ai", model.getProvider());
    try std.testing.expectEqual(@as(u32, 4), GoogleGenerativeAIImageModel.default_max_images_per_call);
}

test "GoogleGenerativeAIImageModel custom max images" {
    const allocator = std.testing.allocator;

    const model = GoogleGenerativeAIImageModel.init(
        allocator,
        "imagen-4.0-generate-001",
        .{ .max_images_per_call = 8 },
        .{},
    );

    try std.testing.expectEqual(@as(u32, 8), model.settings.max_images_per_call.?);
}
