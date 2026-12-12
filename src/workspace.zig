//! Workspace state.
//!
//! sandwm keeps nine workspaces (1-indexed). Each workspace owns its layout
//! selection, master-stack parameters, tiling order and the id of the window
//! to restore focus to when the workspace becomes active again.

const std = @import("std");
const types = @import("layout/types.zig");

pub const MAX_WORKSPACES: u32 = 9;

pub const DEFAULT_MASTER_RATIO: f32 = types.default_master_ratio;
pub const MIN_MASTER_RATIO: f32 = types.min_master_ratio;
pub const MAX_MASTER_RATIO: f32 = types.max_master_ratio;
pub const DEFAULT_MASTER_COUNT: u32 = types.default_master_count;
pub const MAX_MASTER_COUNT: u32 = types.max_master_count;

pub const Workspace = struct {
    id: u32,
    layout_name: []u8,
    master_ratio: f32 = DEFAULT_MASTER_RATIO,
    master_count: u32 = DEFAULT_MASTER_COUNT,
    /// Window that had keyboard focus when this workspace was last active.
    focus_id: ?u64 = null,
    /// Tiling order (toplevel ids) for this workspace.
    order: std.ArrayListUnmanaged(u64) = .{},
    /// Next cascade slot used by the `floating` layout when a window is first
    /// placed. Persists per workspace so new windows continue the cascade.
    cascade_index: u32 = 0,

    pub fn deinit(self: *Workspace, gpa: std.mem.Allocator) void {
        gpa.free(self.layout_name);
        self.order.deinit(gpa);
    }

    pub fn indexOf(self: *const Workspace, window_id: u64) ?usize {
        for (self.order.items, 0..) |id, i| {
            if (id == window_id) return i;
        }
        return null;
    }

    pub fn addWindow(self: *Workspace, gpa: std.mem.Allocator, window_id: u64) !void {
        if (self.indexOf(window_id) != null) return;
        try self.order.append(gpa, window_id);
    }

    pub fn removeWindow(self: *Workspace, window_id: u64) void {
        if (self.indexOf(window_id)) |index| {
            _ = self.order.orderedRemove(index);
        }
        if (self.focus_id) |focus_id| {
            if (focus_id == window_id) self.focus_id = null;
        }
    }

    pub fn swapPositions(self: *Workspace, a: usize, b: usize) void {
        if (a >= self.order.items.len or b >= self.order.items.len) return;
        if (a == b) return;
        const tmp = self.order.items[a];
        self.order.items[a] = self.order.items[b];
        self.order.items[b] = tmp;
    }

    pub fn moveToFront(self: *Workspace, window_id: u64) void {
        const index = self.indexOf(window_id) orelse return;
        if (index == 0) return;
        const item = self.order.orderedRemove(index);
        self.order.insertAssumeCapacity(0, item);
    }
};

pub const Manager = struct {
    gpa: std.mem.Allocator,
    workspaces: [MAX_WORKSPACES]Workspace,
    active: u32 = 1,

    /// Creates all nine workspaces, each with an independent copy of
    /// `default_layout` as its initial layout name.
    pub fn init(gpa: std.mem.Allocator, default_layout: []const u8) !Manager {
        const initial_name = if (default_layout.len == 0)
            types.layout_dwindle
        else
            default_layout;

        var manager: Manager = .{
            .gpa = gpa,
            .workspaces = undefined,
        };

        var initialized: usize = 0;
        errdefer {
            for (manager.workspaces[0..initialized]) |*workspace| {
                workspace.deinit(gpa);
            }
        }

        for (0..MAX_WORKSPACES) |i| {
            const name = try gpa.dupe(u8, initial_name);
            manager.workspaces[i] = .{
                .id = @intCast(i + 1),
                .layout_name = name,
            };
            initialized = i + 1;
        }

        return manager;
    }

    pub fn deinit(self: *Manager) void {
        for (&self.workspaces) |*workspace| {
            workspace.deinit(self.gpa);
        }
    }

    pub fn get(self: *Manager, workspace_id: u32) *Workspace {
        const index = std.math.clamp(workspace_id, 1, MAX_WORKSPACES) - 1;
        return &self.workspaces[index];
    }

    pub fn getConst(self: *const Manager, workspace_id: u32) *const Workspace {
        const index = std.math.clamp(workspace_id, 1, MAX_WORKSPACES) - 1;
        return &self.workspaces[index];
    }

    pub fn activeWorkspace(self: *Manager) *Workspace {
        return self.get(self.active);
    }

    pub fn activeWorkspaceConst(self: *const Manager) *const Workspace {
        return self.getConst(self.active);
    }

    /// Returns true when the active workspace changed.
    pub fn setActive(self: *Manager, workspace_id: u32) bool {
        const target = std.math.clamp(workspace_id, 1, MAX_WORKSPACES);
        if (target == self.active) return false;
        self.active = target;
        return true;
    }

    pub fn setLayout(self: *Manager, workspace_id: u32, name: []const u8) !void {
        if (name.len == 0) return error.InvalidLayoutName;
        const workspace = self.get(workspace_id);
        if (std.mem.eql(u8, workspace.layout_name, name)) return;
        const duped = try self.gpa.dupe(u8, name);
        self.gpa.free(workspace.layout_name);
        workspace.layout_name = duped;
    }

    pub fn setMasterRatio(self: *Manager, workspace_id: u32, ratio: f32) void {
        self.get(workspace_id).master_ratio = types.clampMasterRatio(ratio);
    }

    pub fn adjustMasterRatio(self: *Manager, workspace_id: u32, delta: f32) void {
        const workspace = self.get(workspace_id);
        workspace.master_ratio = types.clampMasterRatio(workspace.master_ratio + delta);
    }

    pub fn setMasterCount(self: *Manager, workspace_id: u32, count: u32) void {
        self.get(workspace_id).master_count = types.clampMasterCount(count);
    }

    pub fn adjustMasterCount(self: *Manager, workspace_id: u32, delta: i32) void {
        const workspace = self.get(workspace_id);
        const current: i64 = workspace.master_count;
        const next = std.math.clamp(
            current + delta,
            @as(i64, types.default_master_count),
            @as(i64, types.max_master_count),
        );
        workspace.master_count = @intCast(next);
    }
};
