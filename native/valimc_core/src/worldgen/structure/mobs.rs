//! What spawning a structure's mobs draws from the level's random
//! (VMC-025f): entities are recorded with the chunk (VMC-042b), not
//! simulated, but their `finalizeSpawn` takes values from the region's
//! random, which later placement in the same chunk shares. Counts follow
//! vanilla at a normal difficulty at the world's start (special multiplier
//! 0, as `WorldGenRegion.getCurrentDifficultyAt` gives then), where nothing
//! is enchanted, picks up loot or breaks doors. What they wear and whether
//! they are babies goes with the entity (VMC-097d).
//!
//! No entity fails generation: a type whose `finalizeSpawn` is not modelled
//! here (only a data pack's template can name one) draws nothing.

use super::super::random::Random;
use super::super::region::Region;
use super::BiomeSet;
use super::place::Ctx;

/// `Mob.finalizeSpawn`: the follow range bonus (a triangle of two doubles)
/// and left-handedness.
fn mob(random: &mut Random) {
    mob_with(random, false);
}

/// `Mob.finalizeSpawn` for a mob that may already have its follow range
/// bonus (a template mob saved with one draws only left-handedness).
fn mob_with(random: &mut Random, bonus: bool) {
    if !bonus {
        random.next_double();
        random.next_double();
    }
    random.next_float();
}

/// The vehicle a mob's `finalizeSpawn` adds before the mob: a baby zombie's
/// chicken, a drowned's zombie nautilus.
pub type Vehicle = Option<&'static str>;

/// What a spawn made of a mob.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Drawn {
    pub vehicle: Vehicle,
    pub baby: bool,
    /// Each slot's item, and its drop chance where that is not the default.
    pub equipment: Vec<(&'static str, &'static str, Option<f32>)>,
}

impl Drawn {
    fn wear(&mut self, slot: &'static str, item: &'static str) {
        self.equipment.push((slot, item, None));
    }

    /// The SNBT `nbt` (None: nothing) with what was drawn beside it, by
    /// vanilla's names.
    pub fn over(&self, nbt: Option<&str>) -> Option<String> {
        let mut text = nbt.unwrap_or("{}").to_string();
        let list = |entries: Vec<String>| entries.join(",");
        let items = self
            .equipment
            .iter()
            .map(|(slot, item, _)| format!("{slot}:{{id:\"{item}\",count:1}}"));
        let chances = self
            .equipment
            .iter()
            .filter_map(|(slot, _, chance)| chance.map(|c| format!("{slot}:{c:?}f")));
        within(&mut text, "equipment", &list(items.collect()));
        within(&mut text, "drop_chances", &list(chances.collect()));
        if self.baby && !text.contains("IsBaby:1b") {
            insert(&mut text, 1, "IsBaby:1b");
        }
        (text != "{}").then_some(text)
    }
}

/// `entries` put into the compound `name` of the SNBT compound `text`.
fn within(text: &mut String, name: &str, entries: &str) {
    if entries.is_empty() {
        return;
    }
    let open = format!("{name}:{{");
    match text.find(&open) {
        Some(at) => insert(text, at + open.len(), entries),
        None => insert(text, 1, &format!("{open}{entries}}}")),
    }
}

/// `entries` put at `at`, just inside a compound.
fn insert(text: &mut String, at: usize, entries: &str) {
    let more = if text[at..].starts_with('}') { "" } else { "," };
    text.insert_str(at, &format!("{entries}{more}"));
}

