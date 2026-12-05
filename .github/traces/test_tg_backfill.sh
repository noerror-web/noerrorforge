#!/usr/bin/env bash
# Gate for tg_backfill_releases.py — the release-page -> channel backfill.
#
# Offline: --plan selects from a fixture asset list and a fixture "already in
# the channel" list, so what is asserted is the selection contract that keeps a
# re-dispatch from reposting 50 GB: the size floor, the skip of existing
# filenames, smallest-first order, and a hard failure when the run has no repo.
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

cat >"$t/assets.json" <<'JSON'
[
 {"tag": "260001", "name": "small-app-v1.0-arm64-v8a.apk",     "size": 5000000,  "url": "u1"},
 {"tag": "260001", "name": "medium-app-v2.0-arm64-v8a.apk",    "size": 60000000, "url": "u2"},
 {"tag": "260002", "name": "already-posted-v3.0-arm-v7a.apk",  "size": 300000000, "url": "u3"},
 {"tag": "260003", "name": "huge-app-v4.0-arm64-v8a.apk",      "size": 600000000, "url": "u4"},
 {"tag": "260004", "name": "huge-app-v4.0-arm64-v8a.apk",      "size": 600000000, "url": "u5"},
 {"tag": "260005", "name": "legacy-app-v5.0-armeabi-v7a.apk",  "size": 700000000, "url": "u6"}
]
JSON
printf 'already-posted-v3.0-arm-v7a.apk\n' >"$t/existing.txt"

plan=$(python3 .github/scripts/tg_backfill_releases.py --plan \
	--assets "$t/assets.json" --existing "$t/existing.txt" 2>&1) || bad "--plan exited non-zero"

grep -qF "would post medium-app-v2.0-arm64-v8a.apk (60.0 MB)" <<<"$plan" && ok ||
	bad "the 60 MB asset is missing from the plan"
grep -qF "would post huge-app-v4.0-arm64-v8a.apk (600.0 MB)" <<<"$plan" && ok ||
	bad "the 600 MB asset is missing from the plan"
grep -qF "small-app-v1.0-arm64-v8a.apk" <<<"$plan" && bad "an asset below the size floor was planned" || ok
grep -qF "already-posted-v3.0-arm-v7a.apk" <<<"$plan" && bad "an asset already in the channel was planned" || ok
grep -qF "legacy-app-v5.0-armeabi-v7a.apk" <<<"$plan" && bad "a v7a asset was planned" || ok
grep -qx "plan: 2 of 5 asset(s), 0.66 GB" <<<"$plan" && ok || bad "plan summary is wrong: $(grep '^plan:' <<<"$plan")"

# smallest first, so a short window finishes the most files
first=$(grep -m1 "^would post" <<<"$plan")
[[ "$first" == *medium-app* ]] && ok || bad "plan is not smallest-first (first: $first)"

# a filename published in two releases must be planned once, not twice
copies=$(grep -cF "would post huge-app-v4.0-arm64-v8a.apk" <<<"$plan")
[ "$copies" -eq 1 ] && ok || bad "a filename repeated across releases was planned $copies time(s)"

capped=$(python3 .github/scripts/tg_backfill_releases.py --plan \
	--assets "$t/assets.json" --existing "$t/existing.txt" --max-files 1 2>&1)
grep -qF "plan: 1 of 5 asset(s)" <<<"$capped" && ok || bad "--max-files did not cap the plan"
grep -qF "huge-app" <<<"$capped" && bad "--max-files did not stop after the first asset" || ok

everything=$(python3 .github/scripts/tg_backfill_releases.py --plan \
	--assets "$t/assets.json" --min-mb 0 2>&1)
grep -qF "plan: 3 of 5 asset(s)" <<<"$everything" && ok || bad "--min-mb 0 did not select everything"

# a live run with nothing configured must fail loudly, not silently do nothing
if out=$(env -u GH_REPO -u GITHUB_TOKEN python3 .github/scripts/tg_backfill_releases.py 2>&1); then
	bad "a live run without GH_REPO exited zero"
else
	grep -qF "GH_REPO is not set" <<<"$out" && ok || bad "missing-repo message not printed"
fi

if python3 .github/scripts/tg_backfill_releases.py --plan >/dev/null 2>&1; then
	bad "--plan without --assets exited zero"
else
	ok
fi

