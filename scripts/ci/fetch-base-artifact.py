#!/usr/bin/env python3
"""Fetch and strictly verify a main-branch ClipCore base artifact.

Accepts an artifact ONLY when ALL of the following hold:
1. It belongs to this exact repository and this exact workflow file path.
2. Its workflow run was triggered by a `push` event on the target branch (`main`),
   from this same repository (not a fork), with the exact requested `base_sha`,
   and completed with conclusion `success`.
3. The artifact is named `clipcore-main-<base_sha>`, is not expired, and belongs
   to that verified workflow run.
4. The zip archive is well-formed, bounded in size, contains no symlinks or path
   traversal, and carries `metadata.json` and `head.log`.
5. `metadata.json` records the exact `base_sha`, the exact current toolchain
   string, `harness_ok == true`, and `passing_count > 0`.
6. Parsing `head.log` with the CURRENT PR head's `passing-features.py` produces
   valid JSON with `harness_ok == true` and `passing_count > 0`.

On ANY failure or mismatch, writes hit=false so the workflow falls back to
running the full base test suite in a git worktree (never treating a missing or
invalid artifact as an empty feature set).
"""
import argparse
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile

MAX_ZIP_BYTES = 50 * 1024 * 1024
MAX_MEMBER_BYTES = 50 * 1024 * 1024
API_BASE = "https://api.github.com"


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _api_headers(token: str) -> dict[str, str]:
    return {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "orbit-ci-fetch-base-artifact",
    }


def api_get_json(path: str, token: str) -> dict:
    req = urllib.request.Request(f"{API_BASE}{path}", headers=_api_headers(token))
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))


def download_artifact_zip(repo: str, artifact_id: int, token: str) -> bytes:
    """Download an artifact zip without leaking Authorization to the redirect host."""
    url = f"{API_BASE}/repos/{repo}/actions/artifacts/{artifact_id}/zip"
    opener = urllib.request.build_opener(_NoRedirect())
    req = urllib.request.Request(url, headers=_api_headers(token))
    try:
        with opener.open(req, timeout=30) as resp:
            data = resp.read(MAX_ZIP_BYTES + 1)
    except urllib.error.HTTPError as err:
        if err.code not in (301, 302, 303, 307, 308):
            raise
        location = err.headers.get("Location")
        if not location:
            raise RuntimeError("redirect missing Location header")
        dl_req = urllib.request.Request(location, headers={"User-Agent": "orbit-ci-fetch-base-artifact"})
        with urllib.request.urlopen(dl_req, timeout=60) as resp:
            data = resp.read(MAX_ZIP_BYTES + 1)
    if len(data) > MAX_ZIP_BYTES:
        raise RuntimeError(f"artifact zip exceeds {MAX_ZIP_BYTES} bytes")
    return data


def _is_safe_member(info: zipfile.ZipInfo) -> bool:
    name = info.filename
    if not name or name.startswith("/") or "\\" in name or ".." in name.split("/"):
        return False
    mode = info.external_attr >> 16
    if stat.S_ISLNK(mode):
        return False
    if info.file_size > MAX_MEMBER_BYTES:
        return False
    return True


def extract_and_verify_zip(
    zip_bytes: bytes,
    base_sha: str,
    toolchain: str,
    counter_path: str,
) -> dict:
    with zipfile.ZipFile(io.BytesIO(zip_bytes)) as zf:
        members: dict[str, zipfile.ZipInfo] = {}
        for info in zf.infolist():
            if info.is_dir():
                continue
            if not _is_safe_member(info):
                raise RuntimeError(f"unsafe zip member: {info.filename!r}")
            members[info.filename] = info

        if "metadata.json" not in members or "head.log" not in members:
            raise RuntimeError("artifact missing metadata.json or head.log")

        meta_raw = zf.read(members["metadata.json"])
        meta = json.loads(meta_raw.decode("utf-8"))
        if not isinstance(meta, dict):
            raise RuntimeError("metadata.json is not a JSON object")
        if meta.get("sha") != base_sha:
            raise RuntimeError(f"metadata sha mismatch: {meta.get('sha')!r} != {base_sha!r}")
        if meta.get("toolchain") != toolchain:
            raise RuntimeError("toolchain mismatch")
        if meta.get("harness_ok") is not True:
            raise RuntimeError("metadata harness_ok is not true")
        if not isinstance(meta.get("passing_count"), int) or meta["passing_count"] <= 0:
            raise RuntimeError(f"metadata passing_count invalid: {meta.get('passing_count')!r}")

        log_bytes = zf.read(members["head.log"])

    with tempfile.TemporaryDirectory() as tmpdir:
        log_path = os.path.join(tmpdir, "base.log")
        with open(log_path, "wb") as f:
            f.write(log_bytes)
        proc = subprocess.run(
            [sys.executable, "-I", counter_path, log_path],
            capture_output=True,
            text=True,
            timeout=30,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"counter failed: {proc.stderr.strip()}")
        parsed = json.loads(proc.stdout)

    if not isinstance(parsed, dict):
        raise RuntimeError("counter output is not a JSON object")
    if parsed.get("harness_ok") is not True:
        raise RuntimeError("re-parsed artifact log has harness_ok != true")
    passing = parsed.get("passing")
    count = parsed.get("passing_count")
    if not isinstance(passing, list) or not isinstance(count, int) or count <= 0 or len(passing) != count:
        raise RuntimeError(f"re-parsed artifact log has invalid/zero passing set ({count!r})")
    return parsed


