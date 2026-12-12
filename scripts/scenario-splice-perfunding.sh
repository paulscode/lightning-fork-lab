#!/usr/bin/env bash
# Per-funding reserves prototype (lightning-blake2b/bolts#15, chrisguida's
# question of 2026-12-08), between two Lightning Fork nodes.
#
# sp-lf opens 1,000,000 sat to sp-lf2 and splices out 600,000. The opening's
# reserve is 10,000 sat; the splice's, 1% of about 400,000, is about 4,000.
# Right after the lock, with no reconnection, sp-lf pays sp-lf2 down to about
# 7,000 sat: between the two reserves, with room for the fee buffer.
#
# EXPECT=old (the release rule, reserves switching at the channel_reestablish
# exchange): the payment fails at sp-lf, which still keeps the old reserve.
# EXPECT=new (each funding's commitments held to its own reserve): it
# succeeds, and nothing is refused at sp-lf2.
#
#   LF_IMAGE=lightning-fork:perfunding bash scripts/scenario-splice-perfunding.sh
#   LF_IMAGE=lightning-fork:capfix2 EXPECT=old bash scripts/scenario-splice-perfunding.sh
#
# CASE=splicein, the cost side: sp-lf opens 1,000,000 sat pushing 300,000 to
# sp-lf2 and splices in 1,000,000, left unconfirmed. While it is pending,
# sp-lf2 pays sp-lf down to about 15,000 sat: between the opening's reserve
# (10,000) and the splice's (20,000). The release rule checks the pending
# splice's commitment against the current reserve and lets it through
# (EXPECT=old); per-funding reserves hold it to the splice's and refuse it at
# sp-lf2 (EXPECT=new).
set -euo pipefail
source "$(dirname "$0")/splice-lib.sh"

FLAGS=(--protocol.splice-peer-input-confs=6)
EXPECT=${EXPECT:-new}
l2() { docker exec sp-lf2 lncli --network=regtest --rpcserver=127.0.0.1:10009 "$@"; }
c1() { lf listchannels | jq -r ".channels[0].$1"; }
synced2() { [ "$(l2 getinfo 2>/dev/null | jq -r .synced_to_chain)" = true ]; }
both_synced() { wait_for "sp-lf synced" 120 lf_synced; wait_for "sp-lf2 synced" 120 synced2; }
active() {
	wait_for "channel active" 90 sh -c "docker exec sp-lf lncli --network=regtest --rpcserver=127.0.0.1:10009 listchannels | jq -e '.channels[0].active' >/dev/null && docker exec sp-lf2 lncli --network=regtest --rpcserver=127.0.0.1:10009 listchannels | jq -e '.channels[0].active' >/dev/null"
}
keysend() {
	lf sendpayment --dest "$p2" --amt "$1" --keysend --max_parts 1 \
		--timeout 60s --json 2>&1 | sed '/^\[lncli\]/d' |
		jq -r '.status // empty' 2>/dev/null | tail -1 || true
}

step "per-funding: a channel of 1,000,000 sat"
run_since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
for n in sp-lf sp-lf2; do docker rm -f $n >/dev/null 2>&1 || true; docker volume rm -f $n-data >/dev/null 2>&1 || true; done
start_lf sp-lf "${FLAGS[@]}"; start_lf sp-lf2 "${FLAGS[@]}"; sleep 5
mine_b2b 1; both_synced
ensure_b2b_funds 5
b2b -rpcwallet=lab sendtoaddress "$(lf newaddress p2wkh | jq -r .address)" 2 >/dev/null
mine_b2b 6; both_synced
p2=$(l2 getinfo | jq -r .identity_pubkey)
lf connect "$p2@sp-lf2:9735" >/dev/null; sleep 2
push=0; [ "${CASE:-spliceout}" = splicein ] && push=300000
lf openchannel --node_key "$p2" --local_amt 1000000 --push_amt "$push" --sat_per_vbyte 2 >/dev/null
mine_b2b 6; both_synced; active
pass "open: reserve $(c1 local_constraints.chan_reserve_sat) sat"

