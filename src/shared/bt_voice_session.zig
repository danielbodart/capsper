// src/shared/bt_voice_session.zig — when a Bluetooth voice session starts
// and ends, and who holds the utterance.
//
// Pure: no I/O, no clock, std only. The caller reads the clock and the
// headset's flag, and acts on what these return.
//
// A headset sends AT+BVRA=1 when you push its assistant or talk button, and
// then nothing when you release it. It sends AT+BVRA=0 only 15-23 s later.
// So capsper ends the session itself, when the speech stops.

const std = @import("std");

/// The shortest wait for the first speech of a session. HFP opens SCO with
/// all-zero samples first, and a case microphone sends exact zeros between
/// words, so the silence clock must give the headset time to start.
pub const first_speech_grace_ns: i64 = 5 * std.time.ns_per_s;

/// The shortest silence timeout. Speech is stamped once per 560 ms chunk, and
/// the trigger looks every 100 ms, so a shorter timeout ends a session in
/// the middle of continuous speech.
pub const min_silence_ms: u32 = 1000;

/// The silence timeout for a configured `ms`, raised to `min_silence_ms`.
pub fn silenceNs(ms_: u32) i64 {
    return @as(i64, @max(ms_, min_silence_ms)) * std.time.ns_per_ms;
}

/// What can hold the utterance live.
pub const LiveSource = enum(u8) { key = 1, bluetooth = 2 };

/// The key and a Bluetooth session share one utterance. The utterance is live
/// while either holds it.
pub const LiveHolders = struct {
    mask: u8 = 0,

    /// The new utterance state if it changed, else null: a holder joined or
    /// left an utterance that another still holds, or the call repeats the
    /// state the holder already has.
    pub fn set(self: *LiveHolders, src: LiveSource, live: bool) ?bool {
        const bit = @intFromEnum(src);
        const was = self.mask != 0;
        if (live) self.mask |= bit else self.mask &= ~bit;
        const now = self.mask != 0;
        return if (was == now) null else now;
    }
};

/// The session timing for one Bluetooth voice trigger.
pub const VoiceTrigger = struct {
    /// How long the session continues after the last speech.
    silence_ns: i64,
    /// The watcher does not report a flag that is already true when it first
    /// sees a device (see `pw_bt_voice_flag_step`), so this starts idle.
    state: union(enum) {
        /// Waiting for the flag to go true.
        idle,
        /// A session is live. The value is when it started.
        live: i64,
        /// The session ended but the flag is still true. Waiting for it to
        /// go false before a new press can count.
        spent,
    } = .idle,

    pub const Decision = enum { none, start, end };

    /// Feed the current flag, the clock, and when speech was last heard.
    /// `last_speech_ns` from before the session started is ignored.
    pub fn step(self: *VoiceTrigger, voice: bool, now_ns: i64, last_speech_ns: i64) Decision {
        switch (self.state) {
            .idle => {
                if (!voice) return .none;
                self.state = .{ .live = now_ns };
                return .start;
            },
            .spent => {
                if (!voice) self.state = .idle;
                return .none;
            },
            .live => |started| {
                if (!voice) {
                    self.state = .idle;
                    return .end;
                }
                if (now_ns >= self.deadline(started, last_speech_ns)) {
                    self.state = .spent;
                    return .end;
                }
                return .none;
            },
        }
    }

    /// End a live session that can not continue, for example because its
    /// capture failed. The flag must go false before a new session starts,
    /// so a failing headset does not start a session again on each step.
    pub fn abandon(self: *VoiceTrigger) Decision {
        if (self.state != .live) return .none;
        self.state = .spent;
        return .end;
    }

    /// When a live session that started at `started` ends for silence.
    pub fn deadline(self: *const VoiceTrigger, started: i64, last_speech_ns: i64) i64 {
        if (last_speech_ns > started) return last_speech_ns + self.silence_ns;
        return started + @max(first_speech_grace_ns, self.silence_ns);
    }
};

// ─── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const ms = std.time.ns_per_ms;

test "LiveHolders: the first holder starts the utterance" {
    var h = LiveHolders{};
    try testing.expectEqual(@as(?bool, true), h.set(.key, true));
}

test "LiveHolders: Bluetooth joining a key utterance changes nothing" {
    var h = LiveHolders{};
    _ = h.set(.key, true);
    try testing.expectEqual(@as(?bool, null), h.set(.bluetooth, true));
}

test "LiveHolders: a key release while Bluetooth holds changes nothing" {
    var h = LiveHolders{};
    _ = h.set(.bluetooth, true);
    _ = h.set(.key, true);
    try testing.expectEqual(@as(?bool, null), h.set(.key, false));
    try testing.expectEqual(@as(?bool, false), h.set(.bluetooth, false));
}

test "LiveHolders: the last holder ends the utterance" {
    var h = LiveHolders{};
    _ = h.set(.key, true);
    _ = h.set(.bluetooth, true);
    try testing.expectEqual(@as(?bool, null), h.set(.bluetooth, false));
    try testing.expectEqual(@as(?bool, false), h.set(.key, false));
}

