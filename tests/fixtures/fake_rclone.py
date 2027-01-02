"""Offline process fixture. The executable only exchanges metadata over pipes."""

import hashlib
import json
import os
import sys
import time


def main(command, *args):
    mode = os.environ.get("DEDUP_DRIVE_FIXTURE")
    if any(key in os.environ for key in ("RCLONE_EXCLUDE", "RCLONE_LOG_FILE", "RCLONE_OUTPUT_FILE")):
        sys.exit(91)
    if command == "listremotes":
        print('[{"name":"archive","type":"drive","source":"file"}]')
        return
    if command == "lsjson":
        if mode == "shared" and "--drive-auth-owner-only=true" in args:
            print("[]")
            return
        if mode == "delayed":
            time.sleep(1.25)
        if mode == "timeout":
            print("[", flush=True)
            time.sleep(20)
            return
        row = dict(
            Path="O'Brien & famille.jpg",
            IsDir=False,
            ID="my-drive-object",
            Size=4,
            ModTime="2026-02-03T10:00:00Z",
            Hashes={"sha256": "a" * 64},
        )
        if mode in ("match", "pair", "shared", "mixed-hashes"):
            row["Hashes"] = {"sha256": hashlib.sha256(b"test").hexdigest()}
        if args[0].endswith(":"):
            if "--recursive" in args:
                row["Path"] = "Photos/" + row["Path"]
            else:
                row = dict(Path="Photos", IsDir=True, ID="my-directory")
        print("[")
        if mode == "mixed-hashes" and not row["IsDir"]:
            notes = dict(
                row,
                ID="notes",
                Path=row["Path"].replace("O'Brien & famille.jpg", "notes.txt"),
                Size=5,
                Hashes={"md5": hashlib.md5(b"notes", usedforsecurity=False).hexdigest()},
            )
            print(json.dumps(notes) + ",")
        if mode == "pair" and not row["IsDir"]:
            print(
                json.dumps(
                    dict(row, ID="second", Path=row["Path"].replace("O'Brien & famille", "Other"))
                )
                + ","
            )
        print(json.dumps(row))
        print("]")
        if mode == "error":
            sys.exit(5)
        return
    if command == "deletefile" and mode != "fail-trash" and "--drive-use-trash=true" in args:
        return
    sys.exit(92)


if __name__ == "__main__":
    main(*sys.argv[1:])
