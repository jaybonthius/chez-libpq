"""Runs a command and ends a test program that hangs.

watch.py COMMAND... runs the command, which names each test as it starts it.
After two minutes without a word, what the hung program's threads are doing
and the end of the server's logs are written, and the program is ended, so
that the other tests run.
"""
import os
import selectors
import signal
import subprocess
import sys

SILENCE = 120


def descendants(root):
    table = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,comm="], capture_output=True, text=True).stdout
    children, names = {}, {}
    for line in table.splitlines():
        pid, parent, name = line.split(None, 2)
        children.setdefault(int(parent), []).append(int(pid))
        names[int(pid)] = os.path.basename(name)
    found, left = [], [root]
    while left:
        for pid in children.get(left.pop(), []):
            found.append((pid, names[pid]))
            left.append(pid)
    return found


def report(pid):
    if sys.platform == "darwin":
        subprocess.run(["sample", str(pid), "1", "-mayDie"], timeout=60)
    folder = os.environ["PGTEST_FOLDER"]
    for log in ("log", "bouncer/log"):
        path = os.path.join(folder, log)
        if os.path.exists(path):
            print(f"--- {log}", flush=True)
            subprocess.run(["tail", "-n", "40", path])


def main():
    # make's children reach its job server through inherited descriptors.
    command = subprocess.Popen(sys.argv[1:], stdout=subprocess.PIPE, close_fds=False)
    hung = False
    with selectors.DefaultSelector() as ready:
        ready.register(command.stdout, selectors.EVENT_READ)
        while True:
            if ready.select(SILENCE):
                data = os.read(command.stdout.fileno(), 65536)
                if not data:
                    break
                sys.stdout.buffer.write(data)
                sys.stdout.flush()
                continue
            hung = True
            print(f"HUNG: no word for {SILENCE} seconds", flush=True)
            for pid, name in descendants(command.pid):
                if name.startswith("scheme"):
                    report(pid)
                    os.kill(pid, signal.SIGKILL)
    return command.wait() or int(hung)


sys.exit(main())
