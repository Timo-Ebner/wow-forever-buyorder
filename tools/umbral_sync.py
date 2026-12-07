#!/usr/bin/env python3
"""Holt Preisdaten von Umbral Market und schreibt sie als UmbralData.lua für das BuyOrder-Addon.

WoW-Addons können nicht ins Internet. Dieses Skript läuft deshalb außerhalb des Spiels
(stündlich per launchd, siehe com.buyorder.umbralsync.plist) und legt die Daten in den
Addon-Ordner. Das Spiel liest die Datei beim Einloggen bzw. nach /reload.

Welche Items? Alle Items, für die es im Addon eine Order oder eigene Preis-Messungen gibt
(gelesen aus den SavedVariables BuyOrder.lua aller Accounts) plus die schon im Cache
vorhandenen Items und optional --item IDs.

Pro Item und Lauf drei Anfragen (aktuelle Werte, 7 Tage stündlich, 30 Tage täglich).
Stündliche Punkte werden im Cache gesammelt, so wächst die Heatmap über die Wochen.

Daten: "Data by Umbral Market" – https://umbralmarket.com/forever
Nutzungsbedingungen: https://umbralmarket.com/forever/developers#terms
(kostenlos, kein Key, schonend abfragen: einmal pro Stunde reicht.)

Nur Python-Standardbibliothek, läuft mit /usr/bin/python3 (3.9+).
"""

import argparse
import glob
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://umbralmarket.com/api/forever/v1"
USER_AGENT = "BuyOrder-WoW-Addon-sync/1.0 (personal addon data sync)"

HERE = os.path.dirname(os.path.abspath(__file__))
ADDON_DIR = os.path.dirname(HERE)
WOW_DIR = os.path.abspath(os.path.join(ADDON_DIR, "..", "..", ".."))  # .../_forever_
OUT_FILE = os.path.join(ADDON_DIR, "UmbralData.lua")
CACHE_FILE = os.path.join(HERE, "umbral_cache.json")

HOURLY_KEEP_DAYS = 42      # stündliche Punkte 6 Wochen behalten
MAX_ITEMS = 60             # schonend bleiben
REQUEST_PAUSE = 0.4        # Sekunden zwischen Anfragen


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)


def get_json(path, **params):
    url = API + path + ("?" + urllib.parse.urlencode(params) if params else "")
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                return json.load(resp)
        except urllib.error.HTTPError as e:
            if e.code == 429:
                wait = int(e.headers.get("Retry-After") or 30)
                log(f"Rate limit, warte {wait}s")
                time.sleep(wait)
                continue
            if e.code == 404:
                return None
            log(f"HTTP {e.code} bei {url}")
            return None
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            log(f"Netzwerkfehler ({e}) bei {url}, Versuch {attempt + 1}/3")
            time.sleep(5)
    return None


