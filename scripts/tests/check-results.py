"""Reject empty/incomplete runs, including a test class missing from the Xcode scheme."""
import collections
import json
import pathlib
import re
import sys

run = pathlib.Path(sys.argv[1])
suite = sys.argv[2]
source = pathlib.Path("SpeedCutIOSTests" if suite == "ios" else "SpeedCutTests")
expected = set()
for path in source.glob("*Tests.swift"):
    if path.name == "ReviewRegressionTests.swift":
        continue
    # The optimized preview suite runs separately, before ordinary tests and TSan.
    code = path.read_text().split("#if SPEEDCUT_PREVIEW_GATE")[0]
    for name in re.findall(r"\bfunc (test\w+)\(\)", code):
        expected.add(f"{path.stem}/{name}()")

def cases(nodes):
    for node in nodes:
        if node["nodeType"] == "Test Case":
            yield node
        yield from cases(node.get("children", []))

summary = json.loads((run / "summary.json").read_text())
tests = json.loads((run / "tests.json").read_text())
actual = list(cases(tests["testNodes"]))
ids = collections.Counter(test["nodeIdentifier"] for test in actual)
failed = [test["nodeIdentifier"] for test in actual if test.get("result") != "Passed"]
print(f"{suite} 通过 {summary['passedTests']}，失败 {summary['failedTests']}，跳过 {summary['skippedTests']}")
if (not expected or summary.get("result") != "Passed" or summary["passedTests"] != len(expected)
        or any(summary.get(name) for name in ("failedTests", "skippedTests", "expectedFailures"))
        or ids != collections.Counter(expected) or failed):
    print("缺失", sorted(expected - ids.keys()), "多出或重复", sorted(k for k in ids if k not in expected or ids[k] != 1))
    sys.exit(f"未通过 {failed}，详情见 {run}")
