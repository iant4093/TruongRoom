#!/usr/bin/env python3
"""ADR-153: a synthetic Lightroom catalog whose recorded folders lead out of a run's folder. Standard library only.

  make_adr153_lightroom.py --out DIR

Writes DIR/plain and DIR/armed, the same data twice, each with

  adr153lr/lr/Synthetic.lrcat     the standard synthetic catalog, with its two roots recorded as
                                    RootA: <that folder>/adr153lr/RootA/ (inside the run's folder `adr153lr`)
                                    RootB: <that folder>/outside/RootB/, also "../../outside/RootB/" from the catalog
  adr153lr/RootA/2026/            placeholder originals; 2026/trip is a symlink to outside/trip
  outside/trip, outside/RootB     placeholder originals outside the run's folder
  expected.json                   {"inside": n, "throughSymlink": n, "outsideRoot": n}: originals per place, counted here

DIR must be its final place: the catalogs record absolute paths.
"""

import argparse
import json
import os
import sqlite3
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import make_synthetic_lrcat as synthetic  # noqa: E402


def make(base):
    run, outside = os.path.join(base, "adr153lr"), os.path.join(base, "outside")
    for folder in (os.path.join(run, "lr"), os.path.join(run, "RootA", "2026"), os.path.join(outside, "trip"), os.path.join(outside, "RootB")):
        os.makedirs(folder)
    os.symlink(os.path.join(outside, "trip"), os.path.join(run, "RootA", "2026", "trip"))
    path = os.path.join(run, "lr", "Synthetic.lrcat")
    synthetic.write_standard(path, 1504001)
    connection = sqlite3.connect(path)
    roots = {1: os.path.join(run, "RootA") + "/", 2: os.path.join(outside, "RootB") + "/"}
    connection.execute("UPDATE AgLibraryRootFolder SET absolutePath=?, relativePathFromCatalog=NULL WHERE id_local=1", (roots[1],))
    connection.execute("UPDATE AgLibraryRootFolder SET absolutePath=?, relativePathFromCatalog='../../outside/RootB/' WHERE id_local=2", (roots[2],))
    connection.commit()
    files = connection.execute("SELECT d.rootFolder, d.pathFromRoot || f.baseName || '.' || f.extension FROM AgLibraryFile f "
                               "JOIN AgLibraryFolder d ON d.id_local = f.folder").fetchall()
    connection.close()
    counts = {"inside": 0, "throughSymlink": 0, "outsideRoot": 0}
    for root, relative in files:
        synthetic.place_original(os.path.join(roots[root], relative), "%s/%s" % (root, relative))
        counts["outsideRoot" if root == 2 else "throughSymlink" if relative.startswith("2026/trip/") else "inside"] += 1
    with open(os.path.join(base, "expected.json"), "w", encoding="utf-8") as handle:
        json.dump(counts, handle)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", required=True)
    out = os.path.realpath(parser.parse_args().out)
    for name in ("plain", "armed"):
        make(os.path.join(out, name))
    return 0


if __name__ == "__main__":
    sys.exit(main())
