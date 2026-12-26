const std = @import("std");
const pw = @import("pipewire_c.zig");
const posix = std.posix;

const log = std.log.scoped(.audio_capture);

/// Shared state between main thread and PipeWire callback thread.
/// Heap-allocated so the pointer remains stable for the stream's lifetime.
const StreamData = struct {
    stream: ?*pw.pw_stream = null,
    pipe_write_fd: posix.fd_t,
    /// Buffers the realtime callback could not hand over (pipe full or a
    /// short write). Counted, never logged from the realtime thread;
    /// setActive(false) reports and clears it.
    dropped_buffers: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// When the current connect was asked for, so the first buffer's
    /// arrival can be timed. Reset on every connect; 0 = not waiting.
    connect_requested_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    /// The gain asked for, kept because asking is not the same as it landing.
    ///
    /// A stream has no volume control until it is connected: `set_control`
    /// before then returns -EIO and changes nothing. Callers set the gain
    /// where it reads naturally, which is while they are setting everything
    /// else up, and that is too early. So the value is remembered here and
    /// applied again when the stream reaches `streaming`, which is the first
    /// moment the control exists.
    ///
    /// Null once it has been applied, so the state callback does its work
    /// once rather than on every transition.
    pending_gain: ?f32 = null,

    /// Set while a session target (see `useSessionTarget`) replaces the
    /// configured target. A stream error then belongs to that session only.
    session_target: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set by a stream error while a session target is in use. Read and
    /// cleared by `takeTargetFailed`.
    target_failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

pub const AudioCapture = struct {
    thread_loop: *pw.pw_thread_loop,
    stream: *pw.pw_stream,
    stream_data: *StreamData,
    channel_position: u32,
    pipe_read_fd: posix.fd_t,
    pipe_write_fd: posix.fd_t,
    monitor: ?*pw.pw_device_monitor,
    connected_to_target: bool,
    /// The configured target, put back when a session target ends.
    base_target: ?[:0]const u8 = null,
    /// When true, the hotplug monitor owns pipe_write_fd (it closes it on
    /// device removal), so deinit must not also close it.
    exit_on_lost_armed: bool = false,

    /// Default channel: PipeWire SPA_AUDIO_CHANNEL_FL.
    pub const default_channel: u32 = pw.SPA_AUDIO_CHANNEL_FL;

    /// Ask for the whole source mixed down rather than one channel of it.
    /// PipeWire's converter routes by position, so naming a real position
    /// selects that channel and drops the others; naming MONO is what makes it
    /// downmix. For a stereo monitor that is the difference between hearing
    /// the call and hearing half of it.
    pub const mono_channel: u32 = pw.SPA_AUDIO_CHANNEL_MONO;

    /// Parse channel name to SPA audio channel position constant.
    pub fn parseChannelName(name: []const u8) ?u32 {
        if (std.ascii.eqlIgnoreCase(name, "MONO")) return pw.SPA_AUDIO_CHANNEL_MONO;
        if (std.ascii.eqlIgnoreCase(name, "FL")) return pw.SPA_AUDIO_CHANNEL_FL;
        if (std.ascii.eqlIgnoreCase(name, "FR")) return pw.SPA_AUDIO_CHANNEL_FR;
        // Parse AUXn (case-insensitive prefix, numeric suffix)
        if (name.len >= 4 and std.ascii.eqlIgnoreCase(name[0..3], "AUX")) {
            const n = std.fmt.parseInt(u32, name[3..], 10) catch return null;
            if (n <= 63) return pw.spaAudioChannelAux(n);
        }
        return null;
    }

    const stream_events = pw.pw_stream_events{
        .version = 2, // PW_VERSION_STREAM_EVENTS
        .process = onProcess,
        .destroy = null,
        .state_changed = onStateChanged,
        .control_info = null,
        .io_changed = null,
        .param_changed = null,
        .add_buffer = null,
        .remove_buffer = null,
        .drained = null,
        .command = null,
        .trigger_done = null,
    };

    pub const Options = struct {
        /// Node to capture from. Null follows the desktop's default input.
        target: ?[:0]const u8 = null,
        channel: u32 = default_channel,
        /// Capture the target's *monitor* rather than the target itself.
        /// Required when the target is a sink, and quietly essential: without
        /// it the stream falls back to the default source and records the
        /// microphone instead. See `sink.zig`.
        capture_sink: bool = false,
    };

    pub fn init(opts: Options) !AudioCapture {
        const target = opts.target;
        const channel_position = opts.channel;
        // Create pipe for passing PCM from PipeWire thread to main thread.
        // The write end is non-blocking: the realtime callback must drop a
        // buffer rather than block PipeWire's thread on a full pipe. The
        // read end stays blocking; its readers poll or block on it.
        const pipe_fds = try posix.pipe();
        errdefer {
            posix.close(pipe_fds[0]);
            posix.close(pipe_fds[1]);
        }
        const write_flags = try posix.fcntl(pipe_fds[1], std.os.linux.F.GETFL, 0);
        const nonblock: usize = @as(u32, @bitCast(std.os.linux.O{ .NONBLOCK = true }));
        _ = try posix.fcntl(pipe_fds[1], std.os.linux.F.SETFL, write_flags | nonblock);

        // Initialize PipeWire library
        pw.pw_init(null, null);

        // Allocate callback data on heap (stable pointer for stream lifetime)
        const stream_data = try std.heap.page_allocator.create(StreamData);
        stream_data.* = .{ .pipe_write_fd = pipe_fds[1] };
        errdefer std.heap.page_allocator.destroy(stream_data);

        // Create thread loop (PipeWire manages the thread)
        const thread_loop = pw.pw_thread_loop_new("capsper", null) orelse {
            log.err("Failed to create PipeWire thread loop", .{});
            return error.PipeWireInitFailed;
        };
        errdefer pw.pw_thread_loop_destroy(thread_loop);

        const loop = pw.pw_thread_loop_get_loop(thread_loop);

        // Built in C: pw_properties_new is variadic, and the pairs vary with
        // whether a target was given and whether it is a sink.
        const props = pw.pw_build_capture_props(
            if (target) |t| t.ptr else null,
            @intFromBool(opts.capture_sink),
        );

        if (props == null) {
            log.err("Failed to create PipeWire properties", .{});
            return error.PipeWireInitFailed;
        }

        // Create stream (takes ownership of props). Not connected yet —
        // call setActive(true) to connect and start streaming.
        const stream = pw.pw_stream_new_simple(
            loop,
            "capsper",
            props,
            &stream_events,
            stream_data,
        ) orelse {
            log.err("Failed to create PipeWire stream", .{});
            return error.PipeWireInitFailed;
        };
        errdefer pw.pw_stream_destroy(stream);

        // Store stream pointer so the callback can access it
        stream_data.stream = stream;

        // Start the thread loop
        const start_result = pw.pw_thread_loop_start(thread_loop);
        if (start_result < 0) {
            log.err("Failed to start PipeWire thread loop: {d}", .{start_result});
            return error.PipeWireInitFailed;
        }

        // Hotplug detection, for a named source device that can be unplugged.
        // Not for a sink monitor: capsper created that sink itself, so it goes
        // away only when capsper does, and the monitor looks for Audio/Source
        // nodes anyway.
        const monitor: ?*pw.pw_device_monitor = if (target != null and !opts.capture_sink)
            pw.pw_device_monitor_create(target.?.ptr)
        else
            null;

        if (target) |t| {
            if (monitor != null) {
                log.info("PipeWire capture ready (target={s}, channel=0x{x}, device monitoring active)", .{ t, channel_position });
            } else {
                log.info("PipeWire capture ready (target={s}, channel=0x{x})", .{ t, channel_position });
            }
        } else {
            log.info("PipeWire capture ready (default source, channel=0x{x})", .{channel_position});
        }

        return .{
            .thread_loop = thread_loop,
            .stream = stream,
            .stream_data = stream_data,
            .channel_position = channel_position,
            .pipe_read_fd = pipe_fds[0],
            .pipe_write_fd = pipe_fds[1],
            .monitor = monitor,
            .connected_to_target = false,
            .base_target = target,
        };
    }

    /// Connect or disconnect the PipeWire stream. When disconnected, no
    /// source-output exists so the desktop microphone indicator disappears.
    /// On connect: if a target device has appeared since last connect, PipeWire
    /// will route to it (the stream has target.object set in its properties).
    pub fn setActive(self: *AudioCapture, active: bool) void {
        pw.pw_thread_loop_lock(self.thread_loop);
        defer pw.pw_thread_loop_unlock(self.thread_loop);
        if (active) {
            // A session target is not the configured target: the monitor's
            // view of that target says nothing about where this records.
            const session = self.stream_data.session_target.load(.monotonic);
            if (session) {} else if (self.monitor) |mon| {
                const target_here = pw.pw_device_monitor_target_available(mon) != 0;
                if (!self.connected_to_target and target_here) {
                    log.info("Target device now available, switching to it", .{});
                }
                self.connected_to_target = target_here;
            }
            self.stream_data.connect_requested_ns.store(@intCast(std.time.nanoTimestamp()), .monotonic);
            _ = pw.pw_connect_capture(self.stream, 16000, self.channel_position);
            if (session) {
                log.info("PipeWire capture connected (session target)", .{});
            } else if (self.monitor != null) {
                if (self.connected_to_target) {
                    log.info("PipeWire capture connected (target device)", .{});
                } else {
                    log.info("PipeWire capture connected (fallback — target device not available)", .{});
                }
            }
        } else {
            _ = pw.pw_stream_disconnect(self.stream);
            self.stream_data.connect_requested_ns.store(0, .monotonic);
            const dropped = self.stream_data.dropped_buffers.swap(0, .monotonic);
            if (dropped > 0) {
                log.warn("dropped {d} capture buffer(s) the consumer did not read in time", .{dropped});
            }
        }
    }

    /// Capture from `target` for one session, or go back to the configured
    /// target when it is null. A session target does not fall back to the
    /// default source: if it is missing, the stream fails, and
    /// `takeTargetFailed` reports it.
    ///
    /// Stream properties go into the node when the stream connects. So call
    /// this while the stream is disconnected, or set `reconnect` to
    /// disconnect and connect again around the change (low-latency mode).
    pub fn useSessionTarget(self: *AudioCapture, target: ?[:0]const u8, reconnect: bool) void {
        pw.pw_thread_loop_lock(self.thread_loop);
        defer pw.pw_thread_loop_unlock(self.thread_loop);
        if (reconnect) _ = pw.pw_stream_disconnect(self.stream);
        const t: ?[*:0]const u8 = if (target) |x| x.ptr else if (self.base_target) |b| b.ptr else null;
        if (pw.pw_stream_set_capture_target(self.stream, t, @intFromBool(target != null)) < 0) {
            log.warn("could not change the capture target", .{});
        }
        self.stream_data.session_target.store(target != null, .monotonic);
        self.stream_data.target_failed.store(false, .monotonic);
        if (reconnect) {
            self.stream_data.connect_requested_ns.store(@intCast(std.time.nanoTimestamp()), .monotonic);
            _ = pw.pw_connect_capture(self.stream, 16000, self.channel_position);
        }
    }

    /// True while a session target replaces the configured target.
    pub fn hasSessionTarget(self: *const AudioCapture) bool {
        return self.stream_data.session_target.load(.monotonic);
    }

    /// True once after a stream error while a session target was in use.
    pub fn takeTargetFailed(self: *AudioCapture) bool {
        return self.stream_data.target_failed.swap(false, .monotonic);
    }

    /// Set software gain on the PipeWire capture stream (1.0 = unity, 4.0 = ~12 dB boost).
    /// Set the level on a source node itself, by name, rather than on one
    /// capture of it.
    ///
    /// Before the echo canceller, which reads the node, and shared by every
    /// path: dictation has no canceller and this works the same for it. The
    /// cost is that this is the level every application sees, and WirePlumber
    /// saves it, so it outlives the process.
    ///
    /// Linear, matching `setGain`: 1.0 is unity. PipeWire clamps it to 10x.
    pub fn setSourceVolume(node_name: [:0]const u8, volume: f32) bool {
        if (pw.pw_set_source_volume(node_name.ptr, volume) == 0) return true;
        log.warn("could not set the level on source '{s}'", .{node_name});
        return false;
    }

    /// Returns false when PipeWire would not take it, which happens when the
    /// stream is not connected yet. The value is remembered and applied when
    /// it is, so a caller setting the calibrated gain during startup gets what
    /// it asked for rather than silence about not getting it.
    pub fn setGain(self: *AudioCapture, gain: f32) bool {
        pw.pw_thread_loop_lock(self.thread_loop);
        defer pw.pw_thread_loop_unlock(self.thread_loop);

        if (pw.pw_set_stream_gain(self.stream, gain, 1) == 0) {
            self.stream_data.pending_gain = null;
            return true;
        }

        self.stream_data.pending_gain = gain;
        return false;
    }

    /// Reconnect the capture stream to the target device. Called by the device
    /// monitor when the target (re)appears after startup — e.g. the user powers
    /// on the mic after login. In low-latency always-active mode the stream is
    /// never corked/reconnected by PTT, so the monitor drives the re-route here.
    /// Runs on the monitor's thread loop, so it locks the stream's own loop.
    fn reconnectToTarget(self: *AudioCapture) void {
        pw.pw_thread_loop_lock(self.thread_loop);
        defer pw.pw_thread_loop_unlock(self.thread_loop);
        // A session target owns the stream until its session ends. Moving the
        // stream now would take it off the headset mid-session.
        if (self.stream_data.session_target.load(.monotonic)) return;
        log.info("Target device appeared — reconnecting capture to it", .{});
        _ = pw.pw_stream_disconnect(self.stream);
        _ = pw.pw_connect_capture(self.stream, 16000, self.channel_position);
        self.connected_to_target = true;
        log.info("PipeWire capture connected (target device)", .{});
    }

    fn onTargetAppeared(ctx: ?*anyopaque) callconv(.c) void {
        const self: *AudioCapture = @ptrCast(@alignCast(ctx.?));
        self.reconnectToTarget();
    }

    /// Arm monitor-driven reconnect: when the target device appears after
    /// startup, re-route the stream to it without waiting for a PTT press.
    /// Used in low-latency (always-active) mode, where the stream is never
    /// corked/reconnected per press. Must be called after the AudioCapture has
    /// its final address (the monitor holds `self` as callback context).
    pub fn armTargetReconnect(self: *AudioCapture) void {
        if (self.monitor) |mon| {
            pw.pw_device_monitor_set_on_appeared(mon, onTargetAppeared, self);
        }
    }

    /// Enable exit-on-device-lost: when the target device is removed, close the
    /// audio pipe so the server's ChunkedReader gets EOF and exits cleanly.
    pub fn setExitOnDeviceLost(self: *AudioCapture) void {
        if (self.monitor) |mon| {
            pw.pw_device_monitor_set_exit_on_lost(mon, self.pipe_write_fd);
            self.exit_on_lost_armed = true;
        }
    }

    pub fn getFd(self: *const AudioCapture) posix.fd_t {
        return self.pipe_read_fd;
    }

    pub fn deinit(self: *AudioCapture) void {
        if (self.monitor) |mon| pw.pw_device_monitor_destroy(mon);
        pw.pw_thread_loop_stop(self.thread_loop);
        pw.pw_stream_destroy(self.stream);
        pw.pw_thread_loop_destroy(self.thread_loop);
        posix.close(self.pipe_read_fd);
        // pipe_write_fd may be closed out-of-band: onStateChanged (stream error)
        // nulls stream_data.pipe_write_fd; the hotplug monitor (when exit-on-lost
        // is armed) closes it on device removal WITHOUT nulling the field. In the
        // armed case the monitor owns the fd, so we must not close it here — a
        // double-close panics (EBADF); a leaked fd at process exit is harmless.
        if (!self.exit_on_lost_armed and self.stream_data.pipe_write_fd != -1) {
            posix.close(self.pipe_write_fd);
        }
        std.heap.page_allocator.destroy(self.stream_data);
        pw.pw_deinit();
    }
};

/// PipeWire state_changed callback — runs in PipeWire's thread.
/// On stream error (e.g. source node destroyed), closes the pipe write fd
/// so the server's read() returns EOF instead of hanging.
fn onStateChanged(userdata: ?*anyopaque, _: pw.pw_stream_state, state: pw.pw_stream_state, err: ?[*:0]const u8) callconv(.c) void {
    const data: *StreamData = @ptrCast(@alignCast(userdata orelse return));

    // Streaming is the first state in which the stream has a volume control,
    // so it is the first moment a gain asked for during setup can be given.
    // Already locked: this runs on PipeWire's own thread.
    if (state == pw.PW_STREAM_STATE_STREAMING) {
        if (data.pending_gain) |gain| {
            if (data.stream) |stream| {
                if (pw.pw_set_stream_gain(stream, gain, 1) == 0) {
                    data.pending_gain = null;
                    log.info("gain {d:.1}x applied", .{gain});
                } else {
                    log.warn("PipeWire would not take a gain of {d:.1}x", .{gain});
                }
            }
        }
    }

    // PW_STREAM_STATE_ERROR = -1
    if (state == pw.PW_STREAM_STATE_ERROR) {
        if (err) |e| {
            log.warn("PipeWire stream error: {s}", .{e});
        } else {
            log.warn("PipeWire stream error (no details)", .{});
        }
        // A session target failed, for example because its node went away.
        // That ends the session, not dictation: keep the pipe open, so the
        // next press on the configured target still works.
        if (data.session_target.load(.monotonic)) {
            data.target_failed.store(true, .monotonic);
            return;
        }
        // Close pipe write fd → server's ChunkedReader.read() returns EOF
        if (data.pipe_write_fd != -1) {
            posix.close(data.pipe_write_fd);
            data.pipe_write_fd = -1;
        }
    }
}

/// PipeWire process callback — runs in PipeWire's realtime thread.
/// Dequeues captured audio buffers and writes raw S16_LE PCM to the pipe.
fn onProcess(userdata: ?*anyopaque) callconv(.c) void {
    const data: *StreamData = @ptrCast(@alignCast(userdata orelse return));
    const stream = data.stream orelse return;
    if (data.pipe_write_fd == -1) return; // fd closed by onStateChanged

    const pw_buf: *pw.pw_buffer = pw.pw_stream_dequeue_buffer(stream) orelse return;
    defer _ = pw.pw_stream_queue_buffer(stream, pw_buf);

    const spa_buf = pw_buf.buffer orelse return;
    if (spa_buf.*.n_datas == 0) return;

    const d = &spa_buf.*.datas[0];
    const chunk = d.chunk orelse return;
    if (chunk.*.size == 0) return;

    const base: [*]u8 = @ptrCast(d.data orelse return);
    const audio_data = base[chunk.*.offset..][0..chunk.*.size];

    // First buffer after a connect: report how long the stream took to
    // deliver. In per-press mode this is the window in which speech is
    // never sampled, so it is the number to watch for lost first words.
    const requested_ns = data.connect_requested_ns.swap(0, .monotonic);
    if (requested_ns != 0) {
        const elapsed_ms = @divTrunc(@as(i64, @intCast(std.time.nanoTimestamp())) - requested_ns, std.time.ns_per_ms);
        log.info("capture first buffer {d} ms after connect", .{elapsed_ms});
    }

    // Write to pipe — the write end is non-blocking. Loop over short
    // writes; on WouldBlock the main thread isn't reading fast enough,
    // so count the drop and move on rather than stall this thread.
    var written: usize = 0;
    while (written < audio_data.len) {
        const n = posix.write(data.pipe_write_fd, audio_data[written..]) catch {
            _ = data.dropped_buffers.fetchAdd(1, .monotonic);
            return;
        };
        if (n == 0) {
            _ = data.dropped_buffers.fetchAdd(1, .monotonic);
            return;
        }
        written += n;
    }
}
