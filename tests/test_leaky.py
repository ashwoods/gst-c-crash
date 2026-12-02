"""Run each leaky method in a child gst-launch-1.0 and count what it leaks.

A leak only shows once the process exits, so each run is its own process.
The source is bounded: a ref leak keeps a whole video frame alive, and the
fd runs lower the open file limit, which is otherwise as high as 61440 per
process on macOS.
"""
import os
import resource
import shutil
import signal
import subprocess

import pytest

TIMEOUT = 60
SOURCE = 20
NUM_BUFFERS = 5
LEAKS = SOURCE - NUM_BUFFERS
MAX_FILES = 64
ALIVE = "object-alive, type-name=(string)GstBuffer,"
TRACER = {"GST_TRACERS": "leaks", "GST_DEBUG": "GST_TRACER:7"}


def launch(method, num_buffers=NUM_BUFFERS, wrap=(), env=None, props="",
           downstream="fakesink", source=SOURCE, timeout=TIMEOUT, **kw):
    return subprocess.run(
        # --no-fault: on Linux gst-launch catches SIGSEGV and spins for gdb
        [*wrap, "gst-launch-1.0", "--no-fault", "videotestsrc",
         f"num-buffers={source}", "!", "leaky", f"method={method}",
         f"num-buffers={num_buffers}", *props.split(), "!",
         *downstream.split()],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=timeout,
        env={**os.environ, **(env or {})},
        **kw,
    )


def leaked_buffers(num_buffers, method="ref"):
    p = launch(method, num_buffers, env=TRACER)
    assert p.returncode == 0, p.stdout
    return p.stdout.count(ALIVE)


def test_ref_leaks_a_buffer_per_buffer_after_num_buffers():
    assert leaked_buffers(NUM_BUFFERS) == LEAKS


def test_ref_leaks_nothing_before_num_buffers():
    assert leaked_buffers(SOURCE) == 0


def few_files():
    resource.setrlimit(resource.RLIMIT_NOFILE, (MAX_FILES, MAX_FILES))


@pytest.mark.parametrize("num_buffers, status", [(NUM_BUFFERS, 1), (110, 0)])
def test_fd_leaves_other_elements_without_files(tmp_path, num_buffers, status):
    # a file per buffer, more than the limit: the sink runs out once leaky
    # has taken the rest, and has enough without leaky
    p = launch("fd", num_buffers, source=110, preexec_fn=few_files,
               downstream=f"multifilesink location={tmp_path}/%03d")
    assert p.returncode == status, p.stdout
    assert ("Too many open files" in p.stdout) == bool(status), p.stdout
    files = len(list(tmp_path.iterdir()))
    assert files < MAX_FILES if status else files == 110, files


def test_flood_holds_buffers_while_it_runs():
    """The leaks tracer lists the held buffers on SIGUSR1, and none at exit."""
    p = subprocess.Popen(
        ["gst-launch-1.0", "-q", "videotestsrc", f"num-buffers={SOURCE}", "!",
         "leaky", "method=flood", f"num-buffers={NUM_BUFFERS}", "!",
         "faulty", "method=stall", f"num-buffers={SOURCE - 1}", "!",
         "fakesink"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        env={**os.environ, **TRACER, "GST_LEAKS_TRACER_SIG": "1",
             "GST_DEBUG": "GST_TRACER:7,faulty:1"})
    try:
        # faulty stalls on the last buffer, so leaky holds all it will hold
        out = []
        assert p.stdout
        for line in p.stdout:
            out.append(line)
            if "Stalling the streaming thread" in line:
                p.send_signal(signal.SIGUSR1)
                break
        out.append(p.communicate(timeout=TIMEOUT)[0])
    finally:
        p.kill()
    out = "".join(out)
    assert p.returncode == 0, out
    assert out.count(ALIVE) == LEAKS, out
    assert "Leaks detected" not in out, out


@pytest.mark.parametrize("method", ["flood", "pool"])
def test_held_buffers_are_given_back_at_stop(method):
    p = launch(method, env=TRACER, downstream="watchdog timeout=500 ! fakesink")
    # the watchdog ends the stalled pool run with an error
    assert p.returncode == (1 if method == "pool" else 0), p.stdout
    assert p.stdout.count(ALIVE) == 0, p.stdout
    assert "Leaks detected" not in p.stdout, p.stdout


def test_pool_holds_upstreams_buffers_when_it_cannot_propose_one():
    # with a size-0 pool for audio, audiotestsrc crashed in a buffer resize
    p = subprocess.run(
        ["gst-launch-1.0", "--no-fault", "audiotestsrc", f"num-buffers={SOURCE}",
         "!", "leaky", "method=pool", f"num-buffers={NUM_BUFFERS}", "!",
         "fakesink"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        timeout=TIMEOUT, env={**os.environ, **TRACER})
    assert p.returncode == 0, p.stdout
    assert p.stdout.count(ALIVE) == 0, p.stdout


@pytest.mark.parametrize("props, passed", [("", NUM_BUFFERS + 4),
                                           ("pool-size=2", NUM_BUFFERS + 2)])
def test_pool_stalls_upstream_once_it_holds_the_pool(props, passed):
    # -v prints fakesink's last-message for every buffer it gets
    p = launch("pool", props=props,
               downstream="watchdog timeout=500 ! fakesink silent=false -v")
    assert p.returncode == 1, p.stdout
    assert "Watchdog triggered" in p.stdout, p.stdout
    assert p.stdout.count("last-message = chain") == passed, p.stdout


@pytest.mark.skipif(shutil.which("leaks") is None,
                    reason="needs macOS leaks")
@pytest.mark.parametrize("num_buffers, lost", [(NUM_BUFFERS, LEAKS - 1),
                                               (SOURCE, 0)])
def test_malloc_leaks_after_num_buffers(num_buffers, lost):
    p = launch("malloc", num_buffers, wrap=("leaks", "--atExit", "--"),
               env={"MallocStackLogging": "1"})
    # the last block stays reachable through a global, so one fewer is lost
    root = "INSTANCES OF 'ROOT LEAK: <malloc in leaky_malloc_leak>'"
    if lost:
        assert f"STACK OF {lost} {root}" in p.stdout, p.stdout
    else:
        assert "leaky_malloc_leak" not in p.stdout, p.stdout
