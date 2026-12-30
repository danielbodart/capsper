// src/shared/config.zig — the settings capsper runs on, and the two ways to say them.
//
// There is one settings type, `Config`. A ZON file fills it in, then command
// line flags overwrite whatever they name, so a flag always wins for one run.
// That ordering is the whole merge strategy: because the file is parsed first
// and the flags are applied on top of the same struct, no "was this flag
// given?" bookkeeping is needed anywhere.
//
// ZON rather than JSON because a hand-edited file needs comments, and
// `std.zon.parse` puts the schema in the type: an unknown field or a mistyped
// enum literal is a parse error with a line number rather than a silent
// default. `build.zig.zon` is already ZON, so this is one format to know.
//
// One-shot commands (--version, --transcribe FILE, ...) are not settings and
// live in `Cli`. A config file describes a running service; it has no business
// saying "and also, exit after printing the version".

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// Audio file container, selectable per output path.
pub const AudioFormat = enum { wav, opus };

/// How much diagnostic detail a transcript carries. `.debug` adds the NOTE
/// blocks holding per-cycle decoder state; `.minimal` writes cues only.
pub const Detail = enum { minimal, debug };

/// What to do when the capture device disappears.
pub const OnDeviceLost = enum { wait, exit };

/// Keys that can be held to talk. Not every key exists on every platform --
/// `pause` and `f21`-`f24` are Linux only -- so the mapping to a real keycode
/// is the platform's job and can still fail; see `platform/input.zig`.
pub const TriggerKey = enum {
    capslock,
    scrolllock,
    numlock,
    pause,
    f13,
    f14,
    f15,
    f16,
    f17,
    f18,
    f19,
    f20,
    f21,
    f22,
    f23,
    f24,
};

/// Which channel of the capture device to listen to.
///
/// Generated rather than written out because the 64 AUX positions are
/// otherwise 64 lines of noise around the three that anyone types. The tag
/// names are what matter: `@tagName` feeds the platform's existing
/// `parseChannelName`, so this enum adds ZON's compile-time checking without
/// a second copy of the name-to-position mapping.
pub const Channel = blk: {
    const named = [_][:0]const u8{ "MONO", "FL", "FR" };
    var fields: [named.len + 64]std.builtin.Type.EnumField = undefined;
    for (named, 0..) |name, i| fields[i] = .{ .name = name, .value = i };
    for (0..64) |n| {
        // Spelled out rather than formatted: `comptimePrint` 64 times costs
        // more comptime branches than the whole rest of this file.
        const name: [:0]const u8 = if (n < 10)
            &[_:0]u8{ 'A', 'U', 'X', '0' + n }
        else
            &[_:0]u8{ 'A', 'U', 'X', '0' + n / 10, '0' + n % 10 };
        fields[named.len + n] = .{ .name = name, .value = named.len + n };
    }
    break :blk @Type(.{ .@"enum" = .{
        .tag_type = u8,
        .fields = &fields,
        .decls = &.{},
        .is_exhaustive = true,
    } });
};

pub const Audio = struct {
    /// Capture device node name. Null follows the desktop's default input.
    target: ?[:0]const u8 = null,
    /// Which channel of the capture device carries the voice. A USB interface
    /// often presents many, of which one is the microphone.
    channel: Channel = .FL,
    /// Multiplier applied to the incoming samples before anything else sees
    /// them. Measured rather than guessed: `--audio-detect` reports one.
    gain: f32 = 1.0,
    /// Track the speaking level and adjust the gain as it drifts, so `gain` is
    /// a starting point rather than a ceiling.
    auto_gain: bool = true,
    /// What to do when the capture device disappears, as a USB interface does
    /// when it is unplugged.
    on_device_lost: OnDeviceLost = .wait,
    /// How many seconds `--audio-detect` listens for before reporting.
    detect_duration: u32 = 5,
};

pub const Trigger = struct {
    /// Push-to-talk key. Null disables push-to-talk.
    key: ?TriggerKey = null,
    /// Let the trigger key reach the focused window as well as capsper, so
    /// holding it still does whatever it normally does.
    passthrough: bool = false,
    /// Also read the keyboards that other programs make, on Linux. Turn it on
    /// for a key remapper such as keyd, which takes the real keyboard and
    /// types on its own.
    virtual_keyboards: bool = false,
    /// How long to wait between the keystrokes capsper types, which is what
    /// keeps a window that drops fast input from losing characters.
    /// Named for its unit, because a bare number in a file has no usage text
    /// beside it to say what the number means.
    type_delay_us: u64 = 12_000,
    /// Keep the microphone stream open between presses, saving about 300ms on
    /// the first word. The desktop's microphone indicator then stays lit
    /// whether or not anyone is speaking.
    low_latency: bool = false,
    /// Turn the speakers down while the trigger is held, to this fraction of
    /// where the volume slider was: 0.4 sounds like dragging it to 40% of the
    /// way it was, 0 mutes. Null leaves them alone. The slider moves while
    /// the key is down and comes back when it is released.
    duck_output: ?f32 = null,
    /// Start dictation when you push the assistant or talk button on a
    /// Bluetooth headset. Capsper records from the microphone of that headset
    /// for that session only, and does not turn the speakers down. Needs `key`,
    /// because capsper types the text with the same virtual keyboard. Needs a
    /// PipeWire that reports `bluez5.voice-recognition`. Linux only.
    bluetooth_voice: bool = false,
    /// How long a Bluetooth voice session continues with no speech before it
    /// ends, in milliseconds. The headset sends nothing when you release its
    /// button, so silence ends the session. Before the first speech the wait
    /// is at least 5 seconds, because the headset needs time to start to send audio.
    /// The minimum is 1000: capsper measures speech in steps of about 0.6 seconds.
    bluetooth_voice_silence_ms: u32 = 3000,
};

