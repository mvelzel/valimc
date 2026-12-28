//! Material rules (VMC-024b): vanilla's `ChunkTerrainBuilder`, which gives
//! each solid block of the noise terrain its material by the noise settings'
//! rule (stone, surface, bedrock and ore veins), leaves out what is carved,
//! and extends eroded badlands pillars and frozen-ocean icebergs.
//!
//! Rules read their context lazily as vanilla's `MaterialRuleContext` does:
//! noises once per column or block, biomes from the chunk's blocks,
//! and densities through the noise chunk's cached sampling context, after the
//! ore-vein volumes vanilla samples when it compiles the rule.

use std::collections::HashMap;
use std::sync::{Arc, LazyLock};

use super::carver::CarvingMask;
use super::compiler::BlockFacts;
use super::java::floor_f32;
use super::json::Json;
use super::noise::{Simplex, Stack};
use super::random::{Positional, Random};
use super::sampler::{Context, Sampler};
use super::terrain::{Aquifer, FilledChunk, NoiseColumn, NoiseTerrain, SOLID};
use super::volume::Volume;

/// `DimensionType.WAY_BELOW_MIN_Y`.
const WAY_BELOW_MIN_Y: i32 = -32512;

// ---------------------------------------------------------------- biomes

/// A biome's climate, as surfaces read it.
#[derive(Clone, Copy, Debug)]
pub struct BiomeClimate {
    pub temperature: f32,
    /// `temperature_modifier: frozen`.
    pub frozen: bool,
}

/// The biome registry: names and climates, indexed in registry order.
#[derive(Clone, Debug, Default)]
pub struct Biomes {
    pub names: Vec<String>,
    pub climate: Vec<BiomeClimate>,
    index: HashMap<String, u16>,
}

impl Biomes {
    pub fn parse(json: &Json) -> Result<Biomes, String> {
        let mut biomes = Biomes::default();
        for (name, entry) in json.entries()? {
            let frozen = match entry.get("temperature_modifier") {
                None => false,
                Some(m) => match m.as_str()? {
                    "none" => false,
                    "frozen" => true,
                    other => return Err(format!("unknown temperature modifier {other}")),
                },
            };
            biomes.index.insert(name.clone(), biomes.names.len() as u16);
            biomes.names.push(name.clone());
            biomes.climate.push(BiomeClimate {
                temperature: entry.field("temperature")?.as_f64()? as f32,
                frozen,
            });
        }
        Ok(biomes)
    }

    pub fn id(&self, name: &str) -> Result<u16, String> {
        self.index
            .get(name)
            .copied()
            .ok_or_else(|| format!("unknown biome {name}"))
    }
}

/// Vanilla's global temperature noises (`Biome.TEMPERATURE_NOISE`,
/// `FROZEN_TEMPERATURE_NOISE` and `BIOME_INFO_NOISE`).
struct TemperatureNoises {
    temperature: Simplex,
    frozen: [(Simplex, f64, f32); 3],
    info: Simplex,
}

static TEMPERATURE_NOISES: LazyLock<TemperatureNoises> = LazyLock::new(|| {
    let mut frozen_random = Random::legacy(3456);
    let a = Simplex::new(&mut frozen_random, true);
    let b = Simplex::new(&mut frozen_random, true);
    let c = Simplex::new(&mut frozen_random, true);
    TemperatureNoises {
        temperature: Simplex::new(&mut Random::legacy(1234), true),
        frozen: [
            (a, 1.0, 0.14285715),
            (b, 0.5, 0.2857143),
            (c, 0.25, 0.5714286),
        ],
        info: Simplex::new(&mut Random::legacy(2345), true),
    }
});

/// `Biome.BIOME_INFO_NOISE.get(x, z)`.
pub fn biome_info_noise(x: f64, z: f64) -> f32 {
    TEMPERATURE_NOISES.info.get_2d(x, z)
}

/// `Biome.getTemperature`: the frozen modifier, then cooling above the snow
/// line.
pub fn temperature(climate: &BiomeClimate, x: i32, y: i32, z: i32, sea_level: i32) -> f32 {
    let noises = &*TEMPERATURE_NOISES;
    let mut adjusted = climate.temperature;
    if climate.frozen {
        let mut large = 0.0f32;
        for (noise, frequency, amplitude) in &noises.frozen {
            large +=
                amplitude * noise.get_2d(x as f64 * 0.05 * frequency, z as f64 * 0.05 * frequency);
        }
        let large = (large * 7.0) as f64;
        let edge = noises.info.get_2d(x as f64 * 0.2, z as f64 * 0.2) as f64;
        if large + edge < 0.3 && (noises.info.get_2d(x as f64 * 0.09, z as f64 * 0.09) as f64) < 0.8
        {
            adjusted = 0.2;
        }
    }
    let snow_level = sea_level + 17;
    if y > snow_level {
        let v = noises
            .temperature
            .get_2d((x as f32 / 8.0) as f64, (z as f32 / 8.0) as f64)
            * 8.0;
        adjusted - (v + y as f32 - snow_level as f32) * 0.05 / 40.0
    } else {
        adjusted
    }
}

// ---------------------------------------------------------------- data

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Anchor {
    Absolute(i32),
    AboveBottom(i32),
    BelowTop(i32),
    SeaLevel(i32),
}

impl Anchor {
    pub(crate) fn parse_json(json: &Json) -> Result<Anchor, String> {
        Anchor::parse(json)
    }

    fn parse(json: &Json) -> Result<Anchor, String> {
        let [(key, value)] = json.entries()? else {
            return Err("a vertical anchor has one field".into());
        };
        let n = value.as_i32()?;
        match key.as_str() {
            "absolute" => Ok(Anchor::Absolute(n)),
            "above_bottom" => Ok(Anchor::AboveBottom(n)),
            "below_top" => Ok(Anchor::BelowTop(n)),
            "relative_to_sea_level" => Ok(Anchor::SeaLevel(n)),
            other => Err(format!("unknown vertical anchor {other}")),
        }
    }

    /// `VerticalAnchor.resolveY` against a generation context.
    pub fn resolve(self, min_y: i32, depth: i32, sea_level: i32) -> i32 {
        match self {
            Anchor::Absolute(y) => y,
            Anchor::AboveBottom(n) => min_y + n,
            Anchor::BelowTop(n) => depth - 1 + min_y - n,
            Anchor::SeaLevel(n) => sea_level + n,
        }
    }
}

#[derive(Clone, Debug)]
pub enum Condition {
    Biome(Vec<u16>),
    Noise {
        noise: String,
        min: f64,
        max: f64,
        three_d: bool,
    },
    VerticalGradient {
        random: String,
        true_below: Anchor,
        false_above: Anchor,
    },
    Y {
        anchor: Anchor,
        multiplier: i32,
        add_stone_depth: bool,
    },
    Water {
        offset: i32,
        multiplier: i32,
        add_stone_depth: bool,
    },
    Temperature,
    Steep,
    Not(Box<Condition>),
    Hole,
    AbovePreliminarySurface,
    StoneDepth {
        offset: i32,
        add_surface_depth: bool,
        secondary_range: i32,
        ceiling: bool,
    },
    Ref(String),
}

