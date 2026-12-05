#!/usr/bin/env python3
"""Which filenames are already in the channel, for a bot account.

A bot may not read channel history: `messages.getHistory` answers
`BotMethodInvalidError: The API access for bot users is restricted`, so the
channel cannot be asked what it already holds. This ledger answers instead — a
JSON file on its own branch, read and written through the contents API, so a
retried or resumed run reposts nothing.

Keys are namespaced by caller ("release/<filename>" for the backfill,
"<build tag>/<filename>" for a build), because the same filename can legitimately
belong to two different builds.
"""

import base64
import json
import os
import urllib.error
import urllib.request

BRANCH = "channel-ledger"
PATH = "channel-ledger.json"
MESSAGE = "channel ledger: record what the poster has already sent"


def _gh(url, token, method="GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Accept", "application/vnd.github+json")
    if data:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            raw = resp.read().decode()
            return resp.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode()
        try:
            return exc.code, json.loads(raw)
        except ValueError:
            return exc.code, {"message": raw}


def _contents_url(repo, path, ref=None):
    url = f"https://api.github.com/repos/{repo}/contents/{path}"
    return f"{url}?ref={ref}" if ref else url


def _ensure_branch(repo, token, branch):
    status, _ = _gh(f"https://api.github.com/repos/{repo}/git/ref/heads/{branch}", token)
    if status == 200:
        return True
    if status != 404:
        return False
    status, out = _gh(f"https://api.github.com/repos/{repo}", token)
    if status != 200:
        return False
    default = out["default_branch"]
    status, out = _gh(f"https://api.github.com/repos/{repo}/git/ref/heads/{default}", token)
    if status != 200:
        return False
    status, _ = _gh(f"https://api.github.com/repos/{repo}/git/refs", token, "POST",
                    {"ref": f"refs/heads/{branch}", "sha": out["object"]["sha"]})
    return status in (200, 201)


class Ledger:
    """In-memory view of the channel ledger, written back on demand."""

    def __init__(self, repo="", token="", entries=None, path=PATH, branch=BRANCH):
        self.repo = repo
        self.token = token
        self.entries = dict(entries or {})
        self.path = path
        self.branch = branch
        self.dirty = False
        self.sha = ""
        self.enabled = bool(repo and token)

    @classmethod
    def load(cls, repo="", token="", path=PATH, branch=BRANCH):
        repo = repo or os.environ.get("GITHUB_REPOSITORY", "")
        token = token or os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or ""
        ledger = cls(repo, token, path=path, branch=branch)
        if not ledger.enabled:
            print("warning: no repository/token, so the channel ledger is unavailable; "
                  "a retried run may repost", flush=True)
            return ledger
        status, out = _gh(_contents_url(repo, path, branch), token)
        if status == 200:
            ledger.sha = out.get("sha", "")
            try:
                ledger.entries = json.loads(base64.b64decode(out["content"]).decode() or "{}")
            except (KeyError, ValueError):
                ledger.entries = {}
        elif status != 404:
            print(f"warning: channel ledger unreadable ({status}); a retried run may repost",
                  flush=True)
            ledger.enabled = False
        return ledger

    def has(self, key):
        return key in self.entries

    def add(self, key, meta=None):
        if key in self.entries and self.entries[key] == meta:
            return
        self.entries[key] = meta
        self.dirty = True

    def flush(self):
        """Write the ledger back. True when nothing is left unwritten."""
        if not self.enabled:
            return True
        if not self.dirty:
            return True
        payload = {
            "message": MESSAGE,
            "content": base64.b64encode(
                json.dumps(self.entries, indent=0, sort_keys=True).encode()).decode(),
            "branch": self.branch,
        }
        if self.sha:
            payload["sha"] = self.sha
        for _ in range(3):
            if not self.sha:
                _ensure_branch(self.repo, self.token, self.branch)
            status, out = _gh(_contents_url(self.repo, self.path), self.token, "PUT", payload)
            if status in (200, 201):
                self.sha = out.get("content", {}).get("sha", self.sha)
                self.dirty = False
                return True
            if status in (404, 409):  # branch or file moved under us: re-read and retry
                got, current = _gh(_contents_url(self.repo, self.path, self.branch), self.token)
                self.sha = current.get("sha", "") if got == 200 else ""
                payload.pop("sha", None)
                if self.sha:
                    payload["sha"] = self.sha
                if got == 200:
                    try:
                        on_remote = json.loads(base64.b64decode(current["content"]).decode() or "{}")
                        on_remote.update(self.entries)
                        self.entries = on_remote
                        payload["content"] = base64.b64encode(
                            json.dumps(self.entries, indent=0, sort_keys=True).encode()).decode()
                    except (KeyError, ValueError):
                        pass
                continue
            print(f"warning: channel ledger write failed ({status}): "
                  f"{str(out.get('message', ''))[:120]}", flush=True)
            return False
        return False