def find_verified_artifact(
    repo: str,
    workflow_path: str,
    branch: str,
    base_sha: str,
    toolchain: str,
    counter_path: str,
    token: str,
) -> tuple[dict | None, str, int | None]:
    wfs = api_get_json(f"/repos/{repo}/actions/workflows?per_page=100", token)
    workflow_id = None
    for wf in wfs.get("workflows", []):
        if wf.get("path") == workflow_path:
            workflow_id = wf.get("id")
            break
    if workflow_id is None:
        return None, f"workflow {workflow_path!r} not found", None

    query = urllib.parse.urlencode({
        "event": "push",
        "branch": branch,
        "head_sha": base_sha,
        "status": "completed",
        "per_page": 20,
    })
    runs_resp = api_get_json(f"/repos/{repo}/actions/workflows/{workflow_id}/runs?{query}", token)
    matching_runs = []
    for run in runs_resp.get("workflow_runs", []):
        if run.get("workflow_id") != workflow_id:
            continue
        if run.get("event") != "push":
            continue
        if run.get("head_branch") != branch:
            continue
        if run.get("head_sha") != base_sha:
            continue
        if run.get("status") != "completed" or run.get("conclusion") != "success":
            continue
        if (run.get("repository") or {}).get("full_name", "").lower() != repo.lower():
            continue
        if (run.get("head_repository") or {}).get("full_name", "").lower() != repo.lower():
            continue
        matching_runs.append(run)

    if not matching_runs:
        return None, f"no completed successful push run on {branch} for {base_sha[:12]}", None

    matching_runs.sort(key=lambda r: (r.get("run_number", 0), r.get("id", 0)), reverse=True)
    expected_name = f"clipcore-main-{base_sha}"
    last_reason = f"artifact {expected_name} not found on verified push run(s)"

    for run in matching_runs:
        run_id = run["id"]
        arts_resp = api_get_json(f"/repos/{repo}/actions/runs/{run_id}/artifacts?per_page=100", token)
        for art in arts_resp.get("artifacts", []):
            if art.get("name") != expected_name:
                continue
            if art.get("expired") is not False:
                last_reason = f"artifact {art.get('id')} on run {run_id} is expired"
                continue
            wrun = art.get("workflow_run") or {}
            if wrun.get("id") != run_id or wrun.get("head_sha") != base_sha or wrun.get("head_branch") != branch:
                last_reason = f"artifact {art.get('id')} workflow_run metadata mismatch"
                continue
            try:
                zip_bytes = download_artifact_zip(repo, art["id"], token)
                parsed = extract_and_verify_zip(zip_bytes, base_sha, toolchain, counter_path)
                return parsed, f"verified push run {run_id} (artifact {art['id']})", run_id
            except Exception as exc:
                last_reason = f"run {run_id} artifact {art.get('id')} rejected: {exc}"
                continue

    return None, last_reason, None


def write_outputs(path: str | None, hit: bool, reason: str, run_id: int | None) -> None:
    if not path:
        return
    safe_reason = reason.replace("\n", " ").replace("\r", " ")
    with open(path, "a", encoding="utf-8") as out:
        out.write(f"hit={'true' if hit else 'false'}\n")
        out.write(f"reason={safe_reason}\n")
        if run_id is not None:
            out.write(f"run_id={run_id}\n")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", required=True)
    parser.add_argument("--workflow-path", default=".github/workflows/ci.yml")
    parser.add_argument("--branch", default="main")
    parser.add_argument("--base-sha", required=True)
    parser.add_argument("--toolchain", required=True)
    parser.add_argument("--counter", required=True)
    parser.add_argument("--base-json-out", required=True)
    parser.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    args = parser.parse_args()

    token = os.environ.get("GH_TOKEN", "")
    if not token:
        reason = "GH_TOKEN not set"
        print(f"artifact fallback: {reason}")
        write_outputs(args.github_output, False, reason, None)
        return 0

    try:
        parsed, reason, run_id = find_verified_artifact(
            repo=args.repo,
            workflow_path=args.workflow_path,
            branch=args.branch,
            base_sha=args.base_sha,
            toolchain=args.toolchain,
            counter_path=args.counter,
            token=token,
        )
    except Exception as exc:
        parsed, reason, run_id = None, f"API error: {exc}", None

    if parsed is None:
        if os.path.exists(args.base_json_out):
            os.remove(args.base_json_out)
        print(f"artifact fallback: {reason}")
        write_outputs(args.github_output, False, reason, None)
        return 0

    with open(args.base_json_out, "w", encoding="utf-8") as out:
        json.dump(parsed, out, indent=2)
        out.write("\n")
    print(f"artifact hit: {reason}; passing_count={parsed['passing_count']}")
    write_outputs(args.github_output, True, reason, run_id)
    return 0


if __name__ == "__main__":
    sys.exit(main())
