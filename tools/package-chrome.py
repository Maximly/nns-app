#!/usr/bin/env python3
"""Package the nns-app Chrome extension into a zip with the release version.

Usage: package-chrome.py <repo_root> <output.zip>

The zip is the Chrome Web Store submission artifact and the payload embedded
by package-chrome-installer.py. The in-repo chrome/manifest.json stays
loadable as an unpacked extension and is not modified; the version is
injected into the packaged copy only (version = VERSION reduced to Chrome's
1-4 dot-separated integers, version_name = the full release string).
"""
import io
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


def read_version(root):
    return (pathlib.Path(root) / "VERSION").read_text(encoding="utf-8").strip()


def package_extension(root, out=None):
    """Return the packaged extension zip bytes; optionally write them to out."""
    raw_version = read_version(root)
    manifest_path = pathlib.Path(root) / "chrome" / "manifest.json"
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

    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as archive:
        info = zipfile.ZipInfo("manifest.json", date_time=FIXED_ZIP_DATE)
        archive.writestr(info, json.dumps(manifest, indent=2) + "\n")
        for name in include:
            source = pathlib.Path(root) / "chrome" / name
            if not source.is_file():
                raise SystemExit(f"missing extension file: {source}")
            info = zipfile.ZipInfo(name, date_time=FIXED_ZIP_DATE)
            archive.writestr(info, source.read_bytes())

    data = buffer.getvalue()
    if out is not None:
        target = pathlib.Path(out)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    return data


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    root, out = sys.argv[1], sys.argv[2]
    data = package_extension(root, out)
    version = read_version(root)
    print(
        f"packaged {out} (extension version {chrome_version(version)}, "
        f"nns-app version {version}, {len(data)} bytes)"
    )


if __name__ == "__main__":
    main()
