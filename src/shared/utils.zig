const std = @import("std");

/// Return a short preview of text for logging (first ~60 chars).
pub fn textPreview(text: []const u8) []const u8 {
    return if (text.len <= 60) text else text[0..60];
}

/// Trim buffer to keep only the last `keep_bytes`, aligned to sample boundary (2-byte).
pub fn trimBuffer(buf: *std.ArrayListUnmanaged(u8), keep_bytes: usize) void {
    if (buf.items.len <= keep_bytes) return;
    const trim = (buf.items.len - keep_bytes) & ~@as(usize, 1);
    if (trim == 0) return;
    const remaining = buf.items.len - trim;
    std.mem.copyForwards(u8, buf.items[0..remaining], buf.items[trim..]);
    buf.items.len = remaining;
}

/// Convert S16_LE PCM bytes to float samples normalized to [-1, 1].
pub fn pcmToFloat(allocator: std.mem.Allocator, pcm_bytes: []const u8) ![]f32 {
    const n_samples = pcm_bytes.len / 2;
    const result = try allocator.alloc(f32, n_samples);
    errdefer allocator.free(result);

    for (result, 0..) |*sample, i| {
        const offset = i * 2;
        if (offset + 2 > pcm_bytes.len) break;
        const raw = std.mem.readInt(i16, pcm_bytes[offset..][0..2], .little);
        sample.* = @as(f32, @floatFromInt(raw)) / 32768.0;
    }

    return result;
}

/// Check if a token's text is blank or punctuation-only (and short).
/// Used to skip leading junk tokens in the decoder output.
pub fn isBlankOrPunct(text: []const u8) bool {
    if (text.len > 1) return false;
    for (text) |ch| {
        switch (ch) {
            ' ', '!', '.', ',' => {},
            else => return false,
        }
    }
    return true;
}

/// A word with its audio frame position from cross-attention analysis.
/// frame is in encoder frame units (50fps = 20ms/frame).
pub const TimedWord = struct {
    text_start: usize, // byte offset into result text (first char of word, after space)
    text_end: usize, // byte offset one past last char of word
    frame: usize, // audio frame (relative to PCM buffer start)
};

/// Parse a WAV file header from raw bytes. Returns metadata needed to extract samples.
/// Validates RIFF/WAVE structure, PCM format (audio_format=1), and 16-bit samples.
pub const WavHeader = struct {
    channels: u16,
    data_start: usize,
    data_size: u32,
};

pub fn parseWavHeader(data: []const u8) !WavHeader {
    if (data.len < 44) return error.InvalidWavFile;
    if (!std.mem.eql(u8, data[0..4], "RIFF")) return error.InvalidWavFile;
    if (!std.mem.eql(u8, data[8..12], "WAVE")) return error.InvalidWavFile;

    var pos: usize = 12;
    var channels: u16 = 0;
    var bits_per_sample: u16 = 0;
    var data_start: usize = 0;
    var data_size: u32 = 0;
    var found_fmt = false;
    var found_data = false;

    while (pos + 8 <= data.len and !found_data) {
        const chunk_id = data[pos..][0..4];
        const chunk_size = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little);
        pos += 8;

        if (std.mem.eql(u8, chunk_id, "fmt ")) {
            if (pos + 16 > data.len) return error.InvalidWavFile;
            const audio_format = std.mem.readInt(u16, data[pos..][0..2], .little);
            if (audio_format != 1) return error.UnsupportedWavFormat;
            channels = std.mem.readInt(u16, data[pos + 2 ..][0..2], .little);
            bits_per_sample = std.mem.readInt(u16, data[pos + 14 ..][0..2], .little);
            found_fmt = true;
            pos += chunk_size;
        } else if (std.mem.eql(u8, chunk_id, "data")) {
            data_start = pos;
            data_size = chunk_size;
            found_data = true;
        } else {
            pos += chunk_size;
        }
    }

    if (!found_fmt or !found_data) return error.InvalidWavFile;
    if (bits_per_sample != 16 or channels == 0) return error.UnsupportedWavFormat;

    return .{
        .channels = channels,
        .data_start = data_start,
        .data_size = data_size,
    };
}

