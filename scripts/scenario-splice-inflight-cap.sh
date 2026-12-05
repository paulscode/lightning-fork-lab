#!/usr/bin/env bash
# A splice raising max_htlc_value_in_flight_msat (lightning-blake2b/bolts#20),
# between two Lightning Fork nodes. Kilombino's reproduction: a channel of
# 1,000,000 sat caps each side's HTLCs in flight at 990,000 (99%); spliced to
# 2,000,000 it kept that cap, so a payment of 1,200,000 failed however large
# the balance.
#
# sp-lf opens 1,000,000 and splices in 1,000,000. After the lock:
# - the first connection applies the new caps (1,980,000), but sp-lf's own
#   HTLCs keep the earlier cap on it (the sending floor);
# - from the next connection sp-lf pays 1,200,000 to sp-lf2 in one HTLC, and
#   its channel_update's max_htlc rises from 990,000 to 1,980,000 sat.
#
# EXPECT=old with LF2_IMAGE a release that records the caps but doesn't apply
# them (0.21.8-beta-blake2b.24.4): sp-lf2 doesn't set splice-inflight-cap, so
# sp-lf keeps to the opening cap and the 1,200,000 payment fails at sp-lf,
# before anything is sent; nothing is refused at sp-lf2 and the channel stays
# up.
#
#   LF_IMAGE=lightning-fork:cap bash scripts/scenario-splice-inflight-cap.sh
#   LF_IMAGE=lightning-fork:cap EXPECT=old \
#     LF2_IMAGE=paulscode/lightning-fork:0.21.8-beta-blake2b.24.4 \
#     bash scripts/scenario-splice-inflight-cap.sh
set -euo pipefail
source "$(dirname "$0")/splice-lib.sh"

# Both lock at depth 6: sp-lf2 would otherwise hold a splice that adds the
# peer's coins deeper.
FLAGS=(--protocol.splice-peer-input-confs=6)
LF2_IMAGE=${LF2_IMAGE:-$LF_IMAGE}
EXPECT=${EXPECT:-new}
l2() { docker exec sp-lf2 lncli --network=regtest --rpcserver=127.0.0.1:10009 "$@"; }
c1() { lf listchannels | jq -r ".channels[0].$1"; }
synced2() { [ "$(l2 getinfo 2>/dev/null | jq -r .synced_to_chain)" = true ]; }
both_synced() { wait_for "sp-lf synced" 120 lf_synced; wait_for "sp-lf2 synced" 120 synced2; }
active() {
	wait_for "channel active" 90 sh -c "docker exec sp-lf lncli --network=regtest --rpcserver=127.0.0.1:10009 listchannels | jq -e '.channels[0].active' >/dev/null && docker exec sp-lf2 lncli --network=regtest --rpcserver=127.0.0.1:10009 listchannels | jq -e '.channels[0].active' >/dev/null"
}
reconnect() {
	lf disconnect "$p2" >/dev/null 2>&1 || true
	sleep 2
	lf connect "$p2@sp-lf2:9735" >/dev/null 2>&1 || true
	active
}
# keysend SATS: sp-lf pays sp-lf2 in one HTLC; prints the result's status.
keysend() {
	lf sendpayment --dest "$p2" --amt "$1" --keysend --max_parts 1 \
		--timeout 60s --json 2>&1 | sed '/^\[lncli\]/d' |
		jq -r '.status // empty' 2>/dev/null | tail -1 || true
}
# our_max_htlc: sp-lf's channel_update max_htlc for the channel, in msat.
our_max_htlc() {
	lf getchaninfo --chan_point "$(c1 channel_point)" 2>/dev/null | jq -r --arg me "$p1" \
		'if .node1_pub == $me then .node1_policy.max_htlc_msat else .node2_policy.max_htlc_msat end' 2>/dev/null || true
}

