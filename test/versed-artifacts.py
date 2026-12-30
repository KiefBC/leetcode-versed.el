"""Check an actual preview independently of the archive writer."""

import hashlib
import os
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]


def check_archive(archive: Path) -> None:
    bundle = archive.name.endswith(".tar.gz")
    root = archive.name.removesuffix(".gz").removesuffix(".tar")
    if bundle:
        with archive.open("rb") as raw:
            assert raw.read(8) == b"\x1f\x8b\x08\x00\x00\x00\x00\x00", archive
    with tarfile.open(archive) as tar:
        entries = tar.getmembers()
        names = [entry.name for entry in entries]
        assert names == sorted(set(names)), "Unsorted or duplicate archive entries"
        assert names[0] == root and entries[0].isdir()
        for entry in entries:
            path = Path(entry.name)
            assert path.parts[0] == root and ".." not in path.parts
            assert entry.isdir() or entry.isreg(), entry
            assert not entry.pax_headers, entry
            assert (entry.uid, entry.gid, entry.uname, entry.gname, entry.mtime) == (
                0,
                0,
                "",
                "",
                0,
            ), f"Noncanonical metadata for {path}"
            executable = path.name in {"install.sh", "leetcode-versed-core"}
            assert entry.mode == (0o755 if entry.isdir() or executable else 0o644), path
        if bundle:
            core = tar.extractfile(f"{root}/bin/leetcode-versed-core")
            assert core
            with core:
                binary = core.read()
            for directory in {Path.home(), REPO, Path("/Users"), Path("/var/folders")}:
                if directory != Path("/"):
                    assert os.fsencode(directory) + b"/" not in binary, (
                        "Builder path in core"
                    )
        else:
            assert f"{root}/leetcode-versed-pkg.el" in names


def check_preview(dist: Path) -> None:
    records = (dist / "SHA256SUMS").read_text(encoding="ascii").splitlines()
    assert len(records) == 2
    for record in records:
        digest, name = record.split("  ")
        assert Path(name).name == name
        archive = dist / name
        assert hashlib.sha256(archive.read_bytes()).hexdigest() == digest
        check_archive(archive)


def check_assembly(dist: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="versed combine ") as temp:
        output = Path(temp) / "result"

        def assemble(*inputs: Path, succeeds: bool = False) -> None:
            result = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    REPO / "packaging/archives.py",
                    "combine",
                    output,
                    *inputs,
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            assert (result.returncode == 0) == succeeds, result.stderr
            if not succeeds:
                assert result.returncode == 1, result.stderr
                assert not output.exists(), "A failed assembly left a partial result"

        assemble(dist, dist)  # Duplicate target.
        fake = Path(temp) / "input"
        fake.mkdir()
        manifest = fake / "SHA256SUMS"
        records = (dist / "SHA256SUMS").read_text(encoding="ascii").splitlines()
        package = next(name.split("  ")[1] for name in records if name.endswith(".tar"))
        bundle = next(
            name.split("  ")[1] for name in records if name.endswith(".tar.gz")
        )
        (fake / bundle).write_bytes((dist / bundle).read_bytes())
        (fake / package).write_bytes(b"altered")
        manifest.write_text("\n".join(records) + "\n", encoding="ascii")
        assemble(fake)  # Checksum mismatch.
        manifest.write_text(manifest.read_text().replace(package, "../" + package))
        assemble(fake)  # Unsafe path.
        (fake / package).unlink()
        (fake / package).symlink_to(dist / package)
        manifest.write_text("\n".join(records) + "\n", encoding="ascii")
        assemble(fake)  # Good hash via a symlink.
        # Each input can have a valid checksum yet ship a different frontend.
        # Use a distinct target so duplicate-target checks cannot mask this.
        (fake / package).unlink()
        (fake / package).write_bytes(b"different Lisp archive")
        alternate = package.removesuffix(".tar") + "-test-linux-gnu.tar.gz"
        (fake / bundle).rename(fake / alternate)
        manifest.write_text(
            "".join(
                f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n"
                for path in (fake / package, fake / alternate)
            ),
            encoding="ascii",
        )
        assemble(dist, fake)
        assemble(dist, succeeds=True)
        check_preview(output)
        for name in (bundle, package):
            assert (output / name).read_bytes() == (dist / name).read_bytes()


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run without Python optimizations")
    directory = Path(sys.argv[1]).resolve()
    check_preview(directory)
    check_assembly(directory)
    print("Preview archives, hashes and assembly checks passed")
