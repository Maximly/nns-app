#!/usr/bin/env python3
"""Package the nns-app Chrome extension into one zip with the release version.

Usage: package-chrome.py <repo_root> <output.zip>

Reads the repository VERSION file and writes the packaged manifest with:
  version       = VERSION reduced to Chrome's 1-4 dot-separated integers
  version_name  = the full nns-app release version
The in-repo chrome/manifest.json stays loadable as an unpacked extension and
is not modified; the version is injected into the packaged copy only.
"""
import json
import pathlib
import sys
import zipfile

FIXED_ZIP_DATE = (1980, 1, 1, 0, 0, 0)  # deterministic archives


def chrome_version(raw):
    """Chrome accepts one to four dot-separated integers, each 0-65535."""
    parts = []
    for segment in raw.split("."):
        if segment.isdigit():
            parts.append(str(int(segment)))
        else:
            break
    parts = parts[:4]
    for part in parts:
        if not 0 <= int(part) <= 65535:
            raise SystemExit(
                f"VERSION component {part!r} is outside Chrome's 0-65535 range"
            )
    return ".".join(parts) if parts else "0"


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    root = pathlib.Path(sys.argv[1])
    out = pathlib.Path(sys.argv[2])

    version_file = root / "VERSION"
    raw_version = version_file.read_text(encoding="utf-8").strip()
    manifest_path = root / "chrome" / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    assert manifest["manifest_version"] == 3, manifest

    extension_version = chrome_version(raw_version)
    if extension_version != raw_version:
        print(
            f"note: VERSION {raw_version!r} reduced to {extension_version!r} "
            "for the Chrome manifest version field",
            file=sys.stderr,
        )
    manifest["version"] = extension_version
    manifest["version_name"] = raw_version

    include = ["background.js", "popup.html", "popup.js"]
    icons = set(manifest.get("icons", {}).values())
    icons |= set((manifest.get("action") or {}).get("default_icon", {}).values())
    include.extend(sorted(icons))

    out.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as archive:
        info = zipfile.ZipInfo("manifest.json", date_time=FIXED_ZIP_DATE)
        archive.writestr(info, json.dumps(manifest, indent=2) + "\n")
        for name in include:
            source = root / "chrome" / name
            if not source.is_file():
                raise SystemExit(f"missing extension file: {source}")
            info = zipfile.ZipInfo(name, date_time=FIXED_ZIP_DATE)
            archive.writestr(info, source.read_bytes())

    print(
        f"packaged {len(include) + 1} files into {out} "
        f"(extension version {extension_version}, nns-app version {raw_version})"
    )


if __name__ == "__main__":
    main()
