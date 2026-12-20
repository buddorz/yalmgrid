# yalmgrid

An [Ashita v4](https://www.ashitaxi.com/) addon for Final Fantasy XI that:

- draws a grid on the ground around your character, measured in yalms, and
- keeps a map of the zone showing which grid squares you've explored.

The grid is drawn in world space using the game's own camera. When you zoom out, rotate or move the camera, the cells shrink and turn with the ground.

## Install

Copy the `yalmgrid` folder into your Ashita `addons` folder, then in game:

```
/addon load yalmgrid
```

## Commands

`/ygrid` works in place of `/yalmgrid`.

| Command | What it does |
| --- | --- |
| `/yalmgrid` | Turn the ground grid on or off |
| `/yalmgrid config` | Open the settings window |
| `/yalmgrid size <yalms>` | Cell size (default 10) |
| `/yalmgrid radius <yalms>` | How far the grid reaches (default and max 20) |
| `/yalmgrid anchor world\|player` | Line up cells with fixed world positions, or centre them on you |
| `/yalmgrid rings` | Turn the range rings on or off |
| `/yalmgrid map` | Open or close the explored map window |
| `/yalmgrid track` | Turn recording explored squares on or off |

## Explored map

The map window shows the current zone's map from the game's own data files. Explored squares are shaded on top.

- Every square you walk into is recorded at the cell size you're using at the time.
- Changing the cell size only affects squares recorded from then on.
- Scroll to zoom, and drag with the left mouse button to pan.
- **Follow** keeps the map centred on you, **Fit** shows the whole map, and **Reset floor** clears the current floor's progress. Reset needs a second click to confirm.
- Zoom and position are kept across reloads.

Progress is saved for each character, zone and floor in:

```
<Ashita>\config\addons\yalmgrid\<Name>_<ServerId>\squares\<zone>_<floor>.txt
```

New squares are held in memory and added to the file in small batches. A batch is written every minute or every 100 squares, and also when you zone, change floor, log out or unload the addon. This keeps disk writes small and infrequent.

## Credits

- The memory patterns for the client's map table and floor lookup, and the map file layout, are community-documented FFXI client details. Thanks to the Ashita community, and to [boussole](https://github.com/loonsies/boussole) by loonsies, whose map addon showed how they fit together.
- The 50-yalm render distance referenced in the code comes from [LandSandBoat](https://github.com/LandSandBoat/server).