/// Extract float samples from WAV data using a parsed header.
/// Reads the first channel only (mono downmix for stereo).
pub fn wavToFloat(allocator: std.mem.Allocator, data: []const u8, header: WavHeader) ![]f32 {
    const bytes_per_sample = header.channels * 2; // 16-bit
    const n_samples = header.data_size / bytes_per_sample;
    const result = try allocator.alloc(f32, n_samples);
    errdefer allocator.free(result);

    const pcm_data = data[header.data_start..];
    for (result, 0..) |*sample, idx| {
        const byte_offset = idx * bytes_per_sample;
        if (byte_offset + 2 > pcm_data.len) break;
        const raw = std.mem.readInt(i16, pcm_data[byte_offset..][0..2], .little);
        sample.* = @as(f32, @floatFromInt(raw)) / 32768.0;
    }

    return result;
}

/// Compute RMS (root mean square) for a single channel from interleaved S16_LE PCM.
/// Returns a normalized value in [0, 1].
pub fn channelRms(pcm_bytes: []const u8, num_channels: u16, channel: u16) f64 {
    if (num_channels == 0) return 0;
    const bytes_per_sample: usize = 2; // S16_LE
    const frame_size = @as(usize, num_channels) * bytes_per_sample;
    const n_frames = pcm_bytes.len / frame_size;
    if (n_frames == 0) return 0;

    var sum_sq: f64 = 0;
    for (0..n_frames) |i| {
        const offset = i * frame_size + @as(usize, channel) * bytes_per_sample;
        if (offset + 2 > pcm_bytes.len) break;
        const raw = std.mem.readInt(i16, pcm_bytes[offset..][0..2], .little);
        const norm: f64 = @as(f64, @floatFromInt(raw)) / 32768.0;
        sum_sq += norm * norm;
    }
    return @sqrt(sum_sq / @as(f64, @floatFromInt(n_frames)));
}

/// Convert RMS to decibels. Returns -100 for silence.
pub fn rmsToDb(rms: f64) f64 {
    if (rms < 1e-10) return -100;
    return 20.0 * @log10(rms);
}

/// Write a RIFF/WAVE file (16kHz mono S16_LE PCM).
/// Inverse of parseWavHeader(). Takes any writer for testability.
pub fn writeWav(writer: anytype, pcm_bytes: []const u8) !void {
    return writeWavChannels(writer, pcm_bytes, 1);
}

/// Write a 16 kHz 16-bit PCM WAV with the given channel count. Meeting
/// sessions are stereo -- near end left, far end right -- and everything else
/// is mono.
pub fn writeWavChannels(writer: anytype, pcm_bytes: []const u8, channels: u16) !void {
    try writeWavHeader(writer, @intCast(pcm_bytes.len), channels);
    try writer.writeAll(pcm_bytes);
}

/// Just the 44-byte header, for a file written as it is captured rather than
/// all at once. A session's length is not known when it starts, so the header
/// goes down with a placeholder size and is rewritten on close.
pub fn writeWavHeader(writer: anytype, data_size: u32, channels: u16) !void {
    const block_align: u16 = channels * 2;
    const byte_rate: u32 = 16000 * @as(u32, block_align);

    try writer.writeAll("RIFF");
    try writer.writeInt(u32, 36 +| data_size, .little);
    try writer.writeAll("WAVE");

    try writer.writeAll("fmt ");
    try writer.writeInt(u32, 16, .little);
    try writer.writeInt(u16, 1, .little); // PCM
    try writer.writeInt(u16, channels, .little);
    try writer.writeInt(u32, 16000, .little);
    try writer.writeInt(u32, byte_rate, .little);
    try writer.writeInt(u16, block_align, .little);
    try writer.writeInt(u16, 16, .little); // bits per sample

    try writer.writeAll("data");
    try writer.writeInt(u32, data_size, .little);
}

