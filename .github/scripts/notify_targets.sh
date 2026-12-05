#!/bin/bash
# notify_targets.sh — the single owner of "may this Telegram send run?". Sourced,
# never executed: every send site (build release notes, CI patch/app report,
# build-failure report, queued issue/PR batch, workflow_call failure alert) asks
# the same question and refuses the same way.
#
# Why it exists: the chat handles and topic IDs used to be spelled out at each
# send site with an inline default — a handle and a topic number written into the
# script. A variable that was missing or misspelled therefore failed nothing: the
# send went to the hardcoded chat, which is the wrong chat after a group rename.
# The targets now come from repository variables only, and an unset one is a
# configuration error: report it and send nothing rather than guess.
#
# A topic ID is required for a forum chat, not optional: the notification group is
# a forum, and Telegram routes a message without message_thread_id into the General
# topic. That looks like a successful delivery, so a missing thread ID must not be
# treated as "no thread". A private chat (a DM with one user) is the exception the
# rule needs: it has no topics, Telegram rejects message_thread_id there, and the
# one thread it does have is the conversation itself. Telegram gives a private chat
# a positive integer id and a group or channel a negative one, so the id decides
# which rule applies — not a separate "mode" variable that could contradict it.
#
# Placement rule for callers: run this AFTER the TG_TOKEN guard (a fork with no
# token skips quietly) and AFTER the script's own "nothing to send" early exit
# (a clean build must not fail a notify step over config nobody needed). On
# failure the step exits non-zero and no message is sent — the step goes red, the
# build/publish result is unchanged (notify steps are fail-soft).

# tg_require_targets NAME=VALUE [NAME=VALUE ...]
# Lists every NAME whose VALUE is empty in one ::error:: annotation and returns
# 1 so the caller can exit; returns 0 when all are set.
tg_require_targets() {
	local missing="" pair name value
	for pair in "$@"; do
		name=${pair%%=*}
		value=${pair#*=}
		[ -n "$value" ] || missing="${missing:+${missing}, }${name}"
	done
	if [ -n "$missing" ]; then
		echo "::error::Telegram target not configured: ${missing} unset. Set it under Settings -> Secrets and variables -> Actions -> Variables; nothing was sent." >&2
		return 1
	fi
	return 0
}

# tg_is_private_chat CHAT_ID
# True for a private chat: a positive integer id, which is what Telegram gives the
# DM between a bot and one user. A group, supergroup or channel id is negative, and
# an @handle is not numeric at all, so both fall through to the forum rule.
tg_is_private_chat() {
	case ${1:-} in
	'' | *[!0-9]*) return 1 ;;
	esac
	[ "$1" -gt 0 ]
}

# tg_set_thread_args CHAT_ID THREAD VALUE_NAME
# Fills the global array TG_CURL_THREAD with the message_thread_id pair a send must
# append, or with nothing when CHAT_ID is a private chat (the DM needs no topic and
# Telegram rejects the field there). Returns 1 — with an ::error:: naming the
# variable — when a forum chat has no thread: a threadless message there lands in
# General and looks delivered, which is the misconfiguration this module exists to
# stop. An empty VALUE_NAME means the chat is not a topic chat at all (the broadcast
# channel mirror): nothing is required and nothing is sent.
tg_set_thread_args() {
	local chat=${1:-} thread=${2:-} name=${3:-}
	TG_CURL_THREAD=()
	if [ -z "$chat" ]; then
		echo "::error::Telegram target not configured: the chat id is unset; nothing was sent." >&2
		return 1
	fi
	if tg_is_private_chat "$chat"; then
		if [ -n "$thread" ]; then
			echo "::warning::${name:-the topic id} (${thread}) is ignored: chat ${chat} is a private chat, which has no topics." >&2
		fi
		return 0
	fi
	if [ -z "$name" ]; then
		return 0
	fi
	if [ -z "$thread" ]; then
		echo "::error::Telegram target not configured: ${name} unset for chat ${chat}. A forum chat needs a topic id — without one Telegram posts to General and it looks delivered. Set it under Settings -> Secrets and variables -> Actions -> Variables; nothing was sent." >&2
		return 1
	fi
	TG_CURL_THREAD=(--data-urlencode "message_thread_id=${thread}")
	return 0
}
