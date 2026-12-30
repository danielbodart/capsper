const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const nemo_mel = @import("shared/nemo_mel.zig");
const nemotron_tokenizer = @import("shared/tokenizer.zig");
const backend = @import("backend/init.zig");
const pipeline_mod = @import("backend/pipeline.zig");
const Pipeline = pipeline_mod.Pipeline;
const server_mod = @import("shared/server.zig");
const Server = server_mod.Server;
const PipelineFactory = server_mod.PipelineFactory;
const TypeCallback = server_mod.TypeCallback;
const AudioCapture = @import("platform/audio.zig").AudioCapture;
const OutputDuck = @import("platform/output_duck.zig").OutputDuck;
const BluetoothVoice = @import("platform/bt_voice.zig").BluetoothVoice;
const bt_voice_session = @import("shared/bt_voice_session.zig");
const input_mod = @import("platform/input.zig");
const InputHandler = input_mod.InputHandler;
const utils = @import("shared/utils.zig");
const audio_detect = @import("platform/detect.zig");
const Recorder = @import("shared/recorder.zig").Recorder;
const config = @import("shared/config.zig");
const config_docs = @import("shared/config_docs.zig");
const sink_mod = @import("platform/sink.zig");
const VirtualSink = sink_mod.VirtualSink;
const SinkWatch = sink_mod.SinkWatch;
const meeting_runner = @import("shared/meeting_runner.zig");
const room_runner = @import("shared/room_runner.zig");
const status = @import("shared/status.zig");
const http_server = @import("shared/http_server.zig");

/// The speakers, turned down while the trigger is held. Module-level because
/// the input handler takes a bare function and this is what it reaches.
var duck: ?OutputDuck = null;
var duck_gain: f32 = 1;

/// The trigger's callback when `trigger.duck_output` is set. Only the trigger
/// comes through here -- an always-live capsper calls `setLive` itself and
/// would otherwise hold the speakers down for as long as it ran -- and the room
/// latch never does, because latching is not holding.
fn liveWithDuck(live: bool) void {
    // Connect capture first: in per-press mode every millisecond before
    // setLive is speech never sampled. Ducking still lands during the
    // stream's connect time, before its first buffer can arrive.
    server_mod.setLive(live);
    if (live) {
        if (!duck.?.hold(duck_gain)) {
            std.debug.print("No output to turn down yet; the speakers stay as they are\n", .{});
        }
    } else {
        duck.?.release();
    }
}

