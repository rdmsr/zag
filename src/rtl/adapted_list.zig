//! Like `rtl.List` but with a custom adapter.

/// A list with a custom adapter. This allows the management of list nodes which
/// aren't pointers -- for instance, indices into an array (in fact, this is
/// used in kernel code to link PFNs).
///
/// `Adapter` needs the following definitions:
/// * `Ref`:  a way to refer to a value (e.g an index).
/// * `nil`:  a `Ref` referring to nothing.
/// * `Context`: A context to pass along to functions calling into `Adapter`.
/// * `entry(ctx, elem)`: returns an `Entry` based on a `Ref`.
///
/// Do note that this is slightly slower than working with pointers in general,
/// but can lead to more size-efficient or cache-efficient layouts.
pub fn AdaptedListType(comptime Adapter: type) type {
    const Ref = Adapter.Ref;
    const Context = Adapter.Context;
    const nil = Adapter.nil;

    const is_opt = @typeInfo(Ref) == .optional;
    const OptionalRef = if (is_opt) Ref else ?Ref;

    return struct {
        head: Ref = nil,
        tail: Ref = nil,

        const List = @This();

        /// A list entry.
        pub const Entry = extern struct {
            next: Ref = undefined,
            prev: Ref = undefined,
        };

        fn to_optional(ref: Ref) OptionalRef {
            if (is_opt) return ref;
            return if (ref == nil) null else ref;
        }

        /// Return whether the list is empty.
        pub fn is_empty(self: *const List) bool {
            return self.head == nil;
        }

        /// Return the first element in the list, if any.
        pub fn first(self: *const List) OptionalRef {
            return to_optional(self.head);
        }

        /// Return the last element in the list, if any.
        pub fn last(self: *const List) OptionalRef {
            return to_optional(self.tail);
        }

        /// Insert an element at the end of the list.
        pub fn insert_tail(self: *List, ctx: Context, elem: Ref) void {
            const e = Adapter.entry(ctx, elem);
            e.prev = self.tail;
            e.next = nil;
            if (self.tail != nil) {
                Adapter.entry(ctx, self.tail).next = elem;
            } else {
                self.head = elem;
            }
            self.tail = elem;
        }

        /// Insert an element at the beginning of the list.
        pub fn insert_head(self: *List, ctx: Context, elem: Ref) void {
            const e = Adapter.entry(ctx, elem);
            e.next = self.head;
            e.prev = nil;
            if (self.head != nil) {
                Adapter.entry(ctx, self.head).prev = elem;
            } else {
                self.tail = elem;
            }
            self.head = elem;
        }

        /// Insert an element before another.
        pub fn insert_before(
            self: *List,
            ctx: Context,
            elem: Ref,
            before: Ref,
        ) void {
            const e = Adapter.entry(ctx, elem);
            const b = Adapter.entry(ctx, before);
            e.prev = b.prev;
            e.next = before;
            if (b.prev != nil) {
                Adapter.entry(ctx, b.prev).next = elem;
            } else {
                self.head = elem;
            }
            b.prev = elem;
        }

        /// Remove an element from the list.
        pub fn remove(self: *List, ctx: Context, elem: Ref) void {
            const e = Adapter.entry(ctx, elem);
            if (e.prev != nil) {
                Adapter.entry(ctx, e.prev).next = e.next;
            } else {
                self.head = e.next;
            }
            if (e.next != nil) {
                Adapter.entry(ctx, e.next).prev = e.prev;
            } else {
                self.tail = e.prev;
            }
        }

        /// Remove the first element from the list and return it.
        pub fn remove_head(self: *List, ctx: Context) OptionalRef {
            if (self.head == nil) return null;
            const elem = self.head;
            self.remove(ctx, elem);
            return to_optional(elem);
        }

        /// Prepend `other` to the list.
        pub fn splice_head(self: *List, ctx: Context, other: *List) void {
            if (other.head == nil) return;

            Adapter.entry(ctx, other.tail).next = self.head;
            if (self.head != nil) {
                Adapter.entry(ctx, self.head).prev = other.tail;
            } else {
                self.tail = other.tail;
            }
            self.head = other.head;

            other.head = nil;
            other.tail = nil;
        }

        pub fn iterator(self: *const List, ctx: Context) Iterator {
            return .{ .ctx = ctx, .current = self.head };
        }

        pub const Iterator = struct {
            ctx: Context,
            current: Ref,

            pub fn next(self: *Iterator) OptionalRef {
                if (self.current == nil) return null;
                const cur = self.current;
                self.current = Adapter.entry(self.ctx, cur).next;
                return to_optional(cur);
            }
        };
    };
}
