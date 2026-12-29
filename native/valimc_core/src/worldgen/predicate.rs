//! Vanilla's block predicates (`levelgen.blockpredicates`) and rule tests
//! (`structure.templatesystem`), as vanilla's codecs write them.

use super::blocks::{
    BlockSet, BlockTable, FLUID_EMPTY, Heightmap, REPLACEABLE, SOLID, STURDY, is_source,
};
use super::feature::Decoration;
use super::json::Json;
use super::providers::GenContext;
use super::random::Random;
use super::region::Region;
use super::surface::Anchor;

/// `Direction` by its serialized name, as an index (down, up, north, south,
/// west, east) and step.
pub fn direction(name: &str) -> Result<(usize, [i32; 3]), String> {
    Ok(match name {
        "down" => (0, [0, -1, 0]),
        "up" => (1, [0, 1, 0]),
        "north" => (2, [0, 0, -1]),
        "south" => (3, [0, 0, 1]),
        "west" => (4, [-1, 0, 0]),
        "east" => (5, [1, 0, 0]),
        other => return Err(format!("unknown direction {other}")),
    })
}

pub fn offset(pos: [i32; 3], by: [i32; 3]) -> [i32; 3] {
    [pos[0] + by[0], pos[1] + by[1], pos[2] + by[2]]
}

fn vec3(json: Option<&Json>) -> Result<[i32; 3], String> {
    match json {
        None => Ok([0; 3]),
        Some(v) => {
            let v = v.as_array()?;
            Ok([v[0].as_i32()?, v[1].as_i32()?, v[2].as_i32()?])
        }
    }
}

#[derive(Clone, Debug)]
pub enum BlockPredicate {
    True,
    Not(Box<BlockPredicate>),
    AllOf(Vec<BlockPredicate>),
    AnyOf(Vec<BlockPredicate>),
    MatchingBlocks([i32; 3], BlockSet),
    /// Fluids, each with the amounts of it that match, a bit for each.
    MatchingFluids([i32; 3], Vec<(u8, u16)>),
    BelowHeightmap(Heightmap),
    /// By their ids, which whoever has the biomes puts in place of the names.
    MatchingBiomes(Vec<u16>),
    Replaceable([i32; 3]),
    Solid([i32; 3]),
    HasSturdyFace([i32; 3], usize),
    WouldSurvive([i32; 3], u16),
    InsideWorldBounds([i32; 3]),
    Unobstructed([i32; 3]),
    HeightRange(Anchor, Anchor),
    VolumeMatch([i32; 3], [i32; 3], Box<BlockPredicate>),
}

impl BlockPredicate {
    pub fn parse(json: &Json, table: &BlockTable) -> Result<BlockPredicate, String> {
        let off = || vec3(json.get("offset"));
        let list = |key: &str| {
            json.field(key)?
                .as_array()?
                .iter()
                .map(|p| BlockPredicate::parse(p, table))
                .collect::<Result<Vec<_>, _>>()
        };
        Ok(match json.field("type")?.as_str()? {
            "minecraft:true" => BlockPredicate::True,
            "minecraft:not" => BlockPredicate::Not(Box::new(BlockPredicate::parse(
                json.field("predicate")?,
                table,
            )?)),
            "minecraft:all_of" => BlockPredicate::AllOf(list("predicates")?),
            "minecraft:any_of" => BlockPredicate::AnyOf(list("predicates")?),
            "minecraft:matching_blocks" => {
                BlockPredicate::MatchingBlocks(off()?, table.block_set(json.field("blocks")?)?)
            }
            // A tag nobody has holds nothing.
            "minecraft:matching_block_tag" => BlockPredicate::MatchingBlocks(
                off()?,
                match table.tag(json.field("tag")?.as_str()?) {
                    Ok(tag) => tag.clone(),
                    Err(_) => BlockSet::from_blocks([]),
                },
            ),
            "minecraft:matching_fluids" => {
                BlockPredicate::MatchingFluids(off()?, matching_fluids(json, table)?)
            }
            "minecraft:below_heightmap" => BlockPredicate::BelowHeightmap(Heightmap::parse(
                json.field("heightmap")?.as_str()?,
            )?),
            "minecraft:matching_biomes" => BlockPredicate::MatchingBiomes(
                json.field("biomes")?
                    .as_array()?
                    .iter()
                    .map(|id| Ok(id.as_i32()? as u16))
                    .collect::<Result<_, String>>()?,
            ),
            "minecraft:replaceable" => BlockPredicate::Replaceable(off()?),
            "minecraft:solid" => BlockPredicate::Solid(off()?),
            "minecraft:has_sturdy_face" => BlockPredicate::HasSturdyFace(
                off()?,
                direction(json.field("direction")?.as_str()?)?.0,
            ),
            "minecraft:would_survive" => {
                BlockPredicate::WouldSurvive(off()?, table.state(json.field("state")?)?)
            }
            "minecraft:inside_world_bounds" => BlockPredicate::InsideWorldBounds(off()?),
            "minecraft:unobstructed" => BlockPredicate::Unobstructed(off()?),
            "minecraft:height_range" => BlockPredicate::HeightRange(
                Anchor::parse_json(json.field("min_inclusive")?)?,
                Anchor::parse_json(json.field("max_inclusive")?)?,
            ),
            "minecraft:volume_match" => BlockPredicate::VolumeMatch(
                vec3(Some(json.field("min")?))?,
                vec3(Some(json.field("max")?))?,
                Box::new(BlockPredicate::parse(json.field("match")?, table)?),
            ),
            other => return Err(format!("unknown block predicate {other}")),
        })
    }

