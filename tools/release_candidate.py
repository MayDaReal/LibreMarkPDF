"""Bind native builds, validation evidence and publication to the same bytes."""

import argparse
import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile

ROOT = Path(__file__).resolve().parents[1]
PLATFORMS = ("linux-x86_64", "windows-x64")
SBOMS = {
    "linux-x86_64": "LibreMarkPDF-linux-x86_64.spdx.json",
    "windows-x64": "LibreMarkPDF-Windows-x64.spdx.json",
}
ALLOWED_SIGNERS = ROOT / "tools" / "release-allowed-signers"


def command(*args: str) -> str:
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def commit() -> str:
    return command("git", "rev-parse", "HEAD")


def version() -> str:
    return (ROOT / "VERSION").read_text(encoding="utf-8").strip()


def digest(path: Path) -> str:
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def archive_name(platform: str, source: str) -> str:
    if platform == "linux-x86_64":
        return "LibreMarkPDF-linux-x86_64-candidate.tar.gz"
    return f"LibreMarkPDF-Windows-x64-unsigned-{source[:12]}.zip"


def read_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8-sig"))


def write_json(path: Path, data: dict) -> None:
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def archive_receipt(platform: str, archive: Path) -> dict:
    source = commit()
    if archive.name != archive_name(platform, source):
        raise ValueError(f"Unexpected archive name for {platform} at {source}")
    return {"platform": platform, "commit": source, "version": version(),
            "archive": archive.name, "sha256": digest(archive)}


def receipt_path(archive: Path) -> Path:
    return archive.with_name(archive.name + ".build.json")


def record(platform: str, archive: Path) -> None:
    if command("git", "status", "--porcelain"):
        raise ValueError("Build receipts require a clean source checkout")
    write_json(receipt_path(archive), archive_receipt(platform, archive))


def check_archive(platform: str, archive: Path) -> dict:
    receipt = archive_receipt(platform, archive)
    if read_json(receipt_path(archive)) != receipt:
        raise ValueError(f"Archive SHA-256 or source checkout differs from {receipt_path(archive)}")
    return receipt


def pack_windows(directory: Path) -> None:
    archive = directory / archive_name("windows-x64", commit())
    candidate = directory / "LibreMarkPDF"
    if not (candidate / "LibreMarkPDF-cli.exe").is_file():
        raise ValueError("Missing Windows build directory")
    with ZipFile(archive, "w", compression=ZIP_DEFLATED, compresslevel=6) as result:
        for path in sorted(candidate.rglob("*")):
            if path.is_file():
                result.write(path, path.relative_to(directory))
    record("windows-x64", archive)


def extract(platform: str, archive: Path, destination: Path) -> None:
    check_archive(platform, archive)
    destination.mkdir(parents=True, exist_ok=False)
    if platform == "linux-x86_64":
        shutil.unpack_archive(archive, destination, filter="data")
    else:
        shutil.unpack_archive(archive, destination)


def validation_receipt(platform: str, archive: Path, canonical: Path, sbom: Path) -> dict:
    receipt = check_archive(platform, archive)
    report = read_json(canonical)
    if report["platform_id"] != platform or report["result"] != "pass" or report["failures"]:
        raise ValueError(f"Canonical validation did not pass on {platform}")
    root_package = read_json(sbom)["packages"][0]
    if root_package["versionInfo"] != receipt["commit"]:
        raise ValueError(f"SBOM source commit mismatch on {platform}")
    return {**receipt, "canonical_sha256": digest(canonical), "sbom_sha256": digest(sbom)}


def attest(platform: str, archive: Path, canonical: Path, sbom: Path, output: Path) -> None:
    write_json(output, validation_receipt(platform, archive, canonical, sbom))


def manifest(directory: Path, files: list[str]) -> str:
    return "".join(f"{digest(directory / name)}  {name}\n" for name in sorted(files))


def assemble(inputs: Path, output: Path) -> None:
    output.mkdir(parents=True, exist_ok=False)
    source = commit()
    for platform in PLATFORMS:
        build = inputs / f"build-{platform}"
        proof = inputs / f"proof-{platform}"
        archive = build / archive_name(platform, source)
        report = proof / "canonical-report.json"
        sbom = proof / SBOMS[platform]
        expected = validation_receipt(platform, archive, report, sbom)
        if read_json(proof / "validated.json") != expected:
            raise ValueError(f"The assembled inputs differ from the validated {platform} archive")
        shutil.copyfile(archive, output / archive.name)
        shutil.copyfile(sbom, output / sbom.name)
        shutil.copyfile(report, output / f"canonical-{platform}.json")
        shutil.copyfile(proof / "validated.json", output / f"validated-{platform}.json")
    write_json(output / "release.json", {"commit": source, "version": version()})
    files = [path.name for path in output.iterdir()]
    (output / "SHA256SUMS").write_text(manifest(output, files), encoding="ascii", newline="\n")


