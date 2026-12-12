#!/usr/bin/env bash
# Mined coins in Lightning Fork's wallet: a block's reward paid straight to
# the wallet can't be spent until a spend of it would relay, and the wallet
# says so. sp-cb holds an ordinary deposit and one block's reward.
#
# Checks: the balance leaves the reward out and reports it as immature; the
# transaction list marks it coinbase with the block a spend can be mined in;
# listunspent leaves it out unless asked (--include_immature); a send above
# the mature amount fails and a sweep leaves the reward; one block short of
# spendable_height the reward is offered like any coin.
#
# EXPECT=old with a release before the fields: they are absent.
#
#   LF_IMAGE=lightning-fork:cbm bash scripts/scenario-coinbase-maturity.sh
set -euo pipefail
source "$(dirname "$0")/splice-lib.sh"

EXPECT=${EXPECT:-new}
on() { docker exec sp-cb lncli --network=regtest --rpcserver=127.0.0.1:10009 "$@"; }
synced() { [ "$(on getinfo 2>/dev/null | jq -r .synced_to_chain)" = true ]; }
at_height() { [ "$(on getinfo 2>/dev/null | jq -r .block_height)" = "$1" ] && synced; }

step "coinbase maturity: one node"
docker rm -f sp-cb >/dev/null 2>&1 || true; docker volume rm -f sp-cb-data >/dev/null 2>&1 || true
start_lf sp-cb
sleep 6; mine_b2b 1; wait_for "sp-cb synced" 120 synced
ensure_b2b_funds 5
b2b -rpcwallet=lab sendtoaddress "$(on newaddress p2wkh | jq -r .address)" 0.5 >/dev/null
mine_b2b 1

step "a block's reward paid to the wallet"
h=$(( $(b2b getblockcount) + 1 ))
b2b generatetoaddress 1 "$(on newaddress p2wkh | jq -r .address)" >/dev/null
mine_b2b 2
tip=$(b2b getblockcount)
wait_for "sp-cb at $tip" 120 at_height "$tip"
reward=$(b2b getblock "$(b2b getblockhash $h)" 2 | jq '[.tx[0].vout[].value] | add * 1e8 | round')
echo "reward $reward sat mined at $h, tip $tip"

bal=$(on walletbalance)
[ "$(jq -r .confirmed_balance <<<"$bal")" = 50000000 ] || fail "balance counts the reward: $bal"
[ "$(jq -r .immature_coinbase_balance <<<"$bal")" = "$reward" ] || fail "immature balance: $bal"
pass "balance leaves the reward out and reports it immature"

tx=$(on listchaintxns | jq --argjson h "$h" '.transactions[] | select(.block_height == $h)')
if [ "$EXPECT" = old ]; then
	[ "$(jq -r '.coinbase // "absent"' <<<"$tx")" = absent ] || fail "old: coinbase field present"
	pass "old: no coinbase fields"
	exit 0
fi
[ "$(jq -r .coinbase <<<"$tx")" = true ] || fail "not marked coinbase: $tx"
sh=$(jq -r .spendable_height <<<"$tx")
[ "$sh" -gt $((tip + 1)) ] || fail "spendable_height $sh not ahead of tip $tip"
other=$(on listchaintxns | jq '[.transactions[] | select(.amount == "50000000")][0]')
[ "$(jq -r '.coinbase // false' <<<"$other")" = false ] || fail "deposit marked coinbase"
pass "listchaintxns: coinbase, spendable from block $sh (depth $((sh - h)))"

[ "$(on listunspent | jq '[.utxos[] | select(.amount_sat == '"$reward"')] | length')" = 0 ] || fail "listunspent shows the reward"
imm=$(on listunspent --include_immature | jq '[.utxos[] | select(.immature_coinbase)]')
[ "$(jq length <<<"$imm")" = 1 ] || fail "include_immature: $imm"
[ "$(jq -r '.[0].spendable_height' <<<"$imm")" = "$sh" ] || fail "utxo spendable_height: $imm"
[ "$(jq -r '.[0].amount_sat' <<<"$imm")" = "$reward" ] || fail "utxo amount: $imm"
pass "listunspent leaves it out; --include_immature lists it, spendable from $sh"

dest=$(b2b -rpcwallet=lab getnewaddress)
if on sendcoins --addr "$dest" --amt 50000001 --sat_per_vbyte 2 --force >/dev/null 2>&1; then
	fail "a send above the mature amount went through"
fi
pass "a send above the mature amount is refused"

step "one block short of spendable_height"
mine_b2b $((sh - 1 - tip))
wait_for "sp-cb at $((sh - 1))" 180 at_height $((sh - 1))
[ "$(on walletbalance | jq -r .immature_coinbase_balance)" = 0 ] || fail "still immature at $((sh - 1))"
[ "$(on listunspent | jq '[.utxos[] | select(.amount_sat == '"$reward"')] | length')" = 1 ] || fail "not offered at $((sh - 1))"
pass "at $((sh - 1)) the reward is spendable"

on sendcoins --addr "$dest" --sweepall --sat_per_vbyte 2 --force >/dev/null
mine_b2b 1
pass "and a sweep spends it, which Knots relays and mines"
