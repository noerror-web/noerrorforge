#!/usr/bin/env python3
"""Post this build's artifacts to a private Telegram channel.

This is the publish step when PUBLISH_APKS_TO=telegram: the files never touch
GitHub, so the channel is the only place they exist. Because nothing else can
see them, a failure here fails the job loudly instead of warning.

Why MTProto (Telethon) and not the plain Bot API: api.telegram.org refuses bot
uploads above 50 MB, and most artifacts in this catalogue are far larger (median
~127 MB, largest ~417 MB). A bot session over MTProto uploads up to 2000 MB per
file, so every artifact in one pass.

Filenames and architecture are parsed by naming.py — the single implementation
(repo rule 6) — never re-derived here.

Env:
  TG_TOKEN, TG_API_ID, TG_API_HASH  bot credentials (secrets)
  TG_CHANNEL_ID                     channel to post to, -100… or @name (required)
  TG_CHANNEL_TOPIC_ID               forum topic inside that channel (optional)
  NEXT_VER_CODE, IS_PRERELEASE      build identity for the captions
  FILES_DIR                         artifacts to post (default: build)
  TG_UPLOAD_LIMIT_MB                per-file ceiling (default 2000)

Already-posted filenames come from the channel ledger (tg_channel_ledger.py),
not from the channel: a bot may not read channel history, so the ledger is what
keeps a retried run from reposting.

Usage: tg_channel_upload.py [--dry-run]
  --dry-run prints what would be posted, without credentials or network.
Exit: 0 everything is in the channel, 1 something did not land.
"""
import asyncio
import html
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import naming  # noqa: E402
import tg_channel_ledger as ledger_mod  # noqa: E402

ARTIFACT_SUFFIXES = (".apk", ".zip", ".jar")


def require(name):
    value = (os.environ.get(name) or "").strip()
    if not value:
        print(f"::error::{name} is not set — the channel upload cannot run", file=sys.stderr)
        sys.exit(1)
    return value


def int_env(name, default):
    raw = (os.environ.get(name) or "").strip()
    if not raw:
        return default
    try:
        return int(raw)
    except ValueError:
        print(f"::error::{name} must be an integer (got: '{raw}')", file=sys.stderr)
        sys.exit(1)


def collect_files(files_dir, limit_mb):
    """Artifacts to post, sorted for a stable order, plus the ones refused for size."""
    root = Path(files_dir)
    if not root.is_dir():
        print(f"::error::{files_dir} does not exist — nothing to post", file=sys.stderr)
        sys.exit(1)
    files, oversized = [], []
    limit = limit_mb * 1024 * 1024
    for path in sorted(root.iterdir()):
        if not path.is_file() or path.suffix.lower() not in ARTIFACT_SUFFIXES:
            continue
        if path.stat().st_size == 0:
            print(f"skipping empty file: {path.name}", file=sys.stderr)
            continue
        if path.stat().st_size > limit:
            oversized.append(path.name)
            continue
        files.append(path)
    if oversized:
        for name in oversized:
            print(
                f"::error::{name} is above the {limit_mb} MB per-file ceiling and was not posted",
                file=sys.stderr,
            )
    return files, oversized


def caption(path, build_tag, channel_label):
    version = naming.extract_version(path.name)
    arch = naming.extract_arch(path.name, version)
    app = naming.file_prefix(path.name).replace("-", " ")
    head = f"<b>{html.escape(app)}</b>"
    if version:
        head += f" · <code>v{html.escape(version)}</code>"
    meta = [html.escape(arch), html.escape(channel_label), f"build {html.escape(build_tag)}"]
    return f"{head}\n{' · '.join(meta)}"


def resolve_channel(raw):
    raw = raw.strip()
    if raw.startswith("@"):
        return raw
    try:
        return int(raw)
    except ValueError:
        print(f"::error::TG_CHANNEL_ID must be -100… or @name (got: '{raw}')", file=sys.stderr)
        sys.exit(1)


