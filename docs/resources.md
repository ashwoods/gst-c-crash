# Running out of resources

Not every leak is a `malloc()` that nobody frees. leaky has three more
methods that use up something a pipeline needs, once `num-buffers` buffers
have passed:

| `method` | The bug                                                        | Caught by                                     |
|----------|----------------------------------------------------------------|-----------------------------------------------|
| `fd`     | opens `/dev/null` for every buffer and never closes it         | `lsof`, `/proc/<pid>/fd`, valgrind            |
| `flood`  | holds every buffer inside leaky until the element stops        | the leaks tracer's signal mode                |
| `pool`   | holds the `pool-size` buffers (default 4) it gave upstream     | the watchdog element, `GST_DEBUG=bufferpool:5` |

The tools of the [leaks page](leaks.md) miss all three. A file descriptor is
not a GStreamer object, so no tracer sees it, and `flood` and `pool` give
their buffers back when the pipeline stops, so the leaks tracer reports
nothing at exit. Bound every pipeline here: `fd` takes a file per buffer, and
`flood` a frame.

## fd: files that never close

Every process has a limit on open files, and every file leaky opens counts
against it. The element that fails is not leaky but the next one that needs
a file. macOS allows 61440 per process, so these commands lower the limit to
64 in a subshell, which leaves your shell alone. `multifilesink` opens one
file per buffer:

```sh
mkdir -p /tmp/leaky-fd
(ulimit -n 64; gst-launch-1.0 -q videotestsrc num-buffers=110 \
    ! video/x-raw,width=16,height=16 \
    ! leaky method=fd num-buffers=5 ! multifilesink location=/tmp/leaky-fd/%03d)
```

```
ERROR: from element /GstPipeline:pipeline0/GstMultiFileSink:multifilesink0: Error while writing to file "…/058".
Additional debug info:
…
Too many open files
ERROR: from element /GstPipeline:pipeline0/GstVideoTestSrc:videotestsrc0: Internal data stream error.
…
```

`gst-launch-1.0` exits 1. The error blames `multifilesink` and then the
source, and nothing names leaky. The number of the file that fails depends on
how many files the process had open before the pipeline started.

An application feels it later and elsewhere. After the first pipeline has run
in a Python process with the same limit, building the next one prints
`GStreamer-CRITICAL … gst_poll_get_read_gpollfd: assertion 'set != NULL'
failed`, because the new bus cannot create its poll set. A long-running
service dies this way, and GLib itself can abort with
`Creating pipes for GWakeup: Too many open files`.

### Finding the files

The tools list a process's open files. On macOS, `lsof -p` does; ask for
descriptors 3 and up (`-d 3-99`, joined with `-a`) to skip stdin, stdout and
stderr. Here a stall in faulty keeps the process alive for 5 s, so there is
time to look:

```sh
(ulimit -n 64
 gst-launch-1.0 -q videotestsrc num-buffers=20 ! video/x-raw,width=16,height=16 \
    ! leaky method=fd num-buffers=5 ! faulty method=stall stall-time=5000 num-buffers=19 \
    ! fakesink &
 sleep 2; lsof -a -p $! -d 3-99 | grep -c /dev/null; wait)
```

```
15
```

Twenty buffers, the first five passed: 15 descriptors on `/dev/null`. With
`method=malloc` the count is 0. A leak that grows by a file per buffer shows
the same way in a running service: count them twice and compare.

lsof is not in the Docker image. On Linux, `ls -l /proc/<pid>/fd` lists the
same files, and valgrind says who opened them:

```sh
valgrind --track-fds=yes gst-launch-1.0 -q videotestsrc num-buffers=20 \
    ! leaky method=fd num-buffers=5 ! fakesink
```

```
==6== Open file descriptor …: /dev/null
…
==6==    by 0x…: leaky_fd_leak (gstleaky.c:106)
…
```

valgrind prints one such entry per open file, each with the stack of the
`open()` call, and lists the descriptors the process inherited too.

## flood: memory that grows without a leak