step "inflight-cap: a channel of 1,000,000 sat"
run_since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
for n in sp-lf sp-lf2; do docker rm -f $n >/dev/null 2>&1 || true; docker volume rm -f $n-data >/dev/null 2>&1 || true; done
start_lf sp-lf "${FLAGS[@]}"; LF_IMAGE=$LF2_IMAGE start_lf sp-lf2 "${FLAGS[@]}"; sleep 5
mine_b2b 1; both_synced
ensure_b2b_funds 5
b2b -rpcwallet=lab sendtoaddress "$(lf newaddress p2wkh | jq -r .address)" 2 >/dev/null
mine_b2b 6; both_synced
p1=$(lf getinfo | jq -r .identity_pubkey)
p2=$(l2 getinfo | jq -r .identity_pubkey)
lf connect "$p2@sp-lf2:9735" >/dev/null; sleep 2
if [ "$EXPECT" = new ]; then
	lf listpeers | jq -e '.peers[0].features | to_entries[] | select(.value.name == "splice-inflight-cap")' >/dev/null ||
		fail "sp-lf2 doesn't advertise splice-inflight-cap"
fi
lf openchannel --node_key "$p2" --local_amt 1000000 --sat_per_vbyte 2 >/dev/null
mine_b2b 6; both_synced; active
for _ in $(seq 60); do [ -n "$(our_max_htlc)" ] && break; sleep 1; done
before=$(our_max_htlc)
echo "  max_htlc at opening: $before msat"
[ "$before" = 990000000 ] || fail "expected a max_htlc of 990,000,000 msat at opening, got $before"
pass "channel of 1,000,000 sat, max_htlc 990,000 sat"

step "inflight-cap: sp-lf splices in 1,000,000"
docker exec -d sp-lf sh -c "lncli --network=regtest --rpcserver=127.0.0.1:10009 splice in --chan_point $(c1 channel_point) --amt 1000000 --sat_per_vbyte 2 > /tmp/s.log 2>&1"
wait_for "splice broadcast" 60 sh -c "docker exec sp-lf grep -q '\"broadcast\"' /tmp/s.log"
mine_b2b 6; both_synced
wait_for "sp-lf locked" 90 sh -c "docker logs sp-lf 2>&1 | grep -q 'locked at'"
wait_for "sp-lf2 locked" 90 sh -c "docker logs sp-lf2 2>&1 | grep -q 'locked at'"
[ "$(c1 capacity)" = 2000000 ] || fail "capacity $(c1 capacity), not 2,000,000"
pass "locked at 2,000,000"

step "inflight-cap: the first connection after the lock"
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
reconnect
if [ "$EXPECT" = new ]; then
	wait_for "the caps applied with a floor" 30 sh -c "docker logs --since $since sp-lf 2>&1 | grep -q 'our HTLCs keep the earlier one on this connection'"
fi
st=$(keysend 1200000)
echo "  1,200,000 on this connection: ${st:-no status}"
[ "$st" = FAILED ] || fail "expected the 1,200,000 payment to fail on the connection the cap rose at, got '${st:-no status}'"
pass "sp-lf's HTLCs keep the earlier cap on this connection"

step "inflight-cap: the next connection"
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
reconnect
st=$(keysend 1200000)
echo "  1,200,000: ${st:-no status}"
if [ "$EXPECT" = new ]; then
	[ "$st" = SUCCEEDED ] || fail "sp-lf could not pay 1,200,000 after the splice"
	for _ in $(seq 60); do [ "$(our_max_htlc)" = 1980000000 ] && break; sleep 1; done
	[ "$(our_max_htlc)" = 1980000000 ] || fail "max_htlc $(our_max_htlc), not raised to 1,980,000,000 msat"
	pass "paid 1,200,000 in one HTLC; max_htlc now 1,980,000 sat"
else
	[ "$st" = SUCCEEDED ] && fail "sp-lf paid above the opening cap to a peer that doesn't apply the caps"
	[ "$(our_max_htlc)" = 990000000 ] || fail "max_htlc changed for a peer that doesn't apply the caps"
	pass "sp-lf keeps the opening cap with a peer that doesn't apply the caps"
fi

for n in sp-lf sp-lf2; do
	docker logs --since "$run_since" $n 2>&1 | grep -E 'unable to handle upstream add|Sending Error|ForceClose|force clos' &&
		fail "$n refused an update"
done
lf listchannels | jq -e '.channels[0].active' >/dev/null || fail "channel inactive"
pass "nothing refused, the channel up"

echo
echo "splice-inflight-cap scenario ($EXPECT): all steps passed"