/// The size of the header `writeWavHeader` produces, and so where the audio
/// starts in a file it wrote.
pub const wav_header_bytes: u64 = 44;

/// Write `text` with the five characters that change the meaning of markup
/// replaced by their entities.
///
/// Everything the console puts on a page comes from somewhere capsper does not
/// control: a PipeWire node name is whatever the device declared, a path is
/// whatever the settings say, and a setting is whatever was last saved. None
/// of it is trusted to be inert, so all of it goes through here.
pub fn writeHtml(w: anytype, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&#39;"),
        else => try w.writeByte(c),
    };
}

// ============================================================
// Tests
// ============================================================

/// A fraction of the volume slider's travel as a gain on the signal.
///
/// Desktop sliders are cubic, so 40% of the way along is 6.4% of the
/// amplitude, and a setting that reads like the slider has to be cubed before
/// it reaches anything that multiplies samples. Clamped to [0, 1]: this only
/// ever turns something down.
pub fn sliderToGain(fraction: f32) f32 {
    const f = std.math.clamp(fraction, 0, 1);
    return f * f * f;
}

pub const Recase = enum { pending, done };

/// Undo the capital a decoder reset puts on the next word.
///
/// A reset sets the last token to BLANK, which is what the prednet sees at
/// the start of an utterance. So the model capitalises the next word as if
/// it starts a sentence: "the Nvidia um Model um". `start` is the length of
/// `text` at the reset. The first letter after it goes to lower case unless
/// the reset was at the start of the text or after `.`, `?` or `!`, or the
/// word is "I", "I'm" and so on, or an acronym.
///
/// Returns `.pending` while no letter has arrived after `start` yet, so the
/// caller asks again after the next token. A proper noun after a reset loses
/// its capital: the model's case there is not reliable, either way.
pub fn decapitalizeAfterReset(text: []u8, start: usize) Recase {
    var i = start;
    while (i < text.len and text[i] == ' ') i += 1;
    if (i == text.len) return .pending;

    const c = text[i];
    if (!std.ascii.isUpper(c)) return .done;

    var j = @min(start, text.len);
    while (j > 0 and text[j - 1] == ' ') j -= 1;
    if (j == 0) return .done;
    switch (text[j - 1]) {
        '.', '?', '!' => return .done,
        else => {},
    }

    const next: ?u8 = if (i + 1 < text.len) text[i + 1] else null;
    if (c == 'I' and (next == null or !std.ascii.isLower(next.?))) return .done;
    if (next != null and std.ascii.isUpper(next.?)) return .done;

    text[i] = std.ascii.toLower(c);
    return .done;
}

test "textPreview: short text unchanged" {
    try std.testing.expectEqualStrings("hello", textPreview("hello"));
}

test "textPreview: exactly 60 chars unchanged" {
    const s = "a" ** 60;
    try std.testing.expectEqual(@as(usize, 60), textPreview(s).len);
}

test "textPreview: long text truncated to 60" {
    const s = "a" ** 100;
    try std.testing.expectEqual(@as(usize, 60), textPreview(s).len);
}

test "textPreview: empty string" {
    try std.testing.expectEqualStrings("", textPreview(""));
}

test "trimBuffer: smaller than keep is no-op" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayListUnmanaged(u8){};
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, &[_]u8{ 1, 2, 3, 4 });
    trimBuffer(&buf, 10);
    try std.testing.expectEqual(@as(usize, 4), buf.items.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4 }, buf.items);
}

test "trimBuffer: trims to keep_bytes" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayListUnmanaged(u8){};
    defer buf.deinit(allocator);
    // 10 bytes, keep 4
    try buf.appendSlice(allocator, &[_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 });
    trimBuffer(&buf, 4);
    try std.testing.expectEqual(@as(usize, 4), buf.items.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 6, 7, 8, 9 }, buf.items);
}

