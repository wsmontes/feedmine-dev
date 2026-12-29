#!/usr/bin/env python3
"""The tests a build must have passed before it is sent, tied to the code they ran on.

    scripts/release_tests.py run [package] [app] [journeys]   runs them (all three when none is named)
    scripts/release_tests.py check                            is this commit's code covered? `release-testflight.sh` asks

A result belongs to the committed code and not to one commit: the build number alone may change after the tests. A suite
that ran nothing has not passed.
"""
import hashlib, json, os, plistlib, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
RESULTS = REPO / ".build/release-tests"
PRODUCTS = Path(os.environ.get("FEEDMINE_TEST_PRODUCTS", REPO / ".build/jump-dd"))
SIMULATOR = os.environ.get("FEEDMINE_SIMULATOR", "FeedMine Bench")
INFO = "feedmine/Info.plist"
# Fewer than this means that something was left out, not that the suite got smaller.
SUITES = {"package": 550, "app": 700, "journeys": 20}


def git(*arguments):
    return subprocess.run(["git", *arguments], cwd=REPO, check=True, capture_output=True, text=True).stdout


def code_key(tree, info):
    """What names the code: every tracked file, but for the build number and the web site, which no test opens."""
    files = "\n".join(
        line for line in tree.splitlines() if not line.endswith("\t" + INFO) and "\twebsite/" not in line)
    info = re.sub(r"(<key>CFBundleVersion</key>\s*<string>)[^<]*", r"\1", info)
    return hashlib.sha256((files + "\n" + info).encode()).hexdigest()[:16]


def key():
    return code_key(git("ls-tree", "-r", "HEAD"), git("show", f"HEAD:{INFO}"))


def reading(log, exit_code):
    """How many tests ran and failed, from what the runner printed about the whole run."""
    found = re.findall(r"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures?", log)
    ran, skipped, failed = (int(n or 0) for n in found[-1]) if found else (0, 0, 0)
    return {"ran": ran - skipped, "skipped": skipped, "failed": failed, "exit": exit_code}


def problem(suite, result):
    if result is None:
        return "not run on this code"
    if result["exit"] or result["failed"]:
        return f"{result['failed']} failed (exit {result['exit']})"
    if result["ran"] < SUITES[suite]:
        return f"only {result['ran']} ran, and there should be at least {SUITES[suite]}"
    return None


def stored():
    file = RESULTS / f"{key()}.json"
    return json.loads(file.read_text()) if file.exists() else {}


def run_logged(name, command, cwd=REPO):
    RESULTS.mkdir(parents=True, exist_ok=True)
    log = RESULTS / f"{name}.log"
    with open(log, "w") as out:
        code = subprocess.run(command, cwd=cwd, stdout=out, stderr=subprocess.STDOUT).returncode
    return log.read_text(errors="replace"), code


def on_simulator(name, *only):
    plans = sorted((PRODUCTS / "Build/Products").glob("feedmine_*.xctestrun"))
    target = "feedmineUITests" if name == "journeys" else "feedmineTests"
    for plan in plans:
        content = plistlib.loads(plan.read_bytes())
        targets = [t for c in content.get("TestConfigurations", []) for t in c["TestTargets"]]
        if any(t.get("BlueprintName") == target and not t.get("OnlyTestIdentifiers") for t in targets):
            break
    else:
        return f"no test plan with {target}", 1
    result = RESULTS / f"{name}.xcresult"
    subprocess.run(["rm", "-rf", str(result)], check=True)
    answer = run_logged(name, [
        "xcodebuild", "test-without-building", "-xctestrun", str(plan),
        "-destination", f"platform=iOS Simulator,name={SIMULATOR}", "-resultBundlePath", str(result),
        "-derivedDataPath", str(PRODUCTS), "COMPILER_INDEX_STORE_ENABLE=NO",
        *(f"-only-testing:{one}" for one in only),
    ])
    subprocess.run(["rm", "-rf", str(result)], check=True)
    return answer


def run(suites):
    if git("status", "--porcelain").strip():
        sys.exit("the tests must run on committed code: there are changes not committed")
    code, results = key(), stored()

    def simulator():
        needed = [s for s in ("app", "journeys") if s in suites]
        if not needed:
            return
        for old in (PRODUCTS / "Build/Products").glob("*.xctestrun"):
            old.unlink()
        log, exit_code = run_logged("build", [
            "xcodebuild", "build-for-testing", "-project", "feedmine.xcodeproj", "-scheme", "feedmine",
            "-destination", f"platform=iOS Simulator,name={SIMULATOR}", "-derivedDataPath", str(PRODUCTS),
            "COMPILER_INDEX_STORE_ENABLE=NO",
        ])
        if exit_code:
            for suite in needed:
                results[suite] = reading("", exit_code)
            return
        if "app" in needed:
            results["app"] = reading(*on_simulator("app", "feedmineTests"))
        if "journeys" in needed:
            log, journey_exit = on_simulator(
                "journeys", "feedmineUITests/FunctionalJourneyTests", "feedmineUITests/RecipeJourneyTests"
            )
            results["journeys"] = reading(log, journey_exit)
            if not re.search(r"Test Case .*RecipeJourneyTests.*testRecipeRoundTrip.* passed", log):
                print("RecipeJourneyTests.testRecipeRoundTrip did not pass")
                results["journeys"]["exit"] = journey_exit or 1

    def package():
        if "package" in suites:
            results["package"] = reading(*run_logged(
                "package", ["swift", "test", "--disable-swift-testing"], cwd=REPO / "Packages/FeedRuntimeV2"
            ))

    with ThreadPoolExecutor() as both:
        for one in [both.submit(simulator), both.submit(package)]:
            one.result()
    if key() != code or git("status", "--porcelain").strip():
        sys.exit("the code changed while the tests ran: their result belongs to none")
    (RESULTS / f"{code}.json").write_text(json.dumps(results, indent=2) + "\n")
    return report(results, suites)


def report(results, suites=SUITES):
    ok = True
    for suite in suites:
        wrong = problem(suite, results.get(suite))
        ok = ok and wrong is None
        ran = results.get(suite, {}).get("ran", 0)
        print(f"{suite:9} {'OK, ' + str(ran) + ' tests' if wrong is None else 'NO: ' + wrong}")
    return ok


if __name__ == "__main__":
    command, *named = sys.argv[1:] or ["check"]
    if command not in ("run", "check") or set(named) - set(SUITES):
        sys.exit(__doc__)
    print(f"code {key()} at {git('rev-parse', '--short', 'HEAD').strip()}")
    sys.exit(0 if (run(named or list(SUITES)) if command == "run" else report(stored())) else 1)