pub fn main() !void {
    // First, so an uptime counts from the process rather than from whenever
    // the last slow thing finished starting.
    status.started_at_ns.store(@intCast(std.time.nanoTimestamp()), .monotonic);

    var gpa = std.heap.GeneralPurposeAllocator(.{ .enable_memory_limit = true }){};
    defer _ = gpa.deinit();
    var ts_allocator = std.heap.ThreadSafeAllocator{ .child_allocator = gpa.allocator() };
    const allocator = ts_allocator.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    // Settings and the strings they point at live here for the whole run.
    // An arena because a parsed Config mixes allocated strings with the static
    // defaults of the fields the file left out, and only the arena can free
    // that mixture without knowing which is which.
    var cfg_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer cfg_arena_state.deinit();
    const cfg_arena = cfg_arena_state.allocator();

    // argv, minus the mutability the parser does not need.
    const argv: []const [:0]const u8 = @ptrCast(args);

    // The file is read first and the flags are applied over it, so a flag
    // always wins for one run. Finding --config therefore has to happen before
    // the general parse, which is why it gets its own scan.
    const explicit_config = config.configPathFromArgs(argv);
    // Kept, because the console saves settings back to wherever they came
    // from. Null only when there is no HOME and no XDG_CONFIG_HOME to build a
    // default from, which the console then says rather than guessing.
    const config_path = explicit_config orelse config.defaultPath(cfg_arena) catch null;
    var cfg = config.Config{};
    if (config_path) |path| {
        if (config.load(cfg_arena, path)) |loaded| {
            if (loaded) |c| {
                cfg = c;
            } else if (explicit_config != null) {
                // Defaults are fine when nobody asked for a file, but a path
                // given explicitly and not there is a mistake.
                std.debug.print("Config file not found: {s}\n", .{path});
                std.process.exit(1);
            }
        } else |_| std.process.exit(1);
    }

    var cli = config.Cli{};
    if (config.parseArgs(&cfg, &cli, argv)) |arg_err| {
        config.reportArgError(arg_err);
        std.process.exit(1);
    }
    // Asked for outright, or asked for by saying nothing at all. Before
    // anything that can fail on the settings themselves: someone reaching for
    // the usage is the last person to be handed an error about a trigger key
    // their platform does not have.
    if (cli.show_help or args.len == 1) {
        try printUsage();
        return;
    }

    // Before expandPaths, so a `~/` the user wrote is still a `~/` when it is
    // written back out. Nothing else has run yet either, so this reports the
    // settings and not the state of a half-started service.
    if (cli.write_config) {
        var buf: [4096]u8 = undefined;
        var out = std.fs.File.stdout().writer(&buf);
        try config_docs.write(&cfg, &out.interface);
        try out.interface.flush();
        return;
    }

    // A copy taken before the expansion, and the console's settings form shows
    // and saves this one. `expandPaths` reassigns each path field to a fresh
    // absolute string, so this keeps the originals -- and a `~/` the user
    // wrote stays a `~/` when it is written back rather than becoming one
    // machine's home directory. It is the same reason `--write-config` runs
    // above this line.
    const cfg_as_written = cfg;

    try cfg.expandPaths(cfg_arena);

    if (cli.show_version) {
        std.debug.print("capsper {s}\n", .{build_options.version});
        return;
    }

    // Channel names are platform-agnostic in the config and platform-specific
    // in the capture layer, so resolve once, here, and fail loudly rather than
    // carrying an unmappable name any further.
    const audio_channel = AudioCapture.parseChannelName(@tagName(cfg.audio.channel)) orelse {
        std.debug.print("Channel {s} is not available on this platform\n", .{@tagName(cfg.audio.channel)});
        return;
    };

    // Trigger key names are platform-agnostic in the config too, and unlike
    // channels some of them genuinely do not exist everywhere.
    const trigger_key: ?u16 = if (cfg.trigger.key) |k|
        input_mod.parseTriggerKey(@tagName(k)) orelse {
            std.debug.print("Trigger key {s} is not available on this platform\n", .{@tagName(k)});
            std.debug.print("Supported: capslock, scrolllock, numlock, " ++
                (if (builtin.os.tag == .linux) "pause, " else "") ++
                "f13-f20" ++
                (if (builtin.os.tag == .linux) ", f21-f24" else "") ++
                "\n", .{});
            return;
        }
    else
        null;

    // Audio detect utility command (early exit, no model loading needed)
    if (cli.audio_detect) {
        audio_detect.detectChannel(allocator, cfg.audio.target, cfg.audio.detect_duration);
        return;
    }

    // Determine run mode from flags:
    // --audio-target (or --trigger which requires audio) → local capture
    // --port → TCP server
    // Both can be active simultaneously.
    const want_local = cfg.audio.target != null or trigger_key != null;
    const want_tcp = cfg.tcp.port != null;
    const want_meeting = cfg.meeting.enabled;
    const want_http = cfg.http.port != null;

    if (!want_local and !want_tcp and !want_meeting and !want_http and
        cli.stream == null and cli.transcribe == null and !cli.dry_run)
    {
        try printUsage();
        return;
    }

    // An unset model path means the copy shipped beside the binary, which is
    // what makes an unpacked dist tarball run without configuring anything.
    //
    // Resolved up here rather than beside the load it feeds, because it is
    // path arithmetic and the console reports it: naming the model capsper is
    // reading is most useful while it is still reading it.
    const exe_dir = std.fs.selfExeDirPathAlloc(allocator) catch null;
    defer if (exe_dir) |d| allocator.free(d);

    const resolved_model_path: [:0]const u8 = cfg.model orelse blk: {
        const d = exe_dir orelse break :blk "../models/nemotron";
        break :blk std.fs.path.joinZ(cfg_arena, &.{ d, "../models/nemotron" }) catch "../models/nemotron";
    };

    // Before the model, the sink and the devices, because none of those are
    // needed to answer and all of them take time. A minute of model reading
    // is exactly when someone wants to be told that is what is happening.
    //
    // It fails loudly rather than quietly: this port was asked for by name,
    // and something else already holding it is worth stopping over rather
    // than discovering later by finding nothing at the address.
    //
    // Not for a one-shot: `--transcribe` and `--stream` read a file and
    // leave, and a console that exists for the length of that is a port
    // taken for nobody to look at.
    const run_http = want_http and !cli.dry_run and
        cli.stream == null and cli.transcribe == null;
    if (run_http) try http_server.start(allocator, .{
        .cfg = &cfg,
        .as_written = &cfg_as_written,
        .config_path = config_path,
        .list_devices = audio_detect.listSources,
        .port = cfg.http.port.?,
        .bind = cfg.http.bind,
        .version = build_options.version,
        .backend = @tagName(build_options.backend),
        .model = resolved_model_path,
    });

    // The sink goes up before the model loads, so it is in the output picker
    // while the model is still being read rather than a minute later.
    var sink: ?VirtualSink = null;
    if (want_meeting and !cli.dry_run) {
        sink = VirtualSink.init(cfg.meeting.sink_name, cfg.meeting.sink_description, cfg.meeting.output) catch |err| {
            std.debug.print("Failed to create virtual sink '{s}': {}\n", .{ cfg.meeting.sink_name, err });
            return;
        };
        status.sink_up.store(true, .monotonic);
    }
    defer if (sink) |*s| s.deinit();

    // Load Nemotron model
    std.debug.print("Loading Nemotron model from: {s}\n", .{resolved_model_path});

    // Load shared resources (filterbank, tokenizer, context graph)
    const fb_path = std.fs.path.joinZ(allocator, &.{ resolved_model_path, "filterbank.bin" }) catch {
        std.debug.print("Failed to build filterbank path\n", .{});
        return;
    };
    defer allocator.free(fb_path);
    const nemo_filterbank = nemo_mel.loadFilterbank(allocator, fb_path) catch |err| {
        std.debug.print("Failed to load filterbank: {}\n", .{err});
        return;
    };
    defer allocator.free(@as([*]u8, @ptrCast(@constCast(nemo_filterbank.ptr)))[0 .. nemo_filterbank.len * @sizeOf(f32)]);

    const tok_path = std.fs.path.joinZ(allocator, &.{ resolved_model_path, "tokens.txt" }) catch {
        std.debug.print("Failed to build tokens path\n", .{});
        return;
    };
    defer allocator.free(tok_path);
    const tok_file = std.fs.cwd().openFile(tok_path, .{}) catch |err| {
        std.debug.print("Failed to open tokens.txt: {}\n", .{err});
        return;
    };
    defer tok_file.close();
    const nemo_tokens_data = tok_file.readToEndAlloc(allocator, 1024 * 1024) catch |err| {
        std.debug.print("Failed to read tokens.txt: {}\n", .{err});
        return;
    };
    defer allocator.free(nemo_tokens_data);
    var nemo_token_map = nemotron_tokenizer.loadTokenMap(nemo_tokens_data);

    // Load ASR backend (selected at compile time via -Dbackend)
    var backend_state = backend.load(allocator, resolved_model_path, nemo_filterbank, &nemo_token_map, cfg.verbose) orelse return;
    defer backend_state.deinit();
    const pipeline_factory = PipelineFactory{ .backend = backend_state };

    warmup(allocator, pipeline_factory);

    // --stream-wav: feed WAV through the streaming pipeline (no PTT, no VAD)
    if (cli.stream) |swf| {
        const file = std.fs.cwd().openFile(swf, .{}) catch |err| {
            std.debug.print("Failed to open WAV file '{s}': {}\n", .{ swf, err });
            return;
        };

        // Seek past standard 44-byte WAV header to the PCM data.
        file.seekTo(44) catch |err| {
            std.debug.print("Failed to seek in WAV file '{s}': {}\n", .{ swf, err });
            file.close();
            return;
        };

        // Reading a file is not capturing audio, so the settings that only
        // describe a live microphone are forced off rather than inherited.
        var stream_cfg = cfg;
        stream_cfg.tcp.port = null;
        stream_cfg.audio.gain = 1.0;
        stream_cfg.audio.auto_gain = false;
        stream_cfg.trigger.low_latency = false;
        stream_cfg.audio.on_device_lost = .wait;

        var server2 = Server.init(allocator, pipeline_factory, .{
            .cfg = &stream_cfg,
            .audio_channel = audio_channel,
        });
        server2.handleDataStream(file.handle, 1) catch |err| {
            std.debug.print("Stream error: {}\n", .{err});
        };
        file.close();
        return;
    }

    // --transcribe: feed WAV through the streaming pipeline, output plain text
    if (cli.transcribe) |tfile| {
        const file = std.fs.cwd().openFile(tfile, .{}) catch |err| {
            std.debug.print("Failed to open WAV file '{s}': {}\n", .{ tfile, err });
            return;
        };
        defer file.close();

        const data = file.readToEndAlloc(allocator, 100 * 1024 * 1024) catch |err| {
            std.debug.print("Failed to read WAV file: {}\n", .{err});
            return;
        };
        defer allocator.free(data);

        const header = utils.parseWavHeader(data) catch |err| {
            std.debug.print("Failed to parse WAV header: {}\n", .{err});
            return;
        };
        const samples = utils.wavToFloat(allocator, data, header) catch |err| {
            std.debug.print("Failed to convert WAV to float: {}\n", .{err});
            return;
        };
        defer allocator.free(samples);

        const pipeline = pipeline_factory.create(allocator) catch |err| {
            std.debug.print("Failed to create pipeline: {}\n", .{err});
            return;
        };
        defer {
            pipeline.deinit();
            allocator.destroy(pipeline);
        }

        if (pipeline.transcribe(samples, true, null) catch |err| {
            std.debug.print("Transcription failed: {}\n", .{err});
            return;
        }) |result| {
            defer allocator.free(result.text);
            defer allocator.free(result.words);
            defer allocator.free(result.tokens);
            defer allocator.free(result.token_frames);
            _ = std.posix.write(1, result.text) catch {};
            _ = std.posix.write(1, "\n") catch {};
        }
        return;
    }

    // Initialize input handler (if --trigger specified, skip in dry-run)
    var input_handler: ?InputHandler = null;
    var type_callback: ?TypeCallback = null;

    if (!cli.dry_run) {
        if (trigger_key) |tkey| {
            // Before the handler, which is handed a different callback when
            // there is an output to turn down. Not fatal: dictation with the
            // speakers at full volume still dictates.
            if (cfg.trigger.duck_output) |fraction| {
                duck_gain = utils.sliderToGain(fraction);
                duck = OutputDuck.init() catch |err| blk: {
                    std.debug.print("Turning the speakers down while dictating is unavailable: {}\n", .{err});
                    break :blk null;
                };
            }
            std.debug.print("Initializing input handler (trigger=keycode {d})\n", .{tkey});
            input_handler = InputHandler.init(.{
                .trigger_key = tkey,
                .trigger_passthrough = cfg.trigger.passthrough,
                .virtual_keyboards = cfg.trigger.virtual_keyboards,
                .type_delay_us = cfg.trigger.type_delay_us,
                .live_fn = if (duck != null) &liveWithDuck else &server_mod.setLive,
                .room = &room_runner.wanted,
            }) catch |err| {
                std.debug.print("Failed to init input handler: {}\n", .{err});
                if (builtin.os.tag == .linux) {
                    std.debug.print("Check: is user in 'input' group? Is /dev/uinput accessible?\n", .{});
                }
                std.process.exit(1);
            };
            type_callback = .{
                .context = @ptrCast(&input_handler.?),
                .func = &InputHandler.typeTextCallback,
            };
        }

        // With trigger key: start not-live (trigger press goes live)
        // Without trigger key but with audio target: start live (always on)
        if (trigger_key != null) {
            server_mod.setLive(false);
        } else if (want_local) {
            server_mod.setLive(true);
        }
    }
    defer {
        if (input_handler != null) input_handler.?.deinit();
        if (duck) |*d| d.deinit();
    }

    if (cli.dry_run) {
        std.debug.print("Dry run complete\n", .{});
        return;
    }

    // Create recorder if --record-dir specified
    var recorder_storage: Recorder = undefined;
    var recorder: ?*Recorder = null;
    if (cfg.debug_recording.dir) |rdir| {
        recorder_storage = Recorder.init(allocator, rdir, cfg.debug_recording.keep, build_options.version, switch (cfg.debug_recording.detail) {
            .minimal => .minimal,
            .debug => .debug,
        }) catch |err| {
            std.debug.print("Failed to open record directory '{s}': {}\n", .{ rdir, err });
            return;
        };
        recorder = &recorder_storage;
    }
    defer if (recorder) |rec| rec.deinit();

    // Start input handler thread (after warmup, before server)
    if (input_handler != null) {
        try input_handler.?.start();
    }

    // The talk button of a Bluetooth headset, as a second trigger. On its own
    // thread, never on the input thread: it waits on PipeWire and on a clock.
    if (cfg.trigger.bluetooth_voice and !cli.dry_run) {
        if (trigger_key == null) {
            std.debug.print("trigger.bluetooth_voice needs trigger.key; ignoring it\n", .{});
        } else if (std.Thread.spawn(.{}, runBluetoothVoice, .{cfg.trigger.bluetooth_voice_silence_ms})) |t| {
            t.detach();
        } else |err| {
            std.debug.print("Could not start the Bluetooth voice trigger: {}\n", .{err});
        }
    }

    // Meeting capture runs beside dictation and the TCP server rather than
    // instead of them, because the case for it is ordinary: mute yourself in a
    // call, dictate a note about what was just said into another window, and
    // let the meeting go on being recorded throughout. The model is already
    // shared across concurrent pipelines, so a third caller costs its own
    // decoder state and nothing else.
    //
    // On its own thread because `server.run()` does not return while there is
    // anything for it to serve. When meeting capture is the only thing
    // enabled, it returns immediately and the `join` below is what keeps the
    // process alive instead.
    //
    // Either way the process stays up for as long as it is left running, and
    // the loop inside waits for a call rather than expecting one: the sink is
    // in the graph from startup, sessions open whenever something plays into
    // it, and nothing has to be started or restarted in time with a meeting.
    // Days of silence between two calls is the ordinary case, not a lapse.
    // Room capture rides on the trigger key and on nothing else: no sink to
    // watch, no port to open, no setting to turn on. If there is a key to
    // latch it with, the thread that answers the latch is up, and until
    // somebody presses ctrl+trigger it costs one atomic read every 200ms.
    var room_thread: ?std.Thread = null;
    if (trigger_key != null and !cli.dry_run) {
        room_thread = std.Thread.spawn(.{}, runRoom, .{
            allocator, &cfg, audio_channel, pipeline_factory,
        }) catch |err| blk: {
            std.debug.print("Could not start room capture: {}\n", .{err});
            break :blk null;
        };
    }

    var meeting_thread: ?std.Thread = null;
    if (want_meeting and !cli.dry_run) {
        meeting_thread = std.Thread.spawn(.{}, runMeeting, .{
            allocator, &cfg, audio_channel, pipeline_factory,
        }) catch |err| blk: {
            std.debug.print("Could not start meeting capture: {}\n", .{err});
            break :blk null;
        };
    }

    // Start server
    var server = Server.init(allocator, pipeline_factory, .{
        .cfg = &cfg,
        .audio_channel = audio_channel,
        .want_local = want_local,
        .type_callback = type_callback,
        .recorder = recorder,
    });
    try server.run();

    if (meeting_thread) |t| t.join();
    if (room_thread) |t| t.join();

    // With the console the only thing asked for, `server.run()` has nothing
    // to serve and returns at once, and there is no thread to join -- the
    // accept loop is detached. Park here instead, because a capsper you
    // turned on to look at its settings should still be there when you do.
    if (run_http and !want_local and !want_tcp and !want_meeting) {
        while (true) std.Thread.sleep(std.time.ns_per_hour);
    }
}

