"""Compare Hex archives from the partition snapshot and the final checkout."""
import filecmp
import gzip
import hashlib
import io
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile


def members(archive):
    entries = {}
    for member in archive:
        if member.name in entries:
            raise ValueError(f"Duplicate TAR member: {member.name!r}")
        header = member.get_info()
        header.update(pax_headers=member.pax_headers, sparse=member.sparse)
        payload = archive.extractfile(member).read() if member.isfile() else None
        entries[member.name] = (header, payload)
    return entries


def package(path):
    try:
        with tarfile.open(path, mode="r:") as tar:
            outer = members(tar)

        version, checksum, metadata, compressed = (
            outer[name][1]
            for name in ("VERSION", "CHECKSUM", "metadata.config", "contents.tar.gz")
        )
        if version != b"3":
            raise ValueError("Expected a Hex v3 package")
        digest = hashlib.sha256(version + metadata + compressed).hexdigest().upper()
        if checksum != digest.encode("ascii"):
            raise ValueError("Invalid Hex inner checksum")

        with tarfile.open(fileobj=io.BytesIO(gzip.decompress(compressed)), mode="r:") as tar:
            contents = members(tar)
    except (OSError, EOFError, ValueError, KeyError, TypeError, tarfile.TarError) as error:
        raise ValueError(f"{path}: {error}") from error

    # Reordering changes serialized metadata, compression and the derived
    # checksum. Their payloads are checked above or compared separately below.
    for name in ("CHECKSUM", "metadata.config", "contents.tar.gz"):
        header, _ = outer[name]
        outer[name] = (header, None)
    for name in ("metadata.config", "contents.tar.gz"):
        header, _ = outer[name]
        del header["size"]
        header.pop("chksum", None)
    return outer, metadata, contents


def metadata_matches(reference, final):
    if reference == final:
        return True

    # Erlang reads Hex's term format. Only the package file list is unordered.
    script = Path(__file__).with_name("package_metadata_match.exs")
    with tempfile.TemporaryDirectory(prefix="exagent-package-match-") as directory:
        left = Path(directory, "reference.config")
        right = Path(directory, "final.config")
        left.write_bytes(reference)
        right.write_bytes(final)
        return subprocess.run(["elixir", str(script), str(left), str(right)]).returncode == 0


def report_differences(label, expected, actual):
    for name in sorted(expected.keys() | actual.keys()):
        if name not in expected:
            print(f"Added {label}: {name!r}")
        elif name not in actual:
            print(f"Removed {label}: {name!r}")
        elif expected[name] != actual[name]:
            print(f"Changed {label}: {name!r}")
    return expected == actual


def compare(reference, final):
    if filecmp.cmp(reference, final, shallow=False):
        print("Final Hex archive matches the partition snapshot byte for byte.")
        return 0

    try:
        expected_outer, expected_metadata, expected_files = package(reference)
        actual_outer, actual_metadata, actual_files = package(final)
    except ValueError as error:
        print(f"Invalid Hex archive: {error}")
        return 1

    outer_equal = report_differences("envelope member", expected_outer, actual_outer)
    files_equal = report_differences("package member", expected_files, actual_files)
    metadata_equal = metadata_matches(expected_metadata, actual_metadata)
    if not metadata_equal:
        print("Changed Hex metadata: 'metadata.config'")

    if outer_equal and files_equal and metadata_equal:
        print("Final Hex package matches the snapshot by members, headers and metadata.")
        return 0

    print(f"Hex archive mismatch between {reference} and {final}")
    return 1


if __name__ == "__main__":
    sys.exit(compare(*sys.argv[1:]))