/// Recording the room you are sitting in, rather than a call.
///
/// The case is an in-person meeting: two people around one laptop, no far end
/// and nothing playing into the sink, so none of the three gates that decide
/// when a *call* is happening can see it. The key decides instead --
/// ctrl+trigger latches it on, the trigger alone turns it off, and the
/// CapsLock light says which it is.
///
/// Everything about the result is borrowed from `meeting` on purpose: the same
/// directory, the same audio format, the same detail, the same voice activity
/// gate. What lands in `~/.local/share/capsper/sessions` is a transcript of a
/// conversation either way, and a second set of settings saying where to put
/// it would only be a second set to keep in step.
pub const Room = struct {
    /// The microphone, overriding `audio.target` for this mode alone. Null
    /// takes `audio.target`, and if that is null too it follows whatever the
    /// desktop's input is set to.
    ///
    /// Its own setting for the same reason `meeting.near` has one: the mic
    /// that suits a room of people is rarely the one that suits dictation.
    source: ?[:0]const u8 = null,

    /// How long a latched session may run before it closes itself, in minutes.
    /// Zero switches the limit off.
    ///
    /// The light is the real guard, and it is a good one right up until the
    /// lid closes on it. This is what stops a toggle you forgot from recording
    /// until the disk fills; a meeting that genuinely runs longer resumes with
    /// another press, in a second file.
    max_minutes: u32 = 240,

    /// Whether shutting the laptop's lid ends the session, as a press of the
    /// key would. Linux only, where the room latch is.
    ///
    /// Shutting the laptop is a way of saying stop, and without this nothing
    /// hears it: the machine sleeps, wakes, and carries on recording, and
    /// with an external display attached it does not sleep at all. Only the
    /// lid shutting counts, not its being shut, so a laptop docked and closed
    /// can still record the room.
    stop_on_lid: bool = true,

    /// A shell command that keeps the machine from sleeping while the room
    /// is recorded, run when the session opens and ended when it closes.
    /// Null, or empty, lets the machine sleep as it would anyway.
    ///
    /// Idle suspend is the case: a room recording is started once and then
    /// nobody touches the keyboard, which is exactly what a desktop takes as
    /// leave to sleep. Room capture alone, and not meetings, because only
    /// this one was asked for by a keystroke -- something that started
    /// itself has no business keeping the machine up.
    ///
    /// Closing the lid still sleeps, because the default asks for `sleep`
    /// and not `handle-lid-switch`: shutting the laptop is a way of saying
    /// stop, and `stop_on_lid` is what ends the session. The command's
    /// standard input closes with the session, and with capsper if it
    /// dies, so one that reads to the end -- as `cat` does -- cannot keep
    /// the machine awake after the recording has gone.
    keep_awake: ?[:0]const u8 = switch (builtin.os.tag) {
        .linux => "exec systemd-inhibit --what=sleep --who=capsper --why='Recording the room' --no-ask-password cat",
        .macos => "exec caffeinate -i cat",
        else => null,
    },
};

pub const Tcp = struct {
    /// The port to listen on. Null means no server; zero takes an
    /// OS-assigned one.
    port: ?u16 = null,
};

pub const Http = struct {
    /// Null means no server. Zero means an OS-assigned port, the same
    /// convention `tcp.port` uses.
    ///
    /// Off unless asked for. It is the one part of capsper that opens a
    /// socket onto what the machine is doing and what it has recorded, and
    /// nothing else here turns itself on.
    port: ?u16 = null,
    /// Loopback only by default. This serves recordings of private
    /// conversations and says what capsper is listening to right now;
    /// reaching it from the network should take saying so.
    bind: [:0]const u8 = "127.0.0.1",
};

pub const DebugRecording = struct {
    /// Where the recordings and their transcripts are written. Null disables
    /// recording.
    dir: ?[:0]const u8 = null,
    /// Ring size: recordings are numbered `seq % keep`, so the last `keep`
    /// survive and older ones are overwritten.
    keep: usize = 10,
    /// WAV here because these are seconds long, ring-bounded, and regression
    /// comparisons want the raw samples.
    audio_format: AudioFormat = .wav,
    /// How much the transcript beside each recording says. `.debug` here,
    /// because troubleshooting is the only reason these exist.
    detail: Detail = .debug,
};

/// The voice activity gate in front of the ASR encoder.
///
/// For cost, not correctness: Nemotron does not hallucinate into silence, so
/// nothing is broken by transcribing some. What it saves is the encoder pass,
/// which costs the same for silence as for speech -- and an unattended meeting
/// is mostly one side being quiet while the other talks.
///
/// Linux only. The CoreML build does not link ONNX Runtime, so there is no
/// gate there until the model is converted.
pub const Vad = struct {
    /// Turning this off transcribes the silence too, which costs encoder
    /// passes rather than accuracy.
    enabled: bool = true,
    /// Probability at which speech starts. Low: opening late clips a word,
    /// opening early wastes one encoder pass.
    onset: f32 = 0.3,
    /// Probability under which it may stop. Lower than `onset`, which is what
    /// stops the gate chattering at the boundary.
    offset: f32 = 0.1,
    /// How long it must stay quiet before the gate closes, so a breath between
    /// sentences does not close it.
    min_silence_ms: u32 = 1000,
};

/// Echo cancellation on the near track, so the far end is not transcribed
/// twice.
///
/// Speakers plus an open microphone means the call comes back in through the
/// mic a few tens of milliseconds later, and the near track ends up carrying a
/// quieter copy of everything the far end said. Headphones make the problem go
/// away; this is for the case where the user would rather not wear any.
///
/// WebRTC's AEC3, through PipeWire's own module, rather than one of the ONNX
/// echo cancellers. The model is not the hard part -- estimating how far
/// behind the microphone hears the speakers, and tracking it as the two clocks
/// drift, is the hard part, and AEC3 is the only one of the candidates that
/// does it rather than expecting the caller to have done it already.
///
/// It runs as a node in the graph, not as a stage in capsper: PipeWire gets
/// the microphone and the speaker reference, and capsper reads what comes out.
/// That placement is what keeps the cleaning off the paths that must not have
/// it. Push-to-talk dictation, its debug recordings, and the TCP server all
/// go on reading the microphone directly, because nothing points them here.
///
/// Linux only, as meeting capture is.
/// The cleaned microphone's node name has no setting. It is `sink_name` with
/// `.mic` on the end, the way the sink's pass-through end is named, because
/// one module makes all of them and a second name to keep in step would only
/// be a second thing to get wrong.
pub const Aec = struct {
    /// Turning this off is right when you wear headphones, where there is no
    /// echo to cancel and the cleaning can only cost you.
    enabled: bool = true,
};

