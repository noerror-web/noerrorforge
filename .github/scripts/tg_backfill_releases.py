#!/usr/bin/env python3
"""Post the back catalogue of GitHub release assets into the Telegram channel.

The cloud Bot API refuses anything over 50 MB, and most of this catalogue is
bigger, so this walks the releases from a runner with open Telegram access and
uploads over MTProto in 512 KB chunks.

Two modes:

--plan   offline. Reads the asset list and the filenames already in the channel
         from files and prints what it would post. This is what the trace gate
         exercises, so the selection rules are testable without a network.

live     fetches every release asset through the GitHub API, reads the channel
         history to learn what is already posted, and uploads the rest.

Every run is resumable: a filename already in the channel is skipped, so a
dispatch that hits max-minutes or the job timeout is continued by the next one.
"""

import argparse
import asyncio
import html
import json
import mimetypes
import os
import sys
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import naming  # noqa: E402  (same directory, no package)
import tg_channel_ledger as ledger_mod  # noqa: E402


def parse_args(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("--plan", action="store_true", help="offline selection only")
    ap.add_argument("--assets", help="JSON asset list for --plan")
    ap.add_argument("--existing", help="newline-separated filenames already posted")
    ap.add_argument("--min-mb", type=float, default=50.0,
                    help="only assets at least this large (default 50)")
    ap.add_argument("--max-files", type=int, default=0, help="stop after N uploads (0 = all)")
    ap.add_argument("--max-minutes", type=float, default=0.0,
                    help="stop starting new uploads after N minutes (0 = no limit)")
    ap.add_argument("--part-kb", type=float, default=512.0,
                    help="MTProto chunk size in KB, at most 512 (default 512; Telethon's own "
                         "pick under 100 MB is 128, which is 4x more round trips)")
    ap.add_argument("--workers", type=int, default=1,
                    help="assets in flight at once (default 1: three at once over one "
                         "MTProto connection thrashed and posted nothing in 12 minutes)")
    return ap.parse_args(argv)


def api_json(url, token):
    req = urllib.request.Request(url)
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Accept", "application/vnd.github+json")
    with urllib.request.urlopen(req, timeout=60) as resp:
        return json.load(resp)


def fetch_assets(repo, token):
    assets, page = [], 1
    while True:
        releases = api_json(
            f"https://api.github.com/repos/{repo}/releases?per_page=100&page={page}", token)
        if not releases:
            return assets
        for release in releases:
            for asset in release.get("assets", []):
                assets.append({
                    "tag": release["tag_name"],
                    "name": asset["name"],
                    "size": asset["size"],
                    "url": asset["url"],
                    "download_url": asset["browser_download_url"],
                })
        page += 1


SKIP_NAME_TAGS = ("-arm-v7a", "-v7a")


def select(assets, min_mb, existing=(), max_files=0):
    """Size floor first, then what is not already posted, smallest first.

    The same filename shows up in several releases (a rebuild republishes it), so
    the list is deduplicated by filename before anything else: posting one name
    twice puts two identical documents in the channel.

    v7a builds are skipped: the catalogue posts one universal APK per app, or
    arm64-v8a where universal is unavailable, so a 32-bit build has no reader.

    Smallest first so a short window finishes the most files; max_files is
    applied after the skip so it counts uploads, not candidates.
    """
    floor = min_mb * 1000 * 1000
    unique = {}
    for asset in assets:
        unique.setdefault(asset["name"], asset)
    picked = [a for a in unique.values() if a["size"] >= floor and a["name"] not in existing
              and not any(tag in a["name"] for tag in SKIP_NAME_TAGS)]
    picked.sort(key=lambda a: (a["size"], a["name"]))
    if max_files > 0:
        picked = picked[:max_files]
    return picked


def caption(asset):
    name = asset["name"]
    return (f"<b>{html.escape(naming.file_prefix(name))}</b>\n"
            f"{html.escape(name)}\n"
            f"release {html.escape(asset['tag'])} · {asset['size'] / 1e6:.1f} MB")


def print_plan(picked, assets_total):
    for asset in picked:
        print(f"would post {asset['name']} ({asset['size'] / 1e6:.1f} MB)")
    total = sum(a["size"] for a in picked)
    print(f"plan: {len(picked)} of {assets_total} asset(s), {total / 1e9:.2f} GB")


def download(asset, dest, token):
    req = urllib.request.Request(asset["url"])
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Accept", "application/octet-stream")
    with urllib.request.urlopen(req, timeout=1800) as resp, open(dest, "wb") as out:
        while chunk := resp.read(1 << 20):
            out.write(chunk)
    size = os.path.getsize(dest)
    if asset["size"] and size != asset["size"]:
        raise RuntimeError(f"downloaded {size} bytes, expected {asset['size']}")
    return size


async def async_imports():
    from telethon import TelegramClient
    from telethon.errors import FloodWaitError, RPCError
    from telethon.sessions import MemorySession
    from telethon.tl.types import DocumentAttributeFilename
    return TelegramClient, FloodWaitError, RPCError, MemorySession, DocumentAttributeFilename


async def run_live(picked, token, stop_at, part_kb=512.0, workers=1, ledger=None):
    api_id = os.environ.get("TG_API_ID", "").strip()
    api_hash = os.environ.get("TG_API_HASH", "").strip()
    bot_token = os.environ.get("TG_TOKEN", "").strip()
    channel = os.environ.get("TG_CHANNEL_ID", "").strip()
    missing = [n for n, v in (("TG_API_ID", api_id), ("TG_API_HASH", api_hash),
                              ("TG_TOKEN", bot_token), ("TG_CHANNEL_ID", channel)) if not v]
    if missing:
        print(f"::error::{', '.join(missing)} not set — the channel backfill cannot run",
              file=sys.stderr)
        return 1

    TelegramClient, FloodWaitError, RPCError, MemorySession, FilenameAttr = await async_imports()

    client = TelegramClient(MemorySession(), int(api_id), api_hash,
                            device_model="noerrorforge-backfill", system_version="GitHub Actions",
                            app_version="1", connection_retries=3, retry_delay=3, timeout=120)
    await client.start(bot_token=bot_token)
    ledger = ledger if ledger is not None else ledger_mod.Ledger.load()
    counts = {"posted": 0, "skipped": 0, "failed": 0}
    cursor = 0
    stopped = False

    async def post(asset):
        """Upload and send one asset. True when it landed in the channel."""
        dest = Path("/tmp") / asset["name"]
        started = time.time()
        try:
            size = download(asset, dest, token)
            # send_file cannot carry the chunk size (it lands in its **kwargs and
            # is never forwarded), so the file is uploaded here and the handle it
            # returns is what gets sent.
            handle = await client.upload_file(str(dest), part_size_kb=part_kb)
            attempt = 0
            while True:
                attempt += 1
                try:
                    await client.send_file(entity, handle, caption=caption(asset),
                                           parse_mode="html", force_document=True,
                                           attributes=[FilenameAttr(asset["name"])],
                                           mime_type=mimetypes.guess_type(asset["name"])[0],
                                           supports_streaming=False)
                    print(f"posted: {asset['name']} ({size / 1e6:.1f} MB, "
                          f"{time.time() - started:.0f}s)")
                    return True
                except FloodWaitError as exc:
                    if attempt > 4:
                        raise
                    print(f"flood wait {exc.seconds}s before retrying {asset['name']}",
                          file=sys.stderr)
                    await asyncio.sleep(exc.seconds + 5)
                except RPCError as exc:
                    if attempt > 2:
                        raise
                    print(f"retry {attempt} for {asset['name']}: {exc}", file=sys.stderr)
                    await asyncio.sleep(5 * attempt)
        except Exception as exc:
            print(f"::error::could not post {asset['name']}: {type(exc).__name__} {exc}",
                  file=sys.stderr)
            return False
        finally:
            if dest.exists():
                dest.unlink()

    async def worker():
        nonlocal cursor, stopped
        while not stopped and cursor < len(picked):
            asset = picked[cursor]
            cursor += 1
            key = f"release/{asset['name']}"
            if ledger.has(key):
                counts["skipped"] += 1
                print(f"already posted: {asset['name']}")
                continue
            if stop_at and time.time() > stop_at:
                stopped = True
                print("stopping on the time budget with files left; the next run resumes")
                return
            if await post(asset):
                counts["posted"] += 1
                # Workers only interleave at awaits, so the ledger is never written
                # from two of them at once.
                ledger.add(key, {"size": asset["size"]})
                if counts["posted"] % 5 == 0 and not ledger.flush():
                    print("warning: could not write the channel ledger", file=sys.stderr)
            else:
                counts["failed"] += 1

    try:
        entity = await client.get_entity(int(channel) if channel.lstrip("-").isdigit() else channel)
        # A bot cannot read channel history (BotMethodInvalidError), so what is
        # already posted comes from the ledger, not from the channel.
        print(f"{len(ledger.entries)} filename(s) in the channel ledger")
        print(f"uploading {min(max(workers, 1), len(picked))} at a time, "
              f"{part_kb:g} KB per chunk")
        await asyncio.gather(*[worker() for _ in range(max(1, workers))])
        print(f"done: posted={counts['posted']} skipped={counts['skipped']} "
              f"failed={counts['failed']}")
        if not ledger.flush():
            print("::warning::the channel ledger could not be written; the next run may repost",
                  file=sys.stderr)
    finally:
        await client.disconnect()
    return 1 if counts["failed"] else 0


def main(argv):
    args = parse_args(argv)
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or ""

    if args.plan:
        if not args.assets:
            print("::error::--plan needs --assets", file=sys.stderr)
            return 2
        assets = json.load(open(args.assets))
        existing = set()
        if args.existing:
            existing = {line.strip() for line in open(args.existing) if line.strip()}
        picked = select(assets, args.min_mb, existing, args.max_files)
        print_plan(picked, len({a["name"] for a in assets}))
        return 0

    repo = os.environ.get("GH_REPO") or ""
    if not repo:
        print("::error::GH_REPO is not set", file=sys.stderr)
        return 2
    if not 0 < args.part_kb <= 512:
        print(f"::error::--part-kb {args.part_kb:g} is outside 0..512 (Telegram's maximum)",
              file=sys.stderr)
        return 2
    if args.workers < 1:
        print(f"::error::--workers {args.workers} must be at least 1", file=sys.stderr)
        return 2
    assets = fetch_assets(repo, token)
    # The ledger skip has to happen before --max-files, or a capped run spends its
    # whole budget on files that are already in the channel.
    ledger = ledger_mod.Ledger.load()
    known = {key.split("/", 1)[1] for key in ledger.entries if key.startswith("release/")}
    picked = select(assets, args.min_mb, known, args.max_files)
    print(f"{len(assets)} release asset(s), {len(known)} already in the channel; "
          f"{len(picked)} at or above {args.min_mb:g} MB to post")
    if not picked:
        return 0
    stop_at = time.time() + args.max_minutes * 60 if args.max_minutes > 0 else 0
    return asyncio.run(run_live(picked, token, stop_at, args.part_kb, args.workers, ledger))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
