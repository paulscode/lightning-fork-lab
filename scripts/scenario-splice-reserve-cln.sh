#!/usr/bin/env bash
# The connection at which a splice's reserves take effect, between Lightning
# Fork (sp-lf) and the Core Lightning port (sp-cln), with one splice_locked
# lost in each direction, and payments at the reserve boundary.
#
# 1. Lightning Fork's splice_locked lost: Core Lightning completes the lock
#    from Lightning Fork's channel_reestablish. Its balance (100,000 sat)
#    sits between the opening reserve (10,000) and the splice's (160,000),
#    and it holds its own sends to the splice's reserve on that connection,
#    so it sends nothing Lightning Fork could refuse (Lightning Fork's
#    leniency toward a peer that does is in scenario-splice-reserve.sh).
#    Lightning Fork's payments must go through, with no error or warning.
# 2. Core Lightning's splice_locked lost: Lightning Fork completes the lock
#    from Core Lightning's channel_reestablish. Core Lightning, at 140,000,
#    holds its sends to the new reserve (310,000) until Lightning Fork's
#    payments take it past it; payments both ways, no error or warning.
#
# Both splices are 15,000,000 sat, which Lightning Fork locks at depth 6 (a
# small one locks sooner). The lost message: see lose_lock.
#
# Core Lightning v26.06.10-blake2b.2 aborts on its first start after the
# kill in case 1 (channel_scid_map_add, from depthcb_update_scid); that one
# crash is noted and the node started again. Any other fails the scenario.
#
#   LF_IMAGE=paulscode/lightning-fork:0.21.8-beta-blake2b.24.2 \
#     CLN_IMAGE=cln-blake2b-release:v9 bash scripts/scenario-splice-reserve-cln.sh
#
# (cln-blake2b-release:v9 is make cln-release CLN_RELEASE=v26.06.10-blake2b.2,
# retagged.)
set -euo pipefail
CLN_IMAGE=${CLN_IMAGE:-cln-blake2b-release:v9}
source "$(dirname "$0")/splice-lib.sh"

# has NODE SINCE PATTERN: whether NODE logged PATTERN since SINCE. grep -c
# reads the whole log, so docker logs is never cut off mid-write (a SIGPIPE
# under pipefail would read as "not found").
has() { [ "$(docker logs --since "$2" "$1" 2>&1 | grep -c -E -- "$3")" -gt 0 ]; }

FLAGS=(--protocol.splice-peer-input-confs=6)
lf_chan()  { lf listchannels | jq -r ".channels[0].$1"; }
cln_chan() { cln listpeerchannels | jq -r "[.channels[] | select(.state == \"CHANNELD_NORMAL\")][0].$1"; }
cln_synced2() { cln getinfo >/dev/null 2>&1 && cln_synced; }
lf_active() { docker exec sp-lf lncli --network=regtest --rpcserver=127.0.0.1:10009 listchannels | jq -e '.channels[0].active' >/dev/null; }
cln_normal() { [ "$(cln listpeerchannels | jq -r '.channels[0].state')" = CHANNELD_NORMAL ]; }
reconnect() {
	lf connect "$(cln getinfo | jq -r .id)@sp-cln:9735" >/dev/null 2>&1 || true
	wait_for "channel active" 90 lf_active
}
same_funding() { [ "$(cln_chan funding_txid)" = "$(lf_chan channel_point | cut -d: -f1)" ]; }

# cln_pays SATS LABEL: Core Lightning pays an invoice of Lightning Fork's.
cln_pays() {
	local inv
	inv=$(lf addinvoice --amt "$1" | jq -r .payment_request)
	[ "$(cln pay "$inv" 2>/dev/null | grep -c '"status": "complete"')" -gt 0 ] ||
		fail "Core Lightning could not pay $1 sat ($2)"
}
# lf_pays SATS LABEL: Lightning Fork pays an invoice of Core Lightning's.
lf_pays() {
	local inv
	inv=$(cln invoice "$(($1 * 1000))" "rc-$2-$RANDOM" x | jq -r .bolt11)
	[ "$(lf payinvoice --force --timeout 60s "$inv" 2>&1 | grep -c SUCCEEDED)" -gt 0 ] ||
		fail "Lightning Fork could not pay $1 sat ($2)"
}
# no_trouble SINCE: nothing refused or failed on either side.
# One warning is known and let through: Core Lightning's own channel_update
# for a scid not yet announced carries dont_forward, which Lightning Fork, as
# upstream lnd, doesn't know and replays to it in gossip; Core Lightning then
# warns "Do not set DONT_FORWARD on public channel_updates". Any other
# warning, either way, fails.
no_trouble() {
	! has sp-lf "$1" 'unable to handle upstream add|Sending Error|Sending Warning|force clos' ||
		fail "Lightning Fork refused an update or sent an error or warning"
	! has sp-cln "$1" 'Peer permanent failure|peer_(out|in) WIRE_ERROR|peer_in WIRE_WARNING' ||
		fail "Core Lightning failed the channel or exchanged an error"
	[ "$(docker logs --since "$1" sp-lf 2>&1 | grep 'Received Warning' | grep -c -v 'Do not set DONT_FORWARD on public channel_updates')" = 0 ] ||
		fail "Core Lightning sent Lightning Fork a warning"
	if has sp-lf "$1" 'Received Warning.*DONT_FORWARD'; then
		echo "  (Core Lightning warned about its own dont_forward channel_update, replayed by Lightning Fork's gossip: the known one)"
	fi
	cln_normal || fail "Core Lightning's channel is $(cln listpeerchannels | jq -r '.channels[0].state')"
}

