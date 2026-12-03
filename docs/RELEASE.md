# Release

The root `VERSION` file is the single version source for the application, CLI,
and candidates. It follows PEP 440: `0.1.0.dev1` for development, `0.1.0b1`
for beta, `0.1.0rc1` for a release candidate, and `0.1.0` for a stable release.

## Prepare one build per platform

1. Merge the changes and the release-candidate `VERSION` into `main` after
   the protected checks pass. Launch **Prepare release candidate** on `main`
   in GitHub Actions, or run `gh workflow run release-candidate.yml --ref main`.
   The workflow freezes the dispatch commit and builds once on each of
   Ubuntu 24.04 x86_64 and Windows x64, using the CPython patch in `.python-version`.
2. The native validation jobs download and extract the original archives.
   They produce independent canonical reports, SPDX inventories, and
   SHA-256-bound validation receipts. Use **Re-run failed jobs** for an
   infrastructure failure during validation. The validation jobs reuse the
   build artifacts from the same run. A source change requires a new run.
3. Review both native reports and complete the applicable manual GUI and
   offline checks on the two exact archives identified by SHA-256. Review
   dependency advisories, bundled binary provenance, and redistribution
   licenses before signing. Keep the review and any owner-approved exceptions
   in the release notes. The workflow retains manual checklists in the native
   proof artifacts. Hosted runs do not establish physical-disconnect evidence.

Each native build packages localized PDF guides generated from the tracked
Markdown manuals through LibreMark PDF's own CLI and the root stylesheet.

A public beta requires complete automated validation on its platform. A stable
release also requires a completed human checklist, a valid canonical corpus
comparison, and applicable signatures. A successful build alone never makes a
release official.

The initial `v0.1.0` release scope is Windows x64 and Ubuntu 24.04 x86_64.
Both native lanes use standard CPython 3.14.
Record the interpreter provider and exact patch in the native evidence. Both
native artifacts must be built from the same immutable release commit and
pass their independent automated and manual gates. Linux support is limited to
the validated distribution, version, architecture, desktop environment, and
display-server matrix recorded with the release evidence.

Large archives, browsers, virtual environments, and generated PDFs are not
versioned. Concise reports, manifests, and checksums for a published release
may be versioned.

## Sign and publish the prepared files

Run the following from the repository root on the maintainer's signing
machine. Set `RUN_ID` to the successful preparation run and `RELEASE_KEY` to
the signing key path. Set `RELEASE_NOTES` to the reviewed Markdown notes.
The workflow has read-only repository permissions and never receives the key.

```bash
candidate=$(mktemp -d)
gh run download "$RUN_ID" --name release-candidate --dir "$candidate"
(cd "$candidate" && sha256sum -c SHA256SUMS)
ssh-keygen -Y sign -f "$RELEASE_KEY" -n file "$candidate/SHA256SUMS"

source_commit=$(jq -er .commit "$candidate/release.json")
version=$(jq -er .version "$candidate/release.json")
git fetch origin main
git merge-base --is-ancestor "$source_commit" origin/main
git tag -s "v$version" "$source_commit" -m "LibreMark PDF v$version"
git push origin "refs/tags/v$version"
python -m tools.release_candidate publish "$candidate" "$RELEASE_NOTES"
```

The publish command verifies the manifest, tag signature, and commit. It
uploads to a prerelease draft and compares each asset's GitHub SHA-256 with
its local SHA-256 before making the draft public. If upload fails, rerun the
publish command with the same files and tag. Matching uploaded files are reused.

## Release checksum signature

Release checksum manifests are signed with the following SSH Ed25519 public
key. Its fingerprint is
`SHA256:/uZzs39mv1QxR2FXYN9ewOlf4FqeNZXzcYD5lKIievM`.

```text
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFQKzDSKXrweG7oz0mWYQhXk/TZI9MitE0XFZnYeAeKi
```

Use the repository's [`tools/release-allowed-signers`](../tools/release-allowed-signers)
file to verify the downloaded manifest and detached signature:

```bash
ssh-keygen -Y verify -f /path/to/LibreMarkPDF/tools/release-allowed-signers \
  -I libremark-pdf-release -n file \
  -s SHA256SUMS.sig < SHA256SUMS
sha256sum -c SHA256SUMS
```

Key rotation requires retaining the previous public key for every release it
signed, publishing the replacement fingerprint, and updating this section
before the replacement key signs a release.