#[derive(Clone, Debug)]
pub enum Rule {
    Block(u16),
    Bandlands,
    Sequence(Vec<Rule>),
    Condition(Condition, Box<Rule>),
    OreVein {
        ore: u16,
        raw_ore: u16,
        filler: u16,
        raw_ore_chance: f32,
        density: super::density::Df,
        richness: super::density::Df,
        gap: super::density::Df,
    },
    Ref(String),
}

fn kind(json: &Json) -> Result<String, String> {
    let t = json.field("type")?.as_str()?;
    Ok(t.strip_prefix("minecraft:").unwrap_or(t).to_string())
}

fn state(json: &Json, key: &str) -> Result<u16, String> {
    u16::try_from(json.field(key)?.as_i32()?).map_err(|_| format!("bad state id in {key}"))
}

impl Condition {
    pub fn parse(json: &Json, biomes: &Biomes) -> Result<Condition, String> {
        if let Json::String(id) = json {
            return Ok(Condition::Ref(super::density::identifier(id)));
        }
        let int = |key: &str| json.field(key)?.as_i32();
        let flag = |key: &str| json.field(key)?.as_bool();
        Ok(match kind(json)?.as_str() {
            "biome" => {
                // A holder set: one identifier or a list of them.
                let field = json.field("biome_is")?;
                let names = match field {
                    Json::String(_) => std::slice::from_ref(field),
                    other => other.as_array()?,
                };
                Condition::Biome(
                    names
                        .iter()
                        .map(|b| biomes.id(&super::density::identifier(b.as_str()?)))
                        .collect::<Result<_, _>>()?,
                )
            }
            "noise_threshold" => Condition::Noise {
                noise: super::density::identifier(json.field("noise")?.as_str()?),
                min: json.field("min_threshold")?.as_f64()?,
                max: json.field("max_threshold")?.as_f64()?,
                three_d: json.get("is_3d").map_or(Ok(false), Json::as_bool)?,
            },
            "vertical_gradient" => Condition::VerticalGradient {
                random: super::density::identifier(json.field("random_name")?.as_str()?),
                true_below: Anchor::parse(json.field("true_at_and_below")?)?,
                false_above: Anchor::parse(json.field("false_at_and_above")?)?,
            },
            "y_above" => Condition::Y {
                anchor: Anchor::parse(json.field("anchor")?)?,
                multiplier: int("surface_depth_multiplier")?,
                add_stone_depth: flag("add_stone_depth")?,
            },
            "water" => Condition::Water {
                offset: int("offset")?,
                multiplier: int("surface_depth_multiplier")?,
                add_stone_depth: flag("add_stone_depth")?,
            },
            "temperature" => Condition::Temperature,
            "steep" => Condition::Steep,
            "not" => Condition::Not(Box::new(Condition::parse(json.field("invert")?, biomes)?)),
            "hole" => Condition::Hole,
            "above_preliminary_surface" => Condition::AbovePreliminarySurface,
            "stone_depth" => Condition::StoneDepth {
                offset: int("offset")?,
                add_surface_depth: flag("add_surface_depth")?,
                secondary_range: int("secondary_depth_range")?,
                ceiling: match json.field("surface_type")?.as_str()? {
                    "floor" => false,
                    "ceiling" => true,
                    other => return Err(format!("unknown surface type {other}")),
                },
            },
            other => return Err(format!("unknown material condition {other}")),
        })
    }
}

impl Rule {
    pub fn parse(json: &Json, biomes: &Biomes) -> Result<Rule, String> {
        if let Json::String(id) = json {
            return Ok(Rule::Ref(super::density::identifier(id)));
        }
        Ok(match kind(json)?.as_str() {
            "block" => Rule::Block(state(json, "result_state")?),
            "bandlands" => Rule::Bandlands,
            "sequence" => Rule::Sequence(
                json.field("sequence")?
                    .as_array()?
                    .iter()
                    .map(|r| Rule::parse(r, biomes))
                    .collect::<Result<_, _>>()?,
            ),
            "condition" => Rule::Condition(
                Condition::parse(json.field("if_true")?, biomes)?,
                Box::new(Rule::parse(json.field("then_run")?, biomes)?),
            ),
            "ore_vein" => Rule::OreVein {
                ore: state(json, "ore_block")?,
                raw_ore: state(json, "raw_ore_block")?,
                filler: state(json, "filler_block")?,
                raw_ore_chance: json.field("raw_ore_chance")?.as_f64()? as f32,
                density: super::density::Df::parse(json.field("density")?)?,
                richness: super::density::Df::parse(json.field("richness")?)?,
                gap: super::density::Df::parse(json.field("filler_gap")?)?,
            },
            other => return Err(format!("unknown material rule {other}")),
        })
    }
}

/// Material rules and conditions by identifier.
#[derive(Clone, Debug, Default)]
pub struct MaterialRegistry {
    pub rules: HashMap<String, Rule>,
    pub conditions: HashMap<String, Condition>,
}

impl MaterialRegistry {
    pub fn parse(
        rules: &Json,
        conditions: &Json,
        biomes: &Biomes,
    ) -> Result<MaterialRegistry, String> {
        let mut registry = MaterialRegistry::default();
        for (id, json) in rules.entries()? {
            registry.rules.insert(
                id.clone(),
                Rule::parse(json, biomes).map_err(|e| format!("material rule {id}: {e}"))?,
            );
        }
        for (id, json) in conditions.entries()? {
            let condition = Condition::parse(json, biomes)
                .map_err(|e| format!("material condition {id}: {e}"))?;
            registry.conditions.insert(id.clone(), condition);
        }
        Ok(registry)
    }
}

// ---------------------------------------------------------------- compiled

/// Densities a rule reads, prefilled over the chunk where vanilla prefills.
/// The two functions of an ore vein that each volume samples up front.
struct Vein {
    density: Arc<Sampler>,
    richness: Arc<Sampler>,
}

/// A vein's two functions over the lower part of the expected volume.
struct VeinValues {
    /// How much of each column was sampled.
    height: usize,
    density: Vec<f32>,
    richness: Vec<f32>,
}

/// A material rule compiled for one seed and its noise settings: everything a
/// volume does not change.
pub struct MaterialRules {
    rule: CompiledRule,
    conditions: Vec<CompiledCondition>,
    ore_veins: Vec<OreVein>,
    /// The noises read at y 0, once per column.
    flat_noises: Vec<Arc<Stack>>,
    /// The noises read at each block.
    noises: Vec<Arc<Stack>>,
    /// The rule's ore veins, in the order the rule names them.
    veins: Vec<Vein>,
}

