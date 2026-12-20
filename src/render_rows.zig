const std = @import("std");
const c = @import("sdk");

// Jobs borrow their buffers until run returns. Only the caller touches
// Direct2D objects or allocators, and each callback owns disjoint rows.
pub fn run(job: anytype, height: usize, chunks: usize, workers: ?u32) void {
    if (chunks < 2 or height < 2 or (workers orelse 2) < 2) return job.rows(0, height);
    const cpus = c.GetActiveProcessorCount(c.ALL_PROCESSOR_GROUPS);
    const count = @min(workers orelse cpus, cpus, height, chunks);
    if (count < 2) return job.rows(0, height);
    const Queue = struct {
        task: @TypeOf(job),
        limit: usize,
        batch: usize,
        next: std.atomic.Value(usize) = .init(0),

        fn worker(_: c.PTP_CALLBACK_INSTANCE, data: c.PVOID, _: c.PTP_WORK) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            while (true) {
                const y = self.next.fetchAdd(self.batch, .monotonic);
                if (y >= self.limit) return;
                self.task.rows(y, @min(y + self.batch, self.limit));
            }
        }
    };
    var queue = Queue{ .task = job, .limit = height, .batch = @max(1, height / (count * 4)) };
    const work = c.CreateThreadpoolWork(Queue.worker, &queue, null) orelse return job.rows(0, height);
    defer c.CloseThreadpoolWork(work);
    for (1..count) |_| c.SubmitThreadpoolWork(work);
    Queue.worker(null, &queue, work);
    c.WaitForThreadpoolWorkCallbacks(work, 0);
}
