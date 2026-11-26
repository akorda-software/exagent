"""Regression cases for the local Hex package snapshot gate."""
from contextlib import redirect_stdout
import gzip
import hashlib
import io
from pathlib import Path
import tarfile
import tempfile
import unittest

from package_match import compare


def entry(name, payload=b""):
    header = tarfile.TarInfo(name)
    header.size = len(payload)
    return header, payload


def archive(entries):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w") as tar:
        for header, payload in entries:
            tar.addfile(header, io.BytesIO(payload))
    return buffer.getvalue()


class PackageMatchTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.files = [entry("lib.ex", b"source"), entry("README.md", b"docs")]
        self.metadata = b'{<<"files">>, [<<"lib.ex">>, <<"README.md">>]}.\n'
        self.reference = self.write("reference", self.files, self.metadata)

    def write(self, name, files, metadata, checksum=None):
        contents = gzip.compress(archive(files), mtime=0)
        if checksum is None:
            checksum = hashlib.sha256(b"3" + metadata + contents).hexdigest().upper().encode()
        path = self.root / (name + ".tar")
        path.write_bytes(archive([
            entry("VERSION", b"3"),
            entry("CHECKSUM", checksum),
            entry("metadata.config", metadata),
            entry("contents.tar.gz", contents),
        ]))
        return path

    def check(self, other, status, diagnostic):
        with redirect_stdout(io.StringIO()) as output:
            self.assertEqual(compare(self.reference, other), status, output.getvalue())
        self.assertIn(diagnostic, output.getvalue())

    def test_order_of_members_and_file_inventory(self):
        reordered = b'{<<"files">>, [<<"README.md">>, <<"lib.ex">>]}.\n'
        other = self.write("reordered", self.files[::-1], reordered)
        self.assertNotEqual(self.reference.read_bytes(), other.read_bytes())
        self.check(other, 0, "matches the snapshot by members, headers and metadata")

    def test_reorder_does_not_hide_changed_payload_or_header(self):
        for field, value in [("mode", 0o755), ("uid", 12), ("mtime", 10)]:
            with self.subTest(field=field):
                changed, payload = entry("lib.ex", b"source")
                setattr(changed, field, value)
                other = self.write(field, [self.files[1], (changed, payload)], self.metadata)
                self.check(other, 1, "Changed package member: 'lib.ex'")

        other = self.write("bytes", [self.files[1], entry("lib.ex", b"edited")], self.metadata)
        self.check(other, 1, "Changed package member: 'lib.ex'")

        link, payload = entry("lib.ex")
        link.type = tarfile.SYMTYPE
        link.linkname = "README.md"
        other = self.write("link", [self.files[1], (link, payload)], self.metadata)
        self.check(other, 1, "Changed package member: 'lib.ex'")

    def test_inventory_metadata_and_integrity_changes_fail(self):
        variants = [
            ("add", [*self.files, entry("extra")], self.metadata, None, "Added package member"),
            ("remove", self.files[1:], self.metadata, None, "Removed package member"),
            ("duplicate", [*self.files, self.files[0]], self.metadata, None, "Duplicate TAR member"),
            ("metadata", self.files, self.metadata + b'{<<"version">>, <<"4">>}.', None,
             "Changed Hex metadata"),
            ("file_list", self.files, b'{<<"files">>, [<<"lib.ex">>]}.', None, "Changed Hex metadata"),
            ("checksum", self.files, self.metadata, b"0" * 64, "Invalid Hex inner checksum"),
        ]
        for name, files, metadata, checksum, diagnostic in variants:
            with self.subTest(name=name):
                self.check(self.write(name, files, metadata, checksum), 1, diagnostic)


if __name__ == "__main__":
    unittest.main()
