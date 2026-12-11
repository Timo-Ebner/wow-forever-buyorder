# Buy Order: auction house buy orders for WoW: Forever

**Buy Order** is a World of Warcraft addon for **WoW: Forever** that adds *buy orders* to the auction house. You choose an item, a **maximum price per unit** and a **gold budget**. The addon finds every listing at or below your price and buys it until the budget is spent. A price analysis panel helps you pick those numbers, with charts and a weekday × hour heatmap built from [Umbral Market](https://umbralmarket.com/forever) data.

---

## Features

| | |
|---|---|
| 🛒 **Buy orders** | For each item you set a max price per unit (gold / silver / copper) and a total budget. The addon remembers how much it has spent and stops when the budget is used up. You can switch orders on and off, edit them and delete them. |
| 🔎 **Item search by name** | Type part of a name. The addon searches the auction house and shows the matches to pick from, so you never need an item ID. Drag & drop and shift-click also work. |
| 👁 **Auto-watch** | While the Buy Orders window is open, the addon rescans your active orders about twice per second (as fast as the auction house throttle allows). When a listing at or below your max price shows up, a popup shows the item, quantity, unit price and total. Click **Buy** to approve, or **Skip** to ignore that listing. |
| ⚡ **Fast buying** | **Scan** builds a purchase queue: the cheapest listings first, within your price and budget, and never more than the gold you carry. You then press one button or key per purchase. Commodities (stackable goods) are bought in bulk: one press gets a price quote, a second press confirms it. If the price went up in the meantime, the purchase is skipped. |
| 📊 **Analysis panel** | Market prices, a profit calculation that includes the 5 % auction house cut, a price comparison bar chart, a 14-day price trend and a **weekday × hour heatmap** showing when the item is cheapest (buy) and most expensive (sell). It names the best buy and sell windows. |
| 🧮 **Calculator** | Handles money directly, e.g. `200 × 1g 50s`. One click copies the result into the price or budget field. |
| 🔄 **Hourly market data** | A small sync script fetches price history from Umbral Market every hour and makes it available to the addon. |

### What the addon does *not* do

Blizzard requires a real **click or key press for every auction purchase**. An addon is not allowed to buy on its own, and doing so would count as botting. Buy Order automates everything else: searching, filtering, sorting, budgeting and price checks. You only press the key or click **Buy** in the auto-watch popup. Bind **Buy next** to a key and keep pressing it. When the queue is empty, the next press starts a fresh scan.

---

## How it works

```
 umbralmarket.com ──(hourly, tools/umbral_sync.py)──▶ UmbralData.lua ──(/reload)──▶ addon
                                                                                     │
 auction house ◀── scan / buy (one key press per purchase) ─────────────────────────┤
                                                                                     │
 your own scans ──▶ SavedVariables (BuyOrderDB) ──▶ heatmap, trend, calculation ◀───┘
```

* **Addons cannot access the internet.** The sync script runs outside the game. It writes `UmbralData.lua` into the addon folder, and WoW loads that file on login or after `/reload`.
* The script syncs only the items you care about: those with a buy order or with your own price records. It reads them from the addon's SavedVariables.
* While the auction house is open, the addon also records the lowest price itself. This happens on open, every 15 minutes, and whenever you look at a watched item. Those records go into the heatmap alongside the Umbral data.

---

## Installation

### 1. Install the addon

Clone or download this repository into your WoW: Forever addon folder. The folder **must be named `BuyOrder`**.

```bash
# macOS (default install location)
cd "/Applications/World of Warcraft/_forever_/Interface/AddOns"
git clone https://github.com/Timo-Ebner/wow-forever-buyorder.git BuyOrder
```

```powershell
# Windows (adjust the path to your installation)
cd "C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns"
git clone https://github.com/Timo-Ebner/wow-forever-buyorder.git BuyOrder
```

Without git: **Code → Download ZIP**, extract it, and rename the folder to `BuyOrder`.

### 2. Set up the hourly price sync (optional, recommended)

The addon works without this step, but you then lose the market data, the Umbral heatmap and the profit calculation. The script needs **Python 3.9+** and uses only the standard library, so no packages are required.

**First run** (also creates `UmbralData.lua`):

```bash
python3 tools/umbral_sync.py                          # EU, PvE (set B), Alliance
python3 tools/umbral_sync.py --set A --faction horde  # other realm type / faction
python3 tools/umbral_sync.py --item 2592              # add items by ID
```

| `--set` | Realm type |
|---|---|
| `A` | PvP |
| `B` | PvE / Normal (default) |
| `D` | Roleplay |
| `E` | Roleplay PvP |

`--faction` accepts `alliance` (default), `horde` or `neutral` (the Blackwater auction house). Use `--region us` for US realms.

**Run it every hour**

* **macOS:** install a LaunchAgent. It runs right away and then hourly. Any arguments you add are passed on to the sync script:
  ```bash
  tools/install_sync.sh                          # defaults
  tools/install_sync.sh --set A --faction horde  # custom
  tools/install_sync.sh --uninstall              # remove it again
  ```
  The log is written to `~/Library/Logs/BuyOrderUmbralSync.log`.
* **Windows:** create a Task Scheduler task that runs hourly:
  ```powershell
  schtasks /Create /SC HOURLY /TN "BuyOrder Umbral Sync" /TR "py -3 \"C:\...\AddOns\BuyOrder\tools\umbral_sync.py\""
  ```
* **Linux / Wine:** add a crontab entry:
  ```cron
  0 * * * * python3 "/path/to/AddOns/BuyOrder/tools/umbral_sync.py" >> ~/buyorder_sync.log 2>&1
  ```

### 3. In game

1. Restart WoW or type `/reload`, then check that **Buy Order** is enabled in the AddOns list.
2. Open the auction house. The **Buy Orders** window appears next to it.
3. **Bind a key:** Options → Keybindings → AddOns → *Buy next / Scan*.

---

## Usage

1. **Find an item.** Type a name into the search field and press Enter, then pick the item from the result list.
2. **Set the price and budget.** Enter the max price per unit and the total budget in gold / silver / copper. The info panel updates as you type. It shows the expected profit and a **recommended max price** that leaves a 15 % safety margin.
3. **Save the order.** Click **Save order**.
4. **Buy.** Press your key or the big button repeatedly: *Scan* → *Buy* / *Request price* → *Confirm* → … When the queue is empty, the next press scans again.
5. **Or let it watch.** With **Auto-watch** ticked (the default), keep the window open. As soon as a matching listing appears, a popup asks you to approve it:
   * **Buy**: buys the listing. For commodities, the first click gets a price quote and a second click on **Confirm** buys.
   * **Skip**: ignores this listing. A skipped commodity is ignored for 60 seconds.
   * **✕**: turns auto-watch off.

   After each purchase the popup moves on to the next listing in the queue. When the queue is empty, watching resumes.

| Slash command | Action |
|---|---|
| `/bo` or `/buyorder` | show or hide the window |
| `/bo scan` | scan all active orders |
| `/bo buy` | run the next purchase step |
| `/bo auto` | turn auto-watch on or off |

### The analysis panel

Click an order, or select an item, to open it.

* **Market prices:** lowest listing, quantity listed, market value, median, 30-day average, average sale price, sale rate and units sold per day.
* **Calculation:**
  * your max price, the target sale price, and the net amount after the 5 % cut;
  * profit per unit and margin;
  * how many units the budget covers and the total profit;
  * the break-even purchase price;
  * a recommended max price.
* **Price comparison:** a bar chart of your max price, the lowest listing, the market value, the average sale price and the net amount.
* **Trend:** daily lows over the last 14 days.
* **Heatmap:** the price compared with the surrounding days, by weekday and hour. Green is cheap (buy), red is expensive (sell). Hover a cell for details. Below the heatmap, the panel names the best 3-hour windows to buy and to sell.

---

## Data, privacy & credits

* Price data: **[Data by Umbral Market](https://umbralmarket.com/forever)**. The API is free and needs no key, but its [terms](https://umbralmarket.com/forever/developers#terms) apply:
  * show attribution wherever prices appear (the addon does this in its panel);
  * keep requests gentle (hourly is enough);
  * do not republish the data as your own feed.

  For these reasons the generated `UmbralData.lua` and `tools/umbral_cache.json` are **not** part of this repository, and you should not commit them.
* The sync script sends requests only to `umbralmarket.com`. Those requests contain item IDs and the region / auction house; they contain no account or character data. The script reads your SavedVariables only on your machine, and only to find which item IDs to sync.
* The addon itself makes no network connections. WoW does not allow that.
* The sales figures (sale rate, units sold per day, average sale price) are TradeSkillMaster region statistics, published by Umbral Market.

## Limitations

* Auto-watch searches share the auction house's search results with the regular auction house window. While it is running, the regular window may briefly show the watched item's listings in place of your own search. Untick **Auto-watch** while you browse.
* Each scan looks only at the first page of auction results. If there are many cheap listings, a second scan picks up the rest.
* For gear with variants (item level or suffix), the item search may be incomplete.
* New Umbral data appears in game only after `/reload` or a re-login, because WoW reads addon files only then.
* WoW: Forever's auction API is not officially documented by Blizzard, so its behaviour may change.

## License

[MIT](LICENSE). World of Warcraft and WoW: Forever are trademarks of Blizzard Entertainment. This project is not affiliated with Blizzard or Umbral Market.
