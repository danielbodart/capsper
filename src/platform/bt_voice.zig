const builtin = @import("builtin");
const impl = if (builtin.os.tag == .macos)
    @import("macos/bt_voice.zig")
else
    @import("linux/bt_voice.zig");

pub const BluetoothVoice = impl.BluetoothVoice;