pub const Meeting = struct {
    /// Record and transcribe both sides of a call. Publishes a sink to select
    /// as the meeting app's output, and runs alongside dictation rather than
    /// instead of it.
    enabled: bool = false,
    /// The node name, which is an identifier rather than a label: it is what
    /// `pw-link` and `pactl` address the sink by, and what it is called as a
    /// JACK client. Lowercase and underscores, following `alsa_output.*`.
    ///
    /// Treat it as fixed once shipped. WirePlumber keys the saved default
    /// output on it, and meeting apps remember a chosen device by it, so
    /// renaming silently drops both back to the system default.
    sink_name: [:0]const u8 = "capsper_transcribe",
    /// The label the desktop's output picker shows, which is free text and may
    /// have capitals and punctuation. The sink's monitor derives its own label
    /// from this one, as "Monitor of ...", so it needs no setting of its own.
    sink_description: [:0]const u8 = "Capsper: Transcribe",
    /// Where the sink passes the call on to, so it is still audible. Null
    /// follows the desktop's default output, which is what anyone actually
    /// running a meeting wants.
    ///
    /// Naming one is for the case where the default is the wrong device, and
    /// for tests: a run that points this at a sink of its own can never make a
    /// sound, and its sink's idle state stops depending on whether something
    /// else on the machine happens to be using the speakers.
    output: ?[:0]const u8 = null,
    /// The source the near end is captured from, overriding `audio.target`
    /// for this mode alone. Null takes `audio.target`, and if that is null too
    /// the near end follows whatever the desktop's input is set to.
    ///
    /// Named for the track rather than for the hardware, because that is the
    /// vocabulary everywhere else here: near is the microphone, far is what
    /// arrives from the call. A separate setting because the two modes can run
    /// at once and need not listen to the same thing -- dictating a note
    /// during a meeting is the case that makes this real, and it may well want
    /// a different microphone from the one the meeting is recorded through.
    near: ?[:0]const u8 = null,
    /// Where each session's audio and transcript are written, one directory
    /// per call. Nothing prunes it: these are kept until you delete them.
    dir: [:0]const u8 = "~/.local/share/capsper/sessions",
    /// Opus here because these are hours of audio, kept indefinitely.
    audio_format: AudioFormat = .opus,
    /// How long a sink can sit idle before the session is closed. Long enough
    /// to survive a screen-share renegotiation or a brief mute.
    idle_close_seconds: u32 = 30,
    /// How long the far track may carry nothing at all -- every sample exactly
    /// zero -- before the session closes, however long the application goes on
    /// holding the sink.
    ///
    /// The setting above asks only whether something is connected, which a
    /// conferencing app can keep true for hours after everyone has gone. This
    /// asks whether anything is actually arriving. A far end that is merely
    /// quiet still sends its microphone's noise floor and never trips this;
    /// only one that is gone does. Zero switches it off.
    far_silence_close_seconds: u32 = 600,
    /// How many consecutive chunks the far track must carry something before a
    /// new session starts, after one closed for silence.
    ///
    /// One, meaning any audio at all. Nothing is being filtered here -- a
    /// click is signal, and deciding which sounds deserve a recording is a
    /// judgement for a layer above this one. Raise it only if stray samples
    /// ever start sessions that should not exist.
    far_signal_chunks: u32 = 1,
    /// How much far audio to keep while waiting for a call to resume, so the
    /// session that starts begins before the sound that started it.
    ///
    /// Bringing a session up takes long enough -- two pipelines, and an echo
    /// canceller that budgets three seconds -- that the words which triggered
    /// it would otherwise be the ones missing from the file.
    far_preroll_seconds: u32 = 5,
    /// How much each transcript says. `.minimal` here, because these are read
    /// as a record of the conversation rather than to debug the decoder.
    detail: Detail = .minimal,
    /// The voice activity gate in front of the encoder.
    vad: Vad = .{},
    /// Echo cancellation on the near track.
    aec: Aec = .{},
};

pub const Config = struct {
    /// The directory the model is loaded from. Null resolves to
    /// `../models/nemotron` relative to the binary, which is what makes an
    /// unpacked dist tarball run without configuring anything.
    model: ?[:0]const u8 = null,
    /// Log what the decoder is doing as it does it, which is a great deal of
    /// output and belongs to troubleshooting rather than to running.
    verbose: bool = false,

    /// Where the audio comes from and how loud it arrives.
    audio: Audio = .{},
    /// Push-to-talk: the key held to speak, and how the text is typed out.
    trigger: Trigger = .{},
    /// The server remote dictation clients connect to. Nothing to do with the
    /// HTTP one, which serves a page rather than audio.
    tcp: Tcp = .{},
    /// The console: what capsper is doing right now, the settings behind it,
    /// and whatever it has recorded. Runs on its own account rather than as
    /// part of any capture mode.
    http: Http = .{},
    /// Keeping the last few seconds of audio and its transcript on disk, for
    /// working out why a particular phrase came out wrong.
    debug_recording: DebugRecording = .{},
    /// Recording and transcribing calls, as opposed to dictating into a
    /// window.
    meeting: Meeting = .{},
    /// Recording and transcribing the room, for the meetings that are not on
    /// a call at all.
    room: Room = .{},

    /// The source the meeting's near track listens to: its own setting if it
    /// has one, otherwise the one every mode shares. Resolved in one place so
    /// the capture and the echo canceller cannot end up listening to two
    /// different microphones, which would leave the canceller subtracting an
    /// echo from a signal that never had it.
    pub fn meetingNear(self: *const Config) ?[:0]const u8 {
        return self.meeting.near orelse self.audio.target;
    }

    /// The microphone room capture listens to, resolved the same way and for
    /// the same reason as `meetingNear`.
    pub fn roomSource(self: *const Config) ?[:0]const u8 {
        return self.room.source orelse self.audio.target;
    }

    /// Expand a leading `~/` in every field that names a path. Done once,
    /// after the file and the flags have both been applied, so nothing
    /// downstream has to remember which strings are paths.
    ///
    /// `audio.target` is deliberately absent: it is a PipeWire node name, not
    /// a path, and a node is entitled to a leading tilde.
    pub fn expandPaths(self: *Config, arena: Allocator) !void {
        self.model = try expandTilde(arena, self.model);
        self.debug_recording.dir = try expandTilde(arena, self.debug_recording.dir);
        self.meeting.dir = (try expandTilde(arena, self.meeting.dir)).?;
    }
};

