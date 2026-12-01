#!/usr/bin/env python3
"""Makes eight disposable copies of one real DNG with IFD0 Orientation = 1…8 (S04 A2,
real-provider orientation coverage; the first 128×96 LinearRaw fixtures rendered empty through
CIRAWFilter, Q-D4-19 — too small for macOS 27's RAW engine; the 256×192 ones decode).

  make_real_orientation_copies.py --source <DNG> --dest <TestWork folder>
                                  [--license TEXT] [--attribution TEXT]

The source is read only (APFS clone, then ExifTool rewrites the clone). The copies and
their manifest live in TestWork and are NEVER committed: only this script is. No CC0 DNG
exists in the lab corpora (q03/q04 manifests, checked 2026-09-30), so the S04 run used the
CC BY-SA 4.0 Play Raw HI-51210 (PENTAX K-5) locally; record its license and attribution.
"""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys

EXIFTOOL_CANDIDATES = ["/opt/homebrew/bin/exiftool", "/usr/local/bin/exiftool"]


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True)
    parser.add_argument("--dest", required=True)
    parser.add_argument("--license", default="")
    parser.add_argument("--attribution", default="")
    args = parser.parse_args()
    exiftool = next((p for p in EXIFTOOL_CANDIDATES if os.path.exists(p)), None) or shutil.which("exiftool")
    if not exiftool:
        sys.exit("exiftool not found")
    source = os.path.abspath(args.source)
    dest = os.path.abspath(args.dest)
    if "/TestWork/" not in dest + "/":
        sys.exit("--dest must be inside TestWork")
    os.makedirs(dest, exist_ok=True)
    source_hash = sha256(source)
    files = []
    for orientation in range(1, 9):
        target = os.path.join(dest, f"orientation-{orientation}.dng")
        if os.path.exists(target):
            os.remove(target)
        # cp -c: an APFS clone; ExifTool then writes a new file in place of the clone.
        subprocess.run(["/bin/cp", "-c", source, target], check=True)
        subprocess.run([exiftool, "-q", "-overwrite_original", "-n", f"-IFD0:Orientation={orientation}", target], check=True)
        read = subprocess.run([exiftool, "-s3", "-n", "-IFD0:Orientation", target], capture_output=True, text=True, check=True)
        files.append({"file": os.path.basename(target), "orientation": orientation, "readBack": int(read.stdout.strip()),
                      "sha256": sha256(target), "bytes": os.path.getsize(target)})
    if sha256(source) != source_hash:
        sys.exit("the source changed")
    manifest = {"source": source, "sourceSha256": source_hash, "license": args.license, "attribution": args.attribution,
                "exiftool": subprocess.run([exiftool, "-ver"], capture_output=True, text=True).stdout.strip(), "files": files,
                "note": "disposable local copies; never commit or redistribute"}
    with open(os.path.join(dest, "manifest.json"), "w", encoding="utf-8") as handle:
        json.dump(manifest, handle, indent=2)
    print(json.dumps({"dest": dest, "files": len(files), "readBackOK": all(f["readBack"] == f["orientation"] for f in files)}))


if __name__ == "__main__":
    main()
