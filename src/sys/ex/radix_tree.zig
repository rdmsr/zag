//! SMR-protected, path-compressed radix tree implementation.

const r = @import("root");
const ex = r.ex;
const exp = ex.private;
const ke = r.ke;
const mm = r.mm;

const std = @import("std");
const assert = std.debug.assert;

const width = 4;
const children_count = 1 << width;

const Index = @Int(.unsigned, width);
const Map = @Int(.unsigned, children_count);
const Key = u64;

const leaf_tag: usize = 1;

const Access = enum {
    Locked,
    Smr,
    Private,
};

const Entry = enum(usize) {
    Empty = 0,
    EmptyLeaf = 1,
    _,

    const leaf_bit: usize = 1;

    fn as_optional(self: Entry) ?Entry {
        if (self == .Empty or self == .EmptyLeaf) return null;
        return self;
    }

    fn from_node(node: *Node) Entry {
        return @fromBackingInt(@intFromPtr(node));
    }

    fn from_leaf(key_ptr: *Key) Entry {
        return @fromBackingInt(@intFromPtr(key_ptr) | leaf_bit);
    }

    fn is_leaf(self: Entry) bool {
        return (@backingInt(self) & leaf_bit) != 0;
    }

    fn as_node(self: Entry) *Node {
        assert(self != .Empty and !self.is_leaf());
        return @ptrFromInt(@backingInt(self));
    }

    fn as_leaf(self: Entry) *Key {
        assert(self.is_leaf());
        return @ptrFromInt(@backingInt(self) & ~leaf_bit);
    }

    fn leaf_match(self: Entry, key: Key) ?*Key {
        if (self == .EmptyLeaf or !self.is_leaf()) return null;

        const leaf = self.as_leaf();
        if (leaf.* == key) return leaf;
        return null;
    }
};

const SmrEntry = ke.smr.PtrType(Entry);

pub const Node = struct {
    /// Prefix of this node.
    prefix: Key,

    /// Map of children.
    map: Map,

    /// Level * width
    level: u6,

    /// Parent of this node.
    parent: ?*Node,

    /// Children of this node.
    children: [children_count]SmrEntry,

    /// Return the slot in the children array for `key`.
    fn slot_for(self: *const Node, key: Key) Index {
        return @intCast((key >> self.level) & (children_count - 1));
    }

    /// Return the slot in the children array for `key` if it exists.
    fn try_slot_for(self: *Node, key: Key) ?Index {
        const index = (key -% self.prefix) >> self.level;
        if (index >= children_count) return null;
        return @intCast(index);
    }

    fn load_child(
        self: *const Node,
        slot: Index,
        comptime access: Access,
    ) Entry {
        return switch (access) {
            .Locked, .Private => self.children[slot].load_relaxed(),
            .Smr => self.children[slot].load(),
        };
    }

    fn store_child(
        self: *Node,
        slot: Index,
        val: Entry,
        comptime access: Access,
    ) void {
        switch (access) {
            .Private => self.children[slot].store_relaxed(val),
            .Locked => self.children[slot].store(val),
            .Smr => @compileLog("store invalid under SMR"),
        }
    }

    inline fn child(self: *Node, key: Key) *SmrEntry {
        return &self.children[self.slot_for(key)];
    }

    fn add_child(
        self: *Node,
        key: Key,
        entry: Entry,
        comptime access: Access,
    ) void {
        const slot = self.slot_for(key);
        self.store_child(slot, entry, access);
        self.map |= @as(Map, 1) << slot;
    }
};

const NodeZone = mm.zone.ZoneType(Node);