    /// `test` where a feature is placed.
    pub fn test(&self, d: &Decoration, region: &mut Region, pos: [i32; 3]) -> bool {
        self.holds(&d.table, &mut (d, region), pos)
    }

    /// `test` at `pos` of any place.
    pub fn holds(&self, table: &BlockTable, place: &mut impl Place, pos: [i32; 3]) -> bool {
        let mut flag = |by: &[i32; 3], flag| table.flag(place.block(offset(pos, *by)), flag);
        match self {
            BlockPredicate::True => true,
            BlockPredicate::Replaceable(o) => flag(o, REPLACEABLE),
            BlockPredicate::Solid(o) => flag(o, SOLID),
            BlockPredicate::HasSturdyFace(o, dir) => flag(o, STURDY << dir),
            BlockPredicate::Not(p) => !p.holds(table, place, pos),
            BlockPredicate::AllOf(ps) => ps.iter().all(|p| p.holds(table, place, pos)),
            BlockPredicate::AnyOf(ps) => ps.iter().any(|p| p.holds(table, place, pos)),
            BlockPredicate::MatchingBlocks(o, set) => {
                table.in_tag(place.block(offset(pos, *o)), set)
            }
            BlockPredicate::MatchingFluids(o, fluids) => {
                let state = place.block(offset(pos, *o));
                let (fluid, amount) = (table.fluid(state), table.fluid_amount(state));
                fluids
                    .iter()
                    .any(|&(one, amounts)| one == fluid && amounts & 1 << amount != 0)
            }
            BlockPredicate::BelowHeightmap(kind) => pos[1] < place.height(*kind, pos[0], pos[2]),
            BlockPredicate::MatchingBiomes(biomes) => biomes.contains(&place.biome(pos)),
            BlockPredicate::WouldSurvive(o, state) => place.survives(*state, offset(pos, *o)),
            BlockPredicate::InsideWorldBounds(o) => place.inside(pos[1] + o[1]),
            BlockPredicate::Unobstructed(o) => place.unobstructed(offset(pos, *o)),
            BlockPredicate::HeightRange(min, max) => {
                let c = place.heights();
                (c.resolve(*min)..=c.resolve(*max)).contains(&pos[1])
            }
            BlockPredicate::VolumeMatch(min, max, p) => {
                for ox in min[0]..=max[0] {
                    for oz in min[2]..=max[2] {
                        for oy in min[1]..=max[1] {
                            if !p.holds(table, place, offset(pos, [ox, oy, oz])) {
                                return false;
                            }
                        }
                    }
                }
                true
            }
        }
    }
}

/// The fluids a `matching_fluids` predicate takes, of its `state` when it asks for one
/// (`StatePropertiesPredicate`): a value of `source` or `level`, or a range of them.
fn matching_fluids(json: &Json, table: &BlockTable) -> Result<Vec<(u8, u16)>, String> {
    let mut asked = Vec::new();
    if let Some(state) = json.get("state") {
        for (property, value) in state.entries()? {
            let bound = |key: &str| value.get(key).map(Json::as_str).transpose();
            asked.push(match value {
                Json::String(_) => (property, Some(value.as_str()?), Some(value.as_str()?)),
                _ => (property, bound("min")?, bound("max")?),
            });
        }
    }
    let takes = |fluid: u8, amount: u8| {
        asked.iter().all(|&(property, low, high)| {
            let (value, read): (u8, fn(&str) -> Option<u8>) = match property.as_str() {
                _ if fluid == FLUID_EMPTY => return false,
                "source" => (is_source(fluid).into(), |text| {
                    text.parse::<bool>().ok().map(u8::from)
                }),
                "level" => (amount, |text| {
                    text.parse().ok().filter(|level| (1..=8).contains(level))
                }),
                _ => return false,
            };
            low.is_none_or(|text| read(text).is_some_and(|low| value >= low))
                && high.is_none_or(|text| read(text).is_some_and(|high| value <= high))
        })
    };
    let fluids = table.fluid_set(json.field("fluids")?)?;
    Ok(fluids
        .into_iter()
        .map(|fluid| {
            let amounts = (0..=8).filter(|&amount| takes(fluid, amount));
            (fluid, amounts.fold(0, |bits, amount| bits | 1 << amount))
        })
        .collect())
}

