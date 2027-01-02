"""Run the Windows download in isolation on disposable data with Edge and Playwright."""

import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from playwright.sync_api import expect, sync_playwright

ROOT = Path(__file__).resolve().parents[1]


def check_large_report(root, page, data):
    """Split one synthetic group across gzip parts in the portable renderer."""
    sys.path.insert(0, str(root / "dedup.pyz"))
    try:
        from dedup.explorer import render
    finally:
        sys.path.pop(0)

    template = data["groups"][0]
    original = template["entries"][0]
    groups, actions = [], []
    for i in range(60):
        copies = 2050 if i == 0 else 2
        entries = []
        for j in range(copies):
            name = f"synthetic-group-{i}-copy-{j}.txt"
            entries.append(dict(original, path=name, identity=name, peers=[name]))
        group = dict(
            template, id=f"group-{i}", entries=entries, potential=(copies - 1) * original["size"]
        )
        groups.append(group)
        actions.extend(
            dict(group=group["id"], target=target, survivor=entries[0], action="quarantine")
            for target in entries[1:]
        )
    saved = dict(data["plan"], actions=actions)
    sample = dict(data, groups=groups, plan=saved, approval="synthetic", comparison=[])
    path = root / "synthetic.html"
    html = render(sample)
    assert html.count('class="part"') > 1
    path.write_text(html, encoding="utf-8")
    page.goto(path.as_uri())
    expect(page.locator("#total")).to_have_text("60")
    expect(page.locator("#files")).to_have_text("2,168")
    expect(page.locator("#selection-count")).to_contain_text("2,108 actions")
    page.locator("#search").fill("copy-2049.txt")
    expect(page.locator("#total")).to_have_text("1")
    expect(page.locator("#selection-count")).to_contain_text("2,049 actions")
    row = page.locator(".open").first
    row.press("Enter")
    expect(page.locator(".item").nth(1)).to_contain_text("copy-2049.txt")
    page.locator(".more").press("Enter")
    expect(page.locator(".item")).to_have_count(50)
    page.keyboard.press("Escape")
    expect(row).to_be_focused()
    expect(row).to_have_attribute("aria-expanded", "false")
    page.locator("#reset").click()
    number = page.locator("#page-number")
    number.fill("4")
    number.press("Enter")
    expect(page.locator("#range")).to_contain_text("1–25")
    number.fill("3")
    number.press("Enter")
    expect(page.locator(".mark").first).to_be_focused()
    expect(page.locator("#range")).to_contain_text("51–60")
    page.locator("#mark-page").press("Space")
    expect(page.locator("#shortlist")).to_be_focused()
    page.keyboard.press("Enter")
    expect(page.locator("#total")).to_have_text("10")
    with page.expect_download() as downloaded:
        page.locator("#save-selection").click()
    selection = root / "synthetic.json"
    downloaded.value.save_as(selection)
    assert json.loads(selection.read_bytes())["groups"] == [f"group-{i}" for i in range(50, 60)]
    print("Compressed report, keyboard navigation and batch selection OK")


def check_phone_report(root, page, cli):
    received = root / "Received files"
    camera = received / "DCIM" / "Camera"
    camera.mkdir(parents=True)
    for i, body in enumerate((b"TEST", b"song", b"song", b"one", b"two", b"three")):
        target = camera / f"track-{i}.mp3" if i < 2 else received / f"track-{i}.mp3"
        target.write_bytes(body)
    review = cli("one-click", root / "files", "--phone-import", received, "--no-open")
    assert "plan" not in review
    page.goto(Path(review["reports"][0]).as_uri())
    expect(page.locator("#phone-files")).to_contain_text("6 files")
    expect(page.locator("#phone-note")).to_contain_text("transfer folder")
    expect(page.locator("#phone-coverage")).to_contain_text("Backed up")
    expect(page.locator("#phone-coverage")).to_contain_text("Only on phone")
    expect(page.locator("#phone-coverage")).to_contain_text("Phone duplicates")
    expect(page.locator("#phone-folders")).to_contain_text("DCIM/Camera")
    expect(page.locator("#phone-folders")).to_contain_text("(root)")
    expect(page.locator("#phone-largest li:visible")).to_have_count(4)
    page.locator("#phone-files-toggle").press("Enter")
    expect(page.locator("#phone-largest li:visible")).to_have_count(6)
    expect(page.locator("#total")).to_have_text("4")
    page.locator("#location").select_option("with-phone", timeout=2000)
    expect(page.locator("#total")).to_have_text("2")
    page.locator("#location").select_option("phone-backed")
    expect(page.locator("#total")).to_have_text("1")
    page.locator("#location").select_option("phone")
    expect(page.locator("#total")).to_have_text("1")
    expect(page.locator("#selection")).to_be_hidden()
    expect(page.locator("#compare")).to_be_hidden()
    for width in (390, 1280):
        page.set_viewport_size({"width": width, "height": 844})
        assert page.evaluate("document.documentElement.scrollWidth") <= width
    print("Read-only phone review and mixed-location filters OK")


def check(root: Path, pw, archive: Path = ROOT / "dist" / "dedup.pyz"):
    shutil.copyfile(archive, root / "dedup.pyz")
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
    page.set_default_timeout(15000)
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
    check_large_report(root, page, data)
    check_phone_report(root, page, cli)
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
