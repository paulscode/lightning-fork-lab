#!/usr/bin/env bash
# BOLT 12 to a private issuer whose only channel is with the payer
# (lightning-fork#32). The issuer's offer path starts at the payer, its only
# peer. The payer has another channel peer, the hub, over a private channel
# the issuer can't route to. Before the fix the payer built the reply path
# through its first channel peer, the hub, so the issuer issued the invoice
# but couldn't send it back, and fetchinvoice timed out.
#
# sp-pay opens to sp-hub first and then accepts a private channel from
# sp-iss, which mints an offer with a path and is fetched from and paid.
#
#   LF_IMAGE=lightning-fork:offers bash scripts/scenario-offer-private-issuer.sh
#   LF_IMAGE=paulscode/lightning-fork:0.21.8-beta-blake2b.24.5 EXPECT=old \
#     bash scripts/scenario-offer-private-issuer.sh
set -euo pipefail
source "$(dirname "$0")/splice-lib.sh"

EXPECT=${EXPECT:-new}
on() { local n=$1; shift; docker exec "$n" lncli --network=regtest --rpcserver=127.0.0.1:10009 "$@"; }
synced() { [ "$(on "$1" getinfo 2>/dev/null | jq -r .synced_to_chain)" = true ]; }
all_synced() { for n in sp-pay sp-hub sp-iss; do wait_for "$n synced" 120 synced $n; done; }
active_with() { # active_with NODE PEER_PUB
	on "$1" listchannels | jq -e --arg p "$2" '.channels[] | select(.remote_pubkey == $p and .active)' >/dev/null
}

step "private issuer: three nodes"
for n in sp-pay sp-hub sp-iss; do docker rm -f $n >/dev/null 2>&1 || true; docker volume rm -f $n-data >/dev/null 2>&1 || true; done
for n in sp-pay sp-hub sp-iss; do start_lf $n --debuglevel=info,OMSG=debug,OFFR=debug,OSRV=debug; done
sleep 5
mine_b2b 1; all_synced
ensure_b2b_funds 5
for n in sp-pay sp-iss; do
	b2b -rpcwallet=lab sendtoaddress "$(on $n newaddress p2wkh | jq -r .address)" 2 >/dev/null
done
mine_b2b 6; all_synced
pay=$(on sp-pay getinfo | jq -r .identity_pubkey)
hub=$(on sp-hub getinfo | jq -r .identity_pubkey)
iss=$(on sp-iss getinfo | jq -r .identity_pubkey)

step "private issuer: sp-pay opens to sp-hub first, privately"
on sp-pay connect "$hub@sp-hub:9735" >/dev/null
on sp-pay openchannel --node_key "$hub" --local_amt 1000000 --private --sat_per_vbyte 2 >/dev/null
mine_b2b 6; all_synced
wait_for "sp-pay<->sp-hub active" 90 active_with sp-pay "$hub"
pass "sp-pay has a channel with sp-hub"

step "private issuer: sp-iss opens a private channel to sp-pay, its only peer"
on sp-iss connect "$pay@sp-pay:9735" >/dev/null
on sp-iss openchannel --node_key "$pay" --local_amt 1000000 --push_amt 300000 --private --sat_per_vbyte 2 >/dev/null
mine_b2b 6; all_synced
wait_for "sp-iss<->sp-pay active" 90 active_with sp-iss "$pay"
[ "$(on sp-iss listpeers | jq '.peers | length')" = 1 ] || fail "sp-iss has more than one peer"
pass "sp-iss's only peer is sp-pay"

step "private issuer: sp-iss mints an offer; its path starts at sp-pay"
lno=$(on sp-iss offer create --description "private issuer" --with_paths | jq -r ".offer.bolt12")
[[ "$lno" == lno1* ]] || fail "no offer: $lno"
pass "offer ${lno:0:24}..."

step "private issuer: sp-pay fetches an invoice for 50000 msat"
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
out=$(on sp-pay offer fetchinvoice "$lno" --amount_msat 50000 2>&1 || true)
lni=$(echo "$out" | jq -r '[.. | .bolt12? // empty] | first // empty' 2>/dev/null || true)
issued=$(docker logs --since "$since" sp-iss 2>&1 | grep -c 'Issued invoice' || true)
echo "  invoices issued by sp-iss: $issued"
if [ "$EXPECT" = new ]; then
	[[ "$lni" == lni1* ]] || fail "no invoice arrived: $(echo "$out" | tr -d '\n' | cut -c1-200)"
	pass "invoice fetched"
	step "private issuer: sp-pay pays it"
	st=$(on sp-pay offer pay --invoice "$lni" 2>&1 | jq -r '[.. | .amount_msat? // empty] | first // empty' 2>/dev/null || true)
	[ "$st" = 50000 ] || fail "payment failed"
	pass "paid 50000 msat"
else
	[ -z "$lni" ] || fail "an invoice arrived with the old reply path"
	[ "$issued" -ge 1 ] || fail "sp-iss never issued an invoice"
	echo "  $(echo "$out" | tr -d '\n' | cut -c1-160)"
	pass "issued but never arrived: the reply path went through sp-hub"
fi

echo
echo "offer-private-issuer scenario ($EXPECT): all steps passed"
