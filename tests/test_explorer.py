"""Exercise packaged HTML, untrusted text and the actual embedded JavaScript."""

import base64
import csv
import gzip
import hashlib
import io
import json
import re
import shutil
import subprocess
import unittest
from dataclasses import asdict
from unittest.mock import patch

from dedup.explorer import render
from dedup.model import Entry


def report():
    entry = asdict(Entry("a", 1024, 0, "inode", sha256="c" * 64))
    pair = [entry, dict(entry, path="b", identity="second")]
    groups = [
        dict(id=f"group-{i}", entries=pair, potential=i, evidence="sha256", kind="local")
        for i in range(27)
    ]
    groups.append(
        dict(
            id="album",
            kind="mixed",
            evidence="md5",
            potential=0,
            entries=[
                dict(entry, links=2, peers=["a", "other/alias"], protected=True, covered=False),
                dict(
                    entry,
                    path='  =IF("x",1,0)',
                    identity="@remote",
                    source="drive",
                    sha256="",
                    md5="f" * 32,
                ),
            ],
        )
    )
    return dict(
        groups=groups,
        warnings=["Unable to open file"],
        stats=dict(indexed=56, skipped=1),
        comparison=[
            dict(strategy="quarantine", actions=27, bytes=123, quarantine=27, hardlink=0, trash=0)
        ],
    )


