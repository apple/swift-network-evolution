# Feedback on "Generalized asynchronous streaming": datapath performance and CPU efficiency

Response to [NNNN-async-streaming.md](NNNN-async-streaming.md) (`AsyncReader`,
`AsyncDrainingReader`, `AsyncWriter`, `AsyncLendingWriter`), from the perspective of
using these protocols as the way protocol layers talk to each other on a networking
datapath.

## Bottom line

The proposal fixes real problems: per-element overhead, noncopyable elements, buffer
ownership, and a write-side protocol. Bulk spans and ownership transfer are the right
tools for the first three, and our measurements agree that they make bulk transfer cheap.

But a bulk span does not remove the cost that dominates a protocol stack: **every
`await` that actually has to wait is a task suspension, a continuation resume, and a
job enqueue/dequeue through the Swift runtime**, and that cost is paid per wakeup, not
per byte. In a layered, multiplexed stack (the QUIC / HTTP/2 / HTTP/3 shape) many
boundaries are wakeup boundaries. In our experiments, an async-awaiting stack used
**1.3x to 3x the CPU cycles of a synchronous event-driven stack on throughput-style
workloads, and 6x to 16x on small-message and request/response workloads**, with
**2.5x to 8x the instructions per message** on small messages. Real syscalls hide much
of this (the gap falls to 1.1x-1.5x when every packet crosses a socket), but a datapath
that is trying to get *more* efficient than the kernel round trip does not have that
cover.

We recommend keeping `async` at the edges, where a hop to the application's executor is
unavoidable and can be amortized over a batch, and **not** making it the general
mechanism by which protocol layers interact. Section 5 lists alternatives; the main
one is to define the layer-to-layer contract as synchronous, non-blocking transfer plus a
readiness signal, with the async protocols in this proposal as adapters over it.

## 1. What we measured

A harness in this repository (`Experiments/StackComparison`, standalone, no dependency on
SwiftNetwork) runs the same workload on two implementations of the same three-layer
stack: a QUIC-like multiplexer (1200-byte packets carrying frames for several streams,
per-stream credit flow control), a TLV layer per stream, and an application.

* **sync** - noncopyable-struct layers. Calls go down and either succeed or would-block;
  events (`readable`, `writable`) go up through an inline queue that the owner drains,
  so no layer is re-entered. Upper layers read eagerly and then ask for an event.
* **async** - every layer `await`s the one below. This is the shape the proposal
  describes: a stream task does `await tlv.receive()`, which awaits the mux, which
  suspends on a continuation resumed by a receive-pump task; sends go through a
  send-pump task.

Everything that is not control flow is shared: wire codec, buffers, per-stream flow
control, workload and verification. Both stacks are zero-copy, single threaded, with
dynamic exclusivity checking off. The async stack was tuned to remove implementation
overhead (hand-rolled `UnsafeContinuation` waiters rather than `AsyncStream`, a
lock-free single-thread run loop, task-executor preference, caller-owned buffers).
Eleven scenarios, two links: an in-memory queue, and a real `AF_UNIX` datagram
socketpair signalled by dispatch sources for both stacks. Cycles and instructions are
whole-process counters from `proc_pid_rusage`.

### Results (CPU cycles per application message, median of 5)

In-memory link:

| scenario | sync | async | async / sync |
| --- | --: | --: | --: |
| bulk (1 stream, 16 KB messages) | 6,988 | 9,351 | 1.3x |
| mixed (64 B with occasional 20 KB) | 1,160 | 1,595 | 1.4x |
| slow-reader (backpressure) | 626 | 1,129 | 1.8x |
| bidi-32 | 1,095 | 1,982 | 1.8x |
| streams-16 (128 B) | 113 | 268 | 2.4x |
| small-msgs (64 B, 1 stream) | 57 | 161 | 2.8x |
| streams-1000 (100 B) | 177 | 512 | 2.9x |
| pipelined-8 | 136 | 420 | 3.1x |
| tiny-window | 671 | 2,036 | 3.0x |
| pingpong-100 | 153 | 990 | 6.5x |
| pingpong-1 (1 outstanding) | 154 | 2,450 | 15.9x |

Datagram socket link (each packet also costs a `send`, a `recv` and a dispatch wakeup in
both stacks):

| scenario | sync | async | async / sync |
| --- | --: | --: | --: |
| bulk | 47,091 | 50,762 | 1.08x |
| mixed | 4,788 | 5,216 | 1.09x |
| bidi-32 | 3,745 | 4,493 | 1.20x |
| small-msgs | 234 | 345 | 1.47x |
| pingpong-1 | 6,005 | 7,884 | 1.31x |
| pingpong-100 | 429 | 1,069 | 2.49x |

