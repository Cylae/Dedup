"""A three-file demonstration that stays within this checkout."""

import sys
import tempfile
from pathlib import Path


def main():
    root = Path(__file__).absolute().parents[1]
    sys.path.insert(0, str(root))
    from dedup.__main__ import main as dedup
    from dedup.storage import mkdir

    with tempfile.TemporaryDirectory(dir=mkdir(root / ".work")) as folder:
        source = Path(folder)
        for name, text in (("original", "invoice 01"), ("copy", "invoice 01"), ("edited", "invoice 02")):
            (source / f"{name}.txt").write_text(text, encoding="utf-8")
        return dedup(
            [
                "plan",
                folder,
                "--min-size",
                "0",
                "--protect",
                str(source / "original.txt"),
                "--state",
                str(source / ".dedup"),
            ]
        )


if __name__ == "__main__":
    sys.exit(main())
