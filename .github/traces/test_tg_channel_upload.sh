#!/usr/bin/env bash
# Gate for the telegram publish target: tg_channel_upload.py (the channel poster)
# and build_publish_target.sh (the release/telegram switch).
#
# Offline: telethon is replaced by a stub in sys.modules, so this runs on a bare
# runner with nothing pip-installed. What is asserted is the contract the publish
# path rests on — only build artifacts are posted, a filename already in the
# channel is not reposted, the filename attribute (not a temp name) is what the
# recipient sees, a file above the ceiling is refused loudly, and an unknown
# publish mode fails instead of defaulting to a value nobody named.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
ROOT="$PWD"
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT

fail=0
passed=0
ok() { passed=$((passed + 1)); }
bad() {
	echo "FAIL: $*"
	fail=$((fail + 1))
}

# --- publish target resolver -------------------------------------------------
for pair in ":release" "release:release" "telegram:telegram"; do
	want=${pair#*:}
	got=$(PUBLISH_APKS_TO="${pair%%:*}" bash .github/scripts/build_publish_target.sh 2>/dev/null) || {
		bad "PUBLISH_APKS_TO='${pair%%:*}' exited non-zero"
		continue
	}
	[ "$got" = "mode=$want" ] && ok || bad "PUBLISH_APKS_TO='${pair%%:*}' -> '$got', want 'mode=$want'"
done
if PUBLISH_APKS_TO=bogus bash .github/scripts/build_publish_target.sh >/dev/null 2>&1; then
	bad "an unknown PUBLISH_APKS_TO did not fail"
else
	ok
fi
mode=$(PUBLISH_APKS_TO=telegram GITHUB_OUTPUT="$t/out" bash .github/scripts/build_publish_target.sh)
grep -qx "mode=telegram" "$t/out" && ok || bad "step output not written to GITHUB_OUTPUT"

# --- the uploader, against a stubbed telethon -------------------------------
mkdir -p "$t/build"
head -c 400 "$ROOT/.github/scripts/naming.py" >"$t/build/youtube-morphe-v19.16.39-arm64-v8a.apk"
head -c 400 "$ROOT/.github/scripts/naming.py" >"$t/build/youtube-morphe-module-v19.16.39-arm64-v8a.zip"
echo notes >"$t/build/build.md"

dry=$(cd "$t" && FILES_DIR=build NEXT_VER_CODE=260009 IS_PRERELEASE=false \
	python3 "$ROOT/.github/scripts/tg_channel_upload.py" --dry-run 2>&1) && ok || bad "dry run failed"
for want in "would post youtube-morphe-v19.16.39-arm64-v8a.apk" \
	"would post youtube-morphe-module-v19.16.39-arm64-v8a.zip" \
	"arm64-v8a · stable · build 260009"; do
	grep -qF "$want" <<<"$dry" && ok || bad "dry run is missing [$want]"
done
grep -qF "build.md" <<<"$dry" && bad "build.md was treated as an artifact" || ok

if (cd "$t" && FILES_DIR=build NEXT_VER_CODE=260009 IS_PRERELEASE=false TG_UPLOAD_LIMIT_MB=0 \
	python3 "$ROOT/.github/scripts/tg_channel_upload.py" --dry-run >/dev/null 2>&1); then
	bad "a file above the ceiling did not fail the run"
else
	ok
fi

(cd "$t" && FILES_DIR=build NEXT_VER_CODE=260009 IS_PRERELEASE=false TG_UPLOAD_LIMIT_MB=notanumber \
	python3 "$ROOT/.github/scripts/tg_channel_upload.py" --dry-run >/dev/null 2>&1) &&
	bad "a non-numeric ceiling was accepted" || ok

stub=$(cd "$t" && FILES_DIR=build NEXT_VER_CODE=260009 IS_PRERELEASE=true \
	python3 - "$ROOT" <<'PY'
import asyncio, sys, types
from pathlib import Path

root = Path(sys.argv[1])
sys.path.insert(0, str(root / ".github" / "scripts"))

telethon = types.ModuleType("telethon")
errors = types.ModuleType("telethon.errors")
tl = types.ModuleType("telethon.tl")
tltypes = types.ModuleType("telethon.tl.types")
sessions = types.ModuleType("telethon.sessions")


class RPCError(Exception):
    pass


class FloodWaitError(RPCError):
    seconds = 0


class DocumentAttributeFilename:
    def __init__(self, file_name):
        self.file_name = file_name


telethon.TelegramClient = object
telethon.errors, telethon.tl = errors, tl
errors.RPCError, errors.FloodWaitError = RPCError, FloodWaitError
tl.types = tltypes
tltypes.DocumentAttributeFilename = DocumentAttributeFilename
sessions.MemorySession = object
sys.modules.update({
    "telethon": telethon,
    "telethon.errors": errors,
    "telethon.tl": tl,
    "telethon.tl.types": tltypes,
    "telethon.sessions": sessions,
})

import tg_channel_upload as tgu


class FakeLedger:
    """Stands in for tg_channel_ledger.Ledger: the channel itself cannot be read by a bot."""

    def __init__(self, keys=()):
        self.entries = {k: None for k in keys}
        self.flushed = 0

    def has(self, key):
        return key in self.entries

    def add(self, key, meta=None):
        self.entries[key] = meta

    def flush(self):
        self.flushed += 1
        return True


class Client:
    def __init__(self):
        self.sent, self.messages = [], []

    async def get_entity(self, channel):
        return channel

    async def send_file(self, entity, path, **kw):
        self.sent.append((Path(path).name, kw))

    async def send_message(self, entity, text, **kw):
        self.messages.append(text)


files, over = tgu.collect_files("build", 2000)
client = Client()
ledger = FakeLedger(keys=["260009/youtube-morphe-v19.16.39-arm64-v8a.apk"])
import contextlib, io

with contextlib.redirect_stdout(io.StringIO()) as quiet:
    posted, skipped, failed = asyncio.run(
        tgu.post(client, -1001, None, files, "260009", "beta", ledger))
sys.stderr.write(quiet.getvalue())

problems = []
if [p.name for p in posted] != ["youtube-morphe-module-v19.16.39-arm64-v8a.zip"]:
    problems.append(f"posted {[p.name for p in posted]}")
if skipped != ["youtube-morphe-v19.16.39-arm64-v8a.apk"]:
    problems.append(f"skipped {skipped}")
if failed:
    problems.append(f"failed {failed}")
if "260009/youtube-morphe-module-v19.16.39-arm64-v8a.zip" not in ledger.entries:
    problems.append("a posted file was not recorded in the channel ledger")
if not ledger.flushed:
    problems.append("the channel ledger was never written")
if not all(w.get("force_document") and w.get("parse_mode") == "html" for _, w in client.sent):
    problems.append("a send was not a forced document with an html caption")
if client.sent and client.sent[0][1]["attributes"][0].file_name != (
        "youtube-morphe-module-v19.16.39-arm64-v8a.zip"):
    problems.append("filename attribute does not carry the artifact name")
if client.sent and "beta" not in client.sent[0][1]["caption"]:
    problems.append("caption has no channel label")
if not client.messages or "1 file(s) posted" not in client.messages[0]:
    problems.append(f"summary {client.messages}")
print("\n".join(problems) if problems else "ok")
PY
)
[ "$stub" = "ok" ] && ok || bad "poster: $stub"

printf '%d passed, %d failed\n' "$passed" "$fail"
[ "$fail" -eq 0 ]
