#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 aerynOS Developers
# SPDX-License-Identifier: MPL-2.0

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = "build.yaml"
GH_REF = os.environ.get("GH_REF") or "main"


def gh(*args: str, cwd: Path | None = None, check: bool = True):
    result = subprocess.run(
        ["gh", *args],
        cwd=cwd,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
    if check and result.returncode != 0:
        sys.stderr.write(result.stderr or "")
        sys.exit(result.returncode)
    return result


def gh_json(*args: str, cwd: Path | None = None, check: bool = True):
    result = gh(*args, cwd=cwd, check=check)
    if result.returncode != 0:
        return None
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        if check:
            sys.exit("error: invalid JSON output from gh")
        return None


def display_path(path: Path) -> str:
    prefix = f"{ROOT}{os.sep}"
    value = str(path)
    return value[len(prefix) :] if value.startswith(prefix) else value


def run_url(run_id: str) -> str:
    result = gh(
        "run", "view", run_id, "--json", "url", "--jq", ".url // empty",
        check=False,
    )
    return result.stdout.strip()


def read_saved_run_id(recipe_dir: Path) -> str | None:
    try:
        return "".join((recipe_dir / ".gh-run").read_text(encoding="utf-8").split())
    except (OSError, UnicodeDecodeError):
        return None


def clear_run_id(recipe_dir: Path, run_id: str) -> None:
    if read_saved_run_id(recipe_dir) == run_id:
        (recipe_dir / ".gh-run").unlink(missing_ok=True)


def read_run_id(recipe_dir: Path) -> str:
    saved = read_saved_run_id(recipe_dir)
    if saved is None:
        sys.exit(f"error: could not read run ID from {display_path(recipe_dir / '.gh-run')}")
    if not re.fullmatch(r"[0-9]+", saved):
        sys.exit(f"error: invalid run ID in {display_path(recipe_dir / '.gh-run')}: '{saved}'")
    return saved


def parse_time(timestamp: str) -> datetime | None:
    try:
        parsed = datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)


def format_duration(duration: timedelta) -> str:
    total = max(0, int(duration.total_seconds()))
    return str(timedelta(seconds=total))


def download_artifact(recipe_dir: Path, run_id: str) -> bool:
    pkg = recipe_dir.name

    def fail(message: str) -> bool:
        print(f"FAILED {pkg}: {message}", file=sys.stderr)
        return False

    with tempfile.TemporaryDirectory() as tmp_name:
        tmp = Path(tmp_name)
        extract_dir = tmp / "extract"
        extract_dir.mkdir()

        tarball = None
        for attempt in range(3):
            result = gh("run", "download", run_id, "-n", pkg, "-D", str(tmp), check=False)
            if result.returncode == 0:
                tarball = next(
                    (p for p in tmp.iterdir() if p.is_file() and p.name.endswith(".tar.gz")),
                    None,
                )
                if tarball is not None:
                    break
            if attempt < 2:
                time.sleep(2)

        if tarball is None:
            return fail(f"could not download artifact for run {run_id}")

        try:
            shutil.unpack_archive(tarball, extract_dir)
        except (shutil.ReadError, OSError, EOFError):
            return fail(f"could not extract artifact for run {run_id}")

        artifacts = sorted(
            p
            for pattern in ("*.stone", "manifest.*.bin", "manifest.*.jsonc")
            for p in (extract_dir / pkg).glob(pattern)
            if p.is_file()
        )
        if not any(p.suffix == ".stone" for p in artifacts):
            return fail(f"artifact for run {run_id} contains no .stone files")

        for artifact in artifacts:
            shutil.copy(artifact, recipe_dir / artifact.name)
            print(f"Downloaded {display_path(recipe_dir)}/{artifact.name}")
        return True


def find_dispatched_run(pkg: str, before_id: int) -> str:
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        runs = gh_json(
            "run", "list", "--workflow", WORKFLOW, "--event", "workflow_dispatch",
            "--limit", "30", "--json", "databaseId,displayTitle", cwd=ROOT,
        )
        matches = [
            int(run["databaseId"])
            for run in (runs if isinstance(runs, list) else [])
            if isinstance(run, dict)
            and int(run.get("databaseId") or 0) > before_id
            and run.get("displayTitle") == f"Build {pkg}"
        ]
        if matches:
            return str(min(matches))
        time.sleep(1)
    return ""


