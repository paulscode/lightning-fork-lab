#!/usr/bin/env bash
# XBT market depth watch, for the bridge's largest swap.
#
# Since Neoxa (neoxa.exchange) was breached and closed on 2026-11-30, the
# bridge prices BTCB2 from NonKYC alone. NonKYC lists BTCB2 as XBT since
# 2026-12-01 (same markets; the BTCB2_* symbols answer "Market not found" and
# are not tried, since a freed symbol can go to another coin). This measures
# NonKYC's XBT_BTC book and recommends a largest swap by one rule: at most 10% of the BTC sitting
# within 2% of the middle price, on the thinner side of the book, rounded down
# to 10,000 sats. It also checks NonKYC's USDT market, CoinCodex's XBT price
# and a few exchanges' APIs for a new BTCB2 listing. (CoinCodex's page names
# exchanges in its generic text, so it is not searched for them.)
#
# Prints one "No change" line when nothing calls for action, else a report
# headed ATTENTION. Fetched data is untrusted: it is only parsed as JSON, a
# reply of the wrong shape counts as no answer, a NonKYC market reply counts
# only if it names the coin "Bitcoin Blake2B" (the book: only if its symbol is
# XBT/BTC), and the few strings printed
# are cut short and stripped of control characters.
#
#   bash scripts/xbt-depth-watch.sh [BASELINE_SATS]   (default 150000)
set -uo pipefail
BASELINE=${1:-150000}
D=$(mktemp -d /tmp/xbt-watch.XXXX)
UA="Mozilla/5.0 (Windows NT 10.0; rv:128.0) Gecko/20100101 Firefox/128.0"
get() { curl -s -m 30 -A "$UA" -o "$D/$1" -w "%{http_code}" "$2" 2>/dev/null || echo 000; }

get book.json 'https://api.nonkyc.io/api/v2/market/orderbook?symbol=XBT_BTC&depth=200' >"$D/book.code"
get nk-btc.json 'https://api.nonkyc.io/api/v2/market/getbysymbol/XBT_BTC' >"$D/nk-btc.code"
get nk-usdt.json 'https://api.nonkyc.io/api/v2/market/getbysymbol/XBT_USDT' >"$D/nk-usdt.code"
get cc.json 'https://coincodex.com/api/coincodex/get_coin/BTCB21' >"$D/cc.code"
get cg.json 'https://api.coingecko.com/api/v3/search?query=blake2b' >"$D/cg.code"
get mexc.json 'https://api.mexc.com/api/v3/ticker/24hr?symbol=BTCB2USDT' >"$D/mexc.code"
get xeggex.json 'https://api.xeggex.com/api/v2/market/getbysymbol/BTCB2_USDT' >"$D/xeggex.code"
get neoxa.json 'https://neoxa.exchange/api/exchange/ticker/BTCB2_BTC' >"$D/neoxa.code"

python3 -I - "$D" "$BASELINE" <<'EOF'
import json, os, re, sys
d, baseline = sys.argv[1], int(sys.argv[2])
def load(n):
    # Only a JSON object counts: anything else is no answer.
    try:
        v = json.load(open(os.path.join(d, n)))
        return v if isinstance(v, dict) else None
    except Exception:
        return None
def num(v):
    try:
        f = float(v)
        return f if f == f and f not in (float('inf'), float('-inf')) else 0.0
    except Exception:
        return 0.0
def text(v):
    return ''.join(c for c in str(v)[:40] if c.isprintable())
attention, facts = [], []

book = load('book.json')
rec = None
try:
    if book.get('symbol') != 'XBT/BTC':
        raise ValueError(f"symbol {text(book.get('symbol'))}")
    # Best first, whatever order the reply came in.
    bids = sorted(((float(x['price']), float(x['quantity'])) for x in book['bids']), reverse=True)
    asks = sorted((float(x['price']), float(x['quantity'])) for x in book['asks'])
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
    facts.append(f"NonKYC XBT_BTC mid {mid:.8g} BTC, spread {spread:.2f}%, "
                 f"within 2%: {bid2:.4f} BTC bids / {ask2:.4f} BTC asks")
    facts.append(f"At {baseline:,} sats: selling into bids "
                 f"{'unfilled' if sell is None else f'{sell:+.2f}%'}, buying from asks "
                 f"{'unfilled' if buy is None else f'{buy:+.2f}%'}")
    if not (baseline / 1.5 <= rec <= baseline * 1.5):
        attention.append(f"Recommended largest swap is now {rec:,} sats "
                         f"(baseline {baseline:,}).")
except Exception as e:
    attention.append(f"NonKYC's XBT_BTC book could not be read ({text(e)}).")

usdt_last = None
for pair, n in (('XBT_BTC', 'nk-btc.json'), ('XBT_USDT', 'nk-usdt.json')):
    m = load(n) or {}
    # A reply naming no market at all (an error) is no answer, below.
    if (m.get('symbol') or m.get('primaryName')) and (
            str(m.get('primaryName', '')).lower() != 'bitcoin blake2b'
            or m.get('symbol') != pair.replace('_', '/')):
        attention.append(f"NonKYC {pair} answered for another coin or market "
                         f"({text(m.get('primaryName'))}, {text(m.get('symbol'))}); not used.")
    elif not m.get('isActive'):
        attention.append(f"NonKYC {pair} is not active or did not answer.")
    else:
        facts.append(f"NonKYC {pair}: last {text(m.get('lastPrice'))}, 24h volume {text(m.get('volume'))} BTCB2")
        if pair == 'XBT_USDT':
            usdt_last = num(m.get('lastPrice'))

cc = load('cc.json') or {}
if not cc:
    attention.append("CoinCodex did not answer.")
elif cc.get('slug') != 'bitcoin-blake2b':
    attention.append("CoinCodex BTCB21 answered for another coin "
                     "(its symbol BTCB2 is another coin; check the code).")
else:
    p = num(cc.get('last_price_usd'))
    facts.append(f"CoinCodex XBT ${p:.2f}, 24h volume ${num(cc.get('volume_24_usd')):,.0f}")
    if usdt_last and p and abs(p - usdt_last) / usdt_last > 0.05:
        attention.append(f"CoinCodex (${p:.2f}) and NonKYC USDT ({usdt_last}) "
                         "are more than 5% apart.")

cg = load('cg.json') or {}
if isinstance(cg.get('coins'), list) and cg['coins']:
    attention.append("CoinGecko now has BLAKE2b results: "
                     + ", ".join(text(c.get('id', '?')) if isinstance(c, dict) else '?'
                                 for c in cg['coins'][:5]))
mexc = load('mexc.json') or {}
if 'lastPrice' in mexc:
    attention.append("MEXC now lists BTCB2USDT.")
xg = load('xeggex.json') or {}
if xg.get('symbol') or xg.get('lastPrice'):
    attention.append("Xeggex now lists BTCB2_USDT.")
nx = (load('neoxa.json') or {}).get('ticker')
nx = nx if isinstance(nx, dict) else {}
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