`flood` keeps a reference to every buffer in a queue inside leaky and gives
them all back when the element stops. Until then memory grows with every
buffer, as a `queue` with no limits does (see
[Growth that is not a leak](leaks.md#growth-that-is-not-a-leak)), but nothing
is lost. The leaks tracer reports at exit, and by then the buffers are
gone. So does the `leak-check` example, which takes its second checkpoint
after setting the pipeline to NULL:

=== "Python"

    ```sh
    GST_TRACERS=leaks python3 examples/python/leak_check.py \
        "videotestsrc num-buffers=20 ! leaky method=flood num-buffers=5 ! fakesink"
    ```

=== "C"

    ```sh
    GST_TRACERS=leaks build/examples/c/leak-check \
        "videotestsrc num-buffers=20 ! leaky method=flood num-buffers=5 ! fakesink"
    ```

=== "Rust"

    ```sh
    GST_TRACERS=leaks cargo run --manifest-path examples/rust/Cargo.toml --bin leak-check -- \
        "videotestsrc num-buffers=20 ! leaky method=flood num-buffers=5 ! fakesink"
    ```

```
no leaks
```

With `method=ref` the same pipeline reports 15 buffers at exit, as on the
[leaks page](leaks.md#gstreamer-objects-the-leaks-tracer). To see `flood`,
ask the tracer while the pipeline runs. With `GST_LEAKS_TRACER_SIG=1` it
logs the live objects when the process gets SIGUSR1, and keeps running. Here
faulty's stall on the last buffer gives a moment to send the signal, with the
buffers held and the pipeline not yet stopped:

```sh
GST_TRACERS=leaks GST_LEAKS_TRACER_SIG=1 GST_DEBUG=GST_TRACER:7 \
    gst-launch-1.0 -q videotestsrc num-buffers=20 ! leaky method=flood num-buffers=5 \
    ! faulty method=stall stall-time=5000 num-buffers=19 ! fakesink 2>/tmp/leaks.log &
sleep 2; kill -USR1 $!; wait $!; echo "exit $?"
grep -c 'object-alive, type-name=(string)GstBuffer,' /tmp/leaks.log
grep -c 'Leaks detected' /tmp/leaks.log
```

```
exit 0
15
0
```

The process exits 0 and does not warn of a leak, yet the log lists 15 live
buffers: the buffers 6 to 20, each with its `GstMemory`. The last `grep` exits
1, because nothing matched. In a running service, send the signal every few
minutes: a count that keeps growing is `flood`, and one that stops is a cache
or a pool.

## pool: upstream runs dry

A hardware decoder or a sink often has a few buffers, and the source waits
when they are all in use. `pool` does the same: leaky answers upstream's
allocation query with a pool of `pool-size` buffers, and keeps a reference to
every buffer after `num-buffers`, so none goes back to the pool. leaky only
proposes a pool for raw video; with other caps it holds upstream's buffers,
as `flood` does. Once the
whole pool is held, upstream blocks in `gst_buffer_pool_acquire_buffer`.
Downstream gets `num-buffers` plus `pool-size` buffers and then silence, with
no error and no EOS. The `watchdog` element notices:

```sh
gst-launch-1.0 -q videotestsrc num-buffers=50 ! leaky method=pool num-buffers=5 \
    ! watchdog timeout=500 ! fakesink
```

```
ERROR: from element /GstPipeline:pipeline0/GstWatchdog:watchdog0: Watchdog triggered
…
```

It exits 1 after about a second. A `fakesink` that prints every buffer it
gets (`silent=false` with `-v`) counts them: 5 passed, 4 from the pool.

```sh
gst-launch-1.0 -v videotestsrc num-buffers=50 ! leaky method=pool num-buffers=5 \
    ! watchdog timeout=500 ! fakesink silent=false 2>&1 | grep -c 'last-message = chain'
```

```
9
```

`pool-size=2` gives 7. Without the pool, videotestsrc's own pool has no
limit (`max-buffers=0`), so holding its buffers would only use memory: that
is `flood`. The debug category `bufferpool` says where the source waits:

```sh
GST_DEBUG_NO_COLOR=1 GST_DEBUG=bufferpool:5 gst-launch-1.0 -q videotestsrc num-buffers=50 \
    ! leaky method=pool num-buffers=5 ! watchdog timeout=500 ! fakesink 2>&1 \
    | grep -m 1 -o 'do_alloc_buffer:.*'
```

```
do_alloc_buffer:<bufferpool0> max buffers reached
```

The pool is full, and the source asks for one more. Unlike
[`hang`](errors.md#notice-when-nothing-happens), this stall stops cleanly:
the streaming thread waits in the pool, and the source flushes the pool when
the pipeline stops. An application that checks the pipeline's position, like
`run-pipeline`, notices the stall, stops the pipeline and tries again. The
retry stalls the same way, since the bug does not change:

=== "Python"

    ```sh
    python3 examples/python/run_pipeline.py --retries 1 --stall-timeout 1 \
        "videotestsrc num-buffers=50 ! leaky method=pool num-buffers=5 ! fakesink"
    ```

=== "C"

    ```sh
    build/examples/c/run-pipeline --retries 1 --stall-timeout 1 \
        "videotestsrc num-buffers=50 ! leaky method=pool num-buffers=5 ! fakesink"
    ```

=== "Rust"

    ```sh
    cargo run --manifest-path examples/rust/Cargo.toml --bin run-pipeline -- \
        --retries 1 --stall-timeout 1 \
        "videotestsrc num-buffers=50 ! leaky method=pool num-buffers=5 ! fakesink"
    ```

```
stalled: no data for 1 s
retrying (1/1)
stalled: no data for 1 s
```

The application exits 1 after stopping both times. With `method=hang` the
same program has to give up on a pipeline that cannot stop, and exits 3.

## In the tests

`tests/test_leaky.py` checks that `fd` leaves a `multifilesink` without files
under a limit of 64, and that the same run with a large `num-buffers` writes
all 110 files; that the leaks tracer lists the 15 buffers `flood` holds on
SIGUSR1 and none at exit; that `flood` and `pool` give their buffers back at
stop; and that `pool` stalls upstream after `num-buffers` plus `pool-size`
buffers. `tests/test_doc_samples.py` runs the commands on this page and
checks the output shown; the `lsof` sample needs macOS and the valgrind one
Linux, and each is skipped elsewhere.
