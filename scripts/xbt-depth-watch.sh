#!/usr/bin/env bash
# XBT market depth watch, for the bridge's largest swap.
#
# Since Neoxa (neoxa.exchange) was breached and closed on 2026-11-30, the
# bridge prices BTCB2 from NonKYC alone. This measures NonKYC's BTCB2_BTC book
# and recommends a largest swap by one rule: at most 10% of the BTC sitting
# within 2% of the middle price, on the thinner side of the book, rounded down
# to 10,000 sats. It also checks NonKYC's USDT market, CoinCodex's XBT price
# and a few exchanges for a new BTCB2 listing.
#
# Prints one "No change" line when nothing calls for action, else a report
# headed ATTENTION. Fetched data is untrusted; it is only parsed as JSON or
# searched for names.
#
#   bash scripts/xbt-depth-watch.sh [BASELINE_SATS]   (default 150000)
set -uo pipefail
BASELINE=${1:-150000}
D=$(mktemp -d /tmp/xbt-watch.XXXX)
UA="Mozilla/5.0 (Windows NT 10.0; rv:128.0) Gecko/20100101 Firefox/128.0"
get() { curl -s -m 30 -A "$UA" -o "$D/$1" -w "%{http_code}" "$2" 2>/dev/null || echo 000; }

get book.json 'https://api.nonkyc.io/api/v2/market/orderbook?symbol=BTCB2_BTC&depth=200' >"$D/book.code"
get nk-btc.json 'https://api.nonkyc.io/api/v2/market/getbysymbol/BTCB2_BTC' >"$D/nk-btc.code"
get nk-usdt.json 'https://api.nonkyc.io/api/v2/market/getbysymbol/BTCB2_USDT' >"$D/nk-usdt.code"
get cc.json 'https://coincodex.com/api/coincodex/get_coin/BTCB21' >"$D/cc.code"
get cg.json 'https://api.coingecko.com/api/v3/search?query=blake2b' >"$D/cg.code"
get mexc.json 'https://api.mexc.com/api/v3/ticker/24hr?symbol=BTCB2USDT' >"$D/mexc.code"
get xeggex.json 'https://api.xeggex.com/api/v2/market/getbysymbol/BTCB2_USDT' >"$D/xeggex.code"
get cc-page.html 'https://coincodex.com/convert/bitcoin-blake2b/usd/' >"$D/cc-page.code"
get neoxa.json 'https://neoxa.exchange/api/exchange/ticker/BTCB2_BTC' >"$D/neoxa.code"

python3 -I - "$D" "$BASELINE" <<'EOF'
import json, os, re, sys
d, baseline = sys.argv[1], int(sys.argv[2])
def load(n):
    try:
        return json.load(open(os.path.join(d, n)))
    except Exception:
        return None
attention, facts = [], []

book = load('book.json')
rec = None
try:
    bids = [(float(x['price']), float(x['quantity'])) for x in book['bids']]
    asks = [(float(x['price']), float(x['quantity'])) for x in book['asks']]
    mid = (bids[0][0] + asks[0][0]) / 2
    spread = (asks[0][0] - bids[0][0]) / mid * 100
    bid2 = sum(p * q for p, q in bids if p >= mid * 0.98)
    ask2 = sum(p * q for p, q in asks if p <= mid * 1.02)
    def impact(levels, btc):
        need, cost, qty = btc, 0.0, 0.0
        for p, q in levels:
            v = p * q
            if v >= need:
                qty += need / p; cost += need; need = 0; break
            qty += q; cost += v; need -= v
        return None if need > 1e-12 else (cost / qty / mid - 1) * 100
    sell, buy = impact(bids, baseline / 1e8), impact(asks, baseline / 1e8)
    rec = int(min(bid2, ask2) * 0.10 * 1e8) // 10000 * 10000
    facts.append(f"NonKYC BTCB2_BTC mid {mid:.8g} BTC, spread {spread:.2f}%, "
                 f"within 2%: {bid2:.4f} BTC bids / {ask2:.4f} BTC asks")
    facts.append(f"At {baseline:,} sats: selling into bids "
                 f"{'unfilled' if sell is None else f'{sell:+.2f}%'}, buying from asks "
                 f"{'unfilled' if buy is None else f'{buy:+.2f}%'}")
    if not (baseline / 1.5 <= rec <= baseline * 1.5):
        attention.append(f"Recommended largest swap is now {rec:,} sats "
                         f"(baseline {baseline:,}).")
except Exception as e:
    attention.append(f"NonKYC's BTCB2_BTC book could not be read ({e}).")

usdt_last = None
for pair, n in (('BTCB2_BTC', 'nk-btc.json'), ('BTCB2_USDT', 'nk-usdt.json')):
    m = load(n) or {}
    if not m.get('isActive'):
        attention.append(f"NonKYC {pair} is not active or did not answer.")
    else:
        facts.append(f"NonKYC {pair}: last {m.get('lastPrice')}, 24h volume {m.get('volume')} BTCB2")
        if pair == 'BTCB2_USDT':
            usdt_last = float(m.get('lastPrice') or 0)

cc = load('cc.json') or {}
if cc.get('slug') != 'bitcoin-blake2b':
    attention.append("CoinCodex BTCB21 did not answer as bitcoin-blake2b "
                     "(its symbol BTCB2 is another coin; check the code).")
else:
    p = float(cc.get('last_price_usd') or 0)
    facts.append(f"CoinCodex XBT ${p:.2f}, 24h volume ${float(cc.get('volume_24_usd') or 0):,.0f}")
    if usdt_last and p and abs(p - usdt_last) / usdt_last > 0.05:
        attention.append(f"CoinCodex (${p:.2f}) and NonKYC USDT ({usdt_last}) "
                         "are more than 5% apart.")

cg = load('cg.json') or {}
if cg.get('coins'):
    attention.append("CoinGecko now has BLAKE2b results: "
                     + ", ".join(c.get('id', '?') for c in cg['coins'][:5]))
mexc = load('mexc.json') or {}
if 'lastPrice' in mexc:
    attention.append("MEXC now lists BTCB2USDT.")
xg = load('xeggex.json') or {}
if xg.get('symbol') or xg.get('lastPrice'):
    attention.append("Xeggex now lists BTCB2_USDT.")
try:
    page = open(os.path.join(d, 'cc-page.html'), errors='replace').read().lower()
    seen = [x for x in ('nonkyc', 'xeggex', 'mexc', 'exbitron', 'tradeogre',
                        'safetrade', 'coinex', 'bitmart', 'klingex', 'neoxa')
            if x in page]
    if seen:
        facts.append("Names on CoinCodex's XBT page: " + ", ".join(seen))
except Exception:
    pass
nx = (load('neoxa.json') or {}).get('ticker') or {}
if nx.get('bestBid') or nx.get('bestAsk'):
    attention.append("Neoxa's BTCB2_BTC book is non-empty again. Do not use "
                     "it: the exchange was breached.")

if attention:
    print("ATTENTION")
    for a in attention:
        print(" - " + a)
    print("Facts:")
    for f in facts:
        print(" - " + f)
    print("Consider: the bridge's largest swap (StartOS: Bridge settings, "
          "Largest Swap; lnd.conf: bridgerpc.maxswapmsat), or a second "
          "venue in the bridge's price feed.")
else:
    line = facts[0] if facts else ""
    print(f"No change: recommended largest swap {rec:,} sats "
          f"(baseline {baseline:,}); {line}.")
EOF
rm -rf "$D"