def cmd_build(directory: str) -> None:
    recipe_dir = Path(directory).resolve()
    if not (recipe_dir / "stone.yaml").is_file():
        sys.exit(f"error: recipe not found: {directory}")

    pkg = recipe_dir.name
    rel = display_path(recipe_dir)
    print(f"Triggering build of {pkg} on ref {GH_REF}...")

    runs = gh_json("run", "list", "--workflow", WORKFLOW, "--limit", "1", "--json", "databaseId")
    before_id = int(runs[0].get("databaseId") or 0) if isinstance(runs, list) and runs else 0

    dispatch = gh(
        "workflow", "run", WORKFLOW, "--ref", GH_REF, "-f", f"package={pkg}",
        cwd=ROOT, check=False,
    )
    if dispatch.returncode != 0:
        sys.stderr.write((dispatch.stdout + dispatch.stderr).rstrip("\n") + "\n")
        sys.exit("error: failed to dispatch workflow")

    # gh workflow run prints the created run URL, so extract the run ID directly.
    match = re.search(r"actions/runs/([0-9]+)", dispatch.stdout)
    run_id = match.group(1) if match else ""
    if not run_id:
        run_id = find_dispatched_run(pkg, before_id)
    if not run_id:
        sys.exit("error: workflow was dispatched but no matching run appeared within 30s")

    (recipe_dir / ".gh-run").write_text(f"{run_id}\n", encoding="utf-8")
    print(f"Run {run_id}: {run_url(run_id)}")
    print(f"Saved run ID to {rel}/.gh-run")
    print("Use 'just gh-fetch' to collect the result.")


def fetch_one(recipe_dir: Path) -> int:
    display = display_path(recipe_dir)

    def fail(message: str) -> int:
        print(f"FAILED {display}: {message}", file=sys.stderr)
        return 1

    run_id = read_run_id(recipe_dir)
    data = gh_json(
        "run", "view", run_id, "--json",
        "status,conclusion,createdAt,startedAt,updatedAt",
        check=False,
    )
    if not isinstance(data, dict):
        return fail(f"could not query run {run_id}")

    status = data.get("status") or ""
    conclusion = data.get("conclusion") or ""
    start_time = parse_time(data.get("startedAt") or "") or parse_time(
        data.get("createdAt") or ""
    )

    duration_info = ""
    if status != "completed":
        if start_time is not None:
            duration_info = f", {format_duration(datetime.now(timezone.utc) - start_time)} elapsed"
        print(f"PENDING {display}: run {run_id} is {status.replace('_', ' ')}{duration_info}")
        return 2

    end_time = parse_time(data.get("updatedAt") or "")
    if end_time is not None and start_time is not None:
        duration_info = f", took {format_duration(end_time - start_time)}"

    if conclusion != "success":
        return fail(f"run {run_id} concluded with {conclusion or 'unknown'}{duration_info}")

    print(f"COMPLETED {display}: run {run_id} succeeded{duration_info}")
    if not download_artifact(recipe_dir, run_id):
        return 1
    clear_run_id(recipe_dir, run_id)
    return 0


def find_run_dirs() -> list[Path]:
    return sorted(
        path.parent for path in Path.cwd().rglob(".gh-run") if path.is_file()
    )


def fetch_available() -> list[tuple[Path, int]]:
    results = [(recipe_dir, fetch_one(recipe_dir)) for recipe_dir in find_run_dirs()]
    if results:
        codes = [code for _, code in results]
        successes = codes.count(0)
        pending = codes.count(2)
        failures = len(codes) - successes - pending
        print(f"Summary: {successes} downloaded, {pending} pending, {failures} failed")
    return results


def cmd_fetch() -> int:
    results = fetch_available()
    return 0 if all(code in (0, 2) for _, code in results) else 1


def cmd_watch(interval: float) -> int:
    try:
        while True:
            results = fetch_available()
            if not any(code == 2 for _, code in results):
                break
            time.sleep(interval)
    except KeyboardInterrupt:
        print()
        return 130

    return 0 if all(code == 0 for _, code in results) else 1


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Trigger and collect GitHub Actions recipe builds.")
    subparsers = parser.add_subparsers(dest="command", required=True)
    build_parser = subparsers.add_parser("build", help="trigger a recipe build on GitHub")
    build_parser.add_argument("directory", help="path to the package directory")
    subparsers.add_parser(
        "fetch", help="check saved builds in the current directory tree and download results"
    )
    watch_parser = subparsers.add_parser(
        "watch", help="periodically fetch until all saved builds are complete"
    )
    watch_parser.add_argument(
        "--interval", type=float, default=10, help="seconds between checks (default: 10)"
    )
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    if shutil.which("gh") is None:
        sys.exit("error: gh CLI is not installed")

    args = parse_args(argv)
    if args.command == "build":
        cmd_build(args.directory)
        return 0
    if args.command == "watch":
        return cmd_watch(args.interval)
    return cmd_fetch()


if __name__ == "__main__":
    try:
        raise SystemExit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        print()
        raise SystemExit(130)
