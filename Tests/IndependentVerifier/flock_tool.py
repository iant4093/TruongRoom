#!/usr/bin/env python3
"""A second, independent process for catalog writer-lock tests (S02, brief C6).

  flock_tool.py hold  <catalog.lock>   take LOCK_EX|LOCK_NB, print "LOCKED <pid> <inode>",
                                       then sleep until killed (SIGKILL releases the lock)
  flock_tool.py probe <catalog.lock>   print "free" or "held" (a free lock is released at once)
  flock_tool.py sqlite-hold-write <catalog.sqlite> <seconds>
                                       BEGIN IMMEDIATE on the database, print "WRITING", hold
                                       the write lock for <seconds>, then roll back

Never creates or deletes the lock file, and never writes data to a catalog.
"""

import errno
import fcntl
import os
import sqlite3
import sys
import time
from urllib.parse import quote


def open_lock(path):
    return os.open(path, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))


def hold(path):
    fd = open_lock(path)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as error:
        if error.errno in (errno.EWOULDBLOCK, errno.EAGAIN):
            print("BUSY", flush=True)
            return 3
        raise
    print(f"LOCKED {os.getpid()} {os.fstat(fd).st_ino}", flush=True)
    while True:
        time.sleep(60)


def probe(path):
    fd = open_lock(path)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            if error.errno in (errno.EWOULDBLOCK, errno.EAGAIN):
                print("held", flush=True)
                return 0
            raise
        fcntl.flock(fd, fcntl.LOCK_UN)
        print("free", flush=True)
        return 0
    finally:
        os.close(fd)


def sqlite_hold_write(path, seconds):
    uri = "file:" + quote(os.path.abspath(path))
    connection = sqlite3.connect(uri, uri=True, isolation_level=None, timeout=0.1)
    connection.execute("BEGIN IMMEDIATE")
    print("WRITING", flush=True)
    time.sleep(float(seconds))
    connection.execute("ROLLBACK")
    connection.close()
    print("RELEASED", flush=True)
    return 0


def main(argv):
    if len(argv) >= 3 and argv[1] == "hold":
        return hold(argv[2])
    if len(argv) >= 3 and argv[1] == "probe":
        return probe(argv[2])
    if len(argv) >= 4 and argv[1] == "sqlite-hold-write":
        return sqlite_hold_write(argv[2], argv[3])
    sys.stderr.write(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
