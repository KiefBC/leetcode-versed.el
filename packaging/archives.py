"""Create deterministic preview archives and collect checked platform builds."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import re
import shutil
import tarfile
import tempfile
from contextlib import nullcontext
from pathlib import Path

PACKAGE = r"leetcode-versed-\d+\.\d+\.\d+"
TARGET = r"[a-zA-Z0-9_]+(?:-[a-zA-Z0-9_]+)*-(?:apple-darwin|linux-gnu|linux-musl)"
RECORD = re.compile(r"([a-f0-9]{64})  ([a-zA-Z0-9_.-]+)")


def archive(root: Path, compress: bool) -> None:
    """Write a sorted USTAR file with no local user, time or extended metadata."""
    destination = root.parent / (root.name + (".tar.gz" if compress else ".tar"))
    with destination.open("xb") as raw:
        stream = (
            gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0)
            if compress
            else nullcontext(raw)
        )
        with (
            stream as output,
            tarfile.open(fileobj=output, mode="w", format=tarfile.USTAR_FORMAT) as tar,
        ):
            for path in [root, *sorted(root.rglob("*"), key=lambda p: p.as_posix())]:
                if path.is_symlink() or not (path.is_dir() or path.is_file()):
                    raise ValueError(f"Unexpected archive entry {path}")
                entry = tarfile.TarInfo(path.relative_to(root.parent).as_posix())
                if path.is_dir():
                    entry.type = tarfile.DIRTYPE
                    entry.mode = 0o755
                    tar.addfile(entry)
                else:
                    entry.mode = (
                        0o755
                        if path.name in ("install.sh", "leetcode-versed-core")
                        else 0o644
                    )
                    entry.size = path.stat().st_size
                    with path.open("rb") as file:
                        tar.addfile(entry, file)


def digest(file: Path) -> str:
    sha = hashlib.sha256()
    with file.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.hexdigest()


def checked_input(directory: Path) -> tuple[str, str, dict[str, str]]:
    """Require a matching pair of ordinary local files per CI target."""
    manifest = directory / "SHA256SUMS"
    if directory.is_symlink() or manifest.is_symlink() or not manifest.is_file():
        raise ValueError("Missing or linked input manifest")
    records = {}
    for line in manifest.read_text(encoding="ascii").splitlines():
        record = RECORD.fullmatch(line)
        if record is None or record[2] in records:
            raise ValueError("Malformed or duplicate checksum record")
        records[record[2]] = record[1]
    package = next((s for s in records if re.fullmatch(PACKAGE + r"\.tar", s)), "")
    bundle = next(
        (
            s
            for s in records
            if re.fullmatch(re.escape(package[:-4]) + "-" + TARGET + r"\.tar\.gz", s)
        ),
        "",
    )
    if not package or not bundle or set(records) != {package, bundle}:
        raise ValueError("Expected one Lisp package and one matching platform bundle")
    for name, expected in records.items():
        file = directory / name
        if file.is_symlink() or not file.is_file() or digest(file) != expected:
            raise ValueError(f"Invalid input file or checksum for {name}")
    return package, bundle, records


def combine(output: Path, inputs: list[Path]) -> None:
    """Collect exact verified bytes. Never unpack or execute downloaded files."""
    if output.exists() or output.is_symlink():
        raise ValueError("Choose a new output directory")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="versed-", dir=output.parent) as temp:
        stage = Path(temp) / "preview"
        stage.mkdir()
        hashes: dict[str, str] = {}
        for directory in inputs:
            package, bundle, records = checked_input(directory)
            if hashes and hashes.get(package) != records[package]:
                raise ValueError("Platform builds disagree on the common Lisp package")
            if bundle in hashes:
                raise ValueError(f"Duplicate platform bundle {bundle}")
            for name, expected in records.items():
                if name not in hashes:
                    copied = shutil.copyfile(directory / name, stage / name)
                    if digest(copied) != expected:
                        raise ValueError(f"{name} changed while collecting previews")
                    hashes[name] = expected
        (stage / "SHA256SUMS").write_text(
            "".join(f"{hashes[name]}  {name}\n" for name in sorted(hashes)),
            encoding="ascii",
        )
        stage.rename(output)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    pack = commands.add_parser("pack")
    pack.add_argument("package", type=Path)
    pack.add_argument("bundle", type=Path)
    collect = commands.add_parser("combine")
    collect.add_argument("output", type=Path)
    collect.add_argument("inputs", type=Path, nargs="+")
    args = parser.parse_args()
    try:
        if args.command == "pack":
            archive(args.package, False)
            archive(args.bundle, True)
        else:
            combine(args.output, args.inputs)
    except (ValueError, OSError, tarfile.TarError) as error:
        parser.exit(1, f"Preview assembly failed: {error}\n")


if __name__ == "__main__":
    main()