def publish(directory: Path, notes: Path) -> None:
    directory = directory.resolve(strict=True)
    notes = notes.resolve(strict=True)
    release = read_json(directory / "release.json")
    source = release["commit"]
    tag = "v" + release["version"]
    if not re.fullmatch(r"v\d+\.\d+\.\d+rc[1-9]\d*", tag) or not re.fullmatch(r"[0-9a-f]{40}", source):
        raise ValueError("Expected a release candidate version and full Git SHA")
    payloads = ["release.json"]
    for platform in PLATFORMS:
        payloads.extend((archive_name(platform, source), SBOMS[platform],
                         f"canonical-{platform}.json", f"validated-{platform}.json"))
    checksums = directory / "SHA256SUMS"
    signature = directory / "SHA256SUMS.sig"
    subprocess.run(
        ["ssh-keygen", "-Y", "verify", "-f", str(ALLOWED_SIGNERS), "-I", "libremark-pdf-release",
         "-n", "file", "-s", str(signature)], input=checksums.read_bytes(), check=True,
    )
    if checksums.read_text(encoding="ascii") != manifest(directory, payloads):
        raise ValueError("Signed SHA256SUMS does not match all release payloads")
    command("git", "fetch", "origin", "main")
    command("git", "merge-base", "--is-ancestor", source, "origin/main")
    if command("git", "show", f"{source}:VERSION") != release["version"]:
        raise ValueError("Release version does not match the candidate commit")
    tag_ref = f"refs/tags/{tag}"
    remote_tag = command("git", "ls-remote", "origin", tag_ref, f"{tag_ref}^{{}}")
    remote_refs = {ref: oid for oid, ref in map(str.split, remote_tag.splitlines())}
    if remote_refs.get(f"{tag_ref}^{{}}") != source:
        raise ValueError(f"Push the signed tag {tag} at the exact candidate commit first")
    command("git", "-c", f"gpg.ssh.allowedSignersFile={ALLOWED_SIGNERS}", "verify-tag", tag)
    local_tag = command("git", "rev-parse", tag_ref)
    if remote_refs.get(tag_ref) != local_tag:
        raise ValueError("Local and remote release tags differ")
    repo = command("gh", "repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner")
    github_tag = command("gh", "api", f"repos/{repo}/git/ref/tags/{tag}", "--jq", ".object.sha")
    if github_tag != local_tag:
        raise ValueError("GitHub release repository does not have the verified tag")
    endpoint = f"repos/{repo}/releases"
    pages = json.loads(command("gh", "api", f"{endpoint}?per_page=100"))
    draft = next((item for item in pages if item["tag_name"] == tag), None)
    if draft is None:
        command("gh", "release", "create", tag, "--repo", repo, "--verify-tag", "--draft",
                "--prerelease", "--title", f"LibreMark PDF {tag}", "--notes-file", str(notes))
        pages = json.loads(command("gh", "api", f"{endpoint}?per_page=100"))
        draft = next(item for item in pages if item["tag_name"] == tag)
    if not draft["draft"] or not draft["prerelease"]:
        raise ValueError(f"Release {tag} is already public or is not a prerelease draft")
    assets_endpoint = f"{endpoint}/{draft['id']}/assets"
    wanted = {name: "sha256:" + digest(directory / name)
              for name in (*payloads, "SHA256SUMS", "SHA256SUMS.sig")}
    assets = json.loads(command("gh", "api", assets_endpoint))
    if any(asset["name"] not in wanted or wanted[asset["name"]] != asset["digest"] for asset in assets):
        raise ValueError("Draft contains unexpected assets or mismatched digests")
    missing = wanted.keys() - {asset["name"] for asset in assets}
    if missing:
        command("gh", "release", "upload", tag, "--repo", repo,
                *(str(directory / name) for name in sorted(missing)))
    assets = json.loads(command("gh", "api", assets_endpoint))
    if {asset["name"]: asset["digest"] for asset in assets if asset["state"] == "uploaded"} != wanted:
        raise ValueError("Uploaded release bytes did not match the signed manifest")
    print(command("gh", "api", "-X", "PATCH", f"{endpoint}/{draft['id']}", "-F", "draft=false",
                  "-F", "prerelease=true", "-f", "make_latest=false", "--jq", ".html_url"))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    subcommands = parser.add_subparsers(dest="action", required=True)
    for action, handler, parameters in (
        ("record", record, ("archive",)),
        ("extract", extract, ("archive", "destination")),
        ("attest", attest, ("archive", "canonical", "sbom", "output")),
        ("pack-windows", pack_windows, ("directory",)),
        ("assemble", assemble, ("inputs", "output")),
        ("publish", publish, ("directory", "notes")),
    ):
        child = subcommands.add_parser(action)
        if action in ("record", "extract", "attest"):
            child.add_argument("platform", choices=PLATFORMS)
        for name in parameters:
            child.add_argument(name, type=Path)
        child.set_defaults(handler=handler)
    args = vars(parser.parse_args())
    handler = args.pop("handler")
    args.pop("action")
    try:
        handler(**args)
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