# Who has sent its splice_locked, and who has completed the lock, since $1.
lf_sent()   { has sp-lf "$1" 'Sending SpliceLocked'; }
lf_done()   { has sp-lf "$1" 'locked at'; }
cln_sent()  { has sp-cln "$1" 'peer_out WIRE_SPLICE_LOCKED'; }
cln_done()  { cln_sent "$1" && has sp-cln "$1" 'peer_in WIRE_SPLICE_LOCKED'; }

# lose_lock LOSER OTHER: the splice locks with LOSER's splice_locked lost.
# LOSER is paused and the blocks for both sides' lock depth are mined at
# once; OTHER sends its splice_locked (Core Lightning looks at a splice's
# depth every 30 seconds, after polling for blocks every 30), which waits in
# LOSER's socket; OTHER is paused and LOSER resumed, reads it, locks and
# sends its own, which waits unread in OTHER's socket; OTHER is killed.
lose_lock() {
	local loser=$1 other=$2 since i
	since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	docker pause "sp-$loser" >/dev/null
	# Both lock by depth 6 (Lightning Fork's for a splice this size; the
	# port's is less): seven blocks at once, so neither side has to wait for
	# more, and LOSER is paused no longer than OTHER takes to send.
	mine_b2b 7
	if [ "$other" = lf ]; then wait_for "sp-lf synced" 60 lf_synced; fi
	wait_for "$other sends splice_locked" 150 "${other}_sent" "$since"
	sleep 1
	docker pause "sp-$other" >/dev/null
	docker unpause "sp-$loser" >/dev/null
	wait_for "$loser completes the lock" 150 "${loser}_done" "$since"
	sleep 2
	docker kill "sp-$other" >/dev/null
	if [ "$other" = cln ]; then
		! has sp-cln "$since" 'peer_in WIRE_SPLICE_LOCKED' ||
			fail "Core Lightning read Lightning Fork's splice_locked before it was killed"
	else
		! lf_done "$since" || fail "Lightning Fork completed the lock before it was killed"
	fi
}

step "splice-reserve-cln: fresh nodes, a channel with Core Lightning at 100,000 sat"
for n in sp-lf sp-cln; do docker rm -f $n >/dev/null 2>&1 || true; docker volume rm -f $n-data >/dev/null 2>&1 || true; done
start_lf sp-lf "${FLAGS[@]}"; start_cln; sleep 5
mine_b2b 1; wait_synced
ensure_b2b_funds 5
b2b -rpcwallet=lab sendtoaddress "$(lf newaddress p2wkh | jq -r .address)" 2 >/dev/null
b2b -rpcwallet=lab sendtoaddress "$(lf newaddress p2wkh | jq -r .address)" 1 >/dev/null
mine_b2b 6; wait_synced
lf connect "$(cln getinfo | jq -r .id)@sp-cln:9735" >/dev/null; sleep 2
lf openchannel --node_key "$(cln getinfo | jq -r .id)" --local_amt 1000000 --push_amt 100000 --sat_per_vbyte 2 >/dev/null
mine_b2b 6; wait_synced
wait_for "channel open" 90 cln_normal
wait_for "channel active" 90 lf_active
echo "  lightningd $(docker exec sp-cln lightningd --version), lnd $(docker exec sp-lf lnd --version | awk '{print $3}')"
pass "channel of 1,000,000 sat, Core Lightning holds 100,000"

# --- 1. Lightning Fork's splice_locked lost -------------------------------
step "splice-reserve-cln 1: Lightning Fork adds 15,000,000 (new reserve 160,000)"
docker exec -d sp-lf sh -c "lncli --network=regtest --rpcserver=127.0.0.1:10009 splice in --chan_point $(lf_chan channel_point) --amt 15000000 --sat_per_vbyte 2 > /tmp/s1.log 2>&1"
wait_for "splice broadcast" 60 sh -c "docker exec sp-lf grep -q '\"broadcast\"' /tmp/s1.log"
pass "broadcast"

