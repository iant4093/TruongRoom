#!/usr/bin/env python3
"""Content digest of selected paths of a source tree (Scripts/build-codecs.sh, ADR-038).

  tree_digest.py [--suffix .c --suffix .h …] <root> <path> [<path> …]     prints one lowercase SHA-256

Every `<path>` is a file or a directory under `<root>`. With `--suffix`, only the files of a
directory whose names end in one of the suffixes count (a path that names a file always counts):
the build's inputs are sources and headers, and a repository may leave other files (test data,
dictionaries) out of its commit archives. The digest is the SHA-256 of the lines

    <sha256 of the file's bytes>  <path relative to root, POSIX separators>\n

for every regular file in scope, sorted by path (bytewise). It depends only on file contents and
names, not on the archive container, timestamps or modes, so the same sources give the same digest
whether they came from a GitHub commit archive or a git checkout. A symbolic link or a missing path
in scope is an error (exit 2): a link could point outside the verified tree.
"""

import hashlib
import os
import sys

sys.dont_write_bytecode = True


def file_sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def tree_digest(root, scopes, suffixes=()):
    root = os.path.abspath(root)
    files = []
    for scope in scopes:
        start = os.path.join(root, scope)
        if os.path.islink(start):
            raise ValueError(f"symbolic link in scope: {scope}")
        if os.path.isfile(start):
            files.append(scope)
        elif os.path.isdir(start):
            for folder, names, leaves in os.walk(start):
                names.sort()
                for name in names + [leaf for leaf in leaves if not suffixes or leaf.endswith(tuple(suffixes))]:
                    if os.path.islink(os.path.join(folder, name)):
                        raise ValueError(f"symbolic link in scope: {os.path.relpath(os.path.join(folder, name), root)}")
                for leaf in leaves:
                    if suffixes and not leaf.endswith(tuple(suffixes)):
                        continue
                    files.append(os.path.relpath(os.path.join(folder, leaf), root).replace(os.sep, "/"))
        else:
            raise ValueError(f"missing path in scope: {scope}")
    lines = [f"{file_sha256(os.path.join(root, path))}  {path}\n".encode() for path in sorted(set(files), key=lambda p: p.encode())]
    return hashlib.sha256(b"".join(lines)).hexdigest(), len(lines)


def main():
    arguments = sys.argv[1:]
    suffixes = []
    while len(arguments) >= 2 and arguments[0] == "--suffix":
        suffixes.append(arguments[1])
        arguments = arguments[2:]
    if len(arguments) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        digest, count = tree_digest(arguments[0], arguments[1:], suffixes)
    except (OSError, ValueError) as error:
        print(f"tree_digest: {error}", file=sys.stderr)
        return 2
    print(digest)
    print(f"{count} files", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
