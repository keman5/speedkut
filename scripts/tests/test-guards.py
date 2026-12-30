"""Run with python3 scripts/tests/test-guards.py from the project root."""
import json
import pathlib
import plistlib
import re
import subprocess
import tempfile
import unittest


class GuardTests(unittest.TestCase):
    def test_unsafe_install_targets(self):
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            plain = root / "file.app"
            plain.write_text("untouched")
            link = root / "linked.app"
            link.symlink_to("/Applications/SpeedCutMac.app")
            unsigned = root / "fake.app"
            (unsigned / "Contents").mkdir(parents=True)
            plist = unsigned / "Contents/Info.plist"
            plist.write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.speedcut.clipflow.mac"}))
            for target in [plain, link, unsigned]:
                with self.subTest(target=target):
                    check = subprocess.run(["bash", "scripts/macos/validate-app.sh", str(target)], capture_output=True)
                    self.assertNotEqual(check.returncode, 0)
            self.assertEqual(plain.read_text(), "untouched")

    def test_incomplete_xctest_runs(self):
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            cases = [{"nodeType": "Test Case", "nodeIdentifier": path.stem + "/" + name + "()",
                      "result": "Passed"}
                     for path in pathlib.Path("SpeedCutIOSTests").glob("*Tests.swift")
                     for name in re.findall(r"\bfunc (test\w+)\(\)", path.read_text())]
            self.assertGreaterEqual(len(cases), 2)
            for nodes, skipped, success in [(cases, 0, True), ([], 0, False), (cases[:1], 0, False),
                                            (cases, 1, False), ([cases[0]] * 2, 0, False)]:
                with self.subTest(nodes=nodes, skipped=skipped):
                    (root / "summary.json").write_text(json.dumps(dict(
                        result="Passed", passedTests=len(nodes), skippedTests=skipped, failedTests=0)))
                    (root / "tests.json").write_text(json.dumps({"testNodes": nodes}))
                    check = subprocess.run(["python3", "scripts/tests/check-results.py", str(root), "ios"],
                                           capture_output=True)
                    self.assertEqual(check.returncode == 0, success, check.stderr)


if __name__ == "__main__":
    unittest.main()
