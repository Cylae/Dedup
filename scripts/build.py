"""Build a portable zipapp with reproducible member order, bytes and metadata."""

import io
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).absolute().parents[1]
if __name__ == "__main__":
    sys.path.insert(0, str(ROOT))

LAUNCHER = b"from dedup.__main__ import main\nraise SystemExit(main())\n"


def build(destination: Path) -> Path:
    from dedup import filesystem as fs
    from dedup.storage import publish, single

    root = fs.checked(ROOT)
    output = fs.checked(destination, missing=True)
    if output.suffix.lower() != ".pyz" or not output.is_relative_to(root):
        raise ValueError("Choose a .pyz file inside the project.")
    source = fs.checked(root / "dedup")
    members = {"__main__.py": LAUNCHER}
    inputs = [*source.glob("*.py"), source / "explorer.html"]
    for path in sorted(inputs, key=lambda p: p.name):
        with fs.lease(single(path)) as stream:
            data = stream.read().replace(b"\r\n", b"\n")
        name = "dedup/" + path.name
        if path.suffix == ".py":
            compile(data, name, "exec", dont_inherit=True)
        members[name] = data
    if not {"dedup/__main__.py", "dedup/__init__.py"} <= members.keys():
        raise ValueError("The package is missing its entry point or initializer.")
    buffer = io.BytesIO()
    # Store without compression so the output is independent of the zlib version.
    with zipfile.ZipFile(buffer, "w") as archive:
        for name, data in members.items():
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data)
    publish(output, buffer.getvalue(), replace=True)
    return output


if __name__ == "__main__":
    print(build(ROOT / "dist" / "dedup.pyz"))
