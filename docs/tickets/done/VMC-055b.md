# VMC-055b — Every mob family to and from vanilla worlds

Status: Done
Milestone: M5
Depends on: [VMC-043g](VMC-043g.md), [VMC-055a](VMC-055a.md), VMC-046d and the
VMC-043m slices for their families.

An import makes live mobs of fifteen families (wolves, cats, horses and what came
with them); every other mob stays a compound that only an export reads again. An
export writes ValiMC's own mobs of those fifteen and leaves the rest out, so a
villager bred in ValiMC is gone from the exported world, and so is a boat with
someone's cow in it.

After this ticket every living type ValiMC runs crosses in both directions with
what vanilla saves of it, riders and vehicles included, in all three dimensions.

| Part | Holds |
|---|---|
| [055b1](VMC-055b1.md) | What each family saves, as rows of the one table `/data` and `/summon` read; brains; what a fight left; the check that a family has its rows |
| [055b2](VMC-055b2.md) | Riders on mobs, boats and minecarts; leashed vehicles; bad entities kept aside; an import that streams |
| [055b3](VMC-055b3.md) | The Nether's and the End's regions and entities |

Player files and world data are [VMC-055c](VMC-055c.md).

Client run 6, December 24, 2026: see [055c](VMC-055c.md).
