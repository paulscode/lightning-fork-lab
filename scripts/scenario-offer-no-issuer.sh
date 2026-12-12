#!/usr/bin/env bash
# BOLT 12 offers that leave the node id out (offer_issuer_id), from a node
# with public channels. BOLT 12 allows it when the offer carries blinded
# paths: payers reach the issuer only over them, and each invoice is signed
# by the issuer's blinded node id on the path the request came over.
#
# sp-pay opens a public channel to sp-iss; sp-cln (Core Lightning) opens one
# to sp-pay. sp-iss mints an offer with --no_issuer_id. Then sp-pay (Lightning
# Fork) and sp-cln each fetch an invoice for it and pay it.
#
# EXPECT=old with a release before the option: offer create refuses the flag.
#
#   LF_IMAGE=lightning-fork:noissuer CLN_IMAGE=cln-blake2b:lab \
#     bash scripts/scenario-offer-no-issuer.sh
set -euo pipefail
source "$(dirname "$0")/splice-lib.sh"

EXPECT=${EXPECT:-new}
on() { local n=$1; shift; docker exec "$n" lncli --network=regtest --rpcserver=127.0.0.1:10009 "$@"; }
synced() { [ "$(on "$1" getinfo 2>/dev/null | jq -r .synced_to_chain)" = true ]; }
all_synced() {
	for n in sp-pay sp-iss; do wait_for "$n synced" 120 synced $n; done
	wait_for "sp-cln synced" 120 cln_synced
}
active_with() {
	on "$1" listchannels | jq -e --arg p "$2" '.channels[] | select(.remote_pubkey == $p and .active)' >/dev/null
}

step "no issuer id: three nodes"
for n in sp-pay sp-iss sp-cln; do docker rm -f $n >/dev/null 2>&1 || true; docker volume rm -f $n-data >/dev/null 2>&1 || true; done
for n in sp-pay sp-iss; do start_lf $n --debuglevel=info,OMSG=debug,OFFR=debug,OSRV=debug; done
start_cln
sleep 5
mine_b2b 1; all_synced
ensure_b2b_funds 5
b2b -rpcwallet=lab sendtoaddress "$(on sp-pay newaddress p2wkh | jq -r .address)" 2 >/dev/null
b2b -rpcwallet=lab sendtoaddress "$(cln newaddr | jq -r .bech32)" 2 >/dev/null
mine_b2b 6; all_synced
pay=$(on sp-pay getinfo | jq -r .identity_pubkey)
iss=$(on sp-iss getinfo | jq -r .identity_pubkey)
clnid=$(cln getinfo | jq -r .id)

step "no issuer id: public channels"
on sp-pay connect "$iss@sp-iss:9735" >/dev/null
on sp-pay openchannel --node_key "$iss" --local_amt 2000000 --sat_per_vbyte 2 >/dev/null
cln connect "$pay@sp-pay:9735" >/dev/null
cln fundchannel "$pay" 1000000 >/dev/null
mine_b2b 6; all_synced
wait_for "sp-pay<->sp-iss active" 120 active_with sp-pay "$iss"
wait_for "sp-cln<->sp-pay active" 120 active_with sp-pay "$clnid"
mine_b2b 6; all_synced
pass "sp-iss has a public channel"

step "no issuer id: sp-iss mints the offer"
out=$(on sp-iss offer create --description "no issuer id" --no_issuer_id 2>&1 || true)
if [ "$EXPECT" = old ]; then
	echo "  $(echo "$out" | tr -d '\n' | cut -c1-160)"
	echo "$out" | grep -q lno1 && fail "an older release made an offer with --no_issuer_id"
	pass "the older release has no such option"
	echo; echo "offer-no-issuer scenario (old): all steps passed"; exit 0
fi
lno=$(echo "$out" | jq -r '.offer.bolt12')
[[ "$lno" == lno1* ]] || fail "no offer: $(echo "$out" | tr -d '\n' | cut -c1-200)"
dec=$(on sp-iss offer decode "$lno")
echo "$dec" | jq -e '.offer.issuer_id == "" and .offer.num_paths > 0' >/dev/null ||
	fail "expected no issuer id and paths: $(echo "$dec" | jq -c '.offer | {issuer_id, num_paths}')"