/// `finalizeSpawn` of a template's entity (`StructureTemplate.placeEntities`
/// with finalized entities, VMC-025f3) from its type and SNBT; entities that
/// are not mobs draw nothing.
pub fn finalize_template(region: &mut Region, kind: &str, snbt: &str) -> Drawn {
    let bonus = snbt.contains("\"minecraft:random_spawn_bonus\"");
    let random = &mut region.random;
    let mut drawn = Drawn::default();
    match kind {
        // A camel's memories and attributes draw nothing.
        "minecraft:villager"
        | "minecraft:iron_golem"
        | "minecraft:allay"
        | "minecraft:witch"
        | "minecraft:evoker"
        | "minecraft:piglin_brute"
        | "minecraft:camel" => mob_with(random, bonus),
        // After `Mob`: the variant (any of eleven at a full moon, the
        // attributes' default), then the sound variant.
        "minecraft:cat" => {
            mob_with(random, bonus);
            random.next_int_bounded(11);
            random.next_int_bounded(2);
        }
        // The variant (one per climate) and the sound variant, then `Mob`.
        "minecraft:cow" => {
            random.next_int_bounded(1);
            random.next_int_bounded(2);
            mob_with(random, bonus);
        }
        "minecraft:pig" => {
            random.next_int_bounded(1);
            random.next_int_bounded(3);
            mob_with(random, bonus);
        }
        // `SheepColorSpawnRules`: a colour of weight 100, where every
        // climate's first four (18) are single colours and the common one
        // draws again between white (499) and pink (1).
        "minecraft:sheep" => {
            if random.next_int_bounded(100) >= 18 {
                random.next_int_bounded(500);
            }
            mob_with(random, bonus);
        }
        // Variant and markings, then `randomizeAttributes`: health (two
        // ints), speed and jump strength (three doubles each).
        "minecraft:horse" => {
            random.next_int_bounded(7);
            random.next_int_bounded(5);
            random.next_int_bounded(8);
            random.next_int_bounded(9);
            for _ in 0..6 {
                random.next_double();
            }
            mob_with(random, bonus);
        }
        // A baby one time in five.
        "minecraft:hoglin" => {
            random.next_float();
            mob_with(random, bonus);
        }
        // A bastion's piglin: its hunting cooldown (30–120 s), golden armour
        // pieces a tenth of the time each (adults), the enchantment chance of
        // its weapon and of each armour piece, then `Mob`.
        "minecraft:piglin" => {
            random.next_int_bounded(1801);
            if !snbt.contains("IsBaby:1b") {
                for (slot, item) in [
                    ("head", "minecraft:golden_helmet"),
                    ("chest", "minecraft:golden_chestplate"),
                    ("legs", "minecraft:golden_leggings"),
                    ("feet", "minecraft:golden_boots"),
                ] {
                    if random.next_float() < 0.1 {
                        drawn.wear(slot, item);
                    }
                }
            }
            if snbt.contains("mainhand:{") {
                random.next_float();
            }
            for _ in &drawn.equipment {
                random.next_float();
            }
            mob_with(random, bonus);
        }
        "minecraft:zombie_villager" => return zombie(random, bonus),
        _ => {}
    }
    drawn
}

/// `Zombie.finalizeSpawn` (a template's zombie villager): `Mob`, loot
/// pickup, a baby (and a jockey's chances), door breaking, armour and weapon
/// chances, the weapon's enchantment chance, Halloween heads.
fn zombie(random: &mut Random, bonus: bool) -> Drawn {
    let mut drawn = Drawn::default();
    mob_with(random, bonus);
    random.next_float();
    (drawn.baby, drawn.vehicle) = baby_jockey(random);
    random.next_float();
    // `Mob.populateDefaultEquipmentSlots` (no armour at the world's start),
    // then a sword, spear or shovel a hundredth of the time.
    random.next_float();
    if random.next_float() < 0.01 {
        let weapon = match random.next_int_bounded(6) {
            0 => "minecraft:iron_sword",
            1 => "minecraft:iron_spear",
            _ => "minecraft:iron_shovel",
        };
        drawn.wear("mainhand", weapon);
        random.next_float();
    }
    halloween(random, &mut drawn);
    drawn
}

/// A quarter wear a pumpkin on Halloween, which never drops.
fn halloween(random: &mut Random, drawn: &mut Drawn) {
    if is_halloween() && random.next_float() < 0.25 {
        let head = if random.next_float() < 0.1 {
            "minecraft:jack_o_lantern"
        } else {
            "minecraft:carved_pumpkin"
        };
        drawn.equipment.push(("head", head, Some(0.0)));
    }
}

/// A zombie's baby chance and, for a baby, its chicken jockey's: a nearby
/// chicken to ride (a generating region lists no entities), else a new one
/// a twentieth of the time, whose `finalizeSpawn` follows (as a cow's: its
/// variant of the climate, its sound variant, then `Mob`'s).
fn baby_jockey(random: &mut Random) -> (bool, Vehicle) {
    let baby = random.next_float() < 0.05;
    if !baby || random.next_float() < 0.05 || random.next_float() >= 0.05 {
        return (baby, None);
    }
    random.next_int_bounded(1);
    random.next_int_bounded(2);
    mob(random);
    (true, Some("minecraft:chicken"))
}