/// Where a predicate or a state provider looks: a chunk region being decorated, or a
/// running world.
pub trait Place {
    fn block(&mut self, pos: [i32; 3]) -> u16;
    fn survives(&mut self, state: u16, pos: [i32; 3]) -> bool;
    fn biome(&mut self, pos: [i32; 3]) -> u16;
    /// Whether no entity keeps a full block out of `pos`.
    fn unobstructed(&mut self, pos: [i32; 3]) -> bool;
    /// Whether height `y` is one the world has.
    fn inside(&self, y: i32) -> bool;
    /// The first free height of a column by a heightmap.
    fn height(&mut self, kind: Heightmap, x: i32, z: i32) -> i32;
    /// What vertical anchors go by.
    fn heights(&self) -> GenContext;
}

impl Place for (&Decoration, &mut Region<'_>) {
    fn block(&mut self, pos: [i32; 3]) -> u16 {
        self.1.get(pos)
    }
    fn survives(&mut self, state: u16, pos: [i32; 3]) -> bool {
        self.0.survives(self.1, state, pos)
    }
    fn biome(&mut self, pos: [i32; 3]) -> u16 {
        self.1.biome(pos)
    }
    // A region has no entities when it is decorated.
    fn unobstructed(&mut self, _pos: [i32; 3]) -> bool {
        true
    }
    fn inside(&self, y: i32) -> bool {
        !self.1.is_outside_build_height(y)
    }
    fn height(&mut self, kind: Heightmap, x: i32, z: i32) -> i32 {
        self.1.height_at(kind, x, z)
    }
    fn heights(&self) -> GenContext {
        self.0.context()
    }
}

/// A rule test (`RuleTest`), testing a state at a position.
#[derive(Clone, Debug)]
pub enum RuleTest {
    AlwaysTrue,
    AllOf(Vec<RuleTest>),
    AnyOf(Vec<RuleTest>),
    Not(Box<RuleTest>),
    Block(u16),
    State(u16),
    Tag(BlockSet),
    Height(i32, i32),
    RandomBlock(u16, f32),
    RandomState(u16, f32),
}

impl RuleTest {
    pub fn parse(json: &Json, table: &BlockTable) -> Result<RuleTest, String> {
        let list = || {
            json.field("rules")?
                .as_array()?
                .iter()
                .map(|r| RuleTest::parse(r, table))
                .collect::<Result<Vec<_>, _>>()
        };
        let probability = || Ok::<f32, String>(json.field("probability")?.as_f64()? as f32);
        Ok(match json.field("predicate_type")?.as_str()? {
            "minecraft:always_true" => RuleTest::AlwaysTrue,
            "minecraft:all_of" => RuleTest::AllOf(list()?),
            "minecraft:any_of" => RuleTest::AnyOf(list()?),
            "minecraft:not" => {
                RuleTest::Not(Box::new(RuleTest::parse(json.field("rule")?, table)?))
            }
            "minecraft:block_match" => {
                RuleTest::Block(table.block(json.field("block")?.as_str()?)?)
            }
            "minecraft:blockstate_match" => {
                RuleTest::State(table.state(json.field("block_state")?)?)
            }
            "minecraft:tag_match" => {
                RuleTest::Tag(table.tag(json.field("tag")?.as_str()?)?.clone())
            }
            "minecraft:height_match" => RuleTest::Height(
                json.field("min_inclusive")?.as_i32()?,
                json.field("max_inclusive")?.as_i32()?,
            ),
            "minecraft:random_block_match" => {
                RuleTest::RandomBlock(table.block(json.field("block")?.as_str()?)?, probability()?)
            }
            "minecraft:random_blockstate_match" => {
                RuleTest::RandomState(table.state(json.field("block_state")?)?, probability()?)
            }
            other => return Err(format!("unknown rule test {other}")),
        })
    }

    pub fn test(&self, table: &BlockTable, state: u16, pos: [i32; 3], random: &mut Random) -> bool {
        match self {
            RuleTest::AlwaysTrue => true,
            RuleTest::AllOf(rules) => rules.iter().all(|r| r.test(table, state, pos, random)),
            RuleTest::AnyOf(rules) => rules.iter().any(|r| r.test(table, state, pos, random)),
            RuleTest::Not(rule) => !rule.test(table, state, pos, random),
            RuleTest::Block(block) => table.block_of(state) == *block,
            RuleTest::State(s) => state == *s,
            RuleTest::Tag(set) => table.in_tag(state, set),
            RuleTest::Height(min, max) => *min <= pos[1] && pos[1] <= *max,
            RuleTest::RandomBlock(block, p) => {
                table.block_of(state) == *block && random.next_float() < *p
            }
            RuleTest::RandomState(s, p) => state == *s && random.next_float() < *p,
        }
    }
}
