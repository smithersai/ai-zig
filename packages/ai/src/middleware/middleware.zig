const std = @import("std");
const provider_types = @import("provider");
const generate_text = @import("../generate-text/generate-text.zig");

const LanguageModelV3 = provider_types.LanguageModelV3;
const CallSettings = generate_text.CallSettings;

/// Middleware function type for transforming requests
pub const RequestMiddleware = *const fn (
    request: *MiddlewareRequest,
    context: *MiddlewareContext,
) anyerror!void;

/// Middleware function type for transforming responses
pub const ResponseMiddleware = *const fn (
    response: *MiddlewareResponse,
    context: *MiddlewareContext,
) anyerror!void;

/// Request data passed through middleware
pub const MiddlewareRequest = struct {
    /// The prompt/messages
    prompt: ?[]const u8 = null,

    /// Call settings
    settings: CallSettings = .{},

    /// Headers to send
    headers: ?std.StringHashMap([]const u8) = null,

    /// Provider-specific options
    provider_options: ?std.json.Value = null,

    /// Custom metadata
    metadata: ?std.StringHashMap([]const u8) = null,
};

/// Response data passed through middleware
pub const MiddlewareResponse = struct {
    /// Generated text
    text: ?[]const u8 = null,

    /// Usage information
    usage: ?generate_text.LanguageModelUsage = null,

    /// Finish reason
    finish_reason: ?generate_text.FinishReason = null,

    /// Response headers
    headers: ?std.StringHashMap([]const u8) = null,

    /// Custom metadata
    metadata: ?std.StringHashMap([]const u8) = null,
};

/// Context passed through middleware chain
pub const MiddlewareContext = struct {
    /// Allocator for middleware operations
    allocator: std.mem.Allocator,

    /// The underlying model
    model: ?*LanguageModelV3 = null,

    /// Whether the request was cancelled
    cancelled: bool = false,

    /// Optional defaults copied into unset request settings. Stop sequences are borrowed.
    default_settings: ?DefaultSettingsMiddleware = null,

    /// Borrowed state. Share a limiter across sequential requests to share their quota.
    rate_limiter: ?*RateLimitMiddleware = null,

    /// Custom data storage
    data: std.StringHashMap(*anyopaque),

    pub fn init(allocator: std.mem.Allocator) MiddlewareContext {
        return .{
            .allocator = allocator,
            .data = std.StringHashMap(*anyopaque).init(allocator),
        };
    }

    pub fn deinit(self: *MiddlewareContext) void {
        self.data.deinit();
    }

    /// Store custom data
    pub fn set(self: *MiddlewareContext, key: []const u8, value: *anyopaque) !void {
        try self.data.put(key, value);
    }

    /// Retrieve custom data
    pub fn get(self: *MiddlewareContext, key: []const u8) ?*anyopaque {
        return self.data.get(key);
    }
};

/// Middleware chain for processing requests/responses
pub const MiddlewareChain = struct {
    allocator: std.mem.Allocator,
    request_middleware: std.ArrayList(RequestMiddleware),
    response_middleware: std.ArrayList(ResponseMiddleware),

    pub fn init(allocator: std.mem.Allocator) MiddlewareChain {
        return .{
            .allocator = allocator,
            .request_middleware = std.ArrayList(RequestMiddleware).empty,
            .response_middleware = std.ArrayList(ResponseMiddleware).empty,
        };
    }

    pub fn deinit(self: *MiddlewareChain) void {
        self.request_middleware.deinit(self.allocator);
        self.response_middleware.deinit(self.allocator);
    }

    /// Add request middleware
    pub fn useRequest(self: *MiddlewareChain, middleware: RequestMiddleware) !void {
        try self.request_middleware.append(self.allocator, middleware);
    }

    /// Add response middleware
    pub fn useResponse(self: *MiddlewareChain, middleware: ResponseMiddleware) !void {
        try self.response_middleware.append(self.allocator, middleware);
    }

    /// Process request through all middleware
    pub fn processRequest(
        self: *MiddlewareChain,
        request: *MiddlewareRequest,
        context: *MiddlewareContext,
    ) !void {
        for (self.request_middleware.items) |middleware| {
            try middleware(request, context);
            if (context.cancelled) break;
        }
    }

    /// Process response through all middleware (in reverse order)
    pub fn processResponse(
        self: *MiddlewareChain,
        response: *MiddlewareResponse,
        context: *MiddlewareContext,
    ) !void {
        var i = self.response_middleware.items.len;
        while (i > 0) {
            i -= 1;
            try self.response_middleware.items[i](response, context);
        }
    }
};