test "trimBuffer: aligns to 2-byte sample boundary" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayListUnmanaged(u8){};
    defer buf.deinit(allocator);
    // 7 bytes, keep 4 → trim=3, but aligned to even → trim=2, remaining=5
    try buf.appendSlice(allocator, &[_]u8{ 0, 1, 2, 3, 4, 5, 6 });
    trimBuffer(&buf, 4);
    try std.testing.expectEqual(@as(usize, 5), buf.items.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 2, 3, 4, 5, 6 }, buf.items);
}

test "trimBuffer: equal to keep is no-op" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayListUnmanaged(u8){};
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, &[_]u8{ 1, 2, 3, 4 });
    trimBuffer(&buf, 4);
    try std.testing.expectEqual(@as(usize, 4), buf.items.len);
}

test "pcmToFloat: silence (zeros)" {
    const allocator = std.testing.allocator;
    const pcm = [_]u8{ 0, 0, 0, 0 }; // two zero samples
    const result = try pcmToFloat(allocator, &pcm);
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), result[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), result[1], 1e-6);
}

test "pcmToFloat: max positive" {
    const allocator = std.testing.allocator;
    // 32767 in little-endian = 0xFF, 0x7F
    const pcm = [_]u8{ 0xFF, 0x7F };
    const result = try pcmToFloat(allocator, &pcm);
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectApproxEqAbs(@as(f32, 32767.0 / 32768.0), result[0], 1e-6);
}

test "pcmToFloat: max negative" {
    const allocator = std.testing.allocator;
    // -32768 in little-endian = 0x00, 0x80
    const pcm = [_]u8{ 0x00, 0x80 };
    const result = try pcmToFloat(allocator, &pcm);
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), result[0], 1e-6);
}

test "pcmToFloat: known value" {
    const allocator = std.testing.allocator;
    // 16384 in little-endian = 0x00, 0x40
    const pcm = [_]u8{ 0x00, 0x40 };
    const result = try pcmToFloat(allocator, &pcm);
    defer allocator.free(result);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), result[0], 1e-4);
}

test "pcmToFloat: empty input" {
    const allocator = std.testing.allocator;
    const result = try pcmToFloat(allocator, &[_]u8{});
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 0), result.len);
}

test "pcmToFloat: odd byte count truncates" {
    const allocator = std.testing.allocator;
    // 3 bytes → only 1 complete sample
    const pcm = [_]u8{ 0, 0, 0xFF };
    const result = try pcmToFloat(allocator, &pcm);
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), result[0], 1e-6);
}

// --- isBlankOrPunct tests ---

test "isBlankOrPunct: space" {
    try std.testing.expect(isBlankOrPunct(" "));
}

test "isBlankOrPunct: comma" {
    try std.testing.expect(isBlankOrPunct(","));
}

test "isBlankOrPunct: period" {
    try std.testing.expect(isBlankOrPunct("."));
}

test "isBlankOrPunct: empty string" {
    try std.testing.expect(isBlankOrPunct(""));
}

test "isBlankOrPunct: actual word" {
    try std.testing.expect(!isBlankOrPunct("hello"));
}

test "isBlankOrPunct: two-char punct rejected (len > 1)" {
    try std.testing.expect(!isBlankOrPunct(".."));
}

test "isBlankOrPunct: word starting with space" {
    try std.testing.expect(!isBlankOrPunct(" the"));
}

// --- parseWavHeader tests ---

fn makeMinimalWav(comptime data_size: u32) [44]u8 {
    var wav: [44]u8 = undefined;
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 36 + data_size, .little); // file size - 8
    @memcpy(wav[8..12], "WAVE");
    // fmt chunk
    @memcpy(wav[12..16], "fmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little); // chunk size
    std.mem.writeInt(u16, wav[20..22], 1, .little); // PCM format
    std.mem.writeInt(u16, wav[22..24], 1, .little); // mono
    std.mem.writeInt(u32, wav[24..28], 16000, .little); // sample rate
    std.mem.writeInt(u32, wav[28..32], 32000, .little); // byte rate
    std.mem.writeInt(u16, wav[32..34], 2, .little); // block align
    std.mem.writeInt(u16, wav[34..36], 16, .little); // bits per sample
    // data chunk
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], data_size, .little);
    return wav;
}

