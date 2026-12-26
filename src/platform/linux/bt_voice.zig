// src/platform/linux/bt_voice.zig — the Bluetooth voice-recognition flag of
// every headset, and the headset microphone to record.
//
// A thin handle over `pw_bt_voice` in pw_helpers.c. Its PipeWire callbacks run
// on its own thread loop, "capsper-btvoice". It writes a byte to a pipe when
// something changes; the caller polls the pipe and then asks `activeNode`.

const std = @import("std");
const posix = std.posix;
const pw = @import("pipewire_c.zig");

pub const BluetoothVoice = struct {
    handle: *pw.pw_bt_voice,
    pipe: [2]posix.fd_t,

    pub fn init() !BluetoothVoice {
        const p = try posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        errdefer {
            posix.close(p[0]);
            posix.close(p[1]);
        }
        const handle = pw.pw_bt_voice_create(p[1]) orelse return error.BluetoothVoiceUnavailable;
        return .{ .handle = handle, .pipe = p };
    }

    pub fn deinit(self: *BluetoothVoice) void {
        pw.pw_bt_voice_destroy(self.handle);
        posix.close(self.pipe[0]);
        posix.close(self.pipe[1]);
    }

    /// Readable when a flag or a headset microphone changed.
    pub fn fd(self: *const BluetoothVoice) posix.fd_t {
        return self.pipe[0];
    }

    /// Empty the pipe. The bytes carry no data: each only says "look again".
    pub fn drain(self: *BluetoothVoice) void {
        var buf: [64]u8 = undefined;
        while (true) {
            const n = posix.read(self.pipe[0], &buf) catch return;
            if (n < buf.len) return;
        }
    }

    /// The microphone node of a headset in a voice session, written to `buf`,
    /// or null when there is none. `prefer` wins when it is one of them.
    pub fn activeNode(self: *BluetoothVoice, prefer: ?[:0]const u8, buf: *[128]u8) ?[:0]const u8 {
        const prefer_ptr: ?[*:0]const u8 = if (prefer) |p| p.ptr else null;
        if (pw.pw_bt_voice_active(self.handle, prefer_ptr, buf, buf.len) == 0) return null;
        return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(buf)), 0);
    }
};

// ─── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

fn parse(mode: c_int, value: c_int) c_int {
    var buf: [1024]u8 align(8) = undefined;
    const pod = pw.pw_bt_voice_test_props(&buf, buf.len, mode, value);
    return pw.pw_bt_voice_parse_props(pod);
}

test "the voice flag reads true" {
    try testing.expectEqual(@as(c_int, 1), parse(1, 1));
}

test "the voice flag reads false" {
    try testing.expectEqual(@as(c_int, 0), parse(1, 0));
}

test "Props with no voice key is not an answer" {
    try testing.expectEqual(@as(c_int, -1), parse(0, 0));
}

test "a voice key that is not a bool is not an answer" {
    try testing.expectEqual(@as(c_int, -1), parse(2, 1));
}

test "an object that is not Props is not an answer" {
    try testing.expectEqual(@as(c_int, -1), parse(-1, 0));
}

test "no param is not an answer" {
    try testing.expectEqual(@as(c_int, -1), pw.pw_bt_voice_parse_props(null));
}

// The flag states of pw_bt_voice_flag_step: 0 unknown, 1 off, 2 on (a press),
// 3 stale (on at the first answer).
const unknown: c_int = 0;
const off: c_int = 1;
const on: c_int = 2;
const stale: c_int = 3;

fn steps(answers: []const c_int) c_int {
    var s = unknown;
    for (answers) |r| s = pw.pw_bt_voice_flag_step(s, r);
    return s;
}

test "a flag already on at the first answer is not a press" {
    try testing.expectEqual(stale, steps(&.{1}));
    try testing.expectEqual(stale, steps(&.{ 1, 1 }));
}

test "a stale flag is a press after it goes off and on again" {
    try testing.expectEqual(off, steps(&.{ 1, 0 }));
    try testing.expectEqual(on, steps(&.{ 1, 0, 1 }));
}

test "a flag that goes on after an off first answer is a press" {
    try testing.expectEqual(off, steps(&.{0}));
    try testing.expectEqual(on, steps(&.{ 0, 1 }));
    try testing.expectEqual(on, steps(&.{ 0, 1, 1 }));
    try testing.expectEqual(off, steps(&.{ 0, 1, 0 }));
}

test "a first answer with no flag counts as off" {
    try testing.expectEqual(off, steps(&.{-1}));
    try testing.expectEqual(on, steps(&.{ -1, 1 }));
}

test "an answer with no flag keeps the state" {
    try testing.expectEqual(on, steps(&.{ 0, 1, -1 }));
    try testing.expectEqual(stale, steps(&.{ 1, -1 }));
}