/// One-shot actions and the config location. None of these are settings, so
/// none of them appear in the file.
pub const Cli = struct {
    /// Read settings from this file instead of the default location.
    config_path: ?[:0]const u8 = null,
    /// Print the version and exit.
    show_version: bool = false,
    /// Print what every flag does and exit.
    show_help: bool = false,
    /// Load the model, report that it loaded, and exit without capturing
    /// anything. What a fresh install runs to find out whether it would work.
    dry_run: bool = false,
    /// Listen to the capture device, report which channel carries a voice and
    /// how much gain it wants, and exit.
    audio_detect: bool = false,
    /// Transcribe a WAV file by feeding it through the streaming pipeline as
    /// if it were arriving live, and write the result to stdout.
    stream: ?[:0]const u8 = null,
    /// Transcribe a WAV file in one pass and write the result to stdout.
    transcribe: ?[:0]const u8 = null,
    /// Print the settings this run would use as ZON, then exit. The point is
    /// migrating a service file full of flags into a config file without
    /// transcribing it by hand.
    write_config: bool = false,
};

// ─── Flags ───────────────────────────────────────────────────────────────────

/// One command line flag, as data.
///
/// This table is the only place a flag name is written. `parseArgs` applies
/// it and `config_docs.writeUsage` prints it, so a flag cannot exist without
/// appearing in the usage, and what it is printed with is the doc comment on
/// the setting it writes. There is no second description to fall out of date,
/// which is the whole reason the parser is a table rather than the if-chain
/// it used to be -- that chain had a hand-written usage message beside it,
/// and the two had already drifted.
pub const Flag = struct {
    /// The flag as typed, dashes included.
    name: []const u8,
    /// Older spellings still accepted. Printed in the usage too: an alias
    /// nobody can discover is a trap for whoever inherits a service file full
    /// of them.
    aliases: []const []const u8 = &.{},
    /// Dotted path to what this writes: `audio.channel`.
    path: []const u8,
    /// Which struct that path is rooted in.
    root: Root = .config,
    /// What a flag over a `bool` sets it to. Every other kind takes the next
    /// argument as its value instead.
    value: bool = true,
    /// The argument placeholder for the usage. Null takes one from the type.
    arg: ?[]const u8 = null,
    /// What to say was expected when a value does not parse. Null lists the
    /// enum's tags, which is the right answer until there are 67 of them.
    choices: ?[]const u8 = null,
    /// What this flag does, for when the prose beside its setting would say
    /// the opposite.
    ///
    /// Descriptions live beside the setting so there is one of them per
    /// setting, and a flag that turns a setting on can borrow it as it
    /// stands. One that turns a setting off cannot: the prose argues for the
    /// behaviour, so printing it under `--no-...` recommends the reverse of
    /// what the flag does. Negated flags carry their own line instead, and
    /// `config_docs` refuses to compile one that does not.
    describes: ?[]const u8 = null,

    pub const Root = enum { config, cli };

    /// Whether this flag consumes the argument after it.
    pub fn takesValue(comptime self: Flag) bool {
        return Leaf(self.Type()) != bool;
    }

    /// The type of the field this writes.
    pub fn Type(comptime self: Flag) type {
        return FieldType(self.RootType(), self.path);
    }

    pub fn RootType(comptime self: Flag) type {
        return switch (self.root) {
            .config => Config,
            .cli => Cli,
        };
    }

    /// `CHANNEL`, `PATH`, `N`: what stands in for the value in the usage.
    pub fn placeholder(comptime self: Flag) []const u8 {
        if (self.arg) |a| return a;
        return switch (@typeInfo(Leaf(self.Type()))) {
            .int => "N",
            .float => "FACTOR",
            else => "VALUE",
        };
    }

    /// What the flag would have accepted, for the message when it did not.
    pub fn expected(comptime self: Flag) []const u8 {
        if (self.choices) |c| return c;
        const T = Leaf(self.Type());
        return switch (@typeInfo(T)) {
            .int, .float => "a number",
            .@"enum" => comptime tagList(T),
            else => "any text",
        };
    }
};

