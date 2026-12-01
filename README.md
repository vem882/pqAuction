# PandaQuest Auction

> Optional auction scanning, market observations and private listing history for PandaQuest.

**Related projects:** [PandaQuest](https://github.com/vem882/pandaquest) · [PandaQuest DB](https://github.com/vem882/pqDB) · [PandaBase](https://pd.zroot.it)

PandaQuest Auction adds price scanning and private auction history to [PandaQuest](https://github.com/vem882/pandaquest). It supports Mists of Pandaria Classic, Classic Era, The Burning Crusade Classic Anniversary and WoW Forever. Available price, quantity and seller observations depend on the game client's auction APIs.

## Install

Install **PandaQuest**, **PandaQuest DB** and **PandaQuest Auction** in the same WoW client. Use matching versions from the [PandaQuest releases](https://github.com/vem882/pandaquest/releases) or the CurseForge app. For manual installation, extract all three addons into the client's `Interface/AddOns` folder so the extension's TOC is at `AddOns/PandaQuestAuction/PandaQuestAuction.toc`. Restart WoW after installing or updating the addons.

PandaQuest Auction requires PandaQuest and is optional for questing. Auctionator, TradeSkillMaster and the separate PandaQuest Sync app are optional.

## In the game

- Open the auction house and select its **PQ** tab. Scans run in a separate, draggable window in the middle of the screen, so the auction house's own pages, search and filters stay usable. Run a full scan or choose **Find missing prices** to work through items lacking recent shared observations. The same window can be opened from the **PandaQuest → Auction** tab; ESC or the close button dismisses it, and its position is remembered.
- Use `/pq price <item name, ID, or link>` to see quotes from Auctionator or TradeSkillMaster, if available. Shift-click an item into the command to resolve duplicate names. Add `--share` to queue a quote when quest telemetry is enabled.
- In **PandaQuest → Options → Sync & Privacy**, turn on **Share completed Auctionator scans** to share supported full scans. This choice is separate from quest telemetry.
- Enable **Record my auctions privately** to keep your listings and settled sale receipts. Visit the auction house's Auctions tab and open your mailbox to collect the information available in the client.

A reload or logout saves the observations. [PandaQuest Sync](https://pd.zroot.it/setup) sends them to [PandaBase](https://pd.zroot.it/) if you have set it up. Public price observations and private listings use separate storage. The existing settings and pending data remain in PandaQuest's SavedVariables so upgrades keep them and Sync reads the same files.

## Development

PandaQuest Auction contains the auction UI, native scanner, Auctionator capture, private auction capture and local price commands. `Database/Overrides/AuctionMissing.lua` is generated from the verified PandaBase production mirror and automatically refreshed every 10 minutes. The [PandaQuest repository](https://github.com/vem882/pandaquest) builds and releases the compatible packages together.


## Licence

GPL-3.0. See [LICENSE](LICENSE). World of Warcraft is a trademark of Blizzard Entertainment. PandaQuest Auction is an unofficial fan project.

The addon icon combines the PandaQuest logo with the WoW texture `INV_MISC_COIN_01`. The game artwork belongs to Blizzard Entertainment.

Each release includes a generated `CHANGELOG.md` in the addon folder. The same added, changed and removed sections appear on GitHub and CurseForge.

## Credits and data provenance

Quest, item and category context comes from the versioned PandaQuest DB, which is built from
[Questie](https://github.com/Questie/Questie), [QuestieDB](https://github.com/Questie/QuestieDB)
and community-data practices documented by [QuestieTrace](https://github.com/Questie/QuestieTrace).
Thank you to the Questie community for the research that makes this ecosystem possible.

Auction observations are opt-in and contain market aggregates rather than seller identities. The
PandaBase community validates incoming observations before publishing shared price information.