/// Default settings middleware - applies default values to requests
pub const DefaultSettingsMiddleware = struct {
    defaults: CallSettings,

    pub fn process(request: *MiddlewareRequest, context: *MiddlewareContext) anyerror!void {
        const config = context.default_settings orelse return;
        inline for (@typeInfo(CallSettings).@"struct".field_names) |name| {
            if (@field(request.settings, name) == null) {
                @field(request.settings, name) = @field(config.defaults, name);
            }
        }
    }
};

/// Logging middleware context - stores the log function
pub const LoggingMiddlewareContext = struct {
    log_fn: *const fn ([]const u8) void,

    const key = "logging_middleware_context";

    pub fn init(log_fn: *const fn ([]const u8) void) LoggingMiddlewareContext {
        return .{ .log_fn = log_fn };
    }

    pub fn store(self: *LoggingMiddlewareContext, context: *MiddlewareContext) !void {
        try context.set(key, @ptrCast(self));
    }

    pub fn retrieve(context: *MiddlewareContext) ?*LoggingMiddlewareContext {
        if (context.get(key)) |ptr| {
            return @ptrCast(@alignCast(ptr));
        }
        return null;
    }
};

/// Logging middleware - logs requests and responses
/// Note: You must store a LoggingMiddlewareContext in the MiddlewareContext before using these middleware functions
pub fn createLoggingMiddleware() struct { request: RequestMiddleware, response: ResponseMiddleware } {
    const RequestLogger = struct {
        fn process(request: *MiddlewareRequest, context: *MiddlewareContext) anyerror!void {
            if (LoggingMiddlewareContext.retrieve(context)) |ctx| {
                if (request.prompt) |p| {
                    ctx.log_fn(p);
                }
            }
        }
    };

    const ResponseLogger = struct {
        fn process(response: *MiddlewareResponse, context: *MiddlewareContext) anyerror!void {
            if (LoggingMiddlewareContext.retrieve(context)) |ctx| {
                if (response.text) |t| {
                    ctx.log_fn(t);
                }
            }
        }
    };

    return .{
        .request = RequestLogger.process,
        .response = ResponseLogger.process,
    };
}

/// Fixed one-minute windows. Use one instance per quota and serialize access.
pub const RateLimitMiddleware = struct {
    requests_per_minute: u32,
    /// Monotonic milliseconds at the first accepted request of the current window.
    last_request_time: i64 = 0,
    request_count: u32 = 0,

    pub fn process(_: *MiddlewareRequest, context: *MiddlewareContext) anyerror!void {
        const limiter = context.rate_limiter orelse return;
        if (context.cancelled) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        try limiter.consume(@intCast(std.Io.Clock.awake.now(io).toMilliseconds()));
    }

    fn consume(self: *RateLimitMiddleware, now_ms: i64) error{RateLimitExceeded}!void {
        if (self.requests_per_minute == 0) return error.RateLimitExceeded;
        if (self.request_count == 0 or now_ms -| self.last_request_time >= std.time.ms_per_min) {
            self.last_request_time = now_ms;
            self.request_count = 0;
        }
        if (self.request_count >= self.requests_per_minute) return error.RateLimitExceeded;
        self.request_count += 1;
    }
};

/// Retry middleware configuration
pub const RetryConfig = struct {
    max_retries: u32 = 3,
    initial_delay_ms: u64 = 1000,
    max_delay_ms: u64 = 30000,
    backoff_multiplier: f64 = 2.0,
};

/// Caching middleware configuration
pub const CacheConfig = struct {
    max_entries: usize = 1000,
    ttl_seconds: u64 = 3600,
};