Instructions per message are worse than cycles (async runs the runtime's predictable
code at higher IPC): `small-msgs` is 282 vs 1,005 instructions (3.6x), `pingpong-1` is
1,123 vs 14,466 (12.9x). Wall-clock ratios track the cycle ratios; the effective clock
was ~3.96 GHz throughout, so this is CPU work, not idle waiting.

### The derived cost model

* A task wakeup (suspend, resume, enqueue, dequeue, return into the awaiter) costs
  roughly **800 cycles and ~4,800 instructions all in** (`pingpong-1`: 490M cycles and
  2.9G instructions for 600k wakeups), about 200 ns at 4 GHz, in the *best* executor
  configuration we found. The sync stack's equivalent hand-off is an event in a queue plus
  a function call, in the tens of cycles.
* The request/response path has 3 wakeups per message in the async stack
  (writer -> send pump -> peer receive pump -> peer stream task, and back). Whatever the
  spans look like, each of those is a suspension.
* Per-byte costs are the same in both stacks (both are zero-copy), so bulk converges: at
  16 KB messages a wakeup is amortized over many packets and the gap is ~1.3x. Below a few
  hundred bytes per wakeup it is not amortized.

## 2. Concerns

Each concern says what we measured and what is reasoned from the design.

### 2.1 The per-wakeup cost is a runtime cost that a library cannot remove

Profiling the *tuned* async stack (`sample`, `pingpong-1`) shows the time is in
`libswift_Concurrency`, not in the stack: job enqueue and run, task-status record locking
(a task-executor preference is stored as a status record and looked up on every enqueue),
`isMainExecutor` checks that dynamic-cast the executor on every enqueue, and
`os_signpost_enabled` / `concurrency::trace::*` hooks (about 20-25% of samples). None of
that is under the control of a protocol library. A design that places a suspension at
every layer boundary makes the whole datapath's cost a function of that runtime path.

### 2.2 Whether a boundary costs a suspension depends on the topology, and the interesting stacks have many such boundaries

The proposal's protocols are fine when a read is satisfied without waiting (no
suspension, just a call) and when a single task drives a linear chain of layers (TLS over
TCP: the one task awaits down the chain, and only the final socket readiness wait
suspends). That case is cheap, and nothing here argues against it.

Multiplexing breaks it. A QUIC/HTTP-2/HTTP-3 connection has **one** thing reading the
network and **many** per-stream consumers and producers, and the hand-off between them is
a suspension in each direction: the demultiplexing task resumes the stream's task, the
stream task's write resumes the connection's send task. Our harness is that shape, which
is why it showed the large gaps; a linear chain would have shown a much smaller one. The
proposal's own example (`AsyncDrainingReader.drainNext` feeding `demultiplexer.route(...)`)
is exactly such a boundary. We think the multiplexed shape is the one that matters most
for the protocols this proposal says it is for ("HTTP and gRPC").

### 2.3 Isolation choices swing the cost by orders of magnitude, and the idiomatic choice is the worst

We tried three configurations of the same async stack:

| configuration | `pingpong-1` wall ns/message | vs sync |
| --- | --: | --: |
| types isolated to a global actor whose executor is our run loop | 19,413 | 517x |
| unisolated `@unchecked Sendable` classes, `Task(executorPreference:)` run loop | 435 | 11.6x |
| sync stack | 37.6 | 1x |

(The last two rows are 2,450 and 154 cycles per message; cycles were not collected for the
actor variant, only wall time.)