impl MaterialRules {
    pub fn new(
        env: &mut dyn SurfaceEnv,
        materials: &MaterialRegistry,
        rule: &Rule,
        (min_y, height, sea_level): (i32, i32, i32),
    ) -> Result<Self, String> {
        let mut compiler = Compiler {
            materials,
            min_y,
            height,
            sea_level,
            flat_noises: Vec::new(),
            noises: Vec::new(),
            veins: Vec::new(),
            conditions: Vec::new(),
            ore_veins: Vec::new(),
        };
        let rule = compiler.rule(env, rule)?;
        let mut stacks = |ids: &[String]| -> Result<Vec<_>, String> {
            ids.iter().map(|id| env.noise(id)).collect()
        };
        Ok(MaterialRules {
            rule,
            conditions: compiler.conditions,
            ore_veins: compiler.ore_veins,
            flat_noises: stacks(&compiler.flat_noises)?,
            noises: stacks(&compiler.noises)?,
            veins: compiler.veins,
        })
    }

    /// The rule for blocks that are all of a biome in `present`, which most of
    /// its tests need not ask then. Nothing else is left out that samples
    /// through the context: those samples depend on their order.
    fn steps_among(&self, present: &BiomeSet) -> Vec<Step> {
        let mut steps = Vec::new();
        add_steps(&mut steps, &self.rule, &self.conditions, present);
        steps
    }

    /// `steps` from `min_y` up as bands of heights, the highest first, each
    /// without what every block in it answers alike. `veins` are the heights
    /// from which on there is no ore, in the order of the rule's veins.
    fn bands(&self, steps: &[Step], min_y: i32, veins: &[i32]) -> Vec<Band> {
        let mut from: Vec<i32> = steps
            .iter()
            .flat_map(|step| match *step {
                Step::Test { condition, .. } => self.conditions[condition].turns(),
                Step::OreVein(vein) => vec![veins[vein]],
                _ => Vec::new(),
            })
            .filter(|&y| y > min_y)
            .chain([min_y])
            .collect();
        from.sort_unstable_by(|a, b| b.cmp(a));
        from.dedup();
        let mut above = i32::MAX;
        from.into_iter()
            .map(|from| {
                let steps = narrow(steps, |step| match step {
                    Step::Test { condition, .. } => self.conditions[condition].between(from, above),
                    Step::OreVein(vein) => (from >= veins[vein]).then_some(true),
                    _ => None,
                });
                above = from;
                Band { from, steps }
            })
            .collect()
    }

    /// The veins over `volume`, each as high up as it may have ore. Sampled in
    /// the rule's order: samples through one context depend on each other.
    fn vein_values(&self, ctx: &mut Context, volume: &Volume) -> Vec<VeinValues> {
        self.veins
            .iter()
            .map(|vein| {
                let volume = vein.reach(volume);
                let mut fill = |sampler: &Sampler| {
                    let mut buffer = vec![0.0f32; volume.len()];
                    if !buffer.is_empty() {
                        sampler.fill(ctx, &mut buffer, &volume);
                    }
                    buffer
                };
                VeinValues {
                    density: fill(&vein.density),
                    richness: fill(&vein.richness),
                    height: volume.size[1] as usize,
                }
            })
            .collect()
    }
}

impl Vein {
    /// `volume` from its bottom up to where no block above is in the vein.
    /// What is left begins where it did: a sample depends on that in its last
    /// digit, and not on how high the volume goes.
    fn reach(&self, volume: &Volume) -> Volume {
        const LAYER: i32 = 8;
        let bottom = volume.min[1];
        let mut top = bottom + volume.size[1];
        while top > bottom {
            let from = ((top - 1).div_euclid(LAYER) * LAYER).max(bottom);
            let layer = Volume {
                size: [volume.size[0], top - from, volume.size[2]],
                min: [volume.min[0], from, volume.min[2]],
                step: volume.step,
            };
            if self.density.settled(&layer).is_none_or(|d| d > 0.0) {
                break;
            }
            top = from;
        }
        Volume {
            size: [volume.size[0], top - bottom, volume.size[2]],
            ..*volume
        }
    }
}

/// Biome registry ids as a bitset.
pub struct BiomeSet(Vec<u64>);

impl BiomeSet {
    pub fn new(ids: &[u16]) -> Self {
        let mut words = vec![0u64; ids.iter().map(|&b| b as usize / 64 + 1).max().unwrap_or(0)];
        for &b in ids {
            words[b as usize / 64] |= 1 << (b % 64);
        }
        Self(words)
    }

    fn contains(&self, biome: u16) -> bool {
        self.0
            .get(biome as usize / 64)
            .is_some_and(|word| word & (1 << (biome % 64)) != 0)
    }

    /// Whether a biome of `present` is in this set, when all answer alike.
    fn of_all(&self, present: &BiomeSet) -> Option<bool> {
        let of = |i: usize| self.0.get(i).copied().unwrap_or(0);
        let mut words = present.0.iter().enumerate();
        if words.clone().all(|(i, word)| word & of(i) == 0) {
            Some(false)
        } else if words.all(|(i, word)| word & !of(i) == 0) {
            Some(true)
        } else {
            None
        }
    }
}

enum CompiledCondition {
    Biome(BiomeSet),
    Noise {
        slot: usize,
        min: f64,
        max: f64,
        three_d: bool,
    },
    VerticalGradient {
        true_below: i32,
        false_above: i32,
        random: Positional,
    },
    Y {
        y: i32,
        multiplier: i32,
        add_stone_depth: bool,
    },
    Water {
        offset: i32,
        multiplier: i32,
        add_stone_depth: bool,
    },
    Temperature,
    Steep,
    Not(Box<CompiledCondition>),
    Hole,
    AbovePreliminarySurface,
    StoneDepth {
        offset: i32,
        add_surface_depth: bool,
        secondary_range: i32,
        ceiling: bool,
    },
}

impl CompiledCondition {
    /// Its answer for every block of a biome in `present`, when that is known.
    fn among(&self, present: &BiomeSet) -> Option<bool> {
        match self {
            CompiledCondition::Biome(set) => set.of_all(present),
            CompiledCondition::Not(inner) => inner.among(present).map(|known| !known),
            _ => None,
        }
    }

    /// Where its answer changes with the height, when that is all it looks at
    /// outside a range.
    fn turns(&self) -> Vec<i32> {
        match self {
            CompiledCondition::VerticalGradient {
                true_below,
                false_above,
                ..
            } => vec![*true_below + 1, *false_above],
            CompiledCondition::Not(inner) => inner.turns(),
            _ => Vec::new(),
        }
    }

