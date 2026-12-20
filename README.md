# AzerothMetaTracker (WoW Forever 1.60.x)

Lightweight, **zero-taint** World of Warcraft Forever (`1.60.1+`) Lua addon that records solo and dungeon farming sessions: kills per NPC, looted drops, raw gold, elapsed time, live G/hr HUD, and empirical drop rates.

- **Web Importer & Live AH Session Evaluator:** [azerothmeta.com/addon](https://azerothmeta.com/addon)
- **Live Class Gold Farms:** [azerothmeta.com/gold-farms](https://azerothmeta.com/gold-farms)
- **Open AH Data Feeds:** [azerothmeta.com/open-data](https://azerothmeta.com/open-data)

## Why Zero-Taint for WoW Forever 1.60.1+?

WoW Forever `1.60.1` runs Blizzard's modern combat-restriction engine where registering `COMBAT_LOG_EVENT_UNFILTERED` or mutating `UISpecialFrames` triggers `ADDON_ACTION_BLOCKED` popups.

`AzerothMetaTracker` uses **100% unprotected read-only APIs** (`UNIT_HEALTH` / `UNIT_FLAGS`, `LOOT_READY` / `GetLootSourceInfo`, `CHAT_MSG_COMBAT_XP_GAIN`, `CHAT_MSG_LOOT`, `CHAT_MSG_MONEY`) with corpse GUID deduplication so kills never double-count on delayed looting.

## Installation

1. Download or clone this repository.
2. Copy the `AzerothMetaTracker/` folder into your WoW Forever `_forever_/Interface/AddOns/` directory.
3. Restart WoW or type `/reload`.

## Slash Commands

| Command | Action |
|---|---|
| `/am start` | Start or resume recording a farming session |
| `/am pause` | Pause the active session timer |
| `/am reset` | Archive the current run (up to 10 runs in history) and start fresh |
| `/am export` | Open the copy-ready `AMT1:` export window (`Ctrl+C` -> paste at [azerothmeta.com/addon](https://azerothmeta.com/addon)) |
| `/am history` | Inspect your last 10 archived runs in chat |
| `/am hud` | Toggle the compact floating G/hr HUD |
| `/am help` | Show all slash commands |

You can also drag-and-drop `WTF/Account/<ACCOUNT>/SavedVariables/AzerothMetaTracker.lua` directly into [azerothmeta.com/addon](https://azerothmeta.com/addon) to value every drop against live 24-market AH prices.

## License

MIT License.
