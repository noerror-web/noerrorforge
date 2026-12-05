#!/usr/bin/env bash
# Regression tests for .github/scripts/notify_targets.sh — the one module that decides
# whether a Telegram send runs, and with which message_thread_id.
#
# The rule under test: a forum chat needs its topic id (a threadless message lands in
# General and looks delivered), while a private chat — a DM between the bot and one user
# — has no topics at all and Telegram rejects message_thread_id there. Telegram gives a
# private chat a positive integer id and a group or channel a negative one, so the id
# decides which rule applies. The end-to-end cases run the real release notifier
# (build_notify_telegram.sh) against a stubbed curl and read the arguments that would
# have been sent, so a change that starts posting to the wrong chat, or drops the topic
# in a forum, fails here instead of in the next build.
#
# Offline by construction: the stub records argv, no network, no token.
set -u
export LC_ALL=C
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "ok: $*"; }

mkdir -p "$t/bin" "$t/work"
cat > "$t/bin/curl" << 'STUB'
#!/usr/bin/env bash
out=${TG_ARGS_OUT:?}
for a in "$@"; do printf '%s\n' "$a" >> "$out"; done
printf -- '----CALL----\n' >> "$out"
exit 0
STUB
chmod +x "$t/bin/curl"

# shellcheck source=../scripts/notify_targets.sh
source "$ROOT/.github/scripts/notify_targets.sh"

# --- the chat-type rule ----------------------------------------------------------

tg_is_private_chat "777000111" || fail "a positive id is not a private chat"
tg_is_private_chat "-1001234567890" && fail "a supergroup id was taken for a private chat"
tg_is_private_chat "@somechannel" && fail "an @handle was taken for a private chat"
tg_is_private_chat "" && fail "an empty chat id was taken for a private chat"
ok "chat id decides private vs forum"

args_now() { printf '%s' "${TG_CURL_THREAD[*]-}"; }

thread_case() { # label chat thread name want_rc want_args
	local label=$1 chat=$2 thread=$3 name=$4 want_rc=$5 want_args=$6 rc=0 out
	TG_CURL_THREAD=(stale)
	# No $( ) here: command substitution would run the function in a subshell and the
	# array it fills would never reach the caller that reads it.
	tg_set_thread_args "$chat" "$thread" "$name" > "$t/out" 2>&1 || rc=$?
	out=$(cat "$t/out")
	[ "$rc" = "$want_rc" ] || fail "$label: rc=$rc want $want_rc ($out)"
	[ "$(args_now)" = "$want_args" ] || fail "$label: args '$(args_now)' want '$want_args'"
	ok "$label"
}

thread_case "forum chat keeps its topic" "-1001234567890" "42" "TG_THREAD_CI" 0 \
	"--data-urlencode message_thread_id=42"
thread_case "forum chat without a topic refuses" "-1001234567890" "" "TG_THREAD_CI" 1 ""
thread_case "private chat sends no topic" "777000111" "" "TG_THREAD_CI" 0 ""
thread_case "private chat drops a stray topic" "777000111" "42" "TG_THREAD_CI" 0 ""
thread_case "channel mirror needs no topic" "-1009999999999" "" "" 0 ""
thread_case "unset chat refuses" "" "" "TG_THREAD_CI" 1 ""

out=$(tg_set_thread_args "-1001234567890" "" "TG_THREAD_NOTIFY" 2>&1) || true
case "$out" in
*TG_THREAD_NOTIFY*) ok "the refusal names the variable an operator must set" ;;
*) fail "refusal does not name TG_THREAD_NOTIFY: $out" ;;
esac
out=$(tg_set_thread_args "777000111" "42" "TG_THREAD_CI" 2>&1) || true
case "$out" in
*private*) ok "a topic configured for a DM is reported, not silently sent" ;;
*) fail "no warning for a DM topic: $out" ;;
esac

# tg_require_targets lists every missing name in one annotation, and passes when set.
if out=$(tg_require_targets "TG_CHAT_ID=-100" 2>&1); then ok "a set chat passes"; else fail "a set chat failed: $out"; fi
if out=$(tg_require_targets "TG_CHAT_ID=" "TG_CHAT_ID_BROADCAST=" 2>&1); then
	fail "two empty targets passed"
fi
case "$out" in
*"TG_CHAT_ID, TG_CHAT_ID_BROADCAST"*) ok "both unset names are listed" ;;
*) fail "missing names not listed: $out" ;;
esac

# --- end to end through the release notifier -------------------------------------

printf '### YouTube\n* **youtube-rv** [arm64](https://example.invalid/yt.apk)\n' > "$t/work/build.md"

run_notify() { # label, then NAME=VALUE pairs; prints rc, leaves argv in $t/args
	local label=$1
	shift
	: > "$t/args"
	rc=0
	(
		cd "$t/work" || exit 1
		env -u TG_THREAD_ID -u TG_CHAT_ID_BROADCAST -u DISCORD_WEBHOOK_BUILDER_LOG \
			TG_ARGS_OUT="$t/args" PATH="$t/bin:$PATH" TG_TOKEN=dummy NEXT_VER_CODE=260007 \
			"$@" bash "$ROOT/.github/scripts/build_notify_telegram.sh"
	) > "$t/stdout" 2>&1 || rc=$?
}

calls() { grep -c -- '^----CALL----$' "$t/args" || true; }

# The user's scenario: one chat, a DM, no topic configured anywhere.
run_notify dm TG_CHAT_ID=777000111
[ "$rc" = 0 ] || fail "DM run failed rc=$rc: $(cat "$t/stdout")"
[ "$(calls)" = 1 ] || fail "DM run made $(calls) sends, want 1"
grep -qx -- 'chat_id=777000111' "$t/args" || fail "DM send did not go to the DM chat"
if grep -q -- 'message_thread_id' "$t/args"; then fail "DM send carried message_thread_id"; fi
grep -q -- 'https://example.invalid/yt.apk' "$t/args" || fail "DM send lost the download link"
ok "DM: one send, no topic, download link intact"

# A forum chat still refuses without its topic, and sends nothing.
run_notify forum-no-topic TG_CHAT_ID=-1001234567890
[ "$rc" != 0 ] || fail "forum run without a topic succeeded"
[ "$(calls)" = 0 ] || fail "forum run without a topic sent $(calls) messages"
ok "forum without a topic: red step, nothing sent"

# A forum chat with its topic keeps it, byte for byte.
run_notify forum-topic TG_CHAT_ID=-1001234567890 TG_THREAD_ID=42
[ "$rc" = 0 ] || fail "forum run with a topic failed rc=$rc: $(cat "$t/stdout")"
grep -qx -- 'message_thread_id=42' "$t/args" || fail "forum send lost its topic"
ok "forum with a topic: topic preserved"

# The broadcast channel stays an optional mirror: unset means no second call.
run_notify mirror TG_CHAT_ID=777000111 TG_CHAT_ID_BROADCAST=-1009999999999
[ "$rc" = 0 ] || fail "broadcast run failed rc=$rc: $(cat "$t/stdout")"
[ "$(calls)" = 2 ] || fail "broadcast run made $(calls) sends, want 2"
grep -qx -- 'chat_id=-1009999999999' "$t/args" || fail "broadcast mirror did not go to the channel"
if grep -q -- 'message_thread_id' "$t/args"; then fail "the channel mirror carried a topic"; fi
ok "broadcast mirror: one extra call, no topic"

echo "ALL OK"