    /// Its answer for every block at `from` or higher and below `above`, when
    /// that is known.
    fn between(&self, from: i32, above: i32) -> Option<bool> {
        match self {
            CompiledCondition::VerticalGradient {
                true_below,
                false_above,
                ..
            } => {
                if above - 1 <= *true_below {
                    Some(true)
                } else {
                    (from >= *false_above).then_some(false)
                }
            }
            CompiledCondition::Not(inner) => inner.between(from, above).map(|known| !known),
            _ => None,
        }
    }

    /// Whether it samples through the context, which later samples depend on.
    fn samples(&self) -> bool {
        match self {
            CompiledCondition::AbovePreliminarySurface => true,
            CompiledCondition::Not(inner) => inner.samples(),
            _ => false,
        }
    }
}

struct OreVein {
    ore: u16,
    raw_ore: u16,
    filler: u16,
    raw_ore_chance: f32,
    gap: Arc<Sampler>,
    random: Positional,
}

/// A rule whose conditions and ore veins are numbered.
enum CompiledRule {
    Block(u16),
    Bandlands,
    Sequence(Vec<CompiledRule>),
    Condition(usize, Box<CompiledRule>),
    /// Among the rule's veins.
    OreVein(usize),
}

/// A rule laid out in a row: a block takes the steps in turn until one gives
/// its material, and goes on at `otherwise` after a test it fails.
#[derive(Clone, Copy)]
enum Step {
    Test { condition: usize, otherwise: usize },
    Block(u16),
    Bandlands,
    OreVein(usize),
}

/// The steps of the blocks at `from` or higher, below the band before.
struct Band {
    from: i32,
    steps: Vec<Step>,
}

/// `steps` without the ones `known` to go on, and without what comes after a
/// test known to fail.
fn narrow(steps: &[Step], known: impl Fn(Step) -> Option<bool>) -> Vec<Step> {
    let mut left = Vec::with_capacity(steps.len());
    // Where each step is among those left, or the first one after it.
    let mut places = vec![0; steps.len() + 1];
    let mut at = 0;
    while let Some(&step) = steps.get(at) {
        let next = match (known(step), step) {
            (Some(false), Step::Test { otherwise, .. }) => otherwise,
            (Some(_), _) => at + 1,
            (None, _) => {
                places[at] = left.len();
                left.push(step);
                at += 1;
                continue;
            }
        };
        places[at..next].fill(left.len());
        at = next;
    }
    places[steps.len()] = left.len();
    for step in &mut left {
        if let Step::Test { otherwise, .. } = step {
            *otherwise = places[*otherwise];
        }
    }
    left
}

/// Lay `rule` out after `steps`, without what blocks of a biome in `present`
/// never reach. Whether every such block has its material by then.
fn add_steps(
    steps: &mut Vec<Step>,
    rule: &CompiledRule,
    conditions: &[CompiledCondition],
    present: &BiomeSet,
) -> bool {
    match rule {
        CompiledRule::Block(s) => steps.push(Step::Block(*s)),
        CompiledRule::Bandlands => steps.push(Step::Bandlands),
        CompiledRule::OreVein(vein) => {
            steps.push(Step::OreVein(*vein));
            return false;
        }
        CompiledRule::Sequence(rules) => {
            return rules
                .iter()
                .any(|rule| add_steps(steps, rule, conditions, present));
        }
        CompiledRule::Condition(condition, then) => {
            let tested = &conditions[*condition];
            match tested.among(present) {
                Some(true) => return add_steps(steps, then, conditions, present),
                Some(false) => return false,
                None => {}
            }
            let test = steps.len();
            steps.push(Step::Test {
                condition: *condition,
                otherwise: 0,
            });
            add_steps(steps, then, conditions, present);
            if steps.len() == test + 1 && !tested.samples() {
                steps.pop();
            } else {
                steps[test] = Step::Test {
                    condition: *condition,
                    otherwise: steps.len(),
                };
            }
            return false;
        }
    }
    true
}

/// What compiling and applying rules needs from the worldgen state.
pub trait SurfaceEnv {
    fn sampler(&mut self, function: &super::density::Df) -> Result<Arc<Sampler>, String>;
    fn noise(&mut self, id: &str) -> Result<Arc<Stack>, String>;
    fn random_factory(&mut self, name: &str) -> Positional;
}

/// The biomes whose terrain surface extensions reach above the noise's.
#[derive(Clone, Copy, Debug)]
pub struct ExtendedBiomes {
    pub eroded_badlands: u16,
    pub frozen_oceans: [u16; 2],
}

/// The chunk-level surface inputs.
pub struct SurfaceInput<'a> {
    pub biomes: &'a Biomes,
    pub system: &'a MaterialSystem,
    pub rules: &'a MaterialRules,
    /// Biome registry index at a block of the chunk.
    pub biome_at: &'a dyn Fn(i32, i32, i32) -> u16,
    pub blocks: &'a BlockFacts,
    /// The biomes whose columns are extended.
    pub extended: ExtendedBiomes,
    pub sea_level: i32,
}

struct Compiler<'a> {
    materials: &'a MaterialRegistry,
    min_y: i32,
    height: i32,
    sea_level: i32,
    flat_noises: Vec<String>,
    noises: Vec<String>,
    veins: Vec<Vein>,
    conditions: Vec<CompiledCondition>,
    ore_veins: Vec<OreVein>,
}