class ExplorerTests(unittest.TestCase):
    def test_large_group_round_trips_without_embedding_plan_actions(self):
        data = report()
        data["groups"][0]["entries"] = [
            dict(data["groups"][0]["entries"][0], path=f"</script>文{i}") for i in range(19)
        ]
        data["plan"] = dict(strategy="quarantine", roots=[], drive=None, actions=["private decision"])
        with patch("dedup.explorer.PART_SIZE", 7):
            page = render(data)
        meta = json.loads(page.split('id="scan">')[1].split("</script>")[0])
        self.assertEqual(meta["plan"]["actionCount"], 1)
        self.assertEqual(data["plan"]["actions"], ["private decision"])
        self.assertNotIn("private decision", page)
        self.assertEqual(meta["groups"], [])
        self.assertEqual(meta["packedGroups"], len(data["groups"]))
        entries = []
        for chunk in re.findall(r'class="part">([^<]+)</script>', page):
            part = json.loads(gzip.decompress(base64.b64decode(chunk)))
            self.assertLessEqual(sum(len(g["entries"]) for g in part), 7)
            entries.extend(e for g in part for e in g["entries"])
        self.assertEqual(len(entries), meta["packedCopies"])
        expected = [e for g in data["groups"] for e in g["entries"]]
        self.assertEqual(entries, json.loads(json.dumps(expected)))

    def test_data_is_inert_and_round_trips(self):
        data = report()
        payload = "</sCrIpT><script>throw 1</script><!--\u2028\u202eÉλ@@DATA@@"
        data["warnings"] = [payload]
        data["groups"][0]["entries"][0]["path"] = payload
        page = render(data)
        self.assertEqual(page.lower().count("</script>"), 2)
        embedded = page.split('id="scan">')[1].split("</script>")[0]
        self.assertNotIn("<", embedded)
        self.assertEqual(json.loads(embedded), json.loads(json.dumps(data)))
        self.assertNotIn("innerHTML", page)

    def test_only_the_embedded_script_and_stylesheet_are_allowed(self):
        page = render(report())
        self.assertIn("default-src 'none'", page)
        self.assertNotIn("unsafe-inline", page)
        for tag in ("style", "script"):
            code = page.split(f"<{tag}>")[1].split(f"</{tag}>")[0]
            digest = base64.b64encode(hashlib.sha256(code.encode()).digest()).decode()
            self.assertIn(f"{tag}-src 'sha256-{digest}'", page)

    @unittest.skipUnless(shutil.which("node"), "Node is optional for testing the offline script")
    def test_browser_script_on_an_in_memory_dom(self):
        data = report()
        data.update(
            command="one-click",
            sha256_only=True,
            file="plan.json",
            approval="abc",
            plan=dict(
                strategy="quarantine",
                actions=[
                    dict(
                        group="group-8",
                        action="quarantine",
                        target=dict(path="a"),
                        survivor=dict(path="b"),
                    )
                ],
                roots=["C:\\", "D:\\"],
                drive="archive:",
            ),
        )
        with patch("dedup.explorer.PART_SIZE", 1):
            page = render(data)
        chunks = re.findall(r'class="part">([^<]+)</script>', page)
        ids = re.findall(r' id="([^"]+)"', page)
        self.assertEqual(len(ids), len(set(ids)))
        script = page.split("<script>")[1].split("</script>")[0]
        payload = page.split('id="scan">')[1].split("</script>")[0]
        # Keep this fixture small. Use real script functions, event handlers and CSV output.
        fixture = """
        const assert = require("node:assert/strict");
        console.debug = () => {};
        class Element {
          children = []; attrs = {}; value = "";
          setAttribute(k,v) { this.attrs[k] = String(v) }
          getAttribute(k) { return this.attrs[k] }
          append(...kids) {
            for (const kid of kids) { kid.remove(); this.children.push(kid); kid.parent = this }
          }
          replaceChildren(...kids) { this.children = []; this.append(...kids) }
          get lastChild() { return this.children.at(-1) }
          remove() {
            if (this.parent) this.parent.children = this.parent.children.filter(k => k !== this);
          }
          scrollIntoView() {} querySelector() {return this} focus() {}
        }
        const elements = Object.fromEntries(ids.map(id => [id,new Element()]));
        const document = {getElementById:id => elements[id], createElement:() => new Element(),
                          querySelectorAll:() => chunks.map(textContent=>Object.assign(new Element(),{textContent})),
                          createElementNS:() => new Element()};
        elements.scan.textContent = json;
        elements.sort.value = "potential";
        """
        checks = r"""
        ready.then(() => {
        assert.equal(elements.review.hidden,false);
        assert.equal(elements.loading.hidden,true);
        assert.match(elements.scope.textContent,/SHA-256 only/);
        assert.match(elements["plan-title"].textContent,/1 action /);
        const rows = elements.groups;
        assert.equal(elements.sources.hidden,false);
        assert.equal(elements.sources.textContent,"Scan scope · C:\\ · D:\\ · Google Drive (archive:)");
        assert.equal(matches.length,28);
        assert.equal(matches[0].id,"group-26");
        assert.equal(rows.children.length,25);
        assert.equal(elements.files.textContent,"56");
        assert.equal([...csv(matches)].length,57);
        assert.equal(elements["planned-filter"].hidden,false);
        assert.deepEqual(selectionData(),{format:"dedup-selection-1",plan:"abc",groups:["group-8"]});
        assert.equal(elements["save-selection"].disabled,false);
        assert.equal(elements["page-count"].textContent,"of 2");
        assert.equal(elements["mark-page"].textContent,"Bookmark page (+25)");
        elements.next.onclick();
        assert.equal(elements["page-number"].value,2);
        elements["mark-page"].onclick();
        assert.equal(selected.size,3);
        assert.equal(elements["mark-page"].disabled,true);
        assert.deepEqual(selectionData().groups,["group-8"]);
        shortlist.onclick();
        assert.equal(matches.length,3);
        assert.equal(elements.jump.hidden,true);
        assert.equal(elements["save-selection"].disabled,true);
        selected.clear();
        elements.reset.onclick();
        search.value = "group-8";
        search.oninput();
        assert.equal(elements.results.inert,true);
        assert.equal(elements["save-selection"].disabled,true);
        assert.equal(elements.export.disabled,true);
        elements.reset.onclick();
        assert.equal(elements.results.inert,false);
        show.value = "delete";
        show.onchange();
        assert.equal(elements["save-selection"].disabled,true);
        assert.equal(selectionData().groups.length,0);
        show.value = "quarantine";
        show.onchange();
        assert.equal(matches.length,1);
        assert.equal(elements["selection-danger"].hidden,true);
        assert.equal(elements["action-breakdown"].textContent,"Quarantine 1 (1 KiB)");
        const pair = matches[0].entries;
        pair.push({...pair[1],path:"extra",decision:"hardlink"});
        filter();
        assert.match(elements["action-breakdown"].textContent,/Hardlinks 1 \(1 KiB\)/);
        assert.match(elements["selection-count"].textContent,/2 actions/);
        pair.pop();
        show.value = "planned";
        show.onchange();
        assert.equal(matches.length,1);
        assert.equal(matches[0].id,"group-8");
        assert.deepEqual(matches[0].entries.map(e=>[e.path,e.decision]),[["b","keep"],["a","quarantine"]]);
        const cards = expand(matches[0]).children;
        assert.equal(cards[1].children[0].children[0].children[0].textContent,"Quarantine");
        assert.match([...csv(matches)][1],/"keep"\r\n$/);
        elements.reset.onclick();
        assert.equal(typeBit("archive:folder/CLIP.MKV"),typeBits.get("video"));
        assert.equal(typeBit("archive:.hidden"),typeBits.get("none"));
        assert.equal(typeBit("C:\\parent.mp4\\foo.unknown"),typeBits.get("other"));
        assert.equal(typeBit("README.TXT"),typeBits.get("text"));
        scan.groups[3].entries = [{...scan.groups[3].entries[0],peers:["a","C:\\alias.MOV"]},
                                  {...scan.groups[3].entries[1],path:"file.txt"}];
        for (const key of ["video","text"]) {
          fileType.value = key;
          fileType.onchange();
          assert.equal(matches.length,1);
          assert.equal(matches[0].id,"group-3");
          assert.equal([...csv(matches)].length,3);
        }
        elements.reset.onclick();
        assert.equal(fileType.value,"");
        assert.equal(matches.length,28);
        elements.next.onclick();
        assert.equal(rows.children.length,3);
        assert.equal(elements.next.disabled,true);
        elements.prev.onclick();
        for (const value of ["protected","peers","incomplete","md5"]) {
          show.value = value;
          show.onchange();
          assert.equal(matches.length,1);
        }
        for (const value of ["ALIAS","@remote","ffFff","album"]) {
          search.value = value;
          filter();
          assert.equal(matches[0].id,"album");
        }
        const group = rows.lastChild;
        const [mark,open] = group.lastChild.children;
        open.onclick();
        assert.equal(group.lastChild.children.length,3);
        open.onclick();
        assert.equal(group.children.length,1);
        mark.onclick();
        elements.reset.onclick();
        assert.equal(matches.length,28);
        shortlist.onclick();
        assert.equal(matches.length,1);
        assert.equal(elements.total.textContent,"1");
        process.stdout.write([...csv(matches)].join(""));
        rows.lastChild.lastChild.children[0].onclick();
        assert.equal(elements.export.disabled,true);
        assert.equal(elements.empty.hidden,false);
        elements.reset.onclick();
        locationFilter.value = "drive";
        locationFilter.onchange();
        assert.equal(matches.length,0);
        const many = Array.from({length:61}, (_,i) => ({...scan.groups[0].entries[0],path:"file-"+i}));
        scan.groups.push({...scan.groups[0],id:"many",entries:many});
        elements.reset.onclick();
        order.value = "copies";
        order.onchange();
        assert.equal(matches[0].id,"many");
        search.value = "file-60";
        filter();
        const details = expand(matches[0]);
        assert.equal(details.children.length,26);
        assert.equal(details.children[0].children[1].textContent,"file-0");
        assert.equal(details.children[1].children[1].textContent,"file-60");
        details.lastChild.onclick();
        details.lastChild.onclick();
        assert.equal(details.children.length,61);
        scan.groups = [];
        filter();
        assert.equal(elements["empty-title"].textContent,"No duplicate groups found");
        });
        """
        source = f"const ids = {json.dumps(ids)}, json = {json.dumps(payload)};\n"
        source += f"const chunks = {json.dumps(chunks)};\n"
        result = subprocess.run(
            [shutil.which("node"), "-"],
            input=(source + fixture + script + checks).encode(),
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        rows = list(csv.DictReader(io.StringIO(result.stdout.decode())))
        self.assertEqual(len(rows), 2)
        self.assertEqual([r["Survivor"] for r in rows], ["true", "false"])
        self.assertEqual(json.loads(rows[0]["PeerPathsJSON"]), ["a", "other/alias"])
        self.assertEqual(rows[1]["Path"], '\'  =IF("x",1,0)')
        self.assertEqual(rows[1]["Identity"], "'@remote")

        failure = """
        ready.then(() => {
          assert.match(elements["load-status"].textContent, /Incomplete scan data/);
          assert.notEqual(elements.loading.hidden,true);
          assert.equal(elements.groups.children.length,0);
          process.stdout.write("error displayed");
        });
        """
        result = subprocess.run(
            [shutil.which("node"), "-"],
            input=(source + "chunks.pop();\n" + fixture + script + failure).encode(),
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(result.stdout, b"error displayed")

    @unittest.skipUnless(shutil.which("node"), "Node is optional for testing the offline script")
    def test_phone_dashboard_in_dom(self):
        entry = asdict(Entry("DCIM/Camera/a.jpg", 100, 0, "id1", source="phone", sha256="a" * 64))
        local = dict(entry, path="C:\\Backup\\a.jpg", identity="id2", source="local")
        dup = dict(entry, path="Download/a-dup.jpg", identity="id3", source="phone")
        data = dict(
            command="one-click",
            groups=[
                dict(
                    id="g-mixed", kind="mixed", evidence="sha256", potential=100, entries=[local, entry]
                ),
                dict(id="g-phone", kind="phone", evidence="sha256", potential=100, entries=[entry, dup]),
            ],
            warnings=[],
            stats=dict(indexed=3, skipped=0),
            scope=dict(roots=["C:\\Backup", "C:\\CrossDevice\\Pixel\\storage"], drive=None),
            phone=dict(
                name="Pixel",
                mode="link",
                root="C:\\CrossDevice\\Pixel\\storage",
                files=5,
                bytes=500,
                categories=[dict(type="image", files=5, bytes=500)],
                folders=[
                    dict(path="DCIM/Camera", files=3, bytes=300),
                    dict(path="Download", files=2, bytes=200),
                ],
                largest=[dict(path="DCIM/Camera/a.jpg", bytes=100)],
                coverage=dict(
                    compared=True,
                    internal_duplicate_files=1,
                    internal_duplicate_bytes=100,
                    backed_up_files=1,
                    backed_up_bytes=100,
                    unbacked_files=4,
                    unbacked_bytes=400,
                ),
            ),
        )
        page = render(data)
        ids = re.findall(r' id="([^"]+)"', page)
        self.assertEqual(len(ids), len(set(ids)))
        script = page.split("<script>")[1].split("</script>")[0]
        payload = page.split('id="scan">')[1].split("</script>")[0]
        source = f"const ids = {json.dumps(ids)}, json = {json.dumps(payload)};\n"
        fixture = """
        const assert = require("node:assert/strict");
        console.debug = () => {};
        class Element {
          children = []; attrs = {}; value = "";
          setAttribute(k,v) { this.attrs[k] = String(v) }
          getAttribute(k) { return this.attrs[k] }
          append(...kids) {
            for (const kid of kids) { kid.remove(); this.children.push(kid); kid.parent = this }
          }
          replaceChildren(...kids) { this.children = []; this.append(...kids) }
          get lastChild() { return this.children.at(-1) }
          remove() {
            if (this.parent) this.parent.children = this.parent.children.filter(k => k !== this);
          }
          scrollIntoView() {} querySelector() {return this} focus() {}
        }
        const elements = Object.fromEntries(ids.map(id => [id,new Element()]));
        const document = {getElementById:id => elements[id], createElement:() => new Element(),
                          querySelectorAll:() => [], createElementNS:() => new Element()};
        elements.scan.textContent = json;
        elements.sort.value = "potential";
        """
        checks = """
        ready.then(() => {
          assert.equal(elements["phone-inventory"].hidden, false);
          assert.equal(elements["phone-coverage"].hidden, false);
          assert.equal(elements["phone-coverage"].children.length, 3);
          assert.equal(elements["phone-folders"].children.length, 2);
          assert.equal(elements["phone-backed-filter"].hidden, false);
          assert.equal(matches.length, 2);
          locationFilter.value = "phone-backed";
          locationFilter.onchange();
          assert.equal(matches.length, 1);
          assert.equal(matches[0].id, "g-mixed");
          locationFilter.value = "with-phone";
          locationFilter.onchange();
          assert.equal(matches.length, 2);
          locationFilter.value = "phone";
          locationFilter.onchange();
          assert.equal(matches.length, 1);
          assert.equal(matches[0].id, "g-phone");
          process.stdout.write("phone dom ok");
        });
        """
        result = subprocess.run(
            [shutil.which("node"), "-"],
            input=(source + fixture + script + checks).encode(),
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(result.stdout, b"phone dom ok")
