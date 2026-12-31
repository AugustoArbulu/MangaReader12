#!/usr/bin/env python3
"""Generate the iOS OTA manifest from an Apple-signed WebReader IPA on macOS."""

import argparse
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
import plistlib
import shutil
import subprocess
import tempfile
from urllib.parse import urlsplit
import zipfile

from validate_webreader_ipa import (
    APP_PREFIX, EXECUTABLE, MAX_IPA_BYTES, IPARejected, _digest_of, validate_ipa,
)


def create_manifest(info, ipa_name):
    address = info.get("WebReaderSystemUpdateManifestURL")
    if not isinstance(address, str) or not address or any(c.isspace() for c in address):
        raise IPARejected("missing or invalid OTA channel URL in Info.plist")
    url = urlsplit(address)
    if (url.scheme != "https" or not url.hostname or url.port not in (None, 443)
            or url.username is not None or url.password is not None
            or "?" in address or "#" in address
            or PurePosixPath(url.path).suffix.lower() != ".plist"):
        raise IPARejected("OTA channel must use a direct HTTPS .plist URL")
    build = int(info["CFBundleVersion"])
    if build > 2147483647:
        raise IPARejected("build number exceeds the WebReader update channel limit")
    package_url = url._replace(path=url.path.rsplit("/", 1)[0] + "/" + ipa_name).geturl()
    return {
        "items": [{
            "assets": [{"kind": "software-package", "url": package_url}],
            "metadata": {
                "bundle-identifier": info["CFBundleIdentifier"],
                "bundle-version": info["CFBundleVersion"],
                "kind": "software",
                "title": info["CFBundleDisplayName"],
            },
        }],
    }


def read_signature(app, work, bundle_id):
    def run(*args):
        try:
            return subprocess.run(args, cwd=work, check=True, capture_output=True).stdout
        except (OSError, subprocess.CalledProcessError) as error:
            raise IPARejected(f"{Path(args[0]).name} could not verify the signed IPA") from error

    run("/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", "anchor apple generic", app)
    entitlements = plistlib.loads(run("/usr/bin/codesign", "-d", "--entitlements", ":-", app))
    profile = plistlib.loads(run("/usr/bin/security", "cms", "-D", "-i", app / "embedded.mobileprovision"))
    run("/usr/bin/codesign", "-d", "--extract-certificates", app)
    if (work / "codesign0").read_bytes() not in profile.get("DeveloperCertificates", []):
        raise IPARejected("the IPA signer is absent from the provisioning profile")
    expiration = profile.get("ExpirationDate")
    if (not isinstance(expiration, datetime)
            or expiration.replace(tzinfo=timezone.utc) <= datetime.now(timezone.utc)):
        raise IPARejected("the Apple provisioning profile has expired")
    if not profile.get("ProvisionedDevices"):
        raise IPARejected("the provisioning profile has no registered devices")
    profile_id = profile.get("Entitlements", {}).get("application-identifier", "")
    prefix, _, allowed_bundle = profile_id.partition(".")
    bundle_allowed = allowed_bundle == bundle_id or (
        allowed_bundle.endswith("*") and bundle_id.startswith(allowed_bundle[:-1])
    )
    if (not prefix or not bundle_allowed
            or entitlements.get("application-identifier") != f"{prefix}.{bundle_id}"):
        raise IPARejected("the application identifier does not match the provisioning profile")


def prepare(ipa, installed_build, output):
    if not output.name.lower().endswith(".plist"):
        raise IPARejected("the manifest output path must end in .plist")
    if not ipa.is_file() or not 0 < ipa.stat().st_size <= MAX_IPA_BYTES:
        raise IPARejected("missing or oversized IPA")
    with tempfile.TemporaryDirectory(prefix="webreader-ota-") as directory:
        work = Path(directory)
        snapshot = work / "input.ipa"
        shutil.copyfile(ipa, snapshot)
        digest = _digest_of(snapshot)
        report = validate_ipa(snapshot, digest, installed_build)
        with zipfile.ZipFile(snapshot) as archive:
            if APP_PREFIX + "embedded.mobileprovision" not in archive.namelist():
                raise IPARejected("the IPA has no embedded Apple provisioning profile")
            info = plistlib.loads(archive.read(APP_PREFIX + "Info.plist"))
            ipa_name = f"WebReader-{report['build']}.ipa"
            manifest = create_manifest(info, ipa_name)
            archive.extractall(work)
        app = work / APP_PREFIX
        (app / EXECUTABLE).chmod(0o700)
        read_signature(app, work, report["bundleId"])
    with output.open("xb") as manifest_file:
        plistlib.dump(manifest, manifest_file, fmt=plistlib.FMT_XML)
    print(f"IPA filename on HTTPS host: {ipa_name}")
    print(f"IPA SHA-256: {digest}")
    print(f"Manifest URL: {info['WebReaderSystemUpdateManifestURL']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    parser.add_argument("--installed-build", required=True, type=int)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    try:
        prepare(args.ipa, args.installed_build, args.output)
    except (ValueError, OSError, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