async def post(client, channel, topic, files, build_tag, channel_label, ledger, depth=None):
    from telethon.errors import FloodWaitError, RPCError
    from telethon.tl.types import DocumentAttributeFilename

    entity = await client.get_entity(channel)
    # A bot cannot read channel history (BotMethodInvalidError), so "already
    # posted" comes from the ledger, not from the channel itself.
    prefix = f"{build_tag}/"
    already = {key[len(prefix):] for key in ledger.entries if key.startswith(prefix)}
    if already:
        print(f"{len(already)} filename(s) already posted for build {build_tag}, "
              f"e.g. {sorted(already)[0]}")

    posted, skipped, failed = [], [], []
    for path in files:
        if path.name in already:
            skipped.append(path.name)
            print(f"already posted: {path.name}")
            continue
        attempt = 0
        while True:
            attempt += 1
            try:
                await client.send_file(
                    entity,
                    str(path),
                    caption=caption(path, build_tag, channel_label),
                    parse_mode="html",
                    force_document=True,
                    attributes=[DocumentAttributeFilename(path.name)],
                    supports_streaming=False,
                    reply_to=topic,
                )
                posted.append(path)
                ledger.add(f"{build_tag}/{path.name}", {"size": path.stat().st_size})
                if not ledger.flush():
                    print(f"warning: could not record {path.name} in the channel ledger",
                          file=sys.stderr)
                print(f"posted: {path.name} ({path.stat().st_size // 1024 // 1024} MB)")
                break
            except FloodWaitError as exc:
                if attempt > 2:
                    failed.append((path.name, f"flood wait {exc.seconds}s"))
                    break
                print(f"flood wait {exc.seconds}s before retrying {path.name}", file=sys.stderr)
                await asyncio.sleep(exc.seconds)
            except RPCError as exc:
                if attempt > 2:
                    failed.append((path.name, str(exc)))
                    break
                print(f"retry {attempt} for {path.name}: {exc}", file=sys.stderr)
                await asyncio.sleep(5 * attempt)

    summary = [f"<b>Build No. {html.escape(build_tag)}</b> · {html.escape(channel_label)}"]
    apps = {naming.file_prefix(p.name) for p in posted}
    summary.append(f"{len(posted)} file(s) posted, {len(apps)} app(s)")
    if skipped:
        summary.append(f"{len(skipped)} already in the channel")
    if failed:
        summary.append(f"<b>{len(failed)} failed</b>: " + ", ".join(html.escape(n) for n, _ in failed))
    try:
        await client.send_message(entity, "\n".join(summary), parse_mode="html", reply_to=topic)
    except RPCError as exc:
        print(f"warning: could not post the summary message: {exc}", file=sys.stderr)
    return posted, skipped, failed


async def main(dry_run):
    files_dir = os.environ.get("FILES_DIR") or "build"
    limit_mb = int_env("TG_UPLOAD_LIMIT_MB", 2000)
    build_tag = (os.environ.get("NEXT_VER_CODE") or "").strip()
    if not build_tag:
        print("::error::NEXT_VER_CODE is not set — captions would have no build number", file=sys.stderr)
        sys.exit(1)
    prerelease = (os.environ.get("IS_PRERELEASE") or "").strip().lower()
    if prerelease in ("", "true"):
        channel_label = "beta" if prerelease == "true" else "build"
    elif prerelease == "false":
        channel_label = "stable"
    else:
        print(f"::error::IS_PRERELEASE must be true, false or unset (got: '{prerelease}')", file=sys.stderr)
        sys.exit(1)

    files, oversized = collect_files(files_dir, limit_mb)
    print(f"{len(files)} artifact(s) in {files_dir} for build {build_tag} ({channel_label})")
    if not files and not oversized:
        print("nothing to post")
        return 0

    if dry_run:
        for path in files:
            print(f"--- would post {path.name}\n{caption(path, build_tag, channel_label)}")
        return 1 if oversized else 0

    token = require("TG_TOKEN")
    api_id = int_env("TG_API_ID", 0)
    if not api_id:
        print("::error::TG_API_ID is not set — MTProto needs the api_id from my.telegram.org", file=sys.stderr)
        return 1
    api_hash = require("TG_API_HASH")
    channel = resolve_channel(require("TG_CHANNEL_ID"))
    topic = int_env("TG_CHANNEL_TOPIC_ID", 0) or None

    from telethon import TelegramClient
    from telethon.sessions import MemorySession

    client = TelegramClient(
        MemorySession(),
        api_id,
        api_hash,
        device_model="noerrorforge-ci",
        system_version="GitHub Actions",
        app_version="1",
        # One-shot publishing: keep the run short instead of retrying for minutes
        # behind GitHub's own retry, which posts duplicates.
        connection_retries=3,
        retry_delay=3,
        timeout=60,
    )
    await client.start(bot_token=token)
    ledger = ledger_mod.Ledger.load()
    try:
        me = await client.get_me()
        print(f"signed in as @{me.username} (id {me.id})")
        _, _, failed = await post(client, channel, topic, files, build_tag, channel_label, ledger)
    finally:
        await client.disconnect()

    for name, reason in failed:
        print(f"::error::could not post {name}: {reason}", file=sys.stderr)
    return 1 if (failed or oversized) else 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main("--dry-run" in sys.argv[1:])))