/// Start and end push-to-talk sessions from a Bluetooth headset's talk button.
///
/// PipeWire callbacks run on the watcher's own thread loop. The decisions and
/// the silence clock run here, every 100 ms or when the watcher says
/// something changed. The headset sends nothing on release, so the session
/// ends on silence, or when the headset clears the flag.
///
/// Never ducks the output: this calls `setLiveFrom`, not `liveWithDuck`.
fn runBluetoothVoice(silence_ms: u32) void {
    var bt = BluetoothVoice.init() catch |err| {
        std.debug.print("Bluetooth voice trigger unavailable: {}\n", .{err});
        return;
    };
    defer bt.deinit();
    std.debug.print("Bluetooth voice trigger ready (silence {d} ms)\n", .{silence_ms});

    var trig = bt_voice_session.VoiceTrigger{
        .silence_ns = bt_voice_session.silenceNs(silence_ms),
    };
    if (silence_ms < bt_voice_session.min_silence_ms) {
        std.debug.print("trigger.bluetooth_voice_silence_ms {d} is too short; using {d}\n", .{
            silence_ms, bt_voice_session.min_silence_ms,
        });
    }
    // The node of the headset that owns the live session.
    var owner_buf: [128]u8 = undefined;
    var owner: ?[:0]const u8 = null;
    var node_buf: [128]u8 = undefined;

    while (true) {
        var fds = [_]std.posix.pollfd{.{ .fd = bt.fd(), .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&fds, 100) catch 0;
        bt.drain();

        const live = trig.state == .live;
        const node = bt.activeNode(if (live) owner else null, &node_buf);
        // While live, only the owner counts: a different headset is a false.
        const voice = node != null and (!live or std.mem.eql(u8, node.?, owner.?));

        var decision: bt_voice_session.VoiceTrigger.Decision = .none;
        var reason: []const u8 = if (voice) "silence" else "headset";
        if (live and server_mod.sessionTargetFailed()) {
            decision = trig.abandon();
            reason = "capture failed";
        } else {
            decision = trig.step(voice, server_mod.monotonicNs(), server_mod.last_speech_ns.load(.monotonic));
        }

        switch (decision) {
            .start => {
                const n = node.?;
                @memcpy(owner_buf[0..n.len], n);
                owner_buf[n.len] = 0;
                owner = owner_buf[0..n.len :0];
                std.debug.print("bluetooth voice: started on {s}\n", .{owner.?});
                server_mod.setLiveFrom(.bluetooth, true, owner.?);
            },
            .end => {
                std.debug.print("bluetooth voice: ended on {s} ({s})\n", .{ owner.?, reason });
                server_mod.setLiveFrom(.bluetooth, false, null);
                owner = null;
            },
            .none => {},
        }
    }
}

/// `room_runner.run` with its error swallowed, for the same reason as
/// `runMeeting` below.
fn runRoom(
    allocator: std.mem.Allocator,
    cfg: *const config.Config,
    audio_channel: u32,
    factory: PipelineFactory,
) void {
    room_runner.run(allocator, cfg, audio_channel, factory) catch {};
}

/// `meeting_runner.run` with its error swallowed, because a thread entry point
/// that fails has nobody to return to. It already logs whatever went wrong.
fn runMeeting(
    allocator: std.mem.Allocator,
    cfg: *const config.Config,
    audio_channel: u32,
    factory: PipelineFactory,
) void {
    meeting_runner.run(allocator, cfg, audio_channel, factory) catch {};
}

/// Prime the pipeline on a short known file so the first real utterance does
/// not pay for CoreML ANE warm-up or the first ORT session's setup. The file ships
/// beside the binary; if it is missing there is nothing to warm up and nothing
/// to say about it, so every failure here is silent by design.
fn warmup(allocator: std.mem.Allocator, factory: PipelineFactory) void {
    const bin_dir = std.fs.selfExeDirPathAlloc(allocator) catch return;
    defer allocator.free(bin_dir);
    const path = std.fs.path.joinZ(allocator, &.{ bin_dir, "jfk.wav" }) catch return;
    defer allocator.free(path);

    const file = std.fs.cwd().openFile(path, .{}) catch return;
    defer file.close();
    const data = file.readToEndAlloc(allocator, 100 * 1024 * 1024) catch return;
    defer allocator.free(data);

    const header = utils.parseWavHeader(data) catch return;
    const samples = utils.wavToFloat(allocator, data, header) catch return;
    defer allocator.free(samples);

    const started = std.time.nanoTimestamp();
    const pipeline = factory.create(allocator) catch return;
    defer {
        pipeline.deinit();
        allocator.destroy(pipeline);
    }

    if (pipeline.transcribe(samples, true, null) catch null) |result| {
        allocator.free(result.text);
        allocator.free(result.words);
        allocator.free(result.tokens);
        allocator.free(result.token_frames);
    }

    const ms: u64 = @intCast(@divTrunc(std.time.nanoTimestamp() - started, 1_000_000));
    std.debug.print("Warmup complete ({d}.{d:0>1}s)\n", .{ ms / 1000, (ms % 1000) / 100 });
}

/// The usage, which is not written here: `config_docs.writeUsage` builds it
/// out of the flag table and the doc comments beside the settings those flags
/// write. A hand-written copy lived here once and had drifted from the flags
/// it described.
fn printUsage() !void {
    var buf: [4096]u8 = undefined;
    var out = std.fs.File.stdout().writer(&buf);
    try config_docs.writeUsage(&out.interface);
    try out.interface.flush();
}
