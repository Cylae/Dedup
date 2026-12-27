"""Run the Windows download in isolation on disposable data with Edge and Playwright."""

import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from playwright.sync_api import expect, sync_playwright

ROOT = Path(__file__).resolve().parents[1]


def check(root: Path, pw):
    shutil.copyfile(ROOT / "dist" / "dedup.pyz", root / "dedup.pyz")
    launcher = root / "One-Click.cmd"
    shutil.copyfile(ROOT / "One-Click.cmd", launcher)
    source = root / "files"
    source.mkdir()
    for i in range(3):
        for j in range(2):
            (source / f"group-{i}-{j}.txt").write_bytes(b"TEST" * (i + 1))
    state = root / "state"

    def cli(*args):
        return json.loads(
            subprocess.check_output(
                [sys.executable, "-B", "-I", root / "dedup.pyz", *args, "--json", "--state", state],
                cwd=root,
                timeout=60,
            )
        )

    data = json.loads(
        subprocess.check_output(
            [launcher, source, "--no-open", "--json", "--state", state],
            cwd=root,
            stdin=subprocess.DEVNULL,
            timeout=60,
        )
    )
    browser = pw.chromium.launch(channel="msedge", headless=True)
    page = browser.new_page(viewport={"width": 1280, "height": 850})
    page.set_default_timeout(6000)
    errors = []
    page.on("pageerror", lambda e: errors.append(str(e)))
    page.goto(Path(data["reports"][0]).as_uri())
    page.locator("#search").fill("group-1-")
    expect(page.locator("#total")).to_have_text("1")
    print(page.locator("#selection-count").inner_text())
    with page.expect_download() as info:
        page.locator("#save-selection").click()
    file = root / "selection.json"
    info.value.save_as(file)
    for width in (390, 1280):
        page.set_viewport_size({"width": width, "height": 844})
        print("width", width, page.evaluate("document.documentElement.scrollWidth"))
        assert page.evaluate("document.documentElement.scrollWidth") <= width
    browser.close()
    assert not errors, errors
    args = ("apply", data["file"], "--selection", file)
    subset = cli(*args)
    assert len(subset["plan"]["actions"]) == 1
    assert "group-1-" in subset["plan"]["actions"][0]["target"]["path"]
    result = cli(*args, "--execute", subset["approval"])
    assert result["completed"] == 1 and len(list(source.glob("*.txt"))) == 5
    cli("restore", result["journal"], "--execute", "RESTORE")
    assert len(list(source.glob("*.txt"))) == 6
    print("browser selection, apply, restore OK")


if __name__ == "__main__":
    with (
        tempfile.TemporaryDirectory(prefix="Dedup test ", dir=ROOT) as directory,
        sync_playwright() as pw,
    ):
        check(Path(directory), pw)