impl Compiler<'_> {
    fn condition(
        &mut self,
        env: &mut dyn SurfaceEnv,
        condition: &Condition,
    ) -> Result<CompiledCondition, String> {
        let resolve = |anchor: &Anchor| anchor.resolve(self.min_y, self.height, self.sea_level);
        Ok(match condition {
            Condition::Ref(id) => {
                let materials = self.materials;
                let target = materials
                    .conditions
                    .get(id)
                    .ok_or_else(|| format!("unknown material condition {id}"))?;
                self.condition(env, target)?
            }
            Condition::Biome(set) => CompiledCondition::Biome(BiomeSet::new(set)),
            Condition::Noise {
                noise,
                min,
                max,
                three_d,
            } => {
                let known = if *three_d {
                    &mut self.noises
                } else {
                    &mut self.flat_noises
                };
                let slot = known.iter().position(|id| id == noise).unwrap_or_else(|| {
                    known.push(noise.clone());
                    known.len() - 1
                });
                CompiledCondition::Noise {
                    slot,
                    min: *min,
                    max: *max,
                    three_d: *three_d,
                }
            }
            Condition::VerticalGradient {
                random,
                true_below,
                false_above,
            } => CompiledCondition::VerticalGradient {
                true_below: resolve(true_below),
                false_above: resolve(false_above),
                random: env.random_factory(random),
            },
            Condition::Y {
                anchor,
                multiplier,
                add_stone_depth,
            } => CompiledCondition::Y {
                y: resolve(anchor),
                multiplier: *multiplier,
                add_stone_depth: *add_stone_depth,
            },
            Condition::Water {
                offset,
                multiplier,
                add_stone_depth,
            } => CompiledCondition::Water {
                offset: *offset,
                multiplier: *multiplier,
                add_stone_depth: *add_stone_depth,
            },
            Condition::Temperature => CompiledCondition::Temperature,
            Condition::Steep => CompiledCondition::Steep,
            Condition::Not(inner) => CompiledCondition::Not(Box::new(self.condition(env, inner)?)),
            Condition::Hole => CompiledCondition::Hole,
            Condition::AbovePreliminarySurface => CompiledCondition::AbovePreliminarySurface,
            Condition::StoneDepth {
                offset,
                add_surface_depth,
                secondary_range,
                ceiling,
            } => CompiledCondition::StoneDepth {
                offset: *offset,
                add_surface_depth: *add_surface_depth,
                secondary_range: *secondary_range,
                ceiling: *ceiling,
            },
        })
    }

    fn rule(&mut self, env: &mut dyn SurfaceEnv, rule: &Rule) -> Result<CompiledRule, String> {
        Ok(match rule {
            Rule::Ref(id) => {
                let materials = self.materials;
                let target = materials
                    .rules
                    .get(id)
                    .ok_or_else(|| format!("unknown material rule {id}"))?;
                self.rule(env, target)?
            }
            Rule::Block(s) => CompiledRule::Block(*s),
            Rule::Bandlands => CompiledRule::Bandlands,
            Rule::Sequence(rules) if rules.len() == 1 => self.rule(env, &rules[0])?,
            Rule::Sequence(rules) => CompiledRule::Sequence(
                rules
                    .iter()
                    .map(|r| self.rule(env, r))
                    .collect::<Result<_, _>>()?,
            ),
            Rule::Condition(condition, then) => {
                let condition = self.condition(env, condition)?;
                self.conditions.push(condition);
                let condition = self.conditions.len() - 1;
                CompiledRule::Condition(condition, Box::new(self.rule(env, then)?))
            }
            Rule::OreVein {
                ore,
                raw_ore,
                filler,
                raw_ore_chance,
                density,
                richness,
                gap,
            } => {
                self.veins.push(Vein {
                    density: env.sampler(density)?,
                    richness: env.sampler(richness)?,
                });
                self.ore_veins.push(OreVein {
                    ore: *ore,
                    raw_ore: *raw_ore,
                    filler: *filler,
                    raw_ore_chance: *raw_ore_chance,
                    gap: env.sampler(gap)?,
                    random: env.random_factory("minecraft:ore"),
                });
                CompiledRule::OreVein(self.veins.len() - 1)
            }
        })
    }
}

// ---------------------------------------------------------------- system

/// Vanilla's `MaterialSystem` for one seed: surface noises, clay bands and
/// the preliminary surface function.
pub struct MaterialSystem {
    pub sea_level: i32,
    pub clay_bands: Vec<u16>,
    pub noise_random: Positional,
    pub preliminary_surface: Arc<Sampler>,
    pub clay_bands_offset: Arc<Stack>,
    pub surface: Arc<Stack>,
    pub surface_secondary: Arc<Stack>,
    pub badlands_pillar: Arc<Stack>,
    pub badlands_pillar_roof: Arc<Stack>,
    pub badlands_surface: Arc<Stack>,
    pub iceberg_pillar: Arc<Stack>,
    pub iceberg_pillar_roof: Arc<Stack>,
    pub iceberg_surface: Arc<Stack>,
    pub snow_block: u16,
    pub packed_ice: u16,
}

/// Terracotta states for clay bands: plain, orange, yellow, brown, red, white,
/// light gray.
pub type Terracotta = [u16; 7];

/// `MaterialSystem.generateBands`.
pub fn clay_bands(random: &mut Random, t: Terracotta) -> Vec<u16> {
    let [plain, orange, yellow, brown, red, white, light_gray] = t;
    let mut bands = vec![plain; 192];
    let len = bands.len() as i32;
    let mut i = 0i32;
    while i < len {
        i += random.next_int_bounded(5) + 1;
        if i < len {
            bands[i as usize] = orange;
        }
        i += 1;
    }
    let make = |random: &mut Random, bands: &mut Vec<u16>, base: i32, state: u16| {
        let count = random.next_int_bounded(15 - 6 + 1) + 6;
        for _ in 0..count {
            let width = base + random.next_int_bounded(3);
            let start = random.next_int_bounded(len);
            let mut p = 0;
            while start + p < len && p < width {
                bands[(start + p) as usize] = state;
                p += 1;
            }
        }
    };
    make(random, &mut bands, 1, yellow);
    make(random, &mut bands, 2, brown);
    make(random, &mut bands, 1, red);
    let white_count = random.next_int_bounded(15 - 9 + 1) + 9;
    let (mut n, mut start) = (0, 0i32);
    while n < white_count && start < len {
        bands[start as usize] = white;
        if start - 1 > 0 && random.next_bool() {
            bands[(start - 1) as usize] = light_gray;
        }
        if start + 1 < len && random.next_bool() {
            bands[(start + 1) as usize] = light_gray;
        }
        n += 1;
        start += random.next_int_bounded(16) + 4;
    }
    bands
}

/// Java's `Math.min(double, double)`.
fn dmin(a: f64, b: f64) -> f64 {
    if a.is_nan() {
        a
    } else if a == 0.0 && b == 0.0 && b.is_sign_negative() {
        b
    } else if a <= b {
        a
    } else {
        b
    }
}

/// Java's `Math.round(float)`.
fn java_round(a: f32) -> i32 {
    let bits = a.to_bits() as i32;
    let biased_exp = (bits & 0x7F80_0000) >> 23;
    let shift = (24 - 2 + 127) - biased_exp;
    if shift & -32 == 0 {
        let mut r = (bits & 0x007F_FFFF) | 0x0080_0000;
        if bits < 0 {
            r = -r;
        }
        ((r >> shift) + 1) >> 1
    } else {
        a as i32
    }
}

impl MaterialSystem {
    fn surface_depth(&self, x: i32, z: i32) -> i32 {
        let noise = self.surface.get(x as f64, 0.0, z as f64) as f64;
        (noise * 2.75 + 3.0 + self.noise_random.at(x, 0, z).next_double() * 0.25) as i32
    }

    fn surface_secondary(&self, x: i32, z: i32) -> f64 {
        self.surface_secondary.get(x as f64, 0.0, z as f64) as f64
    }

    fn band(&self, x: i32, y: i32, z: i32) -> u16 {
        let offset = java_round(self.clay_bands_offset.get(x as f64, 0.0, z as f64) * 4.0);
        let len = self.clay_bands.len() as i32;
        self.clay_bands[(y + offset + len).rem_euclid(len) as usize]
    }
}

// ---------------------------------------------------------------- context

