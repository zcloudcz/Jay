import copy
import datetime
import hashlib
import unittest
from check_share_profiles import validate


class ProfileValidationTests(unittest.TestCase):
    def setUp(self):
        self.now = datetime.datetime(2026, 12, 22, tzinfo=datetime.timezone.utc)
        self.fingerprint = hashlib.sha1(b"test certificate").hexdigest().upper()
        self.profile = {
            "TeamIdentifier": ["TEAM"],
            "ExpirationDate": datetime.datetime(2027, 1, 1),
            "DeveloperCertificates": [b"test certificate"],
            "Entitlements": {"application-identifier": "TEAM.cz.zcloud.jay",
                "com.apple.security.application-groups": ["group.cz.zcloud.jay"],
                "aps-environment": "production", "get-task-allow": False},
        }

    def check(self, profile=None, bundle="cz.zcloud.jay", fingerprint=None):
        validate(profile or self.profile, bundle, "TEAM", fingerprint or self.fingerprint, self.now)

    def test_runner_and_extension(self):
        self.check()
        extension = copy.deepcopy(self.profile)
        extension["Entitlements"]["application-identifier"] = "TEAM.cz.zcloud.jay.ShareExtension"
        del extension["Entitlements"]["aps-environment"]
        self.check(extension, "cz.zcloud.jay.ShareExtension")

    def test_missing_group_wrong_bundle_team_certificate_and_expired_fail_closed(self):
        variants = []
        for field, value in [("com.apple.security.application-groups", []),
                ("application-identifier", "OTHER.app"), ("get-task-allow", True),
                ("aps-environment", "development")]:
            profile = copy.deepcopy(self.profile)
            profile["Entitlements"][field] = value
            variants.append(profile)
        profile = copy.deepcopy(self.profile)
        profile["TeamIdentifier"] = ["OTHER"]
        variants.append(profile)
        profile = copy.deepcopy(self.profile)
        profile["ExpirationDate"] = datetime.datetime(2025, 1, 1)
        variants.append(profile)
        for profile in variants:
            with self.subTest(profile=variants.index(profile)), self.assertRaises(ValueError):
                self.check(profile)
        with self.assertRaises(ValueError):
            self.check(fingerprint="0" * 40)


if __name__ == "__main__":
    unittest.main()