test "MiddlewareChain init and deinit" {
    const allocator = std.testing.allocator;
    var chain = MiddlewareChain.init(allocator);
    defer chain.deinit();

    try std.testing.expectEqual(@as(usize, 0), chain.request_middleware.items.len);
}

test "MiddlewareContext init and deinit" {
    const allocator = std.testing.allocator;
    var context = MiddlewareContext.init(allocator);
    defer context.deinit();

    try std.testing.expect(!context.cancelled);
}

test "MiddlewareChain add middleware" {
    const allocator = std.testing.allocator;
    var chain = MiddlewareChain.init(allocator);
    defer chain.deinit();

    const testMiddleware = struct {
        fn process(_: *MiddlewareRequest, _: *MiddlewareContext) anyerror!void {}
    }.process;

    try chain.useRequest(testMiddleware);
    try std.testing.expectEqual(@as(usize, 1), chain.request_middleware.items.len);
}

test "request middleware fills absent settings and preserves explicit zeroes and empty slices" {
    var context = MiddlewareContext.init(std.testing.allocator);
    defer context.deinit();
    const defaults = CallSettings{
        .max_output_tokens = 128,
        .temperature = 0.75,
        .top_p = 0.8,
        .top_k = 4,
        .presence_penalty = -0.2,
        .frequency_penalty = 0.1,
        .stop_sequences = &.{"STOP"},
        .seed = 42,
    };
    context.default_settings = .{ .defaults = defaults };
    var request = MiddlewareRequest{};
    try DefaultSettingsMiddleware.process(&request, &context);
    try std.testing.expectEqualDeep(defaults, request.settings);

    request.settings = .{ .temperature = 0, .stop_sequences = &.{}, .seed = 0 };
    try DefaultSettingsMiddleware.process(&request, &context);
    try std.testing.expectEqual(0, request.settings.temperature.?);
    try std.testing.expectEqual(0, request.settings.seed.?);
    try std.testing.expectEqual(0, request.settings.stop_sequences.?.len);
    try std.testing.expectEqual(128, request.settings.max_output_tokens.?);
}

test "request middleware rejects excess calls without moving the window" {
    var limiter = RateLimitMiddleware{ .requests_per_minute = 2 };
    try limiter.consume(0);
    try limiter.consume(59_998);
    try std.testing.expectError(error.RateLimitExceeded, limiter.consume(59_999));
    try std.testing.expectEqual(2, limiter.request_count);
    try std.testing.expectEqual(0, limiter.last_request_time);
    try limiter.consume(60_000);
    try std.testing.expectEqual(1, limiter.request_count);
    try std.testing.expectEqual(60_000, limiter.last_request_time);
    try limiter.consume(60_000);
    try std.testing.expectError(error.RateLimitExceeded, limiter.consume(60_000));
}

test "request middleware preserves unconfigured behavior and stops the chain on rejection" {
    var context = MiddlewareContext.init(std.testing.allocator);
    defer context.deinit();
    var chain = MiddlewareChain.init(std.testing.allocator);
    defer chain.deinit();
    try chain.useRequest(RateLimitMiddleware.process);
    try chain.useRequest(DefaultSettingsMiddleware.process);
    var request = MiddlewareRequest{};
    try chain.processRequest(&request, &context);
    try std.testing.expectEqualDeep(CallSettings{}, request.settings);

    var limiter = RateLimitMiddleware{ .requests_per_minute = 0 };
    context.rate_limiter = &limiter;
    context.default_settings = .{ .defaults = .{ .top_k = 5 } };
    try std.testing.expectError(error.RateLimitExceeded, chain.processRequest(&request, &context));
    try std.testing.expect(!context.cancelled);
    try std.testing.expectEqual(null, request.settings.top_k);
    try std.testing.expectEqual(0, limiter.request_count);

    limiter.requests_per_minute = 1;
    context.cancelled = true;
    try chain.processRequest(&request, &context);
    try std.testing.expectEqual(0, limiter.request_count);
    context.cancelled = false;
    try chain.processRequest(&request, &context);
    try std.testing.expectEqual(1, limiter.request_count);
    try std.testing.expectEqual(5, request.settings.top_k.?);
}