struct RuleContext<'a> {
    input: &'a SurfaceInput<'a>,
    expected: Volume,
    block_x: i32,
    block_z: i32,
    gradient_x: i32,
    gradient_z: i32,
    surface_depth: i32,
    surface_secondary: Option<f64>,
    min_surface_level: Option<i32>,
    preliminary: Option<Vec<f32>>,
    noise_2d: Vec<Option<f64>>,
    noise_3d: Vec<Option<f64>>,
    veins: Vec<VeinValues>,
    /// Which column of the expected volume it is, when it is in it.
    column: Option<usize>,
    biome: Option<u16>,
    block_y: i32,
    water_height: i32,
    stone_depth_below: i32,
    stone_depth_above: i32,
}

impl<'a> RuleContext<'a> {
    /// A context over `expected`, whose veins it samples.
    fn new(input: &'a SurfaceInput<'a>, ctx: &mut Context, expected: Volume) -> Self {
        RuleContext {
            input,
            expected,
            block_x: 0,
            block_z: 0,
            gradient_x: 0,
            gradient_z: 0,
            surface_depth: 0,
            surface_secondary: None,
            min_surface_level: None,
            preliminary: None,
            noise_2d: vec![None; input.rules.flat_noises.len()],
            noise_3d: vec![None; input.rules.noises.len()],
            veins: input.rules.vein_values(ctx, &expected),
            column: None,
            biome: None,
            block_y: 0,
            water_height: 0,
            stone_depth_below: 0,
            stone_depth_above: 0,
        }
    }

    fn update_xz(&mut self, x: i32, z: i32, gradient_x: i32, gradient_z: i32) {
        self.block_x = x;
        self.block_z = z;
        self.gradient_x = gradient_x;
        self.gradient_z = gradient_z;
        self.surface_depth = self.input.system.surface_depth(x, z);
        self.surface_secondary = None;
        self.min_surface_level = None;
        let plane = Volume {
            size: [self.expected.size[0], 1, self.expected.size[2]],
            ..self.expected
        };
        self.column = plane.index_of_block(x, plane.min[1], z);
        self.noise_2d.iter_mut().for_each(|n| *n = None);
        self.noise_3d.iter_mut().for_each(|n| *n = None);
        self.biome = None;
    }

    fn update_y(&mut self, stone_above: i32, stone_below: i32, water_height: i32, y: i32) {
        self.biome = None;
        self.block_y = y;
        self.water_height = water_height;
        self.stone_depth_below = stone_below;
        self.stone_depth_above = stone_above;
        self.noise_3d.iter_mut().for_each(|n| *n = None);
    }

    fn biome(&mut self) -> u16 {
        *self
            .biome
            .get_or_insert_with(|| (self.input.biome_at)(self.block_x, self.block_y, self.block_z))
    }

    fn surface_secondary(&mut self) -> f64 {
        let (x, z) = (self.block_x, self.block_z);
        *self
            .surface_secondary
            .get_or_insert_with(|| self.input.system.surface_secondary(x, z))
    }

    fn min_surface_level(&mut self, ctx: &mut Context) -> i32 {
        if let Some(level) = self.min_surface_level {
            return level;
        }
        let volume = Volume {
            size: [self.expected.size[0], 1, self.expected.size[2]],
            min: [self.expected.min[0], 0, self.expected.min[2]],
            step: [1, 1, 1],
        };
        let level = match volume.index_of_block(self.block_x, 0, self.block_z) {
            Some(index) => {
                if self.preliminary.is_none() {
                    let mut buffer = vec![0.0f32; volume.len()];
                    self.input
                        .system
                        .preliminary_surface
                        .fill(ctx, &mut buffer, &volume);
                    self.preliminary = Some(buffer);
                }
                self.preliminary.as_ref().expect("prefilled")[index]
            }
            None => self
                .input
                .system
                .preliminary_surface
                .value(ctx, self.block_x, 0, self.block_z),
        };
        let level = floor_f32(level) + self.surface_depth - 8;
        self.min_surface_level = Some(level);
        level
    }

    fn noise(&mut self, slot: usize, three_d: bool) -> f64 {
        let (x, y, z) = (
            self.block_x as f64,
            self.block_y as f64,
            self.block_z as f64,
        );
        let rules = self.input.rules;
        if three_d {
            *self.noise_3d[slot].get_or_insert_with(|| rules.noises[slot].get(x, y, z) as f64)
        } else {
            *self.noise_2d[slot]
                .get_or_insert_with(|| rules.flat_noises[slot].get(x, 0.0, z) as f64)
        }
    }

    /// The block's column and its height in the expected volume, when it is in it.
    fn expected_place(&self) -> Option<(usize, usize)> {
        let y = self.block_y - self.expected.min[1];
        let column = self.column?;
        (0..self.expected.size[1])
            .contains(&y)
            .then_some((column, y as usize))
    }

    fn test(&mut self, ctx: &mut Context, condition: &CompiledCondition) -> bool {
        match condition {
            CompiledCondition::Biome(set) => {
                let biome = self.biome();
                set.contains(biome)
            }
            CompiledCondition::Noise {
                slot,
                min,
                max,
                three_d,
            } => {
                let value = self.noise(*slot, *three_d);
                value >= *min && value <= *max
            }
            CompiledCondition::VerticalGradient {
                true_below,
                false_above,
                random,
            } => {
                let y = self.block_y;
                if y <= *true_below {
                    return true;
                }
                if y >= *false_above {
                    return false;
                }
                let t =
                    (y as f64 - *true_below as f64) / (*false_above as f64 - *true_below as f64);
                let probability = 1.0 + t * (0.0 - 1.0);
                (random.at(self.block_x, y, self.block_z).next_float() as f64) < probability
            }
            CompiledCondition::Y {
                y,
                multiplier,
                add_stone_depth,
            } => {
                let stone = if *add_stone_depth {
                    self.stone_depth_above
                } else {
                    0
                };
                self.block_y + stone >= y + self.surface_depth * multiplier
            }
            CompiledCondition::Water {
                offset,
                multiplier,
                add_stone_depth,
            } => {
                let stone = if *add_stone_depth {
                    self.stone_depth_above
                } else {
                    0
                };
                self.water_height == i32::MIN
                    || self.block_y + stone
                        >= self.water_height + offset + self.surface_depth * multiplier
            }
            CompiledCondition::Temperature => {
                let biome = self.biome() as usize;
                let i = self.input;
                temperature(
                    &i.biomes.climate[biome],
                    self.block_x,
                    self.block_y,
                    self.block_z,
                    i.sea_level,
                ) < 0.15
            }
            CompiledCondition::Steep => self.gradient_x <= -4 || self.gradient_z >= 4,
            CompiledCondition::Not(inner) => !self.test(ctx, inner),
            CompiledCondition::Hole => self.surface_depth <= 0,
            CompiledCondition::AbovePreliminarySurface => {
                self.block_y >= self.min_surface_level(ctx)
            }
            CompiledCondition::StoneDepth {
                offset,
                add_surface_depth,
                secondary_range,
                ceiling,
            } => {
                let stone = if *ceiling {
                    self.stone_depth_below
                } else {
                    self.stone_depth_above
                };
                let surface = if *add_surface_depth {
                    self.surface_depth
                } else {
                    0
                };
                let secondary = if *secondary_range == 0 {
                    0
                } else {
                    let v = self.surface_secondary();
                    let t = (v - -1.0) / (1.0 - -1.0);
                    (0.0 + t * (*secondary_range as f64 - 0.0)) as i32
                };
                stone <= 1 + offset + surface + secondary
            }
        }
    }