def watched_item_ids():
    ids = set()
    pattern = os.path.join(WOW_DIR, "WTF", "Account", "*", "SavedVariables", "BuyOrder.lua")
    for path in glob.glob(pattern):
        try:
            text = open(path, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        ids.update(int(x) for x in re.findall(r'\["itemID"\]\s*=\s*(\d+)', text))
        hist = text.find('["history"]')
        if hist >= 0:
            ids.update(int(x) for x in re.findall(r'^\s*\[(\d+)\]\s*=\s*\{', text[hist:], re.M))
    return ids


def load_cache():
    try:
        with open(CACHE_FILE, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {"items": {}}


def save_cache(cache):
    tmp = CACHE_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cache, f, separators=(",", ":"))
    os.replace(tmp, CACHE_FILE)


def resolve_house(region, set_letter, faction):
    data = get_json("/houses", region=region)
    if not data:
        return None
    for s in data.get("sets", []):
        if s.get("set") == set_letter:
            return (s.get("houses") or {}).get(faction)
    return None


def series_str(points, n_fields):
    """[[ts, a, b, ...], ...] -> 'ts,a,b,...;' (null -> leer). Ein String statt tausender Lua-Konstanten."""
    parts = []
    for p in points:
        vals = list(p[:n_fields]) + [None] * (n_fields - len(p))
        parts.append(",".join("" if v is None else str(int(round(v))) for v in vals) + ";")
    return "".join(parts)


def lua_str(s):
    return '"' + str(s).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ") + '"'


def lua_num(v, scale=1):
    if v is None:
        return "nil"
    v = v * scale
    return str(int(round(v))) if scale != 1 or float(v).is_integer() else repr(round(v, 6))


def sync_item(item_id, region, house, entry):
    now = int(time.time())

    info = get_json(f"/item/{item_id}", region=region)
    time.sleep(REQUEST_PAUSE)
    if info:
        entry["name"] = (info.get("item") or {}).get("name") or entry.get("name")
        for p in info.get("prices", []):
            if p.get("house") == house and not p.get("bkey"):
                entry["cur"] = [p.get("ts"), p.get("minp"), p.get("mkt"), p.get("med"), p.get("qty"), p.get("n")]
                break
        tsm = info.get("tsm") or {}
        entry["tsm"] = [tsm.get("sold_per_day"), tsm.get("sale_rate"), tsm.get("avg_sale")]

    hourly = get_json(f"/history/{item_id}", region=region, house=house, period="7d")
    time.sleep(REQUEST_PAUSE)
    if hourly and hourly.get("points"):
        merged = {int(p[0]): p for p in entry.get("hourly", [])}
        for p in hourly["points"]:
            merged[int(p[0])] = p  # ts, minp, mkt, med, qty
        cutoff = now - HOURLY_KEEP_DAYS * 86400
        entry["hourly"] = [merged[t] for t in sorted(merged) if t >= cutoff]

    daily = get_json(f"/history/{item_id}", region=region, house=house, period="30d")
    time.sleep(REQUEST_PAUSE)
    if daily and daily.get("points"):
        merged = {int(p[0]): p for p in entry.get("daily", [])}
        for p in daily["points"]:
            merged[int(p[0])] = p
        entry["daily"] = [merged[t] for t in sorted(merged) if t >= now - 90 * 86400]

    entry["synced"] = now
    return entry


def write_lua(cache, region, house, set_letter, faction):
    lines = [
        "-- Automatisch erzeugt von tools/umbral_sync.py – nicht von Hand bearbeiten.",
        "-- Data by Umbral Market – https://umbralmarket.com/forever",
        "BuyOrderUmbralData = {",
        f"  updated = {int(time.time())}, region = {lua_str(region)}, house = {house},",
        f"  set = {lua_str(set_letter)}, faction = {lua_str(faction)},",
        "  items = {",
    ]
    for item_id in sorted(cache["items"], key=int):
        e = cache["items"][item_id]
        cur = e.get("cur") or []
        tsm = e.get("tsm") or [None, None, None]
        fields = [f"name = {lua_str(e.get('name') or '')}"]
        if cur:
            fields.append("cur = { ts = %s, minp = %s, mkt = %s, med = %s, qty = %s, n = %s }" % tuple(lua_num(v) for v in cur))
        fields.append("soldPerDay = %s, saleRate = %s, avgSale = %s" % (
            lua_num(tsm[0]), lua_num(tsm[1]), lua_num(tsm[2])))
        fields.append("hourly = " + lua_str(series_str(e.get("hourly", []), 5)))
        fields.append("daily = " + lua_str(series_str(e.get("daily", []), 5)))
        lines.append(f"    [{int(item_id)}] = {{ " + ", ".join(fields) + " },")
    lines += ["  },", "}", ""]
    tmp = OUT_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))
    os.replace(tmp, OUT_FILE)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--region", default="eu")
    ap.add_argument("--set", default="B", help="A=PvP, B=PvE (normal), D=RP, E=RP-PvP (Standard: B)")
    ap.add_argument("--faction", default="alliance", choices=["alliance", "horde", "neutral"])
    ap.add_argument("--item", type=int, action="append", default=[], help="zusätzliche Item-ID (mehrfach möglich)")
    args = ap.parse_args()

    house = resolve_house(args.region, args.set, args.faction)
    if not house:
        log("Auktionshaus nicht gefunden (Umbral nicht erreichbar?) – Abbruch, alte Daten bleiben.")
        return 1

    cache = load_cache()
    if cache.get("house") != house:
        cache = {"items": {}}
    cache["house"] = house

    ids = watched_item_ids() | set(args.item) | {int(i) for i in cache["items"]}
    ids = sorted(ids)[:MAX_ITEMS]
    if not ids:
        log("Keine Items: im Addon eine Order anlegen, ausloggen oder /reload, dann erneut ausführen.")
    for item_id in ids:
        entry = cache["items"].get(str(item_id), {})
        cache["items"][str(item_id)] = sync_item(item_id, args.region, house, entry)
        e = cache["items"][str(item_id)]
        log(f"{item_id} {e.get('name') or ''}: {len(e.get('hourly', []))} Stunden-, {len(e.get('daily', []))} Tageswerte")

    save_cache(cache)
    write_lua(cache, args.region, house, args.set, args.faction)
    log(f"Fertig: {len(ids)} Item(s), Haus {house} -> {OUT_FILE}. Data by Umbral Market.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
