<img src="docs/logo.png" alt="TotemConflict logo" width="128">

# TotemConflict

WoW Forever addon that warns Shamans when Flametongue Totem and Windfury Totem collide, so your melee don't quietly lose Windfury.

**Download:** [TotemConflict on CurseForge](https://www.curseforge.com/wow/addons/totemconflict)

## Alerts when
- You're about to cast Flametongue while Windfury is active
- Both of your own Windfury and Flametongue totems are down
- Your Windfury buff is replaced by Flametongue

## Features
- Movable on-screen alert with spell icons, adjustable duration and a choice of sounds
- Optional announcements to Say, Party or Raid
- Optional whisper to the shaman who overrode your Windfury, with an editable message
- Options window, Settings menu page and Addon Compartment entry

## Options
<img src="docs/options.png" alt="TotemConflict options window" width="600">

## Install
Copy `TotemConflict.toc`, `TotemConflict.lua` and `TotemConflictIcon.tga` into `World of Warcraft\_forever_\Interface\AddOns\TotemConflict\`, then restart the client.

## Commands
- `/tc`: open options
- `/tc test`: show a test alert
- `/tc unlock`, `/tc lock`, `/tc reset`: move or reset the alert
- `/tc debug`: print troubleshooting info

## Known limitations
- Forever hides some totem and buff data in combat, so detection there can be incomplete. The addon falls back to tracking your own casts, which can't tell if a totem was destroyed or recalled early.
- Blizzard may block Say messages inside instances.

## License
MIT. See [LICENSE](LICENSE).