/// Every flag capsper accepts, in the order the usage prints them: the
/// one-shot commands first, then the settings, grouped the way `Config`
/// groups them.
pub const flags = [_]Flag{
    .{ .name = "--help", .aliases = &.{"-h"}, .path = "show_help", .root = .cli },
    .{ .name = "--version", .path = "show_version", .root = .cli },
    .{ .name = "--config", .path = "config_path", .root = .cli, .arg = "PATH" },
    .{ .name = "--write-config", .path = "write_config", .root = .cli },
    .{ .name = "--dry-run", .path = "dry_run", .root = .cli },
    .{ .name = "--audio-detect", .aliases = &.{"--pw-detect"}, .path = "audio_detect", .root = .cli },
    .{ .name = "--stream", .aliases = &.{"--stream-wav"}, .path = "stream", .root = .cli, .arg = "FILE" },
    .{ .name = "--transcribe", .path = "transcribe", .root = .cli, .arg = "FILE" },

    .{ .name = "--model", .aliases = &.{"-m"}, .path = "model", .arg = "PATH" },
    .{ .name = "--verbose", .aliases = &.{"-v"}, .path = "verbose" },

    .{ .name = "--audio-target", .aliases = &.{"--pw-target"}, .path = "audio.target", .arg = "NODE" },
    .{
        .name = "--audio-channel",
        .aliases = &.{"--pw-channel"},
        .path = "audio.channel",
        .arg = "CHANNEL",
        // Spelled out rather than listed: the 64 AUX positions are a range to
        // anyone reading, and 67 tags is not a message.
        .choices = "MONO, FL, FR, AUX0-AUX63",
    },
    .{ .name = "--audio-gain", .aliases = &.{"--pw-gain"}, .path = "audio.gain", .arg = "FACTOR" },
    .{
        .name = "--no-auto-gain",
        .path = "audio.auto_gain",
        .value = false,
        .describes = "Leave the gain where `--audio-gain` put it, rather than tracking the speaking level and adjusting it as it drifts.",
    },
    .{ .name = "--on-device-lost", .path = "audio.on_device_lost", .arg = "MODE" },
    .{ .name = "--detect-duration", .path = "audio.detect_duration", .arg = "SECONDS" },

    .{ .name = "--trigger", .path = "trigger.key", .arg = "KEY" },
    .{ .name = "--trigger-passthrough", .path = "trigger.passthrough" },
    .{ .name = "--virtual-keyboards", .path = "trigger.virtual_keyboards" },
    .{ .name = "--type-delay", .path = "trigger.type_delay_us", .arg = "MICROSECONDS" },
    .{ .name = "--low-latency", .path = "trigger.low_latency" },
    .{ .name = "--duck-output", .path = "trigger.duck_output", .arg = "FRACTION" },
    .{ .name = "--bluetooth-voice", .path = "trigger.bluetooth_voice" },
    .{ .name = "--bluetooth-voice-silence", .path = "trigger.bluetooth_voice_silence_ms", .arg = "MILLISECONDS" },

    .{ .name = "--port", .aliases = &.{"-p"}, .path = "tcp.port", .arg = "PORT" },

    .{ .name = "--record-dir", .path = "debug_recording.dir", .arg = "DIR" },
    .{ .name = "--record-keep", .path = "debug_recording.keep", .arg = "N" },
};

// ─── Walking a dotted path ───────────────────────────────────────────────────

/// The type behind an optional, or the type itself. A flag writes the value
/// rather than the optionality, so `?u16` and `u16` parse identically.
pub fn Leaf(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

/// The type of the field `path` names, starting from `T`.
pub fn FieldType(comptime T: type, comptime path: []const u8) type {
    if (std.mem.indexOfScalar(u8, path, '.')) |dot| {
        return FieldType(@FieldType(T, path[0..dot]), path[dot + 1 ..]);
    }
    return @FieldType(T, path);
}

/// The struct that directly holds the field `path` names -- `config.Audio`
/// for `audio.channel`. Which is the container its doc comment was harvested
/// under, so it is what `config_docs.docFor` needs.
pub fn Holder(comptime T: type, comptime path: []const u8) type {
    if (std.mem.indexOfScalar(u8, path, '.')) |dot| {
        return Holder(@FieldType(T, path[0..dot]), path[dot + 1 ..]);
    }
    return T;
}

/// The last segment of a dotted path: `channel` for `audio.channel`.
pub fn leafName(comptime path: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return path;
    return path[dot + 1 ..];
}

/// A pointer to the field `path` names inside `root`.
fn fieldPtr(comptime path: []const u8, root: anytype) *FieldType(@TypeOf(root.*), path) {
    if (comptime std.mem.indexOfScalar(u8, path, '.')) |dot| {
        return fieldPtr(path[dot + 1 ..], &@field(root, path[0..dot]));
    }
    return &@field(root, path);
}

// ─── Argument parsing ────────────────────────────────────────────────────────

/// A flag that could not be understood. Returned rather than printed so the
/// parser stays quiet in tests; `reportArgError` does the formatting.
pub const ArgError = struct {
    flag: []const u8,
    value: []const u8,
    /// What would have been accepted, from the flag's own table entry.
    expected: []const u8,
};

/// Find `--config PATH` and nothing else.
///
/// Separate from `parseArgs` because the config file has to be read before the
/// flags are applied over it, and running the whole parser twice would warn
/// about every unknown flag twice.
pub fn configPathFromArgs(args: []const [:0]const u8) ?[:0]const u8 {
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 1) {
        if (eql(args[i], "--config")) return args[i + 1];
    }
    return null;
}

/// Apply command line flags over `cfg`, which should already hold whatever the
/// config file said. Returns the first flag that could not be understood, or
/// null if every flag was applied.
///
/// Unknown flags are a warning rather than an error, and always have been: old
/// service files carry flags that no longer exist, and refusing to start is a
/// worse answer than ignoring them.
pub fn parseArgs(cfg: *Config, cli: *Cli, args: []const [:0]const u8) ?ArgError {
    var i: usize = 1;
    args: while (i < args.len) : (i += 1) {
        const arg = args[i];

        // Null at the end of the argument list, in which case a flag wanting
        // a value is ignored rather than misreading the next flag as one.
        const value: ?[:0]const u8 = if (i + 1 < args.len) args[i + 1] else null;

        inline for (flags) |f| {
            if (matches(f, arg)) {
                if (comptime f.takesValue()) {
                    if (value) |v| {
                        if (comptime f.root == .cli)
                            assign(f, cli, v) orelse return argError(f, v)
                        else
                            assign(f, cfg, v) orelse return argError(f, v);
                    }
                    i += 1;
                } else if (comptime f.root == .cli) {
                    fieldPtr(f.path, cli).* = f.value;
                } else {
                    fieldPtr(f.path, cfg).* = f.value;
                }
                continue :args;
            }
        }

        std.debug.print("Warning: unknown option '{s}' will be ignored\n", .{arg});
        // Skip what looks like this flag's argument, so an unrecognised
        // `--foo bar` does not then warn about `bar` as well.
        if (value) |v| {
            if (v.len > 0 and v[0] != '-') i += 1;
        }
    }
    return null;
}

fn matches(comptime f: Flag, arg: []const u8) bool {
    if (eql(arg, f.name)) return true;
    inline for (f.aliases) |a| {
        if (eql(arg, a)) return true;
    }
    return false;
}

fn argError(comptime f: Flag, value: []const u8) ArgError {
    return .{ .flag = f.name, .value = value, .expected = comptime f.expected() };
}

