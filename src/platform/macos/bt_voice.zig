// src/platform/macos/bt_voice.zig — not implemented here.
//
// The Bluetooth voice trigger reads a flag that PipeWire publishes, so it is
// Linux only. The setting is accepted and does nothing on macOS.

pub const BluetoothVoice = struct {
    pub fn init() !BluetoothVoice {
        return error.BluetoothVoiceUnavailable;
    }

    pub fn deinit(_: *BluetoothVoice) void {}

    pub fn fd(_: *const BluetoothVoice) i32 {
        return -1;
    }

    pub fn drain(_: *BluetoothVoice) void {}

    pub fn activeNode(_: *BluetoothVoice, _: ?[:0]const u8, _: *[128]u8) ?[:0]const u8 {
        return null;
    }
};
