#!/bin/bash
set -euo pipefail

# Where this run's built files land.
#
# PUBLISH_APKS_TO unset (or `release`) is the upstream behaviour: numbered and
# archive GitHub Releases carry the files, and the changelog/website/module
# manifest chain describes them. `telegram` posts every artifact to the private
# channel instead and skips that chain — with no public asset there is nothing
# for it to describe, and merge_archive_branch.sh would refuse to publish an
# archive manifest with no live file behind it.
#
# An unrecognised value fails rather than falling back to a default nobody named
# (docs/decisions/0001-release-metadata-ownership.md).
raw="${PUBLISH_APKS_TO:-release}"
case "$raw" in
	release | telegram) ;;
	*)
		echo "::error::PUBLISH_APKS_TO must be release or telegram (got: '$raw')" >&2
		exit 1
		;;
esac

echo "mode=$raw"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
	echo "mode=$raw" >>"$GITHUB_OUTPUT"
fi