With actor isolation, a continuation resumed from inside actor code was enqueued on the
global pool, run just long enough to hop it back onto the actor, and re-enqueued: a
cross-thread wakeup per resume. Adding a task-executor preference on top made each
resume enqueue twice (~860 ns). The configuration that performed acceptably opts out of
actor isolation checking, which defeats a stated goal of the proposal ("maintaining
structured concurrency", data-race safety). A shared protocol on the datapath cannot assume
its users will find that configuration, and a default-executor deployment (not measured
here) adds thread wakeups and atomics on top.

### 2.4 `async` closures and `inout` spans held across suspension pin resources

* `AsyncReader.read(into:)` holds the caller's `OutputSpan` for the entire time the read
  is suspended. For a server with many idle connections that is a buffer per idle
  connection, whereas a readiness-driven design allocates or borrows a buffer only when
  data is there. (`AsyncDrainingReader` avoids this for reads; `AsyncWriter` and
  `AsyncLendingWriter` have the mirror issue for sends held while suspended on flow
  control.) This is a memory and cache-footprint concern rather than a CPU one, reasoned
  and not measured.
* `drainNext`'s `body` is `async`, so the reader's lent memory (e.g. a kernel-provided
  buffer lease) stays held while the body awaits. In the proposal's example the body awaits
  `demultiplexer.route(buffer)`. During that time the reader cannot make progress, so
  pipelining requires additional tasks, each with its own wakeups.
* The span-across-`await` safety story depends on the separate pitch for asynchronous
  access to pointers of spans. Until that exists, implementations must reach for
  unsafe pointers to be zero-copy across a suspension, which is what we did.

### 2.5 No way to express "multiple event sources" without extra tasks

A datapath protocol layer is not just a reader and a writer. TCP and QUIC also react to
timers, acknowledgements, flow-control credit, path changes, and the application
writing, all mutating one connection's state. A layer written as `await read()` can wait
for one thing. Waiting for several requires a task per source (or a task group, which
allocates) plus shared mutable state that all of them touch. That is the reason our async
stack needed receive and send pump tasks and had to be a class shared between tasks (and,
to be fast, `@unchecked Sendable`). The synchronous event model serializes these sources
by construction: events are drained from a queue, one at a time, on the owner's executor.

### 2.6 Coalescing depends on scheduler order

Our send path batches because the writers are resumed and run before the send-pump task,
on a FIFO single-thread executor. Packets per message matched the sync stack to within
about 1-2%, but that is a property of that executor. With a multi-threaded or
priority-ordered executor the pump can run after one message and emit tiny packets. In the
sync design, "flush once at the end of the event-loop turn" is explicit. Per-message
packets would cost both CPU and wire efficiency (and radio time on a phone).

### 2.7 Bridging and "bulk" can hide per-element costs

`asyncSequence` yields elements one at a time. The data has already arrived, so each
`next()` is a call rather than a suspension, but a datapath user who adopts the bridge for
convenience gets an async call per byte or per message. The proposal's own motivation
notes that this is the original problem, so the bridge is worth documenting as
**not for the datapath**.

### 2.8 Resilient generic protocols with `async`, typed throws, noncopyable and nonescapable associated types

If these protocols ship in the standard library behind ABI stability, calls across the
module boundary go through witness tables, unspecialized generics, and `EitherError`
instantiation, and cannot be inlined unless the requirements are
`@inlinable`/`@_alwaysEmitIntoClient`. That is another per-layer-boundary cost on top of
the suspension cost. We did not measure it (our stacks used concrete types), but it
applies to every layer boundary in a deep stack, including the ones that never suspend.

### 2.9 CPU efficiency is power

On our platforms the instruction and cycle counts above are battery. 3x the cycles for a
small-message workload is a direct cost, and wakeups in a real multi-threaded executor
also mean thread wakeups and context switches, which our single-threaded harness does
not count. Not measured, but directionally worse than what we report.

## 3. What our data does not show

We want this to be a fair reading:

* Single threaded on both sides. We did not measure multi-core scaling, where async's
  thread pool could help many independent connections; per-connection serialization is
  still required for protocol state.
* The in-memory link has no latency or syscalls. The socket link is same-process, lossless
  and on one dispatch queue; with it the gap is far smaller (1.07x-1.5x for most
  scenarios, 2.5x at 100 streams of ping-pong). A deployment where the kernel round trip
  per packet dominates will see less of this.
* The async stack is *our* implementation of the layered-await pattern, not an
  implementation of the proposal's protocols. We believe the cost is structural, because
  the 3-wakeups-per-message structure follows from the topology, but the proposal's
  authors may be able to structure the layers with fewer suspensions.
* Everything was measured with one toolchain/OS build (Swift 6.5, macOS 27.2 on Apple
  silicon). Runtime improvements could move the per-wakeup cost; see 5.4.
* No allocation counts. Each task, closure context and noncopyable async frame is a
  potential allocation we haven't counted.

## 4. Design principle we would suggest

> Between layers on the datapath, transfer is synchronous and non-blocking; `async`
> exists only for *waiting* and only at boundaries where a context switch is intended.

Concretely: the cost of an operation that can complete immediately should be a function
call; the cost of waiting should be paid once per batch; and the number of waiting
boundaries per message should be one at the application edge, not one per layer.

## 5. Alternatives

### 5.1 Synchronous core with readiness signalling, async as an adapter (recommended)

Define the layer-to-layer contract as non-blocking calls plus an event, and keep this
proposal's protocols as the *application-facing* and *adapter* layer:

```swift
protocol PollableReader: ~Copyable {
    // Moves whatever is available now. Never suspends.
    mutating func read(into buffer: inout OutputSpan<Element>) -> ReadStatus   // .data, .wouldBlock, .end(FinalElement)
    // Ask for one event when at least `bytes` are readable; delivered through the owner's event queue.
    mutating func notifyWhenReadable(atLeast bytes: Int)
}
// Same shape for writing: tryWrite / notifyWhenWritable(room:).
```

`AsyncReader`/`AsyncWriter` then become a thin generic adapter over `PollableReader` /
`PollableWriter` (`read` = try; on `.wouldBlock`, install the continuation, resume it from
the event). Stacks that do not need async pay nothing; stacks that do pay one suspension
at the adapter. This is the structure of our sync stack, with events delivered by a queue
the owner drains rather than by callbacks, so layers cannot be re-entered. Our results for
the sync stack show what this buys (14-40 ns per small message, ~57-180 cycles).

### 5.2 One async boundary per connection, batching across it

If the async API is for applications, make the application-facing `read` resume **once
per event-loop turn with everything available** (`drainNext` with a large `maxCount` is
this shape), and `write` accept everything the app has ready and return after enqueueing,
never after the network accepted it. Our `send` completion semantic (the message has been
accepted into the stream's send buffer) is the right one; waiting for transmission would
add a wakeup per write.

### 5.3 Keep per-layer awaits only where one task owns a linear chain

TLS-over-TCP-like chains with a single driving task are fine as `await` chains, since data
availability does not cross tasks. The proposal can say so, and recommend one task per
connection for such stacks rather than a task per layer.

### 5.4 Reduce the per-wakeup cost in the runtime

Specific frames from our profile that a runtime change could address: avoid the
`isMainExecutor` dynamic casts when enqueueing to a custom serial executor; avoid the
status-record lock and `getPreferredTaskExecutor` lookup when resuming a task that has a
preference; make the signpost/trace checks cheaper when tracing is not enabled (we saw
`_os_trace_prefs_and_mode_refresh_slow` repeatedly on the hot path); and a way to resume a
continuation **inline on the current executor** when it is the task's own executor
(without a second enqueue), and to avoid the generic-executor round trip for actor code
with a custom executor (our 517x case). A cheaper wakeup helps every approach, but we would
not expect it to reach the cost of a function call.

### 5.5 Make specialization and inlining a requirement

Whichever protocols ship, they should be usable generically with full specialization from
the client module (`@inlinable` / `@_alwaysEmitIntoClient` requirements, no existential
requirement for the fast path), so that a boundary that never suspends costs nothing.

### 5.6 Buffer ownership: prefer readiness-then-read over posted buffers on the read side

For the caller-provided read (`AsyncReader`), consider documenting and recommending
"await readable, then read synchronously into a buffer you now know you need" over
suspending with a posted buffer, to avoid pinning a buffer per idle connection. The
draining reader already points that way.

## 6. Suggested changes to the proposal

1. State the performance model: which operations suspend, what a suspension costs per
   wakeup, and that bulk spans amortize *bytes* but not *wakeups*.
2. Add a non-suspending `try`-style operation (or a separate pollable protocol) as the
   primitive, and define the async operations in terms of it.
3. Specify the executor/isolation story for datapath use, since the idiomatic global-actor
   configuration was the slowest by far in our tests, and the fast one opts out of
   isolation checking.
4. Say that the `AsyncSequence` bridge, and per-layer `await` chains in multiplexing
   stacks, are not intended for the datapath.
5. Require benchmarks before adoption in datapath code, with the metrics below.

## 7. Suggested acceptance metrics

Using the harness: cycles per message, instructions per message, **wakeups per message**
and packets per message, on `small-msgs`, `streams-1000`, `pingpong-1`, `pingpong-100`,
`pipelined-8` and `bulk`, on both the memory link (layering cost alone) and the socket
link (with real signalling). For a design to be called datapath-ready we would want
wakeups per message well below 1 in throughput scenarios, and a request/response cost
within a small constant factor of the synchronous stack.

## 8. Follow-up experiments we would run

1. **Hybrid**: the sync stack with a single async boundary at the application (the 5.2
   shape). We estimate it costs the sync stack plus about one wakeup (~800 cycles) per
   batch rather than three per message; this should be measured, not assumed.
2. The proposal's protocols implemented directly over the multiplexer, to check whether a
   different layering reduces the number of suspensions per message.
3. Multi-threaded default executors and actors (what an app gets without custom
   executors), with context switches and thread wakeups counted.
4. Owned-buffer (`Data`-returning) reads vs zero-copy views, and allocation counts per
   message.
5. Real I/O (kqueue/Network.framework-style) readiness for both stacks, so that syscall
   cost is realistic.
6. The same comparison after any runtime changes from 5.4.

## Reproducing

```
cd Experiments/StackComparison
swift build -c release --disable-sandbox
.build/release/stack-bench --cpu --stack sync-async                  # cycles, instructions, IPC
.build/release/stack-bench --cpu --stack sync-async --link socket    # with real signalling
.build/release/stack-bench --stack sync-async                        # wall time
.build/release/stack-bench --stack async --scenario pingpong-1 --repeat-seconds 30 &   # then `sample` / Instruments
```

The harness README documents the wire protocol, both stacks, fairness decisions and the
full per-metric tables.
