"""Validate decoded provisioning profiles without printing profile contents."""
import datetime
import hashlib
import plistlib
import sys


def validate(profile, bundle, team, fingerprint, now):
    ent = profile.get("Entitlements", {})
    if ent.get("application-identifier") != f"{team}.{bundle}":
        raise ValueError("Wrong profile application identifier")
    if profile.get("TeamIdentifier") != [team]:
        raise ValueError("Wrong profile team")
    if "group.cz.zcloud.jay" not in ent.get("com.apple.security.application-groups", []):
        raise ValueError("App Group missing from provisioning profile")
    if ent.get("get-task-allow", False):
        raise ValueError("Development profile is not valid for TestFlight")
    if bundle == "cz.zcloud.jay" and ent.get("aps-environment") != "production":
        raise ValueError("Production APNs entitlement missing")
    expiry = profile.get("ExpirationDate")
    if not isinstance(expiry, datetime.datetime) or expiry.replace(tzinfo=datetime.timezone.utc) <= now:
        raise ValueError("Expired or undated provisioning profile")
    certs = {hashlib.sha1(cert).hexdigest().upper() for cert in profile.get("DeveloperCertificates", [])}
    if fingerprint.upper() not in certs:
        raise ValueError("Signing certificate does not match provisioning profile")


def main():
    app_path, extension_path, team, fingerprint = sys.argv[1:]
    now = datetime.datetime.now(datetime.timezone.utc)
    for path, bundle in [(app_path, "cz.zcloud.jay"), (extension_path, "cz.zcloud.jay.ShareExtension")]:
        with open(path, "rb") as source:
            validate(plistlib.load(source), bundle, team, fingerprint, now)
    print("Both signing profiles include the App Group and match the signing certificate")


if __name__ == "__main__":
    main()
