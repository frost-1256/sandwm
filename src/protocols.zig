pub const manager = @import("protocols/manager.zig");
pub const display = @import("protocols/display.zig");
pub const shell = @import("protocols/shell.zig");
pub const session_lock = @import("protocols/session_lock.zig");
pub const input_ext = @import("protocols/input_ext.zig");

pub const ProtocolManager = manager.ProtocolManager;
pub const ForeignToplevel = manager.ForeignToplevel;
pub const LockSurface = manager.LockSurface;
pub const LockHit = manager.LockHit;
