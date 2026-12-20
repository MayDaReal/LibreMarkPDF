"""Release artifacts must retain their validated bytes and source identity."""

import tempfile
import unittest
from pathlib import Path
from unittest import mock
from zipfile import ZipFile

from tools import release_candidate as release


class TestReleaseCandidate(unittest.TestCase):
    def setUp(self):
        root = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(root)
        self.source = "a" * 40
        self.enterContext(mock.patch.object(release, "commit", return_value=self.source))
        self.enterContext(mock.patch.object(release, "version", return_value="0.1.0rc3"))

    def native_inputs(self, platform):
        build = self.root / f"build-{platform}"
        proof = self.root / f"proof-{platform}"
        build.mkdir()
        proof.mkdir()
        archive = build / release.archive_name(platform, self.source)
        archive.write_bytes(f"exact {platform} archive".encode())
        release.write_json(release.receipt_path(archive), release.archive_receipt(platform, archive))
        canonical = proof / "canonical-report.json"
        release.write_json(canonical, {"platform_id": platform, "result": "pass", "failures": []})
        sbom = proof / release.SBOMS[platform]
        release.write_json(sbom, {"packages": [{"versionInfo": self.source}]})
        release.attest(platform, archive, canonical, sbom, proof / "validated.json")
        return archive, proof

    def test_existing_archive_is_extracted_without_changing_its_bytes(self):
        platform = "windows-x64"
        archive = self.root / release.archive_name(platform, self.source)
        with ZipFile(archive, "w") as package:
            package.writestr("LibreMarkPDF/LibreMarkPDF-cli.exe", b"frozen executable")
        receipt = release.archive_receipt(platform, archive)
        release.write_json(release.receipt_path(archive), receipt)
        destination = self.root / "external path"
        release.extract(platform, archive, destination)
        self.assertEqual((destination / "LibreMarkPDF" / "LibreMarkPDF-cli.exe").read_bytes(),
                         b"frozen executable")
        self.assertEqual(release.digest(archive), receipt["sha256"])

    def test_changed_archive_is_rejected_before_extraction(self):
        archive, _ = self.native_inputs("linux-x86_64")
        archive.write_bytes(b"new archive")
        destination = self.root / "external path"
        with self.assertRaisesRegex(ValueError, "Archive SHA-256"):
            release.extract("linux-x86_64", archive, destination)
        self.assertFalse(destination.exists())

    def test_failed_comparison_cannot_produce_a_release_receipt(self):
        platform = "windows-x64"
        archive, proof = self.native_inputs(platform)
        report = proof / "canonical-report.json"
        release.write_json(report, {"platform_id": platform, "result": "fail", "failures": ["test"]})
        with self.assertRaisesRegex(ValueError, "Canonical validation did not pass"):
            release.attest(platform, archive, report, proof / release.SBOMS[platform], proof / "new.json")
        self.assertFalse((proof / "new.json").exists())

    def test_assembly_copies_both_validated_archives_and_signing_manifest(self):
        linux, _ = self.native_inputs("linux-x86_64")
        windows, _ = self.native_inputs("windows-x64")
        output = self.root / "release"
        release.assemble(self.root, output)
        for archive in (linux, windows):
            self.assertEqual((output / archive.name).read_bytes(), archive.read_bytes())
            self.assertIn(f"{release.digest(archive)}  {archive.name}",
                          (output / "SHA256SUMS").read_text())
        self.assertEqual(release.read_json(output / "release.json")["commit"], self.source)

    def test_rebuilt_archive_cannot_reuse_previous_validation(self):
        self.native_inputs("linux-x86_64")
        archive, _ = self.native_inputs("windows-x64")
        archive.write_bytes(b"new archive built on the same commit")
        release.write_json(release.receipt_path(archive), release.archive_receipt("windows-x64", archive))
        with self.assertRaisesRegex(ValueError, "differ from the validated windows-x64 archive"):
            release.assemble(self.root, self.root / "release")
