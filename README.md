# Patron Order Workbench

A World of Warcraft addon that replaces the list in the **Patron** tab of the crafting orders with a sortable list built for crafting patron orders quickly.

![The Patron tab with Patron Order Workbench](assets/Orders.png)

## Features

- Each order shows the crafted item, required materials, rewards and estimated profit, sortable by column.
- A learned recipe you have never crafted shows the first-craft icon after its name, on one of its orders.
- A recipe that can still raise your skill shows the skill-up icon after its name.
- An order with less than 2 hours left shows a clock after its name.
- Materials you are missing are shown in red, and an order you cannot craft with what is in your bags is grayed out.
- Click an order to open it in the Blizzard order view.
- Start, craft, cancel and complete an order from its row, with the same button names as the Blizzard order view, or use **Craft Next** for the next order you can craft right now, preferring orders whose materials the patron supplies, then the sort order of the list across all expansions. Craft Next is only active while at least one order has all its materials.
- See the orders of all expansions on one page, with a header per expansion that shows its orders and concentration and folds its section, or pick a single expansion from the menu above the list.
- The top bar totals the orders you can craft right now: how many, their profit and, for a single expansion, the concentration they use.
- Concentration is planned across all orders of an expansion, for the required quality or a lower material cost.
- Free finishing slots get your soulbound Resourcefulness and Ingenuity reagents, best ones first for the orders with the most valuable materials, without breaking the required quality.
- Prices come from [Auctionator](https://www.curseforge.com/wow/addons/auctionator) when it is installed.

## Installation

Download the zip from the [latest release](https://github.com/inxcitus/patron-workbench/releases/latest), unpack it into `World of Warcraft/_retail_/Interface/AddOns` and restart the game.

## Settings

Press ESC, open **Options > AddOns > Patron Order Workbench**:

**General**

- Default expansion: the last used one, all expansions or a single one
- Profit filter
- Hide unlearned recipes
- Show item icons
- Show profit percentage
- Show tooltips
- Debug messages

**Additional Materials**

- Use concentration
- Add finishing reagents: fills free finishing slots with the soulbound Midnight reagents you have in your bags or banks - Resourcefulness first, then Ingenuity (only with concentration), rarer ones first. Orders you can craft now get them before the others, and among those the orders whose materials are worth the most, the patron's included, since Resourcefulness returns a share of them to you. Multicraft reagents are not used: patron orders do not let you keep the extra items. A reagent that would miss the required quality is left out. Click a reagent icon in the Materials column to pick another one, or none, for that order.

![The Patron Order Workbench settings](assets/Settings.png)

## Commands

- `/pwb` switches between Patron Order Workbench and the Blizzard patron list.
- `/pwb reset` clears a stuck order state.

## Bugs and ideas

Please [open an issue](https://github.com/inxcitus/patron-workbench/issues). Include your game version, profession and, for a Lua error, the full error text (`/console scriptErrors 1` shows it).

## Credits

Based on PatronQueue by Rolandes-BurningBlade. Layout inspired by Patron Offers by foxlit.