step "splice-reserve-cln 1: the lock, Lightning Fork's splice_locked lost"
lose_lock lf cln
pass "Lightning Fork locked; Core Lightning sent its splice_locked and never got Lightning Fork's"

step "splice-reserve-cln 1: reconnecting, Core Lightning completes the lock at the reestablish"
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
docker start sp-cln >/dev/null
# v26.06.10-blake2b.2 aborts on this start, replaying the block that
# confirmed the splice (channel_scid_map_add, from depthcb_update_scid); the
# next start goes on. That crash alone is noted and the node started again.
sleep 20
if [ "$(docker inspect -f '{{.State.Running}}' sp-cln)" != true ]; then
	has sp-cln "$since" 'FATAL SIGNAL' && has sp-cln "$since" 'channel_scid_map_add' &&
		has sp-cln "$since" 'depthcb_update_scid' ||
		fail "Core Lightning exited ($(docker inspect -f '{{.State.ExitCode}}' sp-cln)) on its first start after the kill, not with the known abort"
	echo "  NOTE: Core Lightning aborted on its first start after the kill (channel_scid_map_add, the known crash); starting it again"
	docker start sp-cln >/dev/null
fi
wait_for "Core Lightning back" 120 cln_synced2
reconnect
wait_for "both on the splice's funding" 90 same_funding
docker logs --since "$since" sp-lf 2>&1 | grep 'splice reserves now' | head -1 || true
pass "both on the splice's funding"

step "splice-reserve-cln 1: Core Lightning holds its own sends to the splice's reserve; Lightning Fork pays"
# The port holds its own updates to the new reserve from the connection
# where it completes the lock (its floor), so its 100,000 can't be sent
# under the opening reserve; nothing reaches Lightning Fork to refuse.
# Lightning Fork's leniency toward such sends is covered by
# scenario-splice-reserve.sh (Lightning Fork against Lightning Fork).
[ "$(cln_chan our_reserve_msat)" = 160000000 ] || fail "Core Lightning's own reserve is $(cln_chan our_reserve_msat)"
[ "$(cln_chan spendable_msat)" = 0 ] || fail "Core Lightning can spend $(cln_chan spendable_msat) under the splice's reserve"
lf_pays 20000 "1a"
lf_pays 20000 "1b"
no_trouble "$since"
pass "Core Lightning held at the splice's reserve; Lightning Fork paid twice; no update refused, no error either way"

# --- 2. Core Lightning's splice_locked lost --------------------------------
step "splice-reserve-cln 2: Lightning Fork adds 15,000,000 more (new reserve 310,000)"
docker exec -d sp-lf sh -c "lncli --network=regtest --rpcserver=127.0.0.1:10009 splice in --chan_point $(lf_chan channel_point) --amt 15000000 --sat_per_vbyte 2 > /tmp/s2.log 2>&1"
wait_for "splice broadcast" 60 sh -c "docker exec sp-lf grep -q '\"broadcast\"' /tmp/s2.log"
pass "broadcast"

step "splice-reserve-cln 2: the lock, Core Lightning's splice_locked lost"
lose_lock cln lf
pass "Core Lightning locked; Lightning Fork sent its splice_locked and never got Core Lightning's"

step "splice-reserve-cln 2: reconnecting, Lightning Fork completes the lock at the reestablish"
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
docker start sp-lf >/dev/null
wait_for "Lightning Fork synced" 120 lf_synced
reconnect
wait_for "Lightning Fork completes at the reestablish" 90 lf_done "$since"
wait_for "both on the splice's funding" 90 same_funding
pass "both on the splice's funding"

step "splice-reserve-cln 2: payments both ways"
[ "$(cln_chan our_reserve_msat)" = 310000000 ] || fail "Core Lightning's own reserve is $(cln_chan our_reserve_msat)"
[ "$(cln_chan spendable_msat)" = 0 ] || fail "Core Lightning can spend $(cln_chan spendable_msat) under the splice's reserve"
# Core Lightning holds 140,000, under the splice's 310,000: Lightning
# Fork's payments take it past it before it pays back.
lf_pays 20000 "2a"
lf_pays 200000 "2b"
cln_pays 5000 "2"
no_trouble "$since"
[ "$(lf pendingchannels | jq '.waiting_close_channels | length')" = 0 ] || fail "a close is pending"
pass "every payment through, no update refused, no error either way"

echo
echo "splice-reserve-cln scenario: all steps passed"