test "LiveHolders: a repeat press changes nothing" {
    var h = LiveHolders{};
    _ = h.set(.key, true);
    try testing.expectEqual(@as(?bool, null), h.set(.key, true));
}

test "LiveHolders: a release of a holder that does not hold changes nothing" {
    var h = LiveHolders{};
    try testing.expectEqual(@as(?bool, null), h.set(.key, false));
    _ = h.set(.key, true);
    try testing.expectEqual(@as(?bool, null), h.set(.bluetooth, false));
}

test "silenceNs: a timeout shorter than one chunk is raised" {
    try testing.expectEqual(@as(i64, 1000 * ms), silenceNs(0));
    try testing.expectEqual(@as(i64, 1000 * ms), silenceNs(300));
    try testing.expectEqual(@as(i64, 1500 * ms), silenceNs(1500));
}

test "VoiceTrigger: a held flag does not start again" {
    var t = VoiceTrigger{ .silence_ns = 1500 * ms, .state = .idle };
    try testing.expectEqual(VoiceTrigger.Decision.start, t.step(true, 0, 0));
    try testing.expectEqual(VoiceTrigger.Decision.none, t.step(true, 100 * ms, 0));
}

test "VoiceTrigger: the flag going false ends the session" {
    var t = VoiceTrigger{ .silence_ns = 1500 * ms, .state = .idle };
    _ = t.step(true, 0, 0);
    try testing.expectEqual(VoiceTrigger.Decision.end, t.step(false, 100 * ms, 0));
    try testing.expectEqual(VoiceTrigger.Decision.start, t.step(true, 200 * ms, 0));
}

test "VoiceTrigger: with no speech it ends at the first-speech grace" {
    var t = VoiceTrigger{ .silence_ns = 1500 * ms, .state = .idle };
    _ = t.step(true, 1000, 0);
    try testing.expectEqual(VoiceTrigger.Decision.none, t.step(true, 1000 + first_speech_grace_ns - 1, 0));
    try testing.expectEqual(VoiceTrigger.Decision.end, t.step(true, 1000 + first_speech_grace_ns, 0));
}

test "VoiceTrigger: after speech it ends at the silence timeout" {
    var t = VoiceTrigger{ .silence_ns = 1500 * ms, .state = .idle };
    _ = t.step(true, 1000, 0);
    const spoke: i64 = 1000 + 2000 * ms;
    try testing.expectEqual(VoiceTrigger.Decision.none, t.step(true, spoke + 1499 * ms, spoke));
    try testing.expectEqual(VoiceTrigger.Decision.end, t.step(true, spoke + 1500 * ms, spoke));
}

test "VoiceTrigger: speech from before the start is ignored" {
    var t = VoiceTrigger{ .silence_ns = 1500 * ms, .state = .idle };
    const start: i64 = 10_000 * ms;
    _ = t.step(true, start, start - 100 * ms);
    try testing.expectEqual(VoiceTrigger.Decision.none, t.step(true, start + 2000 * ms, start - 100 * ms));
    try testing.expectEqual(VoiceTrigger.Decision.end, t.step(true, start + first_speech_grace_ns, start - 100 * ms));
}

test "VoiceTrigger: a silence longer than the grace is the first wait too" {
    var t = VoiceTrigger{ .silence_ns = 8000 * ms, .state = .idle };
    _ = t.step(true, 0, 0);
    try testing.expectEqual(VoiceTrigger.Decision.none, t.step(true, 7999 * ms, 0));
    try testing.expectEqual(VoiceTrigger.Decision.end, t.step(true, 8000 * ms, 0));
}

test "VoiceTrigger: spent stays spent while the flag is true, and re-arms on false" {
    var t = VoiceTrigger{ .silence_ns = 1500 * ms, .state = .idle };
    _ = t.step(true, 0, 0);
    try testing.expectEqual(VoiceTrigger.Decision.end, t.step(true, first_speech_grace_ns, 0));
    try testing.expectEqual(VoiceTrigger.Decision.none, t.step(true, first_speech_grace_ns + 100 * ms, 0));
    try testing.expectEqual(VoiceTrigger.Decision.none, t.step(false, first_speech_grace_ns + 200 * ms, 0));
    try testing.expectEqual(VoiceTrigger.Decision.start, t.step(true, first_speech_grace_ns + 300 * ms, 0));
}

test "VoiceTrigger: abandon ends a live session and waits for the flag to clear" {
    var t = VoiceTrigger{ .silence_ns = 1500 * ms, .state = .idle };
    try testing.expectEqual(VoiceTrigger.Decision.none, t.abandon());
    _ = t.step(true, 0, 0);
    try testing.expectEqual(VoiceTrigger.Decision.end, t.abandon());
    try testing.expectEqual(VoiceTrigger.Decision.none, t.step(true, 100 * ms, 0));
    try testing.expectEqual(VoiceTrigger.Decision.none, t.step(false, 200 * ms, 0));
    try testing.expectEqual(VoiceTrigger.Decision.start, t.step(true, 300 * ms, 0));
}