# ---- the upload path, against a stubbed telethon -------------------------
# One 50 MB asset is ~400 MTProto round trips, so the chunk size and the number
# of files in flight set the whole run's wall clock. Asserted: 512 KB chunks are
# requested, the handle upload_file returns is what send_file gets (the chunk
# size cannot travel through send_file), and --workers really overlaps sends.
mkdir -p "$t/stub/telethon/tl"
cat >"$t/stub/telethon/__init__.py" <<'PY'
import asyncio, os
import tgstub
class TelegramClient:
    def __init__(self, *a, **k):
        pass
    async def start(self, **k):
        pass
    async def disconnect(self):
        pass
    async def get_entity(self, x):
        return x
    async def upload_file(self, path, *, part_size_kb=None):
        tgstub.part_kb.append(part_size_kb)
        return ("handle", os.path.basename(path))
    async def send_file(self, entity, file, **kwargs):
        tgstub.inflight += 1
        tgstub.max_inflight = max(tgstub.max_inflight, tgstub.inflight)
        tgstub.handles.append(file)
        tgstub.mimes.append(kwargs.get("mime_type"))
        await asyncio.sleep(0.05)
        tgstub.inflight -= 1
PY
cat >"$t/stub/telethon/errors.py" <<'PY'
class FloodWaitError(Exception):
    seconds = 0
class RPCError(Exception):
    pass
PY
cat >"$t/stub/telethon/sessions.py" <<'PY'
class MemorySession:
    pass
PY
: >"$t/stub/telethon/tl/__init__.py"
cat >"$t/stub/telethon/tl/types.py" <<'PY'
class DocumentAttributeFilename:
    def __init__(self, name):
        self.file_name = name
PY
cat >"$t/stub/tgstub.py" <<'PY'
part_kb = []
handles = []
mimes = []
inflight = 0
max_inflight = 0
PY
cat >"$t/live.py" <<'PY'
import asyncio, os, sys, types
sys.path.insert(0, os.path.abspath(".github/scripts"))
import tgstub
import tg_backfill_releases as mod

class FakeLedger:
    entries = {}
    def has(self, key):
        return key in self.entries
    def add(self, key, value):
        self.entries[key] = value
    def flush(self):
        return True
    @classmethod
    def load(cls):
        return cls()

mod.ledger_mod = types.SimpleNamespace(Ledger=FakeLedger)
def fake_download(asset, dest, token):
    open(dest, "wb").write(b"x" * 8)
    return 8
mod.download = fake_download
os.environ.update(TG_API_ID="1", TG_API_HASH="h", TG_TOKEN="t", TG_CHANNEL_ID="-100")

assets = [{"tag": "r", "name": f"app{i}-v1.0-arm64-v8a.apk", "size": 8, "url": "u",
           "download_url": "d"} for i in range(6)]
rc = asyncio.run(mod.run_live(assets, "tok", 0, part_kb=512, workers=3))
assert rc == 0, f"run_live returned {rc}"
assert set(tgstub.part_kb) == {512.0}, f"chunk sizes requested: {set(tgstub.part_kb)}"
assert all(isinstance(h, tuple) and h[0] == "handle" for h in tgstub.handles), \
    f"send_file got something other than the upload handle: {tgstub.handles[:2]}"
assert tgstub.max_inflight >= 2, f"--workers 3 never overlapped (max {tgstub.max_inflight})"
assert len(FakeLedger.entries) == len(assets), f"ledger holds {len(FakeLedger.entries)} of 6"
assert all(m == "application/vnd.android.package-archive" for m in tgstub.mimes), \
    f"document mime type lost: {set(tgstub.mimes)}"

# --max-files must count uploads, not candidates: with the three smallest already
# in the channel, a cap of 2 has to reach the next two, not spend itself skipping.
sizes = [50.4, 50.9, 51.0, 51.7, 52.5]
catalogue = [{"tag": "r", "name": f"app{i}.apk", "size": int(s * 1e6)}
             for i, s in enumerate(sizes)]
known = {"app0.apk", "app1.apk", "app2.apk"}
got = [a["name"] for a in mod.select(catalogue, 50, known, 2)]
assert got == ["app3.apk", "app4.apk"], f"cap spent on posted files: {got}"
print("live path ok")
PY
out=$(PYTHONPATH="$t/stub" python3 "$t/live.py" 2>&1) || bad "the stubbed live run failed: $out"
grep -qF "live path ok" <<<"$out" && ok || bad "the stubbed live run did not get to the end"

# a chunk size Telegram would reject is refused before any upload
if out=$(GH_REPO=x python3 .github/scripts/tg_backfill_releases.py --part-kb 1024 2>&1); then
	bad "--part-kb 1024 exited zero"
else
	grep -qF "outside 0..512" <<<"$out" && ok || bad "--part-kb 1024 was not refused"
fi

echo "$passed passed, $fail failed"
[ "$fail" -eq 0 ]