    /// The material the rule's `steps` give the block.
    fn apply(&mut self, ctx: &mut Context, steps: &[Step]) -> Option<u16> {
        let rules = self.input.rules;
        let mut at = 0;
        while let Some(&step) = steps.get(at) {
            at += 1;
            match step {
                Step::Test {
                    condition,
                    otherwise,
                } => {
                    if !self.test(ctx, &rules.conditions[condition]) {
                        at = otherwise;
                    }
                }
                Step::Block(s) => return Some(s),
                Step::Bandlands => {
                    let (x, y, z) = (self.block_x, self.block_y, self.block_z);
                    return Some(self.input.system.band(x, y, z));
                }
                Step::OreVein(vein) => {
                    if let Some(s) = self.ore(ctx, vein) {
                        return Some(s);
                    }
                }
            }
        }
        None
    }

    fn ore(&mut self, ctx: &mut Context, vein: usize) -> Option<u16> {
        let (x, y, z) = (self.block_x, self.block_y, self.block_z);
        let samplers = &self.input.rules.veins[vein];
        let values = &self.veins[vein];
        let index = match self.expected_place() {
            // Above what was sampled none of it is in the vein.
            Some((_, height)) if height >= values.height => return None,
            Some((column, height)) => Some(column * values.height + height),
            None => None,
        };
        let d = match index {
            Some(index) => values.density[index],
            None => samplers.density.value(ctx, x, y, z),
        };
        if d <= 0.0 {
            return None;
        }
        let ore = &self.input.rules.ore_veins[vein];
        let mut r = ore.random.at(x, y, z);
        if r.next_float() > d {
            return None;
        }
        let rich = match index {
            Some(index) => values.richness[index],
            None => samplers.richness.value(ctx, x, y, z),
        };
        if r.next_float() < rich && ore.gap.value(ctx, x, y, z) < 0.0 {
            Some(if r.next_float() < ore.raw_ore_chance {
                ore.raw_ore
            } else {
                ore.ore
            })
        } else {
            Some(ore.filler)
        }
    }
}

// ---------------------------------------------------------------- chunk

/// Bits of `BlockFacts::flags`.
const AIR: u8 = 1;
const FLUID: u8 = 2;
const WATER: u8 = 4;
const UNCARVABLE: u8 = 8;
const DIRT: u8 = 16;

/// `ChunkTerrainBuilder`: the noise terrain's columns with the materials of
/// the rule, without what the `mask` carves.
struct TerrainBuilder<'a, 'b> {
    input: &'a SurfaceInput<'a>,
    rules: RuleContext<'a>,
    bands: Vec<Band>,
    aquifer: &'a mut Aquifer<'b>,
    mask: Option<&'a CarvingMask>,
    filled: FilledChunk,
    /// The chunk's.
    volume: Volume,
}

/// A column's place in the chunk and in the level.
#[derive(Clone, Copy)]
struct Place {
    ix: i32,
    iz: i32,
    x: i32,
    z: i32,
    /// Where its bottom block is among the chunk's.
    base: usize,
}

/// `ChunkTerrainBuilder.fillChunk`, all through the noise chunk's sampling
/// context. Every block is of a biome in `present`.
pub fn fill_chunk(
    ctx: &mut Context,
    input: &SurfaceInput,
    terrain: &NoiseTerrain,
    aquifer: &mut Aquifer,
    mask: Option<&CarvingMask>,
    present: &BiomeSet,
) -> FilledChunk {
    let volume = *terrain.volume();
    let (min_y, air) = (volume.min[1], input.blocks.air);
    let rules = RuleContext::new(input, ctx, terrain.volume_with_blocks());
    let ends: Vec<i32> = rules
        .veins
        .iter()
        .map(|vein| min_y + vein.height as i32)
        .collect();
    let steps = input.rules.steps_among(present);
    let mut builder = TerrainBuilder {
        input,
        rules,
        bands: input.rules.bands(&steps, min_y, &ends),
        aquifer,
        mask,
        filled: FilledChunk {
            blocks: vec![air; volume.len()],
            fluid_updates: Vec::new(),
        },
        volume,
    };
    let mut column = NoiseColumn::new(min_y, volume.size[1], air);
    for ix in 0..volume.size[0] {
        for iz in 0..volume.size[2] {
            terrain.column(ctx, builder.aquifer, (ix, iz), &mut column);
            let place = Place {
                ix,
                iz,
                x: volume.block(0, ix),
                z: volume.block(2, iz),
                base: volume.index(ix, 0, iz),
            };
            let first_free = column.first_free();
            let surface_biome = (input.biome_at)(place.x, first_free, place.z);
            if surface_biome == input.extended.eroded_badlands {
                extend_eroded_badlands(input, &mut column, place.x, place.z);
            }
            builder.fill_column(ctx, &column, place);
            if input.extended.frozen_oceans.contains(&surface_biome) {
                builder.extend_frozen_ocean(ctx, surface_biome, first_free, place);
            }
        }
    }
    builder.filled
}

impl TerrainBuilder<'_, '_> {
    fn has(&self, state: u16, flag: u8) -> bool {
        self.input.blocks.flags[state as usize] & flag != 0
    }

    fn carved(&self, place: Place, y: i32) -> bool {
        self.mask
            .is_some_and(|mask| mask.is_carved(place.ix, y, place.iz))
    }

    fn set(&mut self, place: Place, iy: i32, state: u16) {
        self.filled.blocks[place.base + iy as usize] = state;
    }

    fn mark(&mut self, place: Place, y: i32) {
        self.filled.fluid_updates.push((place.x, y, place.z));
    }

