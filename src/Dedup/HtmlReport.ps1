function Get-DedupHtmlHeader {
    return @'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'nonce-REPORT_NONCE'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>Duplicate explorer | DedupMaster Pro</title>
<style>
:root{color-scheme:light;--text:#142f38;--muted:#526872;--line:#dce4e5;--green:#006954;--paper:#fff}
*{box-sizing:border-box}
body{margin:0;background:#f3f6f7;color:var(--text);font:15px/1.5 "Segoe UI",system-ui,sans-serif}
main,header>div{width:min(1120px,94%);margin:auto}
header{background:#102e36;color:white;border-bottom:4px solid #53d7ad}
header>div{display:flex;align-items:center;gap:12px;padding:17px 0}
header strong{letter-spacing:.02em;font-size:17px}
header span{margin-left:auto;color:#b8e3d8;font-size:13px}
h1{font-size:clamp(28px,4vw,40px);margin:28px 0 0;letter-spacing:-.04em;line-height:1.2}
p{margin:6px 0;color:var(--muted)}
.cards{display:grid;grid-template-columns:repeat(4,1fr);gap:14px;margin:24px 0 10px}
.cards div{background:var(--paper);border:1px solid var(--line);border-radius:14px;padding:16px 20px}
.cards small{display:block;color:var(--muted);font-size:13px;font-weight:600}
.cards strong{font-size:clamp(21px,2.4vw,30px);letter-spacing:-.04em;font-variant-numeric:tabular-nums}
.cards div:first-child{background:var(--green);color:white;border-color:var(--green)}
.cards div:first-child small{color:#c3f6df}
.tools,.bar,nav,.tags,.group-tools{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
.group-tools{justify-content:space-between;padding:8px 18px;background:#f7f9fa}
.group-tools button{min-height:32px;padding:5px 10px}
.group-tools button[aria-pressed=true]{background:#d3f4e3;color:#006149;border-color:#79c7ab}
.more{display:block;margin:12px auto}
.tools{margin:26px 0 14px}
label{display:flex;flex-direction:column;gap:5px;font-weight:600;font-size:13px}
label:first-child{flex:1;min-width:215px}
input,select,button{background:white;color:var(--text);font:400 14px "Segoe UI",system-ui,sans-serif;border:1px solid #b1c3c6;border-radius:8px;padding:9px 12px;min-height:40px}
button,summary,select{cursor:pointer}
button:hover,summary:hover{background:#edf8f5}
button:disabled{opacity:.5;cursor:default}
button.primary{color:white;background:var(--green);border-color:var(--green);font-weight:600}
button.primary:hover{background:#075544}
:focus-visible{outline:3px solid #338ce7;outline-offset:3px}
.bar{margin:12px 0}
#count{margin-right:auto;font-size:14px;font-weight:600}
#notice{border-left:4px solid #d38b22;background:#fff3dd;color:#733809;padding:10px}
details.group{background:white;border:1px solid var(--line);border-radius:12px;margin:10px 0;overflow:hidden}
details.group[open]{border-color:#9bbfba;box-shadow:0 4px 12px #163c4808}
summary{list-style:none;padding:17px;display:grid;grid-template-columns:22px minmax(0,1fr) auto;gap:10px;align-items:center}
summary::-webkit-details-marker{display:none}
summary::before{content:'\203A';font-size:24px;line-height:1;text-align:center;color:var(--green)}
details[open]>summary::before{transform:rotate(90deg)}
summary:focus-visible{outline-offset:-4px}
.title{display:block;font-size:17px;font-weight:650;overflow-wrap:anywhere}
.sub{display:block;color:var(--muted);font-size:13px}
.amount{text-align:right;font-size:17px;font-weight:650;font-variant-numeric:tabular-nums}
.entry{border-top:1px solid var(--line);padding:14px 20px 14px 49px}
.entry.keep{background:#f1faf6}
.tags{font-size:13px;color:var(--muted);gap:6px}
.tag{background:#e8eef1;color:#294a59;font-size:12px;font-weight:650;border-radius:5px;padding:2px 7px}
.title .tag{margin-left:8px;color:var(--green)}
.keep .tag:first-child{color:#006149;background:#d3f4e3}
.tag.lock{background:#ffedc7;color:#854513}
.path,code{font:14px/1.55 Consolas,monospace;overflow-wrap:anywhere;white-space:pre-wrap;unicode-bidi:isolate}
.path{display:block;margin:7px 0 0}
.hash{font-size:12px;color:var(--muted);display:block;padding:10px 20px;background:#f7f9fa;border-top:1px solid var(--line)}
.peers{margin:8px 0 0;color:var(--muted)}
.peers summary{display:flex;font-size:13px;padding:3px 0}
.peers summary::before{font-size:18px}
nav{justify-content:center;margin:20px auto}
#empty{text-align:center;background:white;border:1px dashed #aec3ca;border-radius:12px;padding:42px 12px}
footer{font-size:13px;color:var(--muted);border-top:1px solid var(--line);padding:18px 0 28px}
@media(max-width:820px){.cards{grid-template-columns:repeat(2,1fr);gap:8px}.cards div{padding:10px 12px}label{flex:1;min-width:125px}label:first-child{flex-basis:100%}select{width:100%}.entry{padding:12px}summary{padding:12px;gap:5px;grid-template-columns:14px minmax(0,1fr) auto}.title,.amount{font-size:15px}#count{width:100%}}
</style>
</head>
<body>
<header><div>
<svg width="32" height="32" viewBox="0 0 32 32" fill="none" stroke="#72e4bd" stroke-width="2.5" aria-hidden="true"><rect x="3" y="3" width="18" height="18" rx="5"/><rect x="11" y="11" width="18" height="18" rx="5" fill="#102e36"/><path d="m15 20 3 3 7-7"/></svg>
<strong>DedupMaster Pro</strong><span>Offline report</span>
</div></header>
<main>
<h1>Duplicate explorer</h1>
<p id="meta"></p>
<noscript>Enable JavaScript locally to explore this report. For a script-free listing, export CSV.</noscript>
<p id="notice" hidden></p>
<section class="cards" aria-label="Filtered totals">
<div><small>Potential savings</small><strong id="total"></strong></div>
<div><small>Local files</small><strong id="local"></strong></div>
<div><small>Google Drive</small><strong id="drive"></strong></div>
<div><small>Duplicate groups</small><strong id="groups"></strong></div>
</section>
<p>Logical estimates for matching groups. Quarantine and Trash retain data. No files can be changed here.</p>
<section class="tools" aria-label="Filters">
<label>Find a group<input id="search" type="search" placeholder="File, folder, hardlink path or checksum" autocomplete="off"></label>
<label>Location<select id="kind"><option value="">All locations</option><option value="LocalOnly">Local only</option><option value="Cross">Local + Drive</option><option value="DriveOnly">Drive only</option></select></label>
<label>Show<select id="filter"><option value="">All groups</option><option value="saved">Shortlist (0)</option><option value="eligible">Potential savings</option><option value="protected">Protected copies</option><option value="linked">Hardlink peers</option><option value="weak">MD5 fallback</option></select></label>
<label>Sort by<select id="order"><option value="savings">Highest savings</option><option value="size">Largest file</option><option value="copies">Most copies</option><option value="name">Filename A-Z</option></select></label>
</section>
<div class="bar"><span id="count" role="status"></span><button id="reset">Reset filters</button><button id="export" class="primary">Export matches as CSV</button></div>
<section id="results" aria-label="Matching groups"></section>
<p id="empty" hidden></p>
<nav aria-label="Group pages"><button id="prev">Previous</button><span id="page"></span><button id="next">Next</button></nav>
<footer>Shortlists last until you reload or close this tab. Choose Shortlist under Show to export reviewed groups. This report contains private paths and file metadata.</footer>
</main>
<script type="application/json" id="inventory">
'@
}

function Get-DedupHtmlScript {
    return @'
</script>
<script nonce="REPORT_NONCE">
'use strict';
const byId = id => document.getElementById(id);
const data = JSON.parse(byId('inventory').textContent);
byId('inventory').remove();
const locations = {LocalOnly:'Local only',DriveOnly:'Drive only',Cross:'Local + Drive'};
const integer = new Intl.NumberFormat('en-US');
const pageSize = 20;
let matches = [], page = 0, saved = 0;

function size(value) {
    const units = ['B','KiB','MiB','GiB','TiB','PiB','EiB'];
    let n = Number(value), index = 0;
    while (n >= 1024 && index < units.length - 1) { n /= 1024; index++; }
    return n.toLocaleString('en-US',{maximumFractionDigits:2}) + ' ' + units[index];
}
function element(parent, name, text, style) {
    const child = document.createElement(name);
    if (text !== null) child.textContent = text;
    if (style) child.className = style;
    parent.append(child);
    return child;
}
function visible(path) {
    return path.replace(/[\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069]/g,
        c => '\\u' + c.charCodeAt(0).toString(16).padStart(4,'0'));
}
function fileName(group) {
    const keeper = group.copies.find(c => c.keep);
    const path = keeper.path;
    return path.slice(Math.max(path.lastIndexOf('/'),path.lastIndexOf('\\'),path.indexOf(':')) + 1);
}
function hasMatch(copy, query) {
    return copy.path.toLowerCase().includes(query) || copy.peers.some(p => p.toLowerCase().includes(query)) ||
        copy.md5.toLowerCase().includes(query) || copy.sha.toLowerCase().includes(query);
}
function showGroup(group, open) {
    const block = element(byId('results'),'details',null,'group');
    const summary = element(block,'summary',null);
    const label = element(summary,'span',null);
    const title = element(label,'b',visible(group.name),'title');
    const marker = element(title,'span','Shortlisted','tag');
    marker.hidden = !group.saved;
    element(label,'span',locations[group.kind] + '  /  ' + group.copies.length + ' copies  /  ' +
        size(group.bytes) + ' each' + (group.weak ? '  /  MD5 fallback' : ''),'sub');
    const amount = element(summary,'span',size(group.total),'amount');
    element(amount,'span','potential','sub');
    function expand() {
        if (!block.open || block.childElementCount > 1) return;
        const tools = element(block,'div',null,'group-tools');
        element(tools,'span','Shortlist for this tab only','sub');
        const save = element(tools,'button',null);
        function refreshButton() {
            save.textContent = group.saved ? 'Remove from shortlist' : 'Add to shortlist';
            save.setAttribute('aria-pressed',String(!!group.saved));
            marker.hidden = !group.saved;
        }
        save.onclick = () => {
            group.saved = !group.saved;
            saved += group.saved ? 1 : -1;
            byId('filter').querySelector('[value=saved]').textContent = 'Shortlist (' + saved + ')';
            refreshButton();
            if (byId('filter').value === 'saved') update();
        };
        refreshButton();
        const query = byId('search').value.trim().toLowerCase();
        const copies = [...group.copies];
        const rank = c => c.keep ? 0 : query && hasMatch(c,query) ? 1 : 2;
        copies.sort((a,b) => rank(a) - rank(b));
        function addCopy(c) {
            const row = element(block,'div',null,c.keep ? 'entry keep' : 'entry');
            const tags = element(row,'div',null,'tags');
            if (c.keep) element(tags,'span','Suggested survivor','tag');
            if (c.protected) element(tags,'span','Protected','tag lock');
            element(tags,'span',c.source,'tag');
            if (c.links > 1) element(tags,'span',c.scope + ' of ' + c.links + ' paths in scope','tag');
            if (!c.complete) element(tags,'span','Incomplete peers','tag lock');
            element(tags,'span',c.utc.slice(0,19).replace('T',' ') + ' UTC');
            element(row,'bdi',visible(c.path),'path');
            if (c.links > 1) {
                const peers = element(row,'details',null,'peers');
                element(peers,'summary','Known paths for this file');
                for (const path of c.peers) element(peers,'bdi',visible(path),'path');
            }
            if (group.weak) element(row,'code','MD5  ' + c.md5,'sub');
        }
        let shown = 0;
        function more() {
            const end = Math.min(shown+25,copies.length);
            while (shown < end) addCopy(copies[shown++]);
            if (shown < copies.length) {
                const button = element(block,'button','Show more copies (' + (copies.length-shown) + ' remaining)','more');
                button.onclick = () => { button.remove(); more(); };
            } else {
                element(block,'code',group.id,'hash');
            }
        }
        more();
    }
    block.addEventListener('toggle',expand);
    block.open = open;
    expand();
}
function render() {
    const pages = Math.ceil(matches.length / pageSize);
    const start = page * pageSize;
    const end = Math.min(start + pageSize,matches.length);
    byId('results').replaceChildren();
    const range = matches.length > pageSize ? (start+1) + '\u2013' + end + ' of ' : '';
    byId('count').textContent = range + integer.format(matches.length) +
        (matches.length === 1 ? ' group' : ' groups') + (matches.length === data.groups.length ? '' :
        ' matching  /  ' + integer.format(data.groups.length) + ' total');
    byId('empty').hidden = matches.length > 0;
    byId('empty').textContent = byId('filter').value === 'saved' && !saved ?
        'Your shortlist is empty. Reset filters and open a group to add it.' :
        data.groups.length ? 'No groups match. Try a shorter search or reset the filters.' :
        'No duplicate groups found. Check the scan scope, minimum size and exclusions.';
    byId('page').textContent = pages ? 'Page ' + (page + 1) + ' of ' + pages : 'No results';
    byId('prev').disabled = page === 0;
    byId('next').disabled = page + 1 >= pages;
    byId('export').disabled = !matches.length;
    for (let i=start; i<end; i++) showGroup(matches[i],i === start);
}
function update() {
    const query = byId('search').value.trim().toLowerCase();
    const kind = byId('kind').value, filter = byId('filter').value;
    matches = data.groups.filter(g => (!kind || g.kind === kind) && (!filter || g[filter]) &&
        (!query || g.id.toLowerCase().includes(query) || g.copies.some(c => hasMatch(c,query))));
    const order = byId('order').value;
    matches.sort((a,b) => order === 'name' ? a.name.localeCompare(b.name,'en',{numeric:true}) :
        order === 'copies' ? b.copies.length - a.copies.length :
        order === 'size' ? Number(b.bytes) - Number(a.bytes) : Number(b.total - a.total));
    let local = 0n, drive = 0n;
    for (const group of matches) { local += BigInt(group.local); drive += BigInt(group.drive); }
    byId('total').textContent = size(local + drive);
    byId('local').textContent = size(local);
    byId('drive').textContent = size(drive);
    byId('groups').textContent = integer.format(matches.length);
    page = 0;
    render();
}
function csvCell(value) {
    let text = String(value);
    if (/^[\t\r\n]|^\s*[=+@-]/.test(text)) text = "'" + text;
    return '"' + text.replaceAll('"','""') + '"';
}
byId('export').onclick = () => {
    const rows = ['GroupId,Kind,Source,Path,SizeBytes,ModifiedUtc,LinkCount,IsSurvivor,IsProtected\r\n'];
    for (const group of matches) {
        for (const c of group.copies) {
            rows.push([group.id,group.kind,c.source,c.path,group.bytes,c.utc,c.links,c.keep,c.protected]
                .map(csvCell).join(',') + '\r\n');
        }
    }
    const link = document.createElement('a');
    link.href = URL.createObjectURL(new Blob(rows,{type:'text/csv;charset=utf-8'}));
    link.download = 'Dedup_Matches.csv';
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href),30000);
};
byId('meta').textContent = new Date(data.created).toLocaleString() + '  /  ' + data.policy +
    '  /  ' + integer.format(data.indexed) + ' files indexed';
if (data.skipped) {
    byId('notice').hidden = false;
    byId('notice').textContent = data.skipped + ' hash operations skipped. Some files could not be verified.';
}
for (const g of data.groups) {
    g.total = BigInt(g.local) + BigInt(g.drive);
    g.eligible = g.total > 0n;
    g.protected = g.copies.some(c => c.protected);
    g.linked = g.copies.some(c => c.links > 1);
    g.weak = g.copies.some(c => !c.sha);
    g.name = fileName(g);
}
let timer;
byId('search').oninput = () => {
    clearTimeout(timer);
    byId('export').disabled = true;
    timer = setTimeout(update,120);
};
for (const id of ['kind','order','filter']) byId(id).onchange = update;
byId('reset').onclick = () => {
    byId('search').value = '';
    for (const id of ['kind','order','filter']) byId(id).selectedIndex = 0;
    update();
};
function turn(direction) {
    page += direction;
    render();
    byId('count').scrollIntoView({block:'start'});
}
byId('prev').onclick = () => turn(-1);
byId('next').onclick = () => turn(1);
update();
</script>
</body>
</html>
'@
}

function Write-DedupScanHtml {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Scan,
        [string[]]$CloudRoots,
        [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
    )

    # Keep data separate from script. EscapeHtml prevents a path from ending the JSON element.
    # Decimal strings retain exact file sizes when JavaScript exports the filtered CSV.
    $nonce = [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(24))
    if (!$Scan.DryRun) { $CancellationToken = [Threading.CancellationToken]::None }
    Write-DedupReportFile -Path $Path -CloudRoots $CloudRoots -Data $Scan -CancellationToken $CancellationToken -Content {
        param($writer, $scan, $token)
        $writer.WriteLine((Get-DedupHtmlHeader).Replace('REPORT_NONCE', $nonce))
        $metadata = [ordered]@{
            created = $Scan.CreatedAtUtc
            policy = $Scan.KeepPolicy
            indexed = $Scan.Statistics.LocalIndexed + $Scan.Statistics.DriveIndexed
            skipped = $Scan.Statistics.SkippedHashes
        }
        $json = ConvertTo-Json -InputObject $metadata -Compress -EscapeHandling EscapeHtml
        $writer.Write($json.Substring(0, $json.Length - 1) + ',"groups":[')
        $separator = ''
        foreach ($group in $Scan.Groups) {
            $token.ThrowIfCancellationRequested()
            $copies = @(foreach ($entry in $group.Entries) {
                [ordered]@{
                    path = $entry.FullPath
                    source = $entry.Source
                    utc = $entry.ModifiedUtc
                    keep = $entry -eq $group.Survivor
                    protected = $entry.IsProtected
                    links = $entry.LinkCount
                    complete = $entry.IsPeerGraphComplete
                    scope = $entry.InScopePeerPaths.Count
                    peers = @(if ($entry.LinkCount -gt 1) { $entry.PeerPaths })
                    sha = [string]$entry.SHA256
                    md5 = [string]$entry.MD5
                }
            })
            $item = [ordered]@{
                id = $group.Id
                kind = $group.Kind
                bytes = [string]$group.SizeBytes
                local = [string]$group.PotentialLocalBytes
                drive = [string]$group.PotentialDriveBytes
                copies = $copies
            }
            $writer.Write($separator)
            $writer.WriteLine((ConvertTo-Json -InputObject $item -Depth 8 -Compress -EscapeHandling EscapeHtml -WarningAction Stop))
            $separator = ','
        }
        $writer.WriteLine(']}')
        $writer.WriteLine((Get-DedupHtmlScript).Replace('REPORT_NONCE', $nonce))
    }
}
