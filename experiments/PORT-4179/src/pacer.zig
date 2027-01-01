//! Decides when pending text must be committed to synthesis.
//!
//! Committing late gives the voice model more context, committing early avoids
//! silence. The pacer waits until buffered speech runs low, then commits.
const std = @import("std");

pub const Pacer = struct {
    /// Commit an unfinished phrase once less speech than this is left.
    lead_ms: u64 = 700,
    min_words: usize = 4,

    /// Rough speech length used for text whose audio has not arrived yet.
    pub const ms_per_word = 300;

    /// `pending` must end at a word boundary.
    pub fn shouldCommit(self: Pacer, pending: []const u8, runway_ms: u64) bool {
        const text = std.mem.trimEnd(u8, pending, &std.ascii.whitespace);
        if (text.len == 0) return false;
        if (endsSentence(text)) return true;
        const words = wordCount(text);
        if (std.mem.indexOfScalar(u8, ",;:", text[text.len - 1]) != null)
            return words >= 2 and runway_ms < 2 * self.lead_ms;
        return words >= self.min_words and runway_ms < self.lead_ms;
    }
};

pub fn endsSentence(text: []const u8) bool {
    const last = text[text.len - 1];
    if (last == '!' or last == '?') return true;
    if (last != '.') return false;
    // "Dr." and "St." do not end a sentence.
    const start = if (std.mem.lastIndexOfAny(u8, text, &std.ascii.whitespace)) |i| i + 1 else 0;
    const word = text[start .. text.len - 1];
    return !(word.len > 0 and word.len <= 2 and std.ascii.isUpper(word[0]));
}

pub fn wordCount(text: []const u8) usize {
    var it = std.mem.tokenizeAny(u8, text, &std.ascii.whitespace);
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

test "pacer commits early only when speech runs low" {
    const p: Pacer = .{};
    const phrase = "the harbor opened before ";
    try std.testing.expect(p.shouldCommit(phrase, 0));
    try std.testing.expect(!p.shouldCommit(phrase, 5000));
    try std.testing.expect(p.shouldCommit("It opened. ", 5000));
    try std.testing.expect(!p.shouldCommit("Ask Dr. ", 0));
    try std.testing.expect(!p.shouldCommit("  ", 0));
}