CASE=${CASE:-spliceout}
if [ "$CASE" = splicein ]; then
	step "per-funding (splice-in): sp-lf adds 1,000,000, left unconfirmed"
	docker exec -d sp-lf sh -c "lncli --network=regtest --rpcserver=127.0.0.1:10009 splice in --chan_point $(c1 channel_point) --amt 1000000 --sat_per_vbyte 2 > /tmp/s.log 2>&1"
	wait_for "splice broadcast" 60 sh -c "docker exec sp-lf grep -q '\"broadcast\"' /tmp/s.log"
	sleep 3
	p1=$(lf getinfo | jq -r .identity_pubkey)
	bal2=$(l2 listchannels | jq -r '.channels[0].local_balance')
	amt=$((bal2 - 15000))
	echo "  sp-lf2 balance $bal2 sat; paying sp-lf $amt while the splice is pending"
	st=$(docker exec sp-lf2 lncli --network=regtest --rpcserver=127.0.0.1:10009 sendpayment --dest "$p1" --amt "$amt" --keysend --max_parts 1 --timeout 60s --json 2>&1 | sed '/^\[lncli\]/d' | jq -r '.status // empty' 2>/dev/null | tail -1 || true)
	echo "  result: ${st:-no status}"
	if [ "$EXPECT" = new ]; then
		[ "$st" = SUCCEEDED ] && fail "paid below the pending splice's reserve with per-funding reserves"
		pass "the pending splice's higher reserve already binds"
	else
		[ "$st" = SUCCEEDED ] || fail "the release rule refused a payment the current reserve allows"
		pass "the release rule checks the pending splice against the current reserve"
	fi
	for n in sp-lf sp-lf2; do
		docker logs --since "$run_since" $n 2>&1 | grep -E 'unable to handle upstream add|Sending Error|ForceClose|force clos' &&
			fail "$n refused an update"
	done
	active
	pass "nothing refused, the channel up"
	echo
	echo "splice-perfunding scenario (splicein, $EXPECT): all steps passed"
	exit 0
fi

step "per-funding: sp-lf splices out 600,000"
addr=$(lf newaddress p2wkh | jq -r .address)
docker exec -d sp-lf sh -c "lncli --network=regtest --rpcserver=127.0.0.1:10009 splice out --chan_point $(c1 channel_point) --amt 600000 --addr $addr --sat_per_vbyte 2 > /tmp/s.log 2>&1"
wait_for "splice broadcast" 60 sh -c "docker exec sp-lf grep -q '\"broadcast\"' /tmp/s.log"
mine_b2b 6; both_synced
wait_for "sp-lf locked" 120 sh -c "docker logs sp-lf 2>&1 | grep -q 'locked at'"
wait_for "sp-lf2 locked" 120 sh -c "docker logs sp-lf2 2>&1 | grep -q 'locked at'"
cap=$(c1 capacity)
echo "  capacity now $cap sat, reserve shown $(c1 local_constraints.chan_reserve_sat) sat"
pass "locked, no reconnection"

step "per-funding: sp-lf pays down to between the two reserves"
bal=$(c1 local_balance)
amt=$((bal - 7000))
echo "  local balance $bal sat; paying $amt"
st=$(keysend "$amt")
echo "  result: ${st:-no status}"
if [ "$EXPECT" = new ]; then
	[ "$st" = SUCCEEDED ] || fail "sp-lf could not pay down to the splice's reserve without reconnecting"
	pass "paid under the splice's reserve at once"
else
	[ "$st" = SUCCEEDED ] && fail "paid below the old reserve before the exchange with the release rule"
	pass "the release rule keeps the old reserve until the exchange"
fi

for n in sp-lf sp-lf2; do
	docker logs --since "$run_since" $n 2>&1 | grep -E 'unable to handle upstream add|Sending Error|ForceClose|force clos|below chan reserve' &&
		fail "$n refused an update"
done
active
pass "nothing refused, the channel up"

echo
echo "splice-perfunding scenario ($EXPECT): all steps passed"