/// Write `text` into the field `f` names, or null if it does not parse as
/// that field's type. The `orelse` at the call site turns that into the error.
fn assign(comptime f: Flag, root: anytype, text: [:0]const u8) ?void {
    const ptr = fieldPtr(f.path, root);
    ptr.* = parseValue(Leaf(@TypeOf(ptr.*)), text) orelse return null;
}

/// One value, read as whatever type the setting holds. Strings arrive as
/// themselves, which is why the argv slices are sentinel-terminated all the
/// way down: a `[:0]const u8` setting can point straight at one.
fn parseValue(comptime T: type, text: [:0]const u8) ?T {
    return switch (@typeInfo(T)) {
        .int => std.fmt.parseInt(T, text, 10) catch null,
        .float => std.fmt.parseFloat(T, text) catch null,
        .@"enum" => parseEnum(T, text),
        .pointer => text,
        else => @compileError("no flag parser for " ++ @typeName(T)),
    };
}

/// Print an unparseable flag, including what would have been accepted.
pub fn reportArgError(e: ArgError) void {
    std.debug.print("Invalid {s} value '{s}'\n", .{ e.flag, e.value });
    std.debug.print("Expected: {s}\n", .{e.expected});
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Match an enum tag by name, ignoring case, so `--audio-channel fl` keeps
/// working against a `FL` tag and `--trigger CapsLock` against `capslock`.
pub fn parseEnum(comptime T: type, name: []const u8) ?T {
    inline for (@typeInfo(T).@"enum".fields) |f| {
        if (std.ascii.eqlIgnoreCase(name, f.name)) return @enumFromInt(f.value);
    }
    return null;
}

/// An enum's tags as `wait, exit`, for a message saying what was expected.
fn tagList(comptime T: type) []const u8 {
    comptime {
        var list: []const u8 = "";
        for (@typeInfo(T).@"enum".fields, 0..) |f, i| {
            list = list ++ (if (i == 0) "" else ", ") ++ f.name;
        }
        return list;
    }
}

// ─── Loading ─────────────────────────────────────────────────────────────────

/// Parse ZON source into a `Config`. Every field has a default, so a file
/// naming one setting is valid and the rest stay as they are here.
///
/// Unknown fields are deliberately an error: a typo that silently did nothing
/// is the failure mode a config file exists to avoid.
///
/// `arena` must be an arena, and the returned config is only valid for as long
/// as it is. A `Config` mixes allocated strings with the static defaults of
/// whichever fields the file left out, and nothing in the value records which
/// is which -- so `std.zon.parse.free` would try to free a string literal.
/// Freeing the arena sidesteps that distinction entirely.
pub fn parse(
    arena: Allocator,
    source: [:0]const u8,
    diag: ?*std.zon.parse.Diagnostics,
) !Config {
    return std.zon.parse.fromSlice(Config, arena, source, diag, .{});
}

/// Read and parse a config file. Returns null if the file is not there, which
/// is not an error -- it means defaults.
///
/// Parse failures print the diagnostic, which carries a line and column, and
/// are returned as errors: a config that does not mean what it says should
/// stop the service rather than start it with silent defaults.
pub fn load(arena: Allocator, path: []const u8) !?Config {
    const file = std.fs.cwd().openFile(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close();

    const source = try file.readToEndAllocOptions(arena, 1024 * 1024, null, .of(u8), 0);

    var diag: std.zon.parse.Diagnostics = .{};
    defer diag.deinit(arena);
    return parse(arena, source, &diag) catch |err| {
        std.debug.print("{s}:\n{f}", .{ path, diag });
        return err;
    };
}
/// Where the config lives when `--config` does not say otherwise:
/// `$XDG_CONFIG_HOME/capsper/config.zon`, falling back to the base directory
/// spec's own default of `~/.config` when that variable is unset.
///
/// Returns null when neither variable is set, which means there is nowhere to
/// look and therefore nothing to read.
pub fn defaultPath(arena: Allocator) !?[:0]const u8 {
    if (std.process.getEnvVarOwned(arena, "XDG_CONFIG_HOME")) |xdg| {
        if (xdg.len > 0) return try std.fs.path.joinZ(arena, &.{ xdg, "capsper", "config.zon" });
    } else |_| {}

    if (std.process.getEnvVarOwned(arena, "HOME")) |home| {
        if (home.len > 0) return try std.fs.path.joinZ(arena, &.{ home, ".config", "capsper", "config.zon" });
    } else |_| {}

    return null;
}

/// Expand a leading `~/` against `$HOME`. A bare `~` with nothing after it is
/// left alone: it is far more likely to be a real relative filename than an
/// attempt to name the home directory.
fn expandTilde(arena: Allocator, path: ?[:0]const u8) !?[:0]const u8 {
    const p = path orelse return null;
    if (!std.mem.startsWith(u8, p, "~/")) return p;

    const home = std.process.getEnvVarOwned(arena, "HOME") catch return p;
    return try std.fs.path.joinZ(arena, &.{ home, p[2..] });
}

// ─── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Parse ZON in a throwaway arena, the way `main` does. Callers keep the
/// arena alive for as long as they use the result.
fn parseIn(arena: *std.heap.ArenaAllocator, source: [:0]const u8) !Config {
    return parse(arena.allocator(), source, null);
}

/// Build the `[]const [:0]const u8` that `parseArgs` wants out of string
/// literals, including the argv[0] it skips.
fn argv(comptime items: []const [:0]const u8) []const [:0]const u8 {
    return items;
}

test "defaults match the documented schema" {
    const cfg = Config{};
    try testing.expect(cfg.model == null);
    try testing.expect(!cfg.verbose);
    try testing.expectEqual(Channel.FL, cfg.audio.channel);
    try testing.expectEqual(@as(f32, 1.0), cfg.audio.gain);
    try testing.expect(cfg.audio.auto_gain);
    try testing.expectEqual(OnDeviceLost.wait, cfg.audio.on_device_lost);
    try testing.expect(cfg.trigger.key == null);
    try testing.expectEqual(@as(u64, 12_000), cfg.trigger.type_delay_us);
    try testing.expect(cfg.trigger.duck_output == null);
    try testing.expect(!cfg.trigger.bluetooth_voice);
    try testing.expectEqual(@as(u32, 3000), cfg.trigger.bluetooth_voice_silence_ms);
    try testing.expect(cfg.tcp.port == null);
    try testing.expectEqual(AudioFormat.wav, cfg.debug_recording.audio_format);
    try testing.expectEqual(AudioFormat.opus, cfg.meeting.audio_format);
    try testing.expect(!cfg.meeting.enabled);
}

test "an empty file leaves every default in place" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cfg = try parseIn(&arena, ".{}");
    try testing.expectEqual(Config{}, cfg);
}

test "a file naming one setting leaves the rest alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cfg = try parseIn(&arena, ".{ .verbose = true }");
    try testing.expect(cfg.verbose);
    try testing.expectEqual(Channel.FL, cfg.audio.channel);
}

