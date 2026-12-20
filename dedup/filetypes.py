"""Shared suffix classification for local names, Drive names and offline reports."""

LABELS = {
    "all": "All file types",
    "video": "Videos",
    "image": "Images",
    "audio": "Audio",
    "text": "Plain text and notes",
    "document": "Documents and PDF",
    "spreadsheet": "Spreadsheets",
    "presentation": "Presentations",
    "ebook": "E-books and comics",
    "archive": "Archives",
    "disk": "Disk images and virtual disks",
    "app": "Applications and installers",
    "system": "System files and libraries",
    "code": "Source code",
    "data": "Data and databases",
    "config": "Settings and logs",
    "web": "Web pages and styles",
    "design": "Design, CAD and 3D",
    "font": "Fonts",
    "subtitle": "Subtitles",
    "mail": "Email, contacts and calendars",
    "backup": "Backups and temporary files",
    "none": "No extension",
    "other": "Other files",
}
_SUFFIXES = {
    "video": "mp4 mkv avi mov m4v webm wmv flv f4v mpg mpeg m2v mpv mpeg4 m2ts mts ts mxf vob 3gp 3g2 ogv asf divx rm rmvb hevc h264 h265 av1 m4s",
    "image": "jpg jpeg jfif jpe png gif webp bmp heic heif avif tif tiff svg svgz ico raw dng cr2 cr3 nef arw raf rw2 orf jxl tga jp2 ppm pgm exr hdr",
    "audio": "mp3 wav ogg oga flac aac m4a m4b alac wma opus aif aiff amr ape ac3 dts mid midi",
    "text": "txt text md markdown rst org nfo me asc tex adoc rmd",
    "document": "pdf doc docx docm dot dotx odt ott rtf pages wpd xps oxps pub",
    "spreadsheet": "xls xlsx xlsm xlsb ods numbers csv tsv xlt xltx",
    "presentation": "ppt pptx pptm odp pps ppsx key potx",
    "ebook": "epub mobi azw azw3 cbz cbr djvu fb2",
    "archive": "zip rar 7z tar gz bz2 tgz tbz2 xz txz zst lz4 cab jar war ace arj lzh zipx",
    "disk": "iso dmg img vhd vhdx vdi vmdk qcow qcow2 nrg wim esd",
    "app": "exe msi msix msp appx apk ipa deb rpm appimage com run pkg",
    "system": "dll sys drv ocx so dylib lib a o objcode class pyc pdb lnk",
    "code": "py pyw js jsx tsx mjs cjs java cs c cpp cc h hpp go rs rb php swift kt sh ps1 bat cmd sql vue lua pl r scala dart vb vbs ipynb",
    "data": "json jsonl xml ndjson db dbf mdb accdb sqlite sqlite3 parquet feather avro h5 hdf5 pkl npy npz dat bin",
    "config": "ini cfg conf toml yaml yml log reg properties env plist cnf",
    "web": "html htm xhtml css scss sass less mhtml url",
    "design": "psd xcf ai eps indd cdr sketch fig blend stl obj fbx gltf glb dwg dxf step stp 3ds dae skp",
    "font": "ttf otf woff woff2 eot ttc fon",
    "subtitle": "srt vtt ass ssa sub idx sbv smi sup",
    "mail": "eml msg ost pst mbox vcf ics",
    "backup": "bak backup old tmp temp swp part crdownload dmp",
}
BY_EXTENSION = {ext: category for category, suffixes in _SUFFIXES.items() for ext in suffixes.split()}


def classify(name: str) -> str:
    stem, _, suffix = name.rpartition(".")
    return BY_EXTENSION.get(suffix.lower(), "other") if stem and suffix else "none"


def selection(value: str) -> str:
    if not isinstance(value, str):
        raise ValueError("Expected file types.")
    types = {part.strip().lower() for part in value.split(",")}
    if not types <= LABELS.keys() or ("all" in types and len(types) > 1):
        raise ValueError("Choose all or a comma-separated list from " + ", ".join(LABELS))
    return ",".join(key for key in LABELS if key in types)