test "parseWavHeader: valid minimal WAV" {
    const wav = makeMinimalWav(0);
    const header = try parseWavHeader(&wav);
    try std.testing.expectEqual(@as(u16, 1), header.channels);
    try std.testing.expectEqual(@as(usize, 44), header.data_start);
    try std.testing.expectEqual(@as(u32, 0), header.data_size);
}

test "parseWavHeader: valid WAV with data" {
    const wav = makeMinimalWav(100);
    const header = try parseWavHeader(&wav);
    try std.testing.expectEqual(@as(u32, 100), header.data_size);
}

test "parseWavHeader: too small" {
    const wav = [_]u8{ 'R', 'I', 'F', 'F' };
    try std.testing.expectError(error.InvalidWavFile, parseWavHeader(&wav));
}

test "parseWavHeader: wrong RIFF magic" {
    var wav = makeMinimalWav(0);
    @memcpy(wav[0..4], "XXXX");
    try std.testing.expectError(error.InvalidWavFile, parseWavHeader(&wav));
}

test "parseWavHeader: wrong WAVE magic" {
    var wav = makeMinimalWav(0);
    @memcpy(wav[8..12], "XXXX");
    try std.testing.expectError(error.InvalidWavFile, parseWavHeader(&wav));
}

test "parseWavHeader: non-PCM format rejected" {
    var wav = makeMinimalWav(0);
    std.mem.writeInt(u16, wav[20..22], 3, .little); // IEEE float, not PCM
    try std.testing.expectError(error.UnsupportedWavFormat, parseWavHeader(&wav));
}

test "parseWavHeader: 8-bit samples rejected" {
    var wav = makeMinimalWav(0);
    std.mem.writeInt(u16, wav[34..36], 8, .little); // 8-bit
    try std.testing.expectError(error.UnsupportedWavFormat, parseWavHeader(&wav));
}

test "parseWavHeader: stereo parsed correctly" {
    var wav = makeMinimalWav(0);
    std.mem.writeInt(u16, wav[22..24], 2, .little); // stereo
    const header = try parseWavHeader(&wav);
    try std.testing.expectEqual(@as(u16, 2), header.channels);
}

// --- wavToFloat tests ---

test "wavToFloat: mono samples" {
    const allocator = std.testing.allocator;
    var wav_data: [48]u8 = undefined;
    const header_bytes = makeMinimalWav(4);
    @memcpy(wav_data[0..44], &header_bytes);
    // Two mono samples: 0, 16384 (0.5)
    std.mem.writeInt(i16, wav_data[44..46], 0, .little);
    std.mem.writeInt(i16, wav_data[46..48], 16384, .little);
    const header = try parseWavHeader(&wav_data);
    const samples = try wavToFloat(allocator, &wav_data, header);
    defer allocator.free(samples);
    try std.testing.expectEqual(@as(usize, 2), samples.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), samples[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), samples[1], 1e-4);
}

test "wavToFloat: stereo reads first channel" {
    const allocator = std.testing.allocator;
    var wav_data: [52]u8 = undefined;
    var header_bytes = makeMinimalWav(8);
    std.mem.writeInt(u16, header_bytes[22..24], 2, .little); // stereo
    @memcpy(wav_data[0..44], &header_bytes);
    // Two stereo frames: L=16384 R=-16384, L=0 R=0
    std.mem.writeInt(i16, wav_data[44..46], 16384, .little); // L
    std.mem.writeInt(i16, wav_data[46..48], -16384, .little); // R (ignored)
    std.mem.writeInt(i16, wav_data[48..50], 0, .little); // L
    std.mem.writeInt(i16, wav_data[50..52], 32767, .little); // R (ignored)
    const header = try parseWavHeader(&wav_data);
    const samples = try wavToFloat(allocator, &wav_data, header);
    defer allocator.free(samples);
    try std.testing.expectEqual(@as(usize, 2), samples.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), samples[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), samples[1], 1e-6);
}

