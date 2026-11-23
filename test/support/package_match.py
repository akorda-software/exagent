"""Compare Hex archives from the partition snapshot and the final checkout."""
import filecmp
import hashlib
import sys
import tarfile


def members(path):
    with tarfile.open(path) as outer, tarfile.open(
        fileobj=outer.extractfile("contents.tar.gz"), mode="r|gz"
    ) as contents:
        entries = {}
        for member in contents:
            digest = None
            if member.isfile():
                digest = hashlib.sha256(contents.extractfile(member).read()).digest()
            entries[member.name] = (member.type, member.mode, member.linkname, digest)
        return entries


def compare(reference, final):
    if filecmp.cmp(reference, final, shallow=False):
        print("Final Hex archive matches the partition snapshot byte for byte.")
        return 0

    print(f"Hex archive mismatch between {reference} and {final}")
    expected = members(reference)
    actual = members(final)
    for name in sorted(expected.keys() | actual.keys()):
        if name not in expected:
            print(f"Added: {name!r}")
        elif name not in actual:
            print(f"Removed: {name!r}")
        elif expected[name] != actual[name]:
            print(f"Changed: {name!r}")
    if expected == actual:
        print("Member contents and modes match. Check the package metadata and archive headers.")
    return 1


if __name__ == "__main__":
    sys.exit(compare(*sys.argv[1:]))
