#!/usr/bin/env python3
"""Stage the pinned Lemonade helper for a LemonVox release package."""
import argparse
import hashlib
import io
import json
from pathlib import Path, PurePosixPath
import tarfile
import urllib.request
import zipfile

VERSION = "2026.52.0"
DIGESTS = {
    "macos-arm64": "9901a81f1b975fb07cdbe777a0860abcf4c77d5004a3a9c2c1a6f4b531d09e09",
    "ubuntu-arm64": "6128a3f640904943ba797eb00e170a9e06a2aba95c621c4b70c5469174c62a7c",
    "ubuntu-x64": "8072987e5696494bd812352b0feda26c42929a16bae5497803072e9b7564af8c",
    "windows-x64": "190020b0171979c163836604721decc310f8d01094de8c566f0ed9fcf17a62c2",
}


def stage(platform: str, output: Path) -> None:
    windows = platform == "windows-x64"
    prefix = f"lemonade-embeddable-{VERSION}-{platform}"
    name = prefix + (".zip" if windows else ".tar.gz")
    url = f"https://github.com/lemonade-sdk/lemonade/releases/download/v{VERSION}/{name}"
    with urllib.request.urlopen(url, timeout=60) as response:
        archive = response.read()
    if hashlib.sha256(archive).hexdigest() != DIGESTS[platform]:
        raise ValueError(f"Unexpected SHA-256 for {name}")
    output.mkdir(parents=True)
    executable = "lemond.exe" if windows else "lemond"
    with (zipfile.ZipFile(io.BytesIO(archive)) if windows else tarfile.open(fileobj=io.BytesIO(archive))) as bundle:
        entries = bundle.namelist() if windows else bundle.getnames()
        for entry in entries:
            parts = PurePosixPath(entry).parts
            if not parts or parts[0] != prefix or len(parts) < 2:
                continue
            relative = parts[1:]
            if any(part in {".", ".."} or "\\" in part or ":" in part for part in relative):
                raise ValueError(f"Invalid path in {name}")
            if relative[0] == "resources" or (
                len(relative) == 1 and relative[0] in {executable, "LICENSE", "lemonade-hip-probe.exe"}
            ):
                if windows:
                    if bundle.getinfo(entry).is_dir():
                        continue
                    contents = bundle.read(entry)
                else:
                    member = bundle.getmember(entry)
                    if not member.isfile():
                        continue
                    with bundle.extractfile(member) as source:
                        contents = source.read()
                destination = output.joinpath(*relative)
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.write_bytes(contents)
    (output / executable).chmod(0o755)
    if not (output / "LICENSE").is_file():
        raise ValueError(f"Missing license in {name}")
    resources = output / "resources"
    defaults_path = resources / "defaults.json"
    defaults = json.loads(defaults_path.read_text(encoding="utf-8"))
    defaults["broadcast"] = False
    defaults["websocket_port"] = 0
    defaults_path.write_text(json.dumps(defaults, indent=2) + "\n", encoding="utf-8")
    catalog_path = resources / "server_models.json"
    catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
    # The pinned upstream build has Moonshine but no Whisper backend on Linux ARM64.
    transcription = "moonshine" if platform == "ubuntu-arm64" else "whispercpp"
    dictation_models = {name: model for name, model in catalog.items()
                        if model["recipe"] in {transcription, "llamacpp"}}
    catalog_path.write_text(json.dumps(dictation_models, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=DIGESTS)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.output.exists() or args.output.is_symlink():
        parser.error("output must be a new directory")
    stage(args.platform, args.output)