// --- channelRms tests ---

test "channelRms: silence is zero" {
    const pcm = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 }; // 4 mono frames of silence
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), channelRms(&pcm, 1, 0), 1e-10);
}

test "channelRms: max amplitude" {
    // 2 mono frames: +32767, -32767
    var pcm: [4]u8 = undefined;
    std.mem.writeInt(i16, pcm[0..2], 32767, .little);
    std.mem.writeInt(i16, pcm[2..4], -32767, .little);
    const rms = channelRms(&pcm, 1, 0);
    // 32767/32768 ≈ 0.99997, RMS of identical magnitude = same value
    try std.testing.expectApproxEqAbs(@as(f64, 32767.0 / 32768.0), rms, 1e-4);
}

test "channelRms: stereo picks correct channel" {
    // 2 stereo frames: L=16384 R=0, L=16384 R=0
    var pcm: [8]u8 = undefined;
    std.mem.writeInt(i16, pcm[0..2], 16384, .little); // L
    std.mem.writeInt(i16, pcm[2..4], 0, .little); // R
    std.mem.writeInt(i16, pcm[4..6], 16384, .little); // L
    std.mem.writeInt(i16, pcm[6..8], 0, .little); // R
    // Channel 0 (L) should have RMS = 0.5
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), channelRms(&pcm, 2, 0), 1e-4);
    // Channel 1 (R) should be silent
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), channelRms(&pcm, 2, 1), 1e-10);
}

test "channelRms: empty input" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), channelRms(&.{}, 1, 0), 1e-10);
}

test "channelRms: zero channels returns zero" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), channelRms(&[_]u8{ 0, 0 }, 0, 0), 1e-10);
}

// --- rmsToDb tests ---

test "rmsToDb: silence" {
    try std.testing.expectApproxEqAbs(@as(f64, -100.0), rmsToDb(0.0), 1e-10);
}

test "rmsToDb: full scale" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), rmsToDb(1.0), 1e-10);
}

test "rmsToDb: half amplitude is about -6dB" {
    try std.testing.expectApproxEqAbs(@as(f64, -6.0206), rmsToDb(0.5), 0.001);
}

test "rmsToDb: monotonically increasing" {
    try std.testing.expect(rmsToDb(0.1) < rmsToDb(0.5));
    try std.testing.expect(rmsToDb(0.5) < rmsToDb(1.0));
}

// --- writeWav tests ---

test "writeWav: roundtrip with parseWavHeader" {
    var buf: [148]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const pcm = [_]u8{ 0x00, 0x40, 0xFF, 0x7F }; // 16384, 32767 as S16_LE
    try writeWav(fbs.writer(), &pcm);
    const written = fbs.getWritten();
    const header = try parseWavHeader(written);
    try std.testing.expectEqual(@as(u16, 1), header.channels);
    try std.testing.expectEqual(@as(usize, 44), header.data_start);
    try std.testing.expectEqual(@as(u32, 4), header.data_size);
    try std.testing.expectEqualSlices(u8, &pcm, written[44..48]);
}

test "writeWav: empty PCM produces valid header" {
    var buf: [44]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try writeWav(fbs.writer(), &[_]u8{});
    const written = fbs.getWritten();
    try std.testing.expectEqual(@as(usize, 44), written.len);
    const header = try parseWavHeader(written);
    try std.testing.expectEqual(@as(u32, 0), header.data_size);
}