const Core = struct {
    root: SmrEntry = SmrEntry.init(.EmptyLeaf),

    const LookupResult = struct {
        entry: Entry,
        parent: ?*Node,
    };

    fn lookup_internal(
        self: *const Core,
        key: Key,
        comptime access: Access,
    ) LookupResult {
        var entry = switch (access) {
            .Locked, .Private => self.root.load_relaxed(),
            .Smr => self.root.load(),
        };

        var parent: ?*Node = null;

        while (!entry.is_leaf()) {
            const node = entry.as_node();
            const slot = node.try_slot_for(key) orelse break;
            parent = node;
            entry = node.load_child(slot, access);
        }

        return .{ .entry = entry, .parent = parent };
    }

    /// Lookup `key` in the radix tree.
    ///
    /// SMR must be entered.
    pub fn get(self: *const Core, key: Key) ?*Key {
        const val = self.lookup_internal(key, .Smr);
        return val.entry.leaf_match(key);
    }

    const GetOrInsertResult = union(enum) {
        Inserted,
        Existing: *Key,
        NeedsNode: Split,
    };

    const Split = struct {
        /// The parent in which we should insert.
        parent: ?*Node,

        /// The node that collided with ours.
        existing: Entry,
    };

    /// Lookup `key` or insert it if it does not exist.
    ///
    /// If insertion would require an allocation, return to the caller with
    /// `NeedsNode`, a call to `insert_node` will then be necessary to complete
    /// the operation.
    ///
    /// This must be performed under external synchronization (i.e a lock).
    pub fn get_or_insert(self: *Core, key: *Key) GetOrInsertResult {
        const lookup = self.lookup_internal(key.*, .Locked);

        if (lookup.entry == .EmptyLeaf) {
            // The entry is already a leaf and it's empty, this is the happy
            // insertion path.
            if (lookup.parent) |p_node| {
                p_node.add_child(key.*, .from_leaf(key), .Locked);
            } else {
                self.root.store(.from_leaf(key));
            }

            return .Inserted;
        }

        if (lookup.entry.leaf_match(key.*)) |existing| {
            return .{ .Existing = existing };
        }

        // Need to split.
        return .{
            .NeedsNode = .{
                .parent = lookup.parent,
                .existing = lookup.entry,
            },
        };
    }

    /// Complete an insertion that was previously looked up by `get_or_insert`.
    ///
    /// This must be performed under external synchronization (i.e a lock).
    pub fn insert_node(
        self: *Core,
        key: *Key,
        split: Split,
        node: *Node,
    ) void {
        const colliding_key = if (split.existing.is_leaf())
            split.existing.as_leaf().*
        else
            split.existing.as_node().prefix;

        // Find the first differing bit.
        const diff = key.* ^ colliding_key;
        assert(diff != 0);

        // Get the chunk into which this bit belongs, this will be the level
        // in which the new node will be logically.
        const level = std.mem.alignBackward(
            u8,
            std.math.log2_int(Key, diff),
            width,
        );

        // Zero the differing bits and only keep the shared prefix.
        const prefix = key.* & std.math.shl( // key & (~0 << (level + width)).
            Key,
            ~@as(Key, 0),
            level + width,
        );

        node.prefix = prefix;
        node.level = @intCast(level);
        node.parent = split.parent;
        node.map = 0;

        // Add the two children to the new branch.
        node.add_child(colliding_key, split.existing, .Private);
        node.add_child(key.*, .from_leaf(key), .Private);

        // If we pushed down an existing internal node, reparent it.
        if (!split.existing.is_leaf()) {
            split.existing.as_node().parent = node;
        }

        // Insert into the parent node.
        if (split.parent) |p_node| {
            const parent_slot = p_node.slot_for(key.*);
            p_node.store_child(parent_slot, .from_node(node), .Locked);
        } else {
            self.root.store(.from_node(node));
        }
    }

    const RemoveResult = struct {
        to_free: ?*Node,
        removed: *Key,
    };

    /// Remove a given key.
    /// If a node must be freed, return it in `to_free`.
    ///
    /// This must be done under external synchronization.
    pub fn remove(self: *Core, key: Key) error{NotFound}!RemoveResult {
        const lookup = self.lookup_internal(key, .Locked);

        const leaf = lookup.entry.leaf_match(key) orelse return error.NotFound;
        const freed = if (lookup.parent) |p_node|
            self.remove_internal(p_node, key)
        else blk: {
            self.root.store(.EmptyLeaf);
            break :blk null;
        };

        return .{
            .removed = leaf,
            .to_free = freed,
        };
    }

    /// Remove `key` from `node`.
    /// Returns node if it must be freed.
    fn remove_internal(self: *Core, node: *Node, key: Key) ?*Node {
        const slot = node.slot_for(key);

        // Clear the leaf's slot and bitmap bit.
        node.map &= ~(@as(Map, 1) << @intCast(slot));

        if (@popCount(node.map) > 1) {
            // 2+ children are left, just clear our slot and return.
            node.store_child(slot, .EmptyLeaf, .Locked);
            return null;
        }

        // Only one child left, can collapse.
        node.store_child(slot, .EmptyLeaf, .Private);

        const remaining_slot = @ctz(node.map);
        const child = node.load_child(@intCast(remaining_slot), .Locked);

        if (!child.is_leaf()) {
            child.as_node().parent = node.parent;
        }

        // Add child directly into its parent.
        if (node.parent) |p_node| {
            const parent_slot = p_node.slot_for(key);
            p_node.store_child(parent_slot, child, .Locked);
        } else {
            self.root.store(child);
        }

        return node;
    }
};