test "nested groups and enum literals parse" {
    const source =
        \\.{
        \\    // Comments are the reason this is ZON and not JSON.
        \\    .audio = .{ .channel = .FR, .gain = 2.5, .on_device_lost = .exit },
        \\    .trigger = .{ .key = .f13, .low_latency = true },
        \\    .tcp = .{ .port = 43007 },
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cfg = try parseIn(&arena, source);

    try testing.expectEqual(Channel.FR, cfg.audio.channel);
    try testing.expectEqual(@as(f32, 2.5), cfg.audio.gain);
    try testing.expectEqual(OnDeviceLost.exit, cfg.audio.on_device_lost);
    try testing.expectEqual(TriggerKey.f13, cfg.trigger.key.?);
    try testing.expect(cfg.trigger.low_latency);
    try testing.expectEqual(@as(u16, 43007), cfg.tcp.port.?);
}

test "the Bluetooth voice trigger parses from a file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cfg = try parseIn(&arena, ".{ .trigger = .{ .bluetooth_voice = true, .bluetooth_voice_silence_ms = 2000 } }");
    try testing.expect(cfg.trigger.bluetooth_voice);
    try testing.expectEqual(@as(u32, 2000), cfg.trigger.bluetooth_voice_silence_ms);
}

test "strings parse and keep their sentinel" {
    const source =
        \\.{
        \\    .model = "/opt/models/nemotron",
        \\    .audio = .{ .target = "my-mic" },
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cfg = try parseIn(&arena, source);

    try testing.expectEqualStrings("/opt/models/nemotron", cfg.model.?);
    try testing.expectEqualStrings("my-mic", cfg.audio.target.?);
    try testing.expectEqual(@as(u8, 0), cfg.model.?[cfg.model.?.len]);
}

test "an unknown field is an error rather than a silent default" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.ParseZon, parseIn(&arena, ".{ .verbos = true }"));
}

test "a mistyped enum literal is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.ParseZon, parseIn(&arena, ".{ .audio = .{ .channel = .FRONT_LEFT } }"));
}

test "a parse error reports a line and column" {
    var diag: std.zon.parse.Diagnostics = .{};
    defer diag.deinit(testing.allocator);
    const source =
        \\.{
        \\    .verbose = false,
        \\    .nonsense = 1,
        \\}
    ;
    try testing.expectError(error.ParseZon, parse(testing.allocator, source, &diag));

    var buf: [256]u8 = undefined;
    const rendered = try std.fmt.bufPrint(&buf, "{f}", .{diag});
    try testing.expect(std.mem.startsWith(u8, rendered, "3:"));
}

test "AUX channels exist across the full range" {
    try testing.expectEqual(Channel.AUX0, parseEnum(Channel, "AUX0").?);
    try testing.expectEqual(Channel.AUX63, parseEnum(Channel, "aux63").?);
    try testing.expect(parseEnum(Channel, "AUX64") == null);
    try testing.expectEqualStrings("AUX7", @tagName(Channel.AUX7));
}

test "channel and trigger names parse case-insensitively" {
    try testing.expectEqual(Channel.FL, parseEnum(Channel, "fl").?);
    try testing.expectEqual(Channel.MONO, parseEnum(Channel, "Mono").?);
    try testing.expectEqual(TriggerKey.capslock, parseEnum(TriggerKey, "CapsLock").?);
    try testing.expect(parseEnum(TriggerKey, "shift") == null);
}

test "flags set every setting they name" {
    var cfg = Config{};
    var cli = Cli{};
    const err = parseArgs(&cfg, &cli, argv(&.{
        "capsper",
        "--trigger",
        "capslock",
        "--audio-target",
        "my-mic",
        "--audio-channel",
        "FR",
        "--audio-gain",
        "2.0",
        "--no-auto-gain",
        "--on-device-lost",
        "exit",
        "--port",
        "43007",
        "--type-delay",
        "5000",
        "--record-dir",
        "/tmp/rec",
        "--record-keep",
        "3",
        "--detect-duration",
        "9",
        "--model",
        "/opt/m",
        "--low-latency",
        "--duck-output",
        "0.4",
        "--trigger-passthrough",
        "--bluetooth-voice",
        "--bluetooth-voice-silence",
        "2500",
        "--virtual-keyboards",
        "--verbose",
    }));
    try testing.expect(err == null);

    try testing.expectEqual(TriggerKey.capslock, cfg.trigger.key.?);
    try testing.expectEqualStrings("my-mic", cfg.audio.target.?);
    try testing.expectEqual(Channel.FR, cfg.audio.channel);
    try testing.expectEqual(@as(f32, 2.0), cfg.audio.gain);
    try testing.expect(!cfg.audio.auto_gain);
    try testing.expectEqual(OnDeviceLost.exit, cfg.audio.on_device_lost);
    try testing.expectEqual(@as(u16, 43007), cfg.tcp.port.?);
    try testing.expectEqual(@as(u64, 5000), cfg.trigger.type_delay_us);
    try testing.expectEqualStrings("/tmp/rec", cfg.debug_recording.dir.?);
    try testing.expectEqual(@as(usize, 3), cfg.debug_recording.keep);
    try testing.expectEqual(@as(u32, 9), cfg.audio.detect_duration);
    try testing.expectEqualStrings("/opt/m", cfg.model.?);
    try testing.expect(cfg.trigger.low_latency);
    try testing.expectEqual(@as(f32, 0.4), cfg.trigger.duck_output.?);
    try testing.expect(cfg.trigger.passthrough);
    try testing.expect(cfg.trigger.bluetooth_voice);
    try testing.expectEqual(@as(u32, 2500), cfg.trigger.bluetooth_voice_silence_ms);
    try testing.expect(cfg.trigger.virtual_keyboards);
    try testing.expect(cfg.verbose);
}

