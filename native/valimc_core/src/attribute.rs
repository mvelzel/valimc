//! Environment attributes (VMC-053r8) as the rules read them: what `Valimc.World.Attributes`
//! says of a dimension at the moment, and the biomes where it is another value.

/// One attribute's value: everywhere, but for these biomes (by registry id).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Attribute<T> {
    value: T,
    elsewhere: Vec<(u16, T)>,
}

impl<T> Attribute<T> {
    pub fn new(value: T, elsewhere: Vec<(u16, T)>) -> Attribute<T> {
        Attribute { value, elsewhere }
    }

    /// The value where `biome` says one is, which is asked only if it matters.
    pub fn at(&self, biome: impl FnOnce() -> Option<u16>) -> &T {
        if self.elsewhere.is_empty() {
            return &self.value;
        }
        let here = biome();
        self.elsewhere
            .iter()
            .find(|(id, _)| Some(*id) == here)
            .map_or(&self.value, |(_, value)| value)
    }
}

impl<T> From<T> for Attribute<T> {
    fn from(value: T) -> Attribute<T> {
        Attribute::new(value, Vec::new())
    }
}

/// What mobs ask of where they are.
#[derive(Clone, Debug)]
pub struct MobAttributes {
    pub monsters_burn: Attribute<bool>,
    pub piglins_zombify: Attribute<bool>,
    pub snow_golem_melts: Attribute<bool>,
    pub bees_stay: Attribute<bool>,
    /// Whether lava flows and pushes as in the Nether (its dimension's).
    pub fast_lava: Attribute<bool>,
    /// A cat's chance to leave its waking owner a gift.
    pub cat_gift: Attribute<f64>,
    /// How bright the moon's phase is.
    pub moon: Attribute<f64>,
    /// What a villager's schedule says, grown up and as a child.
    pub villager: Attribute<String>,
    pub baby_villager: Attribute<String>,
    /// Whether clouds can be seen, and how high they begin.
    pub cloudy: Attribute<bool>,
    pub clouds: Attribute<f32>,
}

impl Default for MobAttributes {
    /// The attributes' own values.
    fn default() -> MobAttributes {
        MobAttributes {
            monsters_burn: false.into(),
            piglins_zombify: true.into(),
            snow_golem_melts: false.into(),
            bees_stay: false.into(),
            fast_lava: false.into(),
            cat_gift: 0.0.into(),
            moon: 1.0.into(),
            villager: "idle".to_string().into(),
            baby_villager: "idle".to_string().into(),
            cloudy: false.into(),
            clouds: 192.33.into(),
        }
    }
}

/// What the block rules ask of where they work.
#[derive(Clone, Debug, Default)]
pub struct BlockAttributes {
    /// `Level.skyDarken`: 15 less the dimension's sky light level.
    pub sky_darken: i32,
    /// In degrees.
    pub sun_angle: Attribute<f32>,
    /// Whether eyeblossoms open or close, or do as they are.
    pub eyeblossoms: Attribute<Option<bool>>,
    /// Whether creaking hearts are awake.
    pub creakings: Attribute<bool>,
    pub water_evaporates: Attribute<bool>,
    pub fire_burnout: Attribute<bool>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_biome_is_asked_only_where_one_differs() {
        let plain = Attribute::from(3);
        assert_eq!(*plain.at(|| panic!("no biome differs")), 3);
        let mixed = Attribute::new(3, vec![(7, 4)]);
        assert_eq!(*mixed.at(|| Some(7)), 4);
        assert_eq!(*mixed.at(|| Some(8)), 3);
        assert_eq!(*mixed.at(|| None), 3);
    }
}
