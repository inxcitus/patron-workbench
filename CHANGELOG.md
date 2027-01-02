# Changelog

## Unreleased

- Fixed: the list stayed on loading when the profession window was opened again.
- Fixed: the button for the next order always went through Midnight before Khaz Algar. It now picks the best order across all expansions, by the column the list is sorted by.
- Fixed: clicking an item in the bags could be blocked after the workbench was open.
- The list and its totals stay visible while the orders are refreshed.

## 1.3.0

- The orders of all expansions are shown on one page, with a header per expansion that shows its orders and concentration. Click a header to fold its section, or pick a single expansion from the menu as before.
- Concentration is planned separately for each expansion.
- A loading indicator shows while orders are loaded.
- New setting: the default expansion shown when you open the profession window.
- Orders of the Dragon Isles are no longer listed.
- German translation.

## 1.2.6

- Amounts are rounded to the nearest silver and shown without copper.

## 1.2.5

- Orders that can still raise your skill show the skill-up icon of the default UI after the item name, in the recipe's difficulty color. Hover it for the chance.

## 1.2.4

- The top bar shows how many orders you can craft right now, their total profit and the concentration they use.

## 1.2.3

- Orders with less than 2 hours left show a clock after the item name. Hover it for the exact time left.
- New Show profit percentage setting, off by default. The percentage after the profit is now only shown with it on.

## 1.2.2

- Orders whose learned recipe you have never crafted show the first-craft icon of the default UI after the item name. Hover it for the first-craft bonus.
- The first-craft Moxie is no longer shown for unlearned recipes.

## 1.2.1

- Finishing reagents go to the orders you can craft with the most valuable materials first, the patron's materials included.
- Multicraft reagents are no longer added: the extra items of a proc on a patron order are not yours to keep.
- The release notes on CurseForge and in WowUp show only the latest version.

## 1.2.0

- New Add finishing reagents setting: free finishing slots get soulbound Multicraft, Resourcefulness and Ingenuity reagents from your bags and banks, shown in the Materials column. Click the icon to change it for one order.
- The settings are grouped into General and Additional Materials.
- With ElvUI, the buttons and the expansion dropdown use the ElvUI style.

## 1.1.5

- Craft Next picks orders whose materials are all supplied by the patron first.

## 1.1.4

- Renamed to Patron Order Workbench.

## 1.1.3

- Orders planned with concentration craft with it directly, without the extra Add Conc step.
- Concentration is shown with its cost in the Materials column.
- Chat messages appear only with the new Debug messages setting.

## 1.1.2

- The cast bar is no longer hidden behind the order list when crafting the first order.
- A craft interrupted by moving no longer leaves the order on Working until Refresh is clicked.
- More space between the Materials and Rewards columns.

## 1.1.1

- Updated for World of Warcraft 12.1.7.

## 1.1.0

- An order you do not have all materials for is grayed out.
- Craft Next is only active while at least one order can actually be crafted.
- Clicking an order opens it in the Blizzard order view.
- Craft Next no longer appears in the Blizzard order view, where it covered the Blizzard buttons.
- Orders are highlighted on hover, like the Blizzard order list.
- The row buttons use the Blizzard names in your game language: Start Order, the recipe's craft verb (such as Craft), Cancel Order and Complete Order.
- Craft Next and the row buttons stay disabled until the game has handed over the started order, so a fast second click no longer starts the order again.

## 1.0.0

First release.

- Replaces the list in the Patron tab of the crafting orders with its own list. The Public and Personal tabs stay unchanged.
- Shows each order's crafted item, required materials, rewards and estimated profit, sortable by column.
- Materials you are missing are shown in red.
- Claim, Create and Complete an order from its row, or with Craft Next for the most profitable order you can craft right now.
- Switch the expansion of the patron orders directly from the list.
- Plans concentration across all orders for the required quality or lower material cost.
- Uses Auctionator prices when Auctionator is installed.
- Settings in Options > AddOns > Patron Workbench: profit filter, hide unlearned recipes, use concentration, item icons and tooltips.
- `/pwb` switches back to the Blizzard patron list, `/pwb reset` clears a stuck order state.

Based on PatronQueue by Rolandes-BurningBlade. Layout inspired by Patron Offers by foxlit.
