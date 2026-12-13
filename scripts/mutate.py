#!/usr/bin/env python3
"""Apply one mutation to a source file: replace OLD by NEW, which must occur exactly once.

usage: mutate.py <file> <old> <new>
"""
import sys

path, old, new = sys.argv[1:4]
s = open(path).read()
n = s.count(old)
if n != 1:
    sys.exit(f"MUTATION NOT APPLIED: {old!r} occurs {n} times in {path}")
open(path, "w").write(s.replace(old, new))
