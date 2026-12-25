const std = @import("std");
const image = @import("provider").image_model;
const shared = @import("provider").shared;
const provider_utils = @import("provider-utils");

const config_mod = @import("google-vertex-config.zig");
const options_mod = @import("google-vertex-options.zig");
const response_types = @import("google-vertex-response.zig");

/// Vertex takes reference images inline, so URL references are rejected.
fn fileToBase64(
    allocator: std.mem.Allocator,
    file: image.ImageModelV3File,
) error{ OutOfMemory, UnsupportedImageUrl }![]const u8 {
    switch (file) {
        .url => return error.UnsupportedImageUrl,
        .file => |inline_file| switch (inline_file.data) {
            .base64 => |data| return data,
            .binary => |data| {
                const encoder = std.base64.standard.Encoder;
                const encoded = try allocator.alloc(u8, encoder.calcSize(data.len));
                return encoder.encode(encoded, data);
            },
        },
    }
}

/// Google Vertex AI Image Model
pub const GoogleVertexImageModel = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    model_id: []const u8,
    config: config_mod.GoogleVertexConfig,

    /// Maximum images per API call
    pub const max_images_per_call: u32 = 4;

    /// Create a new Google Vertex AI image model
    pub fn init(
        allocator: std.mem.Allocator,
        model_id: []const u8,
        config: config_mod.GoogleVertexConfig,
    ) Self {
        return .{
            .allocator = allocator,
            .model_id = model_id,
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
        _ = self;
        callback(ctx, max_images_per_call);
    }

    /// Generate images
    pub fn doGenerate(
        self: *const Self,
        call_options: image.ImageModelV3CallOptions,
        result_allocator: std.mem.Allocator,
        callback: *const fn (?*anyopaque, image.ImageModelV3.GenerateResult) void,
        callback_context: ?*anyopaque,
    ) void {
        const provider_options = options_mod.parseProviderOptions(
            options_mod.GoogleVertexImageProviderOptions,
            call_options.provider_options,
            &options_mod.image_option_names,
        ) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };
        // Use arena for request processing
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const request_allocator = arena.allocator();

        var warnings = std.ArrayList(shared.SharedV3Warning).empty;

        // Check for size option (not supported)
        if (call_options.size != null) {
            warnings.append(request_allocator, shared.SharedV3Warning.unsupportedFeature(
                "size",
                "This model does not support the size option. Use aspect_ratio instead.",
            )) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            };
        }

        if (provider_options) |opts| {
            if (opts.storage_uri != null) {
                warnings.append(request_allocator, .{ .other = .{
                    .message = "Vertex writes images to storage_uri instead of returning them, so the result may contain no images.",
                } }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }
        }

        // Check if this is an edit operation
        const is_edit_mode = call_options.files != null and call_options.files.?.len > 0;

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

        if (is_edit_mode) {
            // Build edit request with reference images
            var instances = std.json.Array.init(request_allocator);
            var instance = std.json.ObjectMap.empty;

            if (call_options.prompt) |prompt| {
                instance.put(request_allocator, "prompt", .{ .string = prompt }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }

            // Build reference images
            var reference_images = std.json.Array.init(request_allocator);
            if (call_options.files) |files| {
                for (files, 0..) |file, i| {
                    var ref = std.json.ObjectMap.empty;
                    ref.put(request_allocator, "referenceType", .{ .string = "REFERENCE_TYPE_RAW" }) catch |err| {
                        callback(callback_context, .{ .failure = err });
                        return;
                    };
                    const ref_id = provider_utils.safeCast(i64, i + 1) catch |err| {
                        callback(callback_context, .{ .failure = err });
                        return;
                    };
                    ref.put(request_allocator, "referenceId", .{ .integer = ref_id }) catch |err| {
                        callback(callback_context, .{ .failure = err });
                        return;
                    };

                    // Add reference image data
                    var ref_image = std.json.ObjectMap.empty;
                    const file_data = fileToBase64(request_allocator, file) catch |err| {
                        callback(callback_context, .{ .failure = err });
                        return;
                    };
                    ref_image.put(request_allocator, "bytesBase64Encoded", .{ .string = file_data }) catch |err| {
                        callback(callback_context, .{ .failure = err });
                        return;
                    };
                    ref.put(request_allocator, "referenceImage", .{ .object = ref_image }) catch |err| {
                        callback(callback_context, .{ .failure = err });
                        return;
                    };

                    reference_images.append(.{ .object = ref }) catch |err| {
                        callback(callback_context, .{ .failure = err });
                        return;
                    };
                }
            }

            // Add mask if provided
            if (call_options.mask) |mask| {
                var ref = std.json.ObjectMap.empty;
                ref.put(request_allocator, "referenceType", .{ .string = "REFERENCE_TYPE_MASK" }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };

                const files_len = if (call_options.files) |f| f.len else 0;
                const mask_ref_id = provider_utils.safeCast(i64, files_len + 1) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
                ref.put(request_allocator, "referenceId", .{ .integer = mask_ref_id }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };

                var ref_image = std.json.ObjectMap.empty;
                const mask_data = fileToBase64(request_allocator, mask) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
                ref_image.put(request_allocator, "bytesBase64Encoded", .{ .string = mask_data }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
                ref.put(request_allocator, "referenceImage", .{ .object = ref_image }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };

                // Add mask config
                var mask_config = std.json.ObjectMap.empty;
                if (provider_options) |opts| {
                    if (opts.edit) |edit| {
                        if (edit.mask_mode) |mm| {
                            mask_config.put(request_allocator, "maskMode", .{ .string = mm.toString() }) catch |err| {
                                callback(callback_context, .{ .failure = err });
                                return;
                            };
                        }
                        if (edit.mask_dilation) |md| {
                            mask_config.put(request_allocator, "dilation", .{ .float = md }) catch |err| {
                                callback(callback_context, .{ .failure = err });
                                return;
                            };
                        }
                    }
                }
                if (!mask_config.contains("maskMode")) {
                    mask_config.put(request_allocator, "maskMode", .{ .string = "MASK_MODE_USER_PROVIDED" }) catch |err| {
                        callback(callback_context, .{ .failure = err });
                        return;
                    };
                }
                ref.put(request_allocator, "maskImageConfig", .{ .object = mask_config }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };

                reference_images.append(.{ .object = ref }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }

            instance.put(request_allocator, "referenceImages", .{ .array = reference_images }) catch |err| {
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
        } else {
            // Standard generation request
            var instances = std.json.Array.init(request_allocator);
            var instance = std.json.ObjectMap.empty;
            if (call_options.prompt) |prompt| {
                instance.put(request_allocator, "prompt", .{ .string = prompt }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }
            instances.append(.{ .object = instance }) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            };
            body.put(request_allocator, "instances", .{ .array = instances }) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            };
        }

        // Build parameters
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

        if (call_options.seed) |seed| {
            parameters.put(request_allocator, "seed", .{ .integer = seed }) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            };
        }

        // Add provider options
        if (provider_options) |opts| {
            if (opts.negative_prompt) |np| {
                parameters.put(request_allocator, "negativePrompt", .{ .string = np }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }
            if (opts.person_generation) |pg| {
                parameters.put(request_allocator, "personGeneration", .{ .string = pg.toString() }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }
            if (opts.safety_setting) |ss| {
                parameters.put(request_allocator, "safetySetting", .{ .string = ss.toString() }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }
            if (opts.add_watermark) |aw| {
                parameters.put(request_allocator, "addWatermark", .{ .bool = aw }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }
            if (opts.storage_uri) |su| {
                parameters.put(request_allocator, "storageUri", .{ .string = su }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }
            if (opts.sample_image_size) |sis| {
                parameters.put(request_allocator, "sampleImageSize", .{ .string = sis.toString() }) catch |err| {
                    callback(callback_context, .{ .failure = err });
                    return;
                };
            }
            if (is_edit_mode) {
                if (opts.edit) |edit| {
                    if (edit.mode) |mode| {
                        parameters.put(request_allocator, "editMode", .{ .string = mode.toString() }) catch |err| {
                            callback(callback_context, .{ .failure = err });
                            return;
                        };
                    }
                    if (edit.base_steps) |bs| {
                        var edit_config = std.json.ObjectMap.empty;
                        const bs_val = provider_utils.safeCast(i64, bs) catch |err| {
                            callback(callback_context, .{ .failure = err });
                            return;
                        };
                        edit_config.put(request_allocator, "baseSteps", .{ .integer = bs_val }) catch |err| {
                            callback(callback_context, .{ .failure = err });
                            return;
                        };
                        parameters.put(request_allocator, "editConfig", .{ .object = edit_config }) catch |err| {
                            callback(callback_context, .{ .failure = err });
                            return;
                        };
                    }
                }
            }
        }

        body.put(request_allocator, "parameters", .{ .object = parameters }) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        // Get headers
        const headers = self.config.requestHeaders(request_allocator, call_options.headers) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        // Serialize request body
        var body_buffer: std.Io.Writer.Allocating = .init(request_allocator);
        std.json.Stringify.value(std.json.Value{ .object = body }, .{}, &body_buffer.writer) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        // Get HTTP client
        const http_client = self.config.http_client orelse {
            callback(callback_context, .{ .failure = error.NoHttpClient });
            return;
        };

        // Convert headers to slice
        var header_list = std.ArrayList(provider_utils.HttpHeader).empty;
        var header_iter = headers.iterator();
        while (header_iter.next()) |entry| {
            header_list.append(request_allocator, .{
                .name = entry.key_ptr.*,
                .value = entry.value_ptr.*,
            }) catch |err| {
                callback(callback_context, .{ .failure = err });
                return;
            };
        }

        // Create context for callback
        const ResponseContext = struct {
            response_body: ?[]const u8 = null,
            failed: bool = false,
        };
        var response_ctx = ResponseContext{};

        // Make HTTP request
        http_client.request(
            .{
                .method = .POST,
                .url = url,
                .headers = header_list.items,
                .body = body_buffer.written(),
            },
            request_allocator,
            struct {
                fn onResponse(ctx: ?*anyopaque, response: provider_utils.HttpResponse) void {
                    const rctx: *ResponseContext = @ptrCast(@alignCast(ctx.?));
                    rctx.failed = !response.isSuccess();
                    rctx.response_body = response.body;
                }
            }.onResponse,
            struct {
                fn onError(ctx: ?*anyopaque, _: provider_utils.HttpError) void {
                    const rctx: *ResponseContext = @ptrCast(@alignCast(ctx.?));
                    rctx.failed = true;
                }
            }.onError,
            &response_ctx,
        );

        // Check for errors
        if (response_ctx.failed) {
            callback(callback_context, .{ .failure = error.HttpRequestFailed });
            return;
        }

        const response_body = response_ctx.response_body orelse {
            callback(callback_context, .{ .failure = error.NoResponse });
            return;
        };

        // Parse response
        const parsed = response_types.VertexPredictImageResponse.fromJson(request_allocator, response_body) catch {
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

        // The caller keeps the result after the request arena is freed.
        const result_warnings = result_allocator.dupe(shared.SharedV3Warning, warnings.items) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        const result_model_id = result_allocator.dupe(u8, self.model_id) catch |err| {
            callback(callback_context, .{ .failure = err });
            return;
        };

        const result = image.ImageModelV3.GenerateSuccess{
            .images = .{ .base64 = images_list.toOwnedSlice(result_allocator) catch &[_][]const u8{} },
            .warnings = result_warnings,
            .response = .{
                .timestamp = @import("provider").wallMillis(),
                .model_id = result_model_id,
            },
        };

        callback(callback_context, .{ .success = result });
    }

    /// Convert to ImageModelV3 interface
    pub fn asImageModel(self: *Self) image.ImageModelV3 {
        return image.asImageModel(Self, self);
    }
};

test "GoogleVertexImageModel init" {
    const allocator = std.testing.allocator;

    var model = GoogleVertexImageModel.init(
        allocator,
        "imagen-3.0-generate-001",
        .{ .base_url = "https://us-central1-aiplatform.googleapis.com" },
    );

    try std.testing.expectEqualStrings("imagen-3.0-generate-001", model.getModelId());
    var limit: ?u32 = null;
    model.getMaxImagesPerCall(struct {
        fn capture(ctx: ?*anyopaque, value: ?u32) void {
            const result: *?u32 = @ptrCast(@alignCast(ctx.?));
            result.* = value;
        }
    }.capture, &limit);
    try std.testing.expectEqual(@as(?u32, 4), limit);
}