    /// `fillColumn`: from the column's top down.
    fn fill_column(&mut self, ctx: &mut Context, column: &NoiseColumn, place: Place) {
        let air = self.input.blocks.air;
        let [gradient_x, gradient_z] = column.gradient;
        self.rules
            .update_xz(place.x, place.z, gradient_x, gradient_z);
        let mut solid_above = 0;
        let mut fluid_height = i32::MIN;
        let mut next_ceiling = i32::MAX;
        // Whether what was the top block is carved, and nothing solid is above.
        let mut carved_top = false;
        let mut band = 0;
        for iy in (0..=column.top).rev() {
            let y = column.min_y + iy;
            let noise = column.blocks[iy as usize];
            if noise == air {
                solid_above = 0;
                fluid_height = i32::MIN;
                carved_top = carved_top && self.carved(place, y);
                continue;
            }
            if noise != SOLID {
                if fluid_height == i32::MIN {
                    fluid_height = y + 1;
                }
                self.set(place, iy, noise);
                if column.fluid_updates[iy as usize] {
                    self.mark(place, y);
                }
                carved_top = carved_top && self.carved(place, y);
                continue;
            }
            if iy <= next_ceiling {
                next_ceiling = column
                    .ceiling_below(iy as usize)
                    .map_or(WAY_BELOW_MIN_Y, |ceiling| ceiling as i32);
            }
            solid_above += 1;
            let solid_below = iy - next_ceiling + 1;
            while self.bands.get(band).is_some_and(|band| y < band.from) {
                band += 1;
            }
            let mut block = self.material(ctx, band, [solid_above, solid_below, fluid_height, y]);
            if self.carved(place, y) && block.is_none_or(|block| !self.has(block, UNCARVABLE)) {
                let left = self
                    .aquifer
                    .compute_substance(ctx, place.x, y, place.z, 0.0);
                if let Some(state) = left {
                    carved_top = carved_top || solid_above == 1;
                    if state != air {
                        self.set(place, iy, state);
                        if self.aquifer.should_schedule_fluid_update() {
                            self.mark(place, y);
                        }
                    }
                    continue;
                }
            }
            if std::mem::take(&mut carved_top) && block.is_some_and(|block| self.has(block, DIRT)) {
                block = self.material(ctx, band, [1, solid_below, fluid_height, y]);
            }
            if let Some(state) = block {
                self.set(place, iy, state);
                if self.has(state, FLUID) {
                    self.mark(place, y);
                }
            }
        }
    }

    /// The rule's material for a block with that many solid ones above and
    /// below, itself counted, below fluid up to a height, at a height.
    fn material(
        &mut self,
        ctx: &mut Context,
        band: usize,
        [above, below, fluid_height, y]: [i32; 4],
    ) -> Option<u16> {
        self.rules.update_y(above, below, fluid_height, y);
        let band = self.bands.get(band)?;
        self.rules.apply(ctx, &band.steps)
    }

    /// `SurfaceExtensions.extendFrozenOcean`: an iceberg, except where carved.
    fn extend_frozen_ocean(
        &mut self,
        ctx: &mut Context,
        biome: u16,
        first_free: i32,
        place: Place,
    ) {
        let system = self.input.system;
        let bottom_y = self.rules.min_surface_level(ctx);
        let sea = system.sea_level;
        let (x, z) = (place.x as f64, place.z as f64);
        let surface = (system.iceberg_surface.get(x, 0.0, z) as f64 * 8.25).abs();
        let pillar = (system.iceberg_pillar.get(x * 1.28, 0.0, z * 1.28) * 15.0) as f64;
        let iceberg = dmin(surface, pillar);
        if iceberg <= 1.8 {
            return;
        }
        let roof = system.iceberg_pillar_roof.get(x * 1.17, 0.0, z * 1.17);
        let roof = (roof as f64 * 1.5).abs();
        let mut top = dmin(iceberg * iceberg * 1.2, (roof * 40.0).ceil() + 14.0);
        let climate = &self.input.biomes.climate[biome as usize];
        if temperature(climate, place.x, sea, place.z, sea) > 0.1 {
            top -= 2.0;
        }
        if top <= 2.0 {
            return;
        }
        let bottom = sea as f64 - top - 7.0;
        top += sea as f64;
        let mut random = system.noise_random.at(place.x, 0, place.z);
        let max_snow_depth = 2 + random.next_int_bounded(4);
        let min_snow_height = sea + 18 + random.next_int_bounded(10);
        let mut snow_depth = 0;
        let (top, bottom) = (top as i32, bottom as i32);
        for y in (bottom_y..=first_free.max(top + 1)).rev() {
            let iy = y - self.volume.min[1];
            let inside = (0..self.volume.size[1]).contains(&iy);
            // Above and below the chunk is air.
            let current = if inside {
                self.filled.blocks[place.base + iy as usize]
            } else {
                self.input.blocks.air
            };
            let ice = (self.has(current, AIR) && y < top && random.next_double() > 0.01)
                || (self.has(current, WATER)
                    && y > bottom
                    && y < sea
                    && random.next_double() > 0.15);
            if !ice {
                continue;
            }
            let state = if snow_depth <= max_snow_depth && y > min_snow_height {
                snow_depth += 1;
                system.snow_block
            } else {
                system.packed_ice
            };
            if inside && !self.carved(place, y) {
                self.set(place, iy, state);
            }
        }
    }
}

/// `SurfaceExtensions.extendErodedBadlands`: a pillar on the noise column.
fn extend_eroded_badlands(input: &SurfaceInput, column: &mut NoiseColumn, x: i32, z: i32) {
    let system = input.system;
    let air = input.blocks.air;
    let (bx, bz) = (x as f64, z as f64);
    let surface = (system.badlands_surface.get(bx, 0.0, bz) as f64 * 8.25).abs();
    let pillar = (system.badlands_pillar.get(bx * 0.2, 0.0, bz * 0.2) * 15.0) as f64;
    let buffer = dmin(surface, pillar);
    if buffer <= 0.0 {
        return;
    }
    let floor = system.badlands_pillar_roof.get(bx * 0.75, 0.0, bz * 0.75);
    let floor = (floor as f64 * 1.5).abs();
    let top = 64.0 + dmin(buffer * buffer * 2.5, (floor * 50.0).ceil() + 24.0);
    let start = (top.floor() as i32).min(column.max_y());
    if column.first_free() > start {
        return;
    }
    // Not on water: only what is above the first solid block counts.
    let mut below = (column.min_y..=start).rev().map(|y| column.block(y));
    let water = |block: u16| input.blocks.flags[block as usize] & WATER != 0;
    if below
        .find(|&block| block == SOLID || water(block))
        .is_some_and(|block| block != SOLID)
    {
        return;
    }
    for y in (column.min_y..=start).rev() {
        if column.block(y) != air {
            break;
        }
        column.set_solid(y);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn java_round_matches_java() {
        assert_eq!(java_round(0.5), 1);
        assert_eq!(java_round(-0.5), 0);
        assert_eq!(java_round(0.49999997), 0);
        assert_eq!(java_round(-1.5), -1);
        assert_eq!(java_round(2.4), 2);
        assert_eq!(java_round(f32::NAN), 0);
        assert_eq!(java_round(1.0e10), i32::MAX);
    }
}
