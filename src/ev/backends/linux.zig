const std = @import("std");

const IoUring = @import("linux/io_uring.zig");
const Epoll = @import("linux/epoll.zig");
const Completion = @import("../completion.zig").Completion;
const Op = @import("../completion.zig").Op;
const Support = @import("../completion.zig").Support;
const WallTimerMode = @import("../completion.zig").WallTimerMode;
const LoopState = @import("../loop.zig").LoopState;
const Loop = @import("../loop.zig").Loop;
const Duration = @import("../../time.zig").Duration;
const Clock = @import("../../time.zig").Clock;
const os = @import("../../os/root.zig");
const sockreg = @import("../sockreg.zig");

/// Compile-time Linux backend policy. `auto` prefers io_uring and falls back to
/// epoll only when ring setup itself is unavailable; explicit engine selections
/// remain useful for tests and for diagnosing engine-specific behavior.
pub const Mode = enum {
    auto,
    io_uring,
    epoll,
};

pub fn Backend(comptime mode: Mode) type {
    return struct {
        const Self = @This();

        pub const Engine = enum {
            io_uring,
            epoll,
        };

        const Selection = enum {
            undecided,
            io_uring,
            epoll,
        };

        pub const NetHandle = IoUring.NetHandle;
        /// Both engines arm boot and real natively (timerfd or io_uring
        /// timeouts), and the kernel rebases an absolute CLOCK_REALTIME timer
        /// across a clock step, so neither needs a cap.
        pub const wall_timer_modes: [3]WallTimerMode = .{ .fallback, .native, .native };
        // In auto mode a delegated open means epoll was selected; probePollable
        // applies O_NONBLOCK after opening, matching the old epoll behavior.
        pub const supports_nonblocking_file_io = mode == .io_uring;
        pub const supports_recv_dontwait = true;
        pub const supports_recvmmsg = mode == .epoll;

        // io_uring needs these operation-owned syscall arguments to outlive SQE
        // submission. Epoll has no corresponding per-operation scratch.
        pub const NetRecvData = if (mode == .epoll) struct {} else IoUring.NetRecvData;
        pub const NetSendData = if (mode == .epoll) struct {} else IoUring.NetSendData;
        pub const NetRecvFromData = if (mode == .epoll) struct {} else IoUring.NetRecvFromData;
        pub const NetSendToData = if (mode == .epoll) struct {} else IoUring.NetSendToData;
        pub const NetRecvMsgData = if (mode == .epoll) struct {} else IoUring.NetRecvMsgData;
        pub const NetRecvMmsgData = if (mode == .epoll) struct {} else IoUring.NetRecvMmsgData;
        pub const NetSendMsgData = if (mode == .epoll) struct {} else IoUring.NetSendMsgData;
        pub const NetSendMmsgData = if (mode == .epoll) struct {} else IoUring.NetSendMmsgData;
        pub const FileOpenData = IoUring.FileOpenData;
        pub const FileCreateData = IoUring.FileCreateData;
        pub const DirCreateDirData = IoUring.DirCreateDirData;
        pub const DirRenameData = IoUring.DirRenameData;
        pub const DirRenamePreserveData = IoUring.DirRenamePreserveData;
        pub const DirDeleteFileData = IoUring.DirDeleteFileData;
        pub const DirDeleteDirData = IoUring.DirDeleteDirData;
        pub const FileSizeData = IoUring.FileSizeData;
        pub const FileStatData = IoUring.FileStatData;
        pub const DirOpenData = IoUring.DirOpenData;
        pub const NetSendFileData = IoUring.NetSendFileData;
        pub const ProcessWaitData = switch (mode) {
            .auto => struct {
                siginfo: @FieldType(IoUring.ProcessWaitData, "siginfo") = undefined,
                pidfd: @FieldType(Epoll.ProcessWaitData, "pidfd") = -1,
            },
            .io_uring => IoUring.ProcessWaitData,
            .epoll => Epoll.ProcessWaitData,
        };

        /// See `IoUring.CompletionData`. The epoll engine keeps none.
        pub const CompletionData = if (mode == .epoll) struct {} else IoUring.CompletionData;

        pub const SharedState = struct {
            selection_mutex: os.Mutex = .init(),
            selection: Selection = .undecided,
            io_uring: IoUring.SharedState = .{},
            epoll: Epoll.SharedState = .{},
        };

        /// The engine's waker. `wake` runs on any thread and reads only
        /// this, since the loop thread writes `engine`.
        waker_eventfd: i32 = -1,
        engine: union(Engine) {
            io_uring: IoUring,
            epoll: Epoll,
        },
        shared_state: *SharedState,

        pub fn capability(comptime op: Op) Support {
            return switch (mode) {
                .io_uring => IoUring.capability(op),
                .epoll => Epoll.capability(op),
                .auto => combine(IoUring.capability(op), Epoll.capability(op)),
            };
        }

        fn combine(a: Support, b: Support) Support {
            if (a == b) return a;
            return .maybe;
        }

        fn ringUnavailable(err: anyerror) bool {
            return err == error.SystemOutdated or
                err == error.PermissionDenied or
                err == error.ArgumentsInvalid;
        }

        fn initIoUring(
            self: *Self,
            allocator: std.mem.Allocator,
            queue_size: u16,
            shared_state: *SharedState,
        ) !void {
            var engine: IoUring = undefined;
            try engine.init(allocator, queue_size, &shared_state.io_uring);
            self.* = .{ .engine = .{ .io_uring = engine }, .shared_state = shared_state };
            shared_state.selection = .io_uring;
            self.waker_eventfd = engine.waker_eventfd;
        }

        fn initEpoll(
            self: *Self,
            allocator: std.mem.Allocator,
            queue_size: u16,
            shared_state: *SharedState,
        ) !void {
            var engine: Epoll = undefined;
            try engine.init(allocator, queue_size, &shared_state.epoll);
            self.* = .{ .engine = .{ .epoll = engine }, .shared_state = shared_state };
            shared_state.selection = .epoll;
            self.waker_eventfd = engine.waker_eventfd;
        }

        pub fn init(
            self: *Self,
            allocator: std.mem.Allocator,
            queue_size: u16,
            shared_state: *SharedState,
        ) !void {
            // The decision belongs to the LoopGroup. Holding this mutex through
            // initialization prevents two first loops from selecting different
            // engines and also serializes publication of io_uring's master WQ.
            shared_state.selection_mutex.lock();
            defer shared_state.selection_mutex.unlock();

            switch (shared_state.selection) {
                .io_uring => {
                    std.debug.assert(mode != .epoll);
                    return self.initIoUring(allocator, queue_size, shared_state);
                },
                .epoll => {
                    std.debug.assert(mode != .io_uring);
                    return self.initEpoll(allocator, queue_size, shared_state);
                },
                .undecided => switch (mode) {
                    .io_uring => return self.initIoUring(allocator, queue_size, shared_state),
                    .epoll => return self.initEpoll(allocator, queue_size, shared_state),
                    .auto => {
                        self.initIoUring(allocator, queue_size, shared_state) catch |err| {
                            if (!ringUnavailable(err)) return err;
                            return self.initEpoll(allocator, queue_size, shared_state);
                        };
                    },
                },
            }
        }

        /// See `Loop.has_sock_table`. Only the epoll engine uses it, and an
        /// io_uring group keeps it empty.
        pub fn sockTable(shared_state: *SharedState) *sockreg.Table {
            return &shared_state.epoll.sock_table;
        }

        /// See `sockreg.leave`. epoll arms a socket with a plain
        /// `epoll_ctl`, which any thread may call.
        pub fn registerSocketOn(loop: *Loop, fd: os.net.fd_t, dir: sockreg.Dir, other_owned_here: bool) bool {
            return switch (loop.backend.engine) {
                .epoll => |*engine| engine.registerSocket(fd, dir, other_owned_here),
                // An io_uring group keeps its socket table empty.
                .io_uring => unreachable,
            };
        }

        pub fn deinit(self: *Self) void {
            // The last io_uring loop of the group closes the master ring,
            // which `init` attaches new rings to under this lock.
            self.shared_state.selection_mutex.lock();
            defer self.shared_state.selection_mutex.unlock();
            switch (mode) {
                .io_uring => self.engine.io_uring.deinit(),
                .epoll => self.engine.epoll.deinit(),
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.deinit(),
                    .epoll => |*engine| engine.deinit(),
                },
            }
        }

        pub fn selectedEngine(self: *const Self) Engine {
            return switch (mode) {
                .io_uring => .io_uring,
                .epoll => .epoll,
                .auto => std.meta.activeTag(self.engine),
            };
        }

        pub fn supports(self: *const Self, comptime op: Op, data: *op.toType()) bool {
            comptime std.debug.assert(capability(op) == .maybe);
            return switch (mode) {
                .io_uring => self.engine.io_uring.supports(op, data),
                .epoll => self.engine.epoll.supports(op, data),
                .auto => switch (self.engine) {
                    .io_uring => |*engine| switch (comptime IoUring.capability(op)) {
                        .yes => true,
                        .no => false,
                        .maybe => engine.supports(op, data),
                    },
                    .epoll => |*engine| switch (comptime Epoll.capability(op)) {
                        .yes => true,
                        .no => false,
                        .maybe => engine.supports(op, data),
                    },
                },
            };
        }

        pub fn hasRecvBuffers(self: *const Self) bool {
            return switch (mode) {
                .io_uring => self.engine.io_uring.hasRecvBuffers(),
                .epoll => false,
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.hasRecvBuffers(),
                    .epoll => false,
                },
            };
        }

        /// See IoUring.initRecvBuffers. error.Unsupported on epoll, which has
        /// no multishot receive.
        pub fn initRecvBuffers(self: *Self, gpa: std.mem.Allocator, count: u16, size: u32) !void {
            return switch (mode) {
                .io_uring => self.engine.io_uring.initRecvBuffers(gpa, count, size),
                .epoll => error.Unsupported,
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.initRecvBuffers(gpa, count, size),
                    .epoll => error.Unsupported,
                },
            };
        }

        pub fn wake(self: *Self, state: *LoopState) void {
            _ = state;
            // Any thread may call this, so it keeps off `engine`.
            os.posix.eventfd_write(self.waker_eventfd, 1) catch {};
        }

        pub fn syncWallTimer(self: *Self, clock: Clock, deadline: ?u64) bool {
            return switch (mode) {
                .io_uring => self.engine.io_uring.syncWallTimer(clock, deadline),
                .epoll => self.engine.epoll.syncWallTimer(clock, deadline),
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.syncWallTimer(clock, deadline),
                    .epoll => |*engine| engine.syncWallTimer(clock, deadline),
                },
            };
        }

        pub fn decrInflight(self: *Self) void {
            switch (mode) {
                .io_uring => self.engine.io_uring.decrInflight(),
                .epoll => self.engine.epoll.decrInflight(),
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.decrInflight(),
                    .epoll => |*engine| engine.decrInflight(),
                },
            }
        }

        pub fn hasInflight(self: *const Self) bool {
            return switch (mode) {
                .io_uring => self.engine.io_uring.hasInflight(),
                .epoll => self.engine.epoll.hasInflight(),
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.hasInflight(),
                    .epoll => |*engine| engine.hasInflight(),
                },
            };
        }

        pub fn hostHandle(self: *const Self) ?os.net.fd_t {
            return switch (mode) {
                .io_uring => self.engine.io_uring.hostHandle(),
                .epoll => self.engine.epoll.hostHandle(),
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.hostHandle(),
                    .epoll => |*engine| engine.hostHandle(),
                },
            };
        }

        pub fn adoptWakeThread(self: *Self) void {
            _ = self;
        }

        pub fn hasPendingChanges(self: *const Self) bool {
            return switch (mode) {
                .io_uring => self.engine.io_uring.hasPendingChanges(),
                .epoll => self.engine.epoll.hasPendingChanges(),
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.hasPendingChanges(),
                    .epoll => |*engine| engine.hasPendingChanges(),
                },
            };
        }

        /// Whether the next poll has events that another thread took. Only
        /// the epoll engine takes them.
        pub fn hasPrefetched(self: *const Self) bool {
            return switch (mode) {
                .io_uring => false,
                .epoll => self.engine.epoll.hasPrefetched(),
                .auto => switch (self.engine) {
                    .io_uring => false,
                    .epoll => |*engine| engine.hasPrefetched(),
                },
            };
        }

        pub fn submit(self: *Self, state: *LoopState, comptime op: Op, completion: *Completion) void {
            switch (mode) {
                .io_uring => self.engine.io_uring.submit(state, op, completion),
                .epoll => self.engine.epoll.submit(state, op, completion),
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.submit(state, op, completion),
                    .epoll => |*engine| engine.submit(state, op, completion),
                },
            }
        }

        pub fn cancel(self: *Self, state: *LoopState, completion: *Completion) void {
            switch (mode) {
                .io_uring => self.engine.io_uring.cancel(state, completion),
                .epoll => self.engine.epoll.cancel(state, completion),
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.cancel(state, completion),
                    .epoll => |*engine| engine.cancel(state, completion),
                },
            }
        }

        pub fn poll(self: *Self, state: *LoopState, timeout: Duration) !bool {
            return switch (mode) {
                .io_uring => self.engine.io_uring.poll(state, timeout),
                .epoll => self.engine.epoll.poll(state, timeout),
                .auto => switch (self.engine) {
                    .io_uring => |*engine| engine.poll(state, timeout),
                    .epoll => |*engine| engine.poll(state, timeout),
                },
            };
        }
    };
}