echo "$dec" | grep -q "$iss" && fail "the node id appears in the decoded offer"
pass "offer ${lno:0:24}...: no issuer id, $(echo "$dec" | jq -r .offer.num_paths) path(s), the node id nowhere in it"

step "no issuer id: Lightning Fork pays"
out=$(on sp-pay offer fetchinvoice "$lno" --amount_msat 50000 2>&1 || true)
lni=$(echo "$out" | jq -r '[.. | .bolt12? // empty] | first // empty' 2>/dev/null || true)
[[ "$lni" == lni1* ]] || fail "sp-pay got no invoice: $(echo "$out" | tr -d '\n' | cut -c1-200)"
st=$(on sp-pay offer pay --invoice "$lni" 2>&1 | jq -r '[.. | .amount_msat? // empty] | first // empty' 2>/dev/null || true)
[ "$st" = 50000 ] || fail "sp-pay's payment failed"
pass "sp-pay fetched and paid 50000 msat"

step "no issuer id: a plain payment to the issuer fails as unknown"
# Paying an invoice's hash straight to a node, not over the invoice's blinded
# path, must not settle: if it did, a successful payment would show that
# node issued the offer.
out=$(on sp-pay offer fetchinvoice "$lno" --amount_msat 40000 2>&1 || true)
lni=$(echo "$out" | jq -r '[.. | .bolt12? // empty] | first // empty' 2>/dev/null || true)
[[ "$lni" == lni1* ]] || fail "sp-pay got no second invoice: $(echo "$out" | tr -d '\n' | cut -c1-200)"
hash=$(on sp-pay offer decode "$lni" | jq -r '.invoice.payment_hash')
[ -n "$hash" ] && [ "$hash" != null ] || fail "no payment hash in the decoded invoice"
direct=$(on sp-pay sendpayment --dest "$iss" --amt 40 --payment_hash "$hash" \
	--final_cltv_delta 80 --timeout 60s --json 2>&1 || true)
echo "$direct" | grep -q '"status": *"SUCCEEDED"' && fail "a plain payment to sp-iss settled the invoice"
echo "$direct" | grep -q 'INCORRECT_PAYMENT_DETAILS' ||
	fail "expected an unknown-payment failure: $(echo "$direct" | tr -d '\n' | tail -c 300)"
st=$(on sp-pay offer pay --invoice "$lni" 2>&1 | jq -r '[.. | .amount_msat? // empty] | first // empty' 2>/dev/null || true)
[ "$st" = 40000 ] || fail "the same invoice paid over its path failed"
pass "paid straight to sp-iss it failed as unknown; over its path it paid 40000 msat"

step "no issuer id: Core Lightning pays"
# Core Lightning can't connect to an issuer the offer doesn't name, so the
# invoice goes back over its reply path, which starts at sp-cln: sp-iss needs
# sp-pay<->sp-cln in its graph with both directions' policies first.
both_policies() {
	on sp-iss describegraph | jq -e --arg c "$clnid" '[.edges[] | select((.node1_pub == $c or .node2_pub == $c) and .node1_policy != null and .node2_policy != null)] | length > 0' >/dev/null
}
wait_for "sp-iss knows the sp-pay<->sp-cln channel both ways" 300 both_policies
on sp-iss listpeers | jq -e --arg c "$clnid" '[.peers[] | select(.pub_key == $c)] | length == 0' >/dev/null ||
	fail "sp-cln is connected to sp-iss, so the reply route isn't tested"
fi_out=$(cln -k fetchinvoice offer="$lno" amount_msat=60000 2>&1 || true)
clni=$(echo "$fi_out" | jq -r '.invoice // empty' 2>/dev/null || true)
[[ "$clni" == lni1* ]] || fail "sp-cln got no invoice: $(echo "$fi_out" | tr -d '\n' | cut -c1-300)"
dn=$(cln decode "$clni" | jq -r '.invoice_node_id // empty')
echo "  invoice_node_id $dn (node id $iss)"
[ "$dn" != "$iss" ] || fail "the invoice names the node id"
# pay prints its progress before the result.
pst=$(cln pay "$clni" 2>&1 | sed -n '/^{/,$p' | jq -r '.status // empty' 2>/dev/null || true)
[ "$pst" = complete ] || fail "sp-cln's payment failed: $pst"
pass "sp-cln fetched (checking the blinded invoice_node_id) and paid 60000 msat"

echo
echo "offer-no-issuer scenario (new): all steps passed"