test "the pw aliases still mean what they always did" {
    var cfg = Config{};
    var cli = Cli{};
    const err = parseArgs(&cfg, &cli, argv(&.{
        "capsper",
        "--pw-target",
        "mic",
        "--pw-channel",
        "MONO",
        "--pw-gain",
        "3.0",
        "--pw-detect",
    }));
    try testing.expect(err == null);
    try testing.expectEqualStrings("mic", cfg.audio.target.?);
    try testing.expectEqual(Channel.MONO, cfg.audio.channel);
    try testing.expectEqual(@as(f32, 3.0), cfg.audio.gain);
    try testing.expect(cli.audio_detect);
}

test "a flag overrides what the file said" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var cfg = try parseIn(&arena, ".{ .audio = .{ .gain = 4.0, .channel = .FR } }");

    var cli = Cli{};
    const err = parseArgs(&cfg, &cli, argv(&.{ "capsper", "--audio-gain", "1.5" }));
    try testing.expect(err == null);

    try testing.expectEqual(@as(f32, 1.5), cfg.audio.gain);
    // Untouched by the flags, so the file still wins here.
    try testing.expectEqual(Channel.FR, cfg.audio.channel);
}

test "one-shot commands land in Cli, not Config" {
    var cfg = Config{};
    var cli = Cli{};
    const err = parseArgs(&cfg, &cli, argv(&.{
        "capsper", "--dry-run", "--transcribe", "a.wav", "--config", "/etc/c.zon", "--version",
    }));
    try testing.expect(err == null);
    try testing.expect(cli.dry_run);
    try testing.expect(cli.show_version);
    try testing.expectEqualStrings("a.wav", cli.transcribe.?);
    try testing.expectEqualStrings("/etc/c.zon", cli.config_path.?);
    try testing.expectEqual(Config{}, cfg);
}

test "configPathFromArgs finds the file without touching anything else" {
    try testing.expectEqualStrings(
        "/etc/c.zon",
        configPathFromArgs(argv(&.{ "capsper", "--verbose", "--config", "/etc/c.zon", "--port", "1" })).?,
    );
    try testing.expect(configPathFromArgs(argv(&.{ "capsper", "--verbose" })) == null);
    // A trailing --config names nothing, so there is nothing to return.
    try testing.expect(configPathFromArgs(argv(&.{ "capsper", "--config" })) == null);
}

test "--stream-wav is still a spelling of --stream" {
    var cfg = Config{};
    var cli = Cli{};
    _ = parseArgs(&cfg, &cli, argv(&.{ "capsper", "--stream-wav", "x.wav" }));
    try testing.expectEqualStrings("x.wav", cli.stream.?);
}

test "an unparseable value names the flag that carried it, and what it wanted" {
    var cfg = Config{};
    var cli = Cli{};

    const bad_channel = parseArgs(&cfg, &cli, argv(&.{ "capsper", "--audio-channel", "SIDEWAYS" })).?;
    try testing.expectEqualStrings("--audio-channel", bad_channel.flag);
    try testing.expectEqualStrings("SIDEWAYS", bad_channel.value);
    // The 64 AUX positions as a range rather than as 64 tags.
    try testing.expectEqualStrings("MONO, FL, FR, AUX0-AUX63", bad_channel.expected);

    // No override on this one, so the list comes from the enum itself.
    const bad_key = parseArgs(&cfg, &cli, argv(&.{ "capsper", "--trigger", "escape" })).?;
    try testing.expect(std.mem.startsWith(u8, bad_key.expected, "capslock, scrolllock"));

    const bad_port = parseArgs(&cfg, &cli, argv(&.{ "capsper", "--port", "http" })).?;
    try testing.expectEqualStrings("--port", bad_port.flag);
    try testing.expectEqualStrings("a number", bad_port.expected);

    const bad_mode = parseArgs(&cfg, &cli, argv(&.{ "capsper", "--on-device-lost", "panic" })).?;
    try testing.expectEqualStrings("wait, exit", bad_mode.expected);

    // An alias reports the flag it stands for, which is the one to go and read
    // about.
    const bad_alias = parseArgs(&cfg, &cli, argv(&.{ "capsper", "--pw-channel", "SIDEWAYS" })).?;
    try testing.expectEqualStrings("--audio-channel", bad_alias.flag);
}

test "a value-taking flag at the end of the line is ignored, not misread" {
    var cfg = Config{};
    var cli = Cli{};
    const err = parseArgs(&cfg, &cli, argv(&.{ "capsper", "--audio-target" }));
    try testing.expect(err == null);
    try testing.expect(cfg.audio.target == null);
}

test "the retired no-ops warn and do not stop anything else applying" {
    var cfg = Config{};
    var cli = Cli{};
    const err = parseArgs(&cfg, &cli, argv(&.{
        "capsper", "--domain-terms", "terms.txt", "--no-warmup", "--verbose",
    }));
    try testing.expect(err == null);
    try testing.expect(cfg.verbose);
}

test "expandPaths rewrites a leading tilde and leaves everything else" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cfg = Config{ .model = "~/models/n", .debug_recording = .{ .dir = "./rec" } };
    try cfg.expandPaths(arena);

    const home = std.process.getEnvVarOwned(arena, "HOME") catch null;
    if (home) |h| {
        try testing.expect(std.mem.startsWith(u8, cfg.model.?, h));
        try testing.expect(std.mem.endsWith(u8, cfg.model.?, "/models/n"));
    }
    try testing.expectEqualStrings("./rec", cfg.debug_recording.dir.?);
}

test "a bare tilde is treated as a filename, not a home directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    var cfg = Config{ .model = "~" };
    try cfg.expandPaths(arena_state.allocator());
    try testing.expectEqualStrings("~", cfg.model.?);
}