/// Path-compressed Radix Tree protected by SMR.
pub fn Tree(comptime T: type, comptime key_field: []const u8) type {
    comptime {
        if (@FieldType(T, key_field) != Key) {
            @compileError("key field must be of type " ++ @typeName(Key));
        }
    }

    return struct {
        const Self = @This();

        pub const Split = Core.Split;

        pub const GetOrInsertResult = union(enum) {
            Inserted,
            Existing: *T,
            NeedsNode: Split,
        };

        pub const RemoveResult = struct {
            removed: *T,
            to_free: ?*Node,
        };

        core: Core = .{},

        inline fn to_key(item: *T) *Key {
            return &@field(item, key_field);
        }

        inline fn from_key(key: *Key) *T {
            return @fieldParentPtr(key_field, key);
        }

        /// Lookup `key` in the radix tree.
        ///
        /// SMR must be entered.
        pub fn get(self: *const Self, key: Key) ?*T {
            const found = self.core.get(key) orelse return null;
            return from_key(found);
        }

        /// Lookup `item` or insert it if it does not exist.
        ///
        /// If insertion would require an allocation, return to the caller with
        /// `NeedsNode`, a call to `insert_node` will then be necessary to
        /// complete the operation.
        ///
        /// This must be performed under external synchronization (i.e a lock).
        pub fn get_or_insert(self: *Self, item: *T) GetOrInsertResult {
            return switch (self.core.get_or_insert(to_key(item))) {
                .Inserted => .Inserted,
                .Existing => |existing| .{ .Existing = from_key(existing) },
                .NeedsNode => |split| .{ .NeedsNode = split },
            };
        }

        /// Complete an insertion that was previously started by `get_or_insert`.
        ///
        /// This must be performed under external synchronization (i.e a lock).
        pub fn insert_node(
            self: *Self,
            item: *T,
            split: Split,
            node: *Node,
        ) void {
            self.core.insert_node(to_key(item), split, node);
        }

        /// Remove a given key.
        /// If a node must be freed, return it in `to_free`.
        ///
        /// This must be done under external synchronization.
        pub fn remove(self: *Self, key: Key) error{NotFound}!RemoveResult {
            const res = try self.core.remove(key);
            return .{
                .removed = from_key(res.removed),
                .to_free = res.to_free,
            };
        }
    };
}

pub var zone: NodeZone = undefined;

fn node_ctor(node: *Node) void {
    node.* = .{
        .map = 0,
        .parent = null,
        .level = 0,
        .prefix = 0,
        .children = @splat(.init(.EmptyLeaf)),
    };
}

fn node_smr_dtor(node: *Node) void {
    if (node.map != 0) {
        const slot = @ctz(node.map);
        node.store_child(@intCast(slot), .EmptyLeaf, .Private);
        node.map = 0;
    }
}

pub fn init() void {
    zone.init("SMR radix", .{
        .smr = mm.zone.smr_sys_domain,
        .ctor = node_ctor,
        .smr_reclaim = node_smr_dtor,
    });
}