test "writeWav: header fields correct" {
    var buf: [48]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try writeWav(fbs.writer(), &[_]u8{ 0, 0, 0, 0 });
    const w = fbs.getWritten();
    try std.testing.expectEqualStrings("RIFF", w[0..4]);
    try std.testing.expectEqual(@as(u32, 40), std.mem.readInt(u32, w[4..8], .little));
    try std.testing.expectEqualStrings("WAVE", w[8..12]);
    try std.testing.expectEqual(@as(u32, 16000), std.mem.readInt(u32, w[24..28], .little));
    try std.testing.expectEqual(@as(u32, 32000), std.mem.readInt(u32, w[28..32], .little));
}

test "sliderToGain: cubes the slider fraction" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.064), sliderToGain(0.4), 1e-6);
    try std.testing.expectEqual(@as(f32, 1), sliderToGain(1));
    try std.testing.expectEqual(@as(f32, 0), sliderToGain(0));
}

test "sliderToGain: never turns anything up" {
    try std.testing.expectEqual(@as(f32, 1), sliderToGain(3));
    try std.testing.expectEqual(@as(f32, 0), sliderToGain(-1));
}

fn recased(before: []const u8, after: []const u8) ![]u8 {
    const buf = try std.testing.allocator.alloc(u8, before.len + after.len);
    @memcpy(buf[0..before.len], before);
    @memcpy(buf[before.len..], after);
    return buf;
}

test "decapitalizeAfterReset: lowers a capital in mid-sentence" {
    const t = try recased(" the Nvidia um", " Model um");
    defer std.testing.allocator.free(t);
    try std.testing.expectEqual(Recase.done, decapitalizeAfterReset(t, 14));
    try std.testing.expectEqualStrings(" the Nvidia um model um", t);
}

test "decapitalizeAfterReset: keeps a capital after a sentence end" {
    inline for (.{ ".", "?", "!" }) |end| {
        const t = try recased(" it works" ++ end, " So then");
        defer std.testing.allocator.free(t);
        _ = decapitalizeAfterReset(t, 10);
        try std.testing.expectEqualStrings(" it works" ++ end ++ " So then", t);
    }
}

test "decapitalizeAfterReset: keeps a capital at the start of the text" {
    const t = try recased("", " Okay so");
    defer std.testing.allocator.free(t);
    try std.testing.expectEqual(Recase.done, decapitalizeAfterReset(t, 0));
    try std.testing.expectEqualStrings(" Okay so", t);
}

test "decapitalizeAfterReset: keeps I and I'm, lowers It" {
    const a = try recased(" and", " I think");
    defer std.testing.allocator.free(a);
    _ = decapitalizeAfterReset(a, 4);
    try std.testing.expectEqualStrings(" and I think", a);

    const b = try recased(" and", " I'm sure");
    defer std.testing.allocator.free(b);
    _ = decapitalizeAfterReset(b, 4);
    try std.testing.expectEqualStrings(" and I'm sure", b);

    const c = try recased(" and", " It works");
    defer std.testing.allocator.free(c);
    _ = decapitalizeAfterReset(c, 4);
    try std.testing.expectEqualStrings(" and it works", c);
}

test "decapitalizeAfterReset: keeps an acronym" {
    const t = try recased(" plug in the", " USB stick");
    defer std.testing.allocator.free(t);
    _ = decapitalizeAfterReset(t, 12);
    try std.testing.expectEqualStrings(" plug in the USB stick", t);
}

test "decapitalizeAfterReset: pending until a letter arrives" {
    const t = try recased(" so", " ");
    defer std.testing.allocator.free(t);
    try std.testing.expectEqual(Recase.pending, decapitalizeAfterReset(t, 3));
}

test "decapitalizeAfterReset: done with no change for a lower-case word or punctuation" {
    const a = try recased(" so", " then");
    defer std.testing.allocator.free(a);
    try std.testing.expectEqual(Recase.done, decapitalizeAfterReset(a, 3));
    try std.testing.expectEqualStrings(" so then", a);

    const b = try recased(" so", ",");
    defer std.testing.allocator.free(b);
    try std.testing.expectEqual(Recase.done, decapitalizeAfterReset(b, 3));
    try std.testing.expectEqualStrings(" so,", b);
}
