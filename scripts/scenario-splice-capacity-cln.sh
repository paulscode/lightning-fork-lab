#!/usr/bin/env bash
# A splice-in toward the Core Lightning port, whose in-flight cap is above
# the channel's capacity (Kilombino, lightning-blake2b/bolts#20, 2026-12-08).
# Lightning Fork's channel_update max_htlc starts at the channel's capacity,
# the lower of the two. A splice-in raises the capacity, but the peer's cap
# never rises, so nothing raised max_htlc: after a splice from 1,000,000 to
# 2,000,000 sat, a payment of 1,500,000 in one HTLC found no route.
#
# sp-lf opens a public 1,000,000 sat channel to sp-cln and splices in
# 1,000,000. After the lock and two reconnections, sp-lf's max_htlc is
# 2,000,000 sat and it pays sp-cln 1,500,000 in one HTLC.
#
# EXPECT=old with a release before the fix (0.21.8-beta-blake2b.24.6):
# max_htlc stays at 1,000,000 sat and the payment fails at sp-lf.
#
# Also reported: whether sp-cln refused an announcement_signatures of
# sp-lf's (privkeyio/lightning#117), which this doesn't fail on.
#
#   LF_IMAGE=lightning-fork:capfix CLN_IMAGE=cln-blake2b:lab \
#     bash scripts/scenario-splice-capacity-cln.sh
#   LF_IMAGE=paulscode/lightning-fork:0.21.8-beta-blake2b.24.6 EXPECT=old \
#     CLN_IMAGE=cln-blake2b:lab bash scripts/scenario-splice-capacity-cln.sh
set -euo pipefail
source "$(dirname "$0")/splice-lib.sh"

EXPECT=${EXPECT:-new}
c1() { lf listchannels | jq -r ".channels[0].$1"; }
active() {
	wait_for "channel active" 90 sh -c "docker exec sp-lf lncli --network=regtest --rpcserver=127.0.0.1:10009 listchannels | jq -e '.channels[0].active' >/dev/null"
}
reconnect() {
	lf disconnect "$cid" >/dev/null 2>&1 || true
	sleep 2
	lf connect "$cid@sp-cln:9735" >/dev/null 2>&1 || true
	active
}
# our_max_htlc: sp-lf's channel_update max_htlc for the channel, in msat.
our_max_htlc() {
	lf getchaninfo --chan_point "$(c1 channel_point)" 2>/dev/null | jq -r --arg me "$p1" \
		'if .node1_pub == $me then .node1_policy.max_htlc_msat else .node2_policy.max_htlc_msat end' 2>/dev/null || true
}
# pay SATS: sp-lf pays a Core Lightning invoice in one HTLC; prints the status.
pay() {
	local inv
	inv=$(cln invoice "${1}000" "cap-$1-$RANDOM" x | jq -r .bolt11)
	lf payinvoice --force --max_parts 1 --timeout 60s --json "$inv" 2>&1 |
		sed '/^\[lncli\]/d' | jq -r '.status // empty' 2>/dev/null | tail -1 || true
}

step "capacity: a public channel of 1,000,000 sat to Core Lightning"
run_since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
for n in sp-lf sp-cln; do docker rm -f $n >/dev/null 2>&1 || true; docker volume rm -f $n-data >/dev/null 2>&1 || true; done
start_lf; start_cln; sleep 5
mine_b2b 1; wait_synced
ensure_b2b_funds 5
b2b -rpcwallet=lab sendtoaddress "$(lf newaddress p2wkh | jq -r .address)" 2 >/dev/null
b2b -rpcwallet=lab sendtoaddress "$(lf newaddress p2wkh | jq -r .address)" 1 >/dev/null
mine_b2b 6; wait_synced
p1=$(lf getinfo | jq -r .identity_pubkey)
cid=$(cln getinfo | jq -r .id)
lf connect "$cid@sp-cln:9735" >/dev/null; sleep 2
lf openchannel --node_key "$cid" --local_amt 1000000 --sat_per_vbyte 2 >/dev/null
mine_b2b 6; wait_synced; active
for _ in $(seq 60); do [ -n "$(our_max_htlc)" ] && break; sleep 1; done
before=$(our_max_htlc)
echo "  max_htlc at opening: $before msat"
[ "$before" = 1000000000 ] || fail "expected max_htlc at the capacity, 1,000,000,000 msat, got $before"
pass "max_htlc is the capacity: Core Lightning's cap is above it"

step "capacity: sp-lf splices in 1,000,000"
docker exec -d sp-lf sh -c "lncli --network=regtest --rpcserver=127.0.0.1:10009 splice in --chan_point $(c1 channel_point) --amt 1000000 --sat_per_vbyte 2 > /tmp/s.log 2>&1"
wait_for "splice broadcast" 60 sh -c "docker exec sp-lf grep -q '\"broadcast\"' /tmp/s.log"
mine_b2b 6; wait_synced
wait_for "sp-lf locked" 120 sh -c "[ \"\$(docker exec sp-lf lncli --network=regtest --rpcserver=127.0.0.1:10009 listchannels | jq -r '.channels[0].capacity')\" = 2000000 ]"
pass "locked at 2,000,000"

step "capacity: two reconnections"
reconnect
reconnect
after=""
for _ in $(seq 60); do
	after=$(our_max_htlc)
	[ "$EXPECT" = new ] && [ "$after" = 2000000000 ] && break
	sleep 1
done
echo "  max_htlc now: $after msat"
st=$(pay 1500000)
echo "  1,500,000 in one HTLC: ${st:-no status}"
if [ "$EXPECT" = new ]; then
	[ "$after" = 2000000000 ] || fail "max_htlc $after, not raised to the capacity of 2,000,000,000 msat"
	[ "$st" = SUCCEEDED ] || fail "sp-lf could not pay 1,500,000 after the splice-in"
	pass "max_htlc followed the capacity; paid 1,500,000 in one HTLC"
else
	[ "$after" = 1000000000 ] || fail "max_htlc changed: $after"
	[ "$st" = SUCCEEDED ] && fail "paid above the old capacity with the old release"
	pass "max_htlc stays at the old capacity and the payment fails"
fi

step "capacity: what the peer refused"
n=$(docker logs --since "$run_since" sp-cln 2>&1 | grep -c 'Bad gossip announcement_signatures' || true)
echo "  announcement_signatures refused by sp-cln: $n"
docker logs --since "$run_since" sp-cln 2>&1 | grep 'Bad gossip announcement_signatures' | head -3 | cut -c1-220 || true
docker logs --since "$run_since" sp-lf 2>&1 | grep -E 'ForceClose|force clos' && fail "sp-lf force closed"
active
pass "the channel up"

echo
echo "splice-capacity-cln scenario ($EXPECT): all steps passed"