/// `finalizeSpawn` of a mob a structure spawns, by entity type.
pub fn finalize(c: &mut Ctx, kind: &str) -> Drawn {
    let random = &mut c.region.random;
    let mut drawn = Drawn::default();
    match kind {
        "minecraft:witch" | "minecraft:evoker" | "minecraft:allay" | "minecraft:elder_guardian" => {
            mob(random)
        }
        // The cat's variant (one of the variants that pass, the black ones
        // in a swamp hut) and its sound variant (classic or royal).
        "minecraft:cat" => {
            mob(random);
            random.next_int_bounded(1);
            random.next_int_bounded(2);
        }
        // An iron axe, then the chance to enchant it.
        "minecraft:vindicator" => {
            mob(random);
            drawn.wear("mainhand", "minecraft:iron_axe");
            random.next_float();
        }
        _ => {}
    }
    drawn
}

/// `Drowned.finalizeSpawn` over `Zombie.finalizeSpawn`: the vehicle it
/// rides, a chicken (a baby jockey) or a zombie nautilus (outside `frequent`
/// biomes, an adult with a trident half the time), whose own `finalizeSpawn`
/// follows.
pub fn finalize_drowned(c: &mut Ctx, pos: [i32; 3], frequent: &BiomeSet) -> Drawn {
    let random = &mut c.region.random;
    let mut drawn = Drawn::default();
    mob(random);
    // Picking up loot, then a baby (and its chicken jockey).
    random.next_float();
    (drawn.baby, drawn.vehicle) = baby_jockey(random);
    // Breaking doors, then the trident or fishing rod and its enchantment.
    random.next_float();
    let mut trident = false;
    if random.next_float() > 0.9 {
        trident = random.next_int_bounded(16) < 10;
        drawn.wear(
            "mainhand",
            if trident {
                "minecraft:trident"
            } else {
                "minecraft:fishing_rod"
            },
        );
        random.next_float();
    }
    halloween(random, &mut drawn);
    // A nautilus shell, which always drops, then a zombie nautilus to ride
    // for some with a trident.
    if random.next_float() < 0.03 {
        drawn
            .equipment
            .push(("offhand", "minecraft:nautilus_shell", Some(2.0)));
    }
    if !(trident && random.next_float() < 0.5 && !drawn.baby)
        || frequent.contains(c.region.biome(pos))
    {
        return drawn;
    }
    // `ZombieNautilus.finalizeSpawn`: its variant (the one of the highest
    // priority that the biome allows), the attack cooldown memory
    // (2,400–3,600 ticks), then `Mob.finalizeSpawn` (adults only, no baby
    // chance for the first of a group).
    let random = &mut c.region.random;
    random.next_int_bounded(1);
    random.next_int_bounded(1201);
    mob(random);
    drawn.vehicle = Some("minecraft:zombie_nautilus");
    drawn
}

/// `SpecialDates.isHalloween`: October 31 (by the system clock, in UTC).
fn is_halloween() -> bool {
    let days = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() / 86_400)
        .unwrap_or(0) as i64;
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    month == 10 && day == 31
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_was_drawn_goes_beside_a_templates_own() {
        let mut drawn = Drawn::default();
        assert_eq!(drawn.over(None), None);
        assert_eq!(drawn.over(Some("{A:1b}")).unwrap(), "{A:1b}");
        drawn.wear("head", "minecraft:golden_helmet");
        drawn
            .equipment
            .push(("offhand", "minecraft:nautilus_shell", Some(2.0)));
        drawn.baby = true;
        assert_eq!(
            drawn.over(None).unwrap(),
            "{IsBaby:1b,drop_chances:{offhand:2.0f},equipment:{head:{id:\"minecraft:golden_helmet\",\
             count:1},offhand:{id:\"minecraft:nautilus_shell\",count:1}}}"
        );
        let own = "{equipment:{mainhand:{id:\"minecraft:crossbow\",count:1}},IsBaby:1b}";
        drawn.equipment.pop();
        assert_eq!(
            drawn.over(Some(own)).unwrap(),
            "{equipment:{head:{id:\"minecraft:golden_helmet\",count:1},\
             mainhand:{id:\"minecraft:crossbow\",count:1}},IsBaby:1b}"
        );
    }
}
