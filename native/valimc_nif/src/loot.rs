//! Loot tables. Evaluating one takes microseconds, so it runs on a normal
//! scheduler in the region owner.

use crate::codec::nbt_atoms;
use crate::worldgen::json_of;
use crate::{binary, reply};
use rustler::{Atom, Encoder, Env, NifResult, ResourceArc, Term};
use valimc_core::loot::{EnchantmentLevel, Offer};

mod atoms {
    rustler::atoms! { unknown_loot_table }
}

// ---- Container loot tables (VMC-072a) ----

pub struct LootRegistry {
    pub(crate) loot: std::sync::Arc<valimc_core::loot::Loot>,
}

#[rustler::resource_impl]
impl rustler::Resource for LootRegistry {}

/// Parse the loot facts (`priv/loot/tables.json`, `registries.json`); facts it
/// cannot evaluate raise.
#[rustler::nif(schedule = "DirtyCpu")]
fn loot_registry(tables: Term, registries: Term) -> NifResult<(Atom, ResourceArc<LootRegistry>)> {
    reply((|| {
        let loot = valimc_core::loot::Loot::parse(&json_of(tables)?, &json_of(registries)?)?;
        Ok(ResourceArc::new(LootRegistry {
            loot: std::sync::Arc::new(loot),
        }))
    })())
}

/// `{:error, :unknown_loot_table}` unless the facts hold `table` (a world's
/// block entity may name any).
fn known(registry: &LootRegistry, table: &str) -> NifResult<()> {
    if registry.loot.has_table(table) {
        Ok(())
    } else {
        Err(rustler::Error::Term(Box::new(atoms::unknown_loot_table())))
    }
}

/// What a table may ask the world, answered up front: the biome at the loot
/// origin, what exploration maps' searches find by structure tag (`"*"`
/// answers any) and the next free map id. `missing` is the first search it has
/// no answer for; without `next_map` a map's id says its scale, `i32::MAX - scale`
/// (VMC-051d4).
struct LootAnswers {
    biome: Option<String>,
    structures: Vec<(String, Option<[i32; 3]>)>,
    missing: Option<(String, i32, bool)>,
    next_map: Option<i32>,
}

/// Structure searches answered by tag: `[{tag, {x, y, z} | nil}]`.
type StructureAnswers = Vec<(String, Option<(i32, i32, i32)>)>;

/// `LootAnswers` as they come: the biome, the structures and the next map id.
#[derive(rustler::NifTuple)]
struct AnswersTerm {
    biome: Option<String>,
    structures: StructureAnswers,
    next_map: Option<i32>,
}

/// Where a table is opened, and with what luck.
#[derive(rustler::NifTuple)]
struct Opening {
    luck: f64,
    origin: (f64, f64, f64),
}

impl Opening {
    fn origin(&self) -> [f64; 3] {
        let (x, y, z) = self.origin;
        [x, y, z]
    }
}

impl From<AnswersTerm> for LootAnswers {
    fn from(term: AnswersTerm) -> Self {
        LootAnswers::new(term.biome, term.structures, term.next_map)
    }
}

impl LootAnswers {
    fn new(biome: Option<String>, structures: StructureAnswers, next_map: Option<i32>) -> Self {
        Self {
            biome,
            structures: structures
                .into_iter()
                .map(|(k, p)| (k, p.map(|(x, y, z)| [x, y, z])))
                .collect(),
            missing: None,
            next_map,
        }
    }

    /// `{:locate, tag, radius, skip_existing}` for the search that is missing.
    fn locate<'a>(&self, env: Env<'a>) -> Option<Term<'a>> {
        let (tag, radius, skip) = self.missing.as_ref()?;
        Some((crate::atoms::locate(), tag, radius, skip).encode(env))
    }
}

impl valimc_core::loot::LootWorld for LootAnswers {
    fn biome(&mut self, _pos: [i32; 3]) -> Option<String> {
        self.biome.clone()
    }
    fn map_structure(
        &mut self,
        tag: Option<&str>,
        structures: &[String],
        _origin: [i32; 3],
        radius: i32,
        skip_existing: bool,
    ) -> Option<[i32; 3]> {
        let key = tag.map_or_else(|| structures.join(","), str::to_string);
        match self.structures.iter().find(|(k, _)| *k == key || k == "*") {
            Some((_, found)) => *found,
            None => {
                self.missing.get_or_insert((key, radius, skip_existing));
                None
            }
        }
    }
    fn new_map(&mut self, _x: i32, _z: i32, scale: i32) -> i32 {
        match &mut self.next_map {
            Some(next) => {
                *next += 1;
                *next - 1
            }
            None => i32::MAX - scale,
        }
    }
}

/// A `Valimc.NBT` term.
fn nbt_term<'a>(env: Env<'a>, kind: Atom, value: Term<'a>) -> Term<'a> {
    (kind, value).encode(env)
}

fn nbt_compound<'a>(env: Env<'a>, fields: Vec<(&str, Term<'a>)>) -> Term<'a> {
    let map = fields.into_iter().fold(Term::map_new(env), |map, (k, v)| {
        map.map_put(binary(env, k.as_bytes()).encode(env), v)
            .expect("map")
    });
    nbt_term(env, nbt_atoms::compound(), map)
}

fn nbt_string<'a>(env: Env<'a>, s: &str) -> Term<'a> {
    nbt_term(
        env,
        nbt_atoms::string(),
        binary(env, s.as_bytes()).encode(env),
    )
}

fn nbt_int<'a>(env: Env<'a>, n: i32) -> Term<'a> {
    nbt_term(env, nbt_atoms::int(), n.encode(env))
}

/// A text component's JSON as NBT: objects as compounds, strings, booleans
/// as bytes, integers as ints, other numbers as doubles, lists.
fn json_nbt<'a>(env: Env<'a>, json: &valimc_core::worldgen::json::Json) -> Term<'a> {
    use valimc_core::worldgen::json::Json;
    match json {
        Json::Object(fields) => nbt_compound(
            env,
            fields
                .iter()
                .map(|(k, v)| (k.as_str(), json_nbt(env, v)))
                .collect(),
        ),
        Json::String(s) => nbt_string(env, s),
        Json::Bool(b) => nbt_term(env, nbt_atoms::byte(), (*b as i32).encode(env)),
        Json::Number(n) if n.fract() == 0.0 && n.abs() < 2_147_483_648.0 => nbt_int(env, *n as i32),
        Json::Number(n) => nbt_term(
            env,
            nbt_atoms::double(),
            binary(env, &n.to_be_bytes()).encode(env),
        ),
        Json::Array(items) => {
            let tags: Vec<Term<'a>> = items.iter().map(|i| json_nbt(env, i)).collect();
            list_term(env, tags)
        }
        Json::Null => nbt_compound(env, Vec::new()),
    }
}

/// `Valimc.NBT.list/1` of tagged terms: one element type, values unwrapped.
fn list_term<'a>(env: Env<'a>, tags: Vec<Term<'a>>) -> Term<'a> {
    if tags.is_empty() {
        return nbt_term(
            env,
            nbt_atoms::list(),
            (nbt_atoms::end_(), Vec::<Term>::new()).encode(env),
        );
    }
    let mut kind = None;
    let mut values = Vec::with_capacity(tags.len());
    for tag in tags {
        let (k, v): (Atom, Term<'a>) = tag.decode().expect("tagged term");
        kind = Some(k);
        values.push(v);
    }
    nbt_term(
        env,
        nbt_atoms::list(),
        (kind.expect("a kind"), values).encode(env),
    )
}

/// A loot stack as an item tag (`{id, count, components}` as world files
/// store it), with what it was `smelted` from where that adds to it.
fn loot_stack<'a>(env: Env<'a>, stack: &valimc_core::loot::Stack) -> Term<'a> {
    let mut components: Vec<(&str, Term<'a>)> = Vec::new();
    let levels = |list: &Vec<(String, i32)>| {
        nbt_compound(
            env,
            list.iter()
                .map(|(e, l)| (e.as_str(), nbt_int(env, *l)))
                .collect(),
        )
    };
    if !stack.enchantments.is_empty() {
        components.push(("minecraft:enchantments", levels(&stack.enchantments)));
    }
    if !stack.stored_enchantments.is_empty() {
        components.push((
            "minecraft:stored_enchantments",
            levels(&stack.stored_enchantments),
        ));
    }
    if stack.damage != 0 {
        components.push(("minecraft:damage", nbt_int(env, stack.damage)));
    }
    if let Some(p) = &stack.potion {
        components.push((
            "minecraft:potion_contents",
            nbt_compound(env, vec![("potion", nbt_string(env, p))]),
        ));
    }
    if !stack.stew_effects.is_empty() {
        let entries = stack
            .stew_effects
            .iter()
            .map(|(e, d)| {
                let mut fields = vec![("id", nbt_string(env, e))];
                if *d != 160 {
                    fields.push(("duration", nbt_int(env, *d)));
                }
                nbt_compound(env, fields)
            })
            .collect();
        components.push(("minecraft:suspicious_stew_effects", list_term(env, entries)));
    }
    if let Some(i) = &stack.instrument {
        components.push(("minecraft:instrument", nbt_string(env, i)));
    }
    if let Some(a) = stack.ominous_amplifier {
        components.push(("minecraft:ominous_bottle_amplifier", nbt_int(env, a)));
    }
    if let Some(n) = &stack.item_name {
        components.push(("minecraft:item_name", json_nbt(env, n)));
    }
    if let Some(n) = &stack.custom_name {
        components.push(("minecraft:custom_name", json_nbt(env, n)));
    }
    if let Some(id) = stack.map_id {
        components.push(("minecraft:map_id", nbt_int(env, id)));
    }
    if !stack.map_decorations.is_empty() {
        let entries = stack
            .map_decorations
            .iter()
            .map(|(key, kind, x, z, rotation)| {
                (
                    key.as_str(),
                    nbt_compound(
                        env,
                        vec![
                            ("type", nbt_string(env, kind)),
                            (
                                "x",
                                nbt_term(
                                    env,
                                    nbt_atoms::double(),
                                    binary(env, &x.to_be_bytes()).encode(env),
                                ),
                            ),
                            (
                                "z",
                                nbt_term(
                                    env,
                                    nbt_atoms::double(),
                                    binary(env, &z.to_be_bytes()).encode(env),
                                ),
                            ),
                            (
                                "rotation",
                                nbt_term(
                                    env,
                                    nbt_atoms::float(),
                                    binary(env, &rotation.to_be_bytes()).encode(env),
                                ),
                            ),
                        ],
                    ),
                )
            })
            .collect();
        components.push(("minecraft:map_decorations", nbt_compound(env, entries)));
    }
    for (name, value) in &stack.components {
        components.push((name.as_str(), json_nbt(env, value)));
    }
    if let Some(rgb) = stack.dyed_color {
        components.push(("minecraft:dyed_color", nbt_int(env, rgb)));
    }
    if !stack.block_state.is_empty() {
        components.push((
            "minecraft:block_state",
            nbt_compound(
                env,
                stack
                    .block_state
                    .iter()
                    .map(|(k, v)| (k.as_str(), nbt_string(env, v)))
                    .collect(),
            ),
        ));
    }
    let mut fields = vec![
        ("id", nbt_string(env, &stack.item)),
        ("count", nbt_int(env, stack.count)),
    ];
    if !components.is_empty() {
        fields.push(("components", nbt_compound(env, components)));
    }
    if let Some(item) = &stack.smelted {
        fields.push(("smelted", nbt_string(env, item)));
    }
    nbt_compound(env, fields)
}

fn loot_random(seed: i64) -> valimc_core::worldgen::random::Random {
    valimc_core::worldgen::random::Random::legacy(seed)
}

/// What a table draws from: a seed, or a world's random sequence at its
/// state `{lo, hi}` (VMC-053q5) or a level's random `{:legacy, state}`
/// (VMC-034v), whose state after the draws comes back.
#[derive(rustler::NifUntaggedEnum)]
enum LootSource {
    Seed(i64),
    Sequence((i64, i64)),
    Level((Atom, u64)),
}

/// The state a table left what it drew from in.
#[derive(rustler::NifUntaggedEnum)]
enum LootState {
    Sequence((i64, i64)),
    Level(u64),
}

impl LootSource {
    fn random(&self) -> valimc_core::worldgen::random::Random {
        match *self {
            LootSource::Seed(seed) => loot_random(seed),
            LootSource::Sequence((lo, hi)) => {
                valimc_core::worldgen::random::Random::xoroshiro128(lo as u64, hi as u64)
            }
            LootSource::Level((_, state)) => {
                valimc_core::worldgen::random::Random::legacy_at(state)
            }
        }
    }

    /// The state of `random`, drawn from since, unless it began at a seed.
    fn after(&self, random: &valimc_core::worldgen::random::Random) -> Option<LootState> {
        match self {
            LootSource::Seed(_) => None,
            LootSource::Sequence(_) => random
                .xoroshiro_state()
                .map(|(lo, hi)| LootState::Sequence((lo as i64, hi as i64))),
            LootSource::Level(_) => random.legacy_state().map(LootState::Level),
        }
    }
}

/// The items' tags and the state of what they were drawn from (`LootSource::after`).
type Drawn<'a> = (Vec<Term<'a>>, Option<LootState>);

fn drawn<'a>(
    env: Env<'a>,
    source: &LootSource,
    (items, random): (
        Vec<valimc_core::loot::Stack>,
        valimc_core::worldgen::random::Random,
    ),
) -> Drawn<'a> {
    (
        items.iter().map(|s| loot_stack(env, s)).collect(),
        source.after(&random),
    )
}

/// `LootTable.fill` of an empty container with `size` slots and a stored
/// seed: the slots (item tags or nil) and the next free map id.
#[rustler::nif]
fn loot_fill<'a>(
    env: Env<'a>,
    registry: ResourceArc<LootRegistry>,
    table: String,
    seed: i64,
    at: Opening,
    size: usize,
    answers: AnswersTerm,
) -> NifResult<(Atom, Term<'a>)> {
    known(&registry, &table)?;
    let mut world = LootAnswers::from(answers);
    let slots = match registry.loot.fill(
        &table,
        loot_random(seed),
        at.luck as f32,
        at.origin(),
        size,
        &mut world,
    ) {
        Ok(slots) => slots,
        Err(message) => return reply(Err(message)),
    };
    let terms: Vec<Term<'a>> = slots
        .iter()
        .map(|slot| match slot {
            Some(stack) => loot_stack(env, stack),
            None => rustler::types::atom::nil().encode(env),
        })
        .collect();
    let filled = (terms, world.next_map).encode(env);
    reply(Ok(world.locate(env).unwrap_or(filled)))
}

/// `LootTable.getRandomItems` (brushable blocks with a stored seed, `/loot`):
/// the item tags, the next free map id and the sequence's state (`drawn`).
#[rustler::nif]
fn loot_items<'a>(
    env: Env<'a>,
    registry: ResourceArc<LootRegistry>,
    table: String,
    source: LootSource,
    at: Opening,
    answers: AnswersTerm,
) -> NifResult<(Atom, Term<'a>)> {
    known(&registry, &table)?;
    let mut world = LootAnswers::from(answers);
    reply(
        registry
            .loot
            .items(
                &table,
                source.random(),
                at.luck as f32,
                at.origin(),
                &mut world,
            )
            .map(|items| {
                let (items, state) = drawn(env, &source, items);
                let given = (items, world.next_map, state).encode(env);
                world.locate(env).unwrap_or(given)
            }),
    )
}

/// An entity's death drops (`LivingEntity.dropFromLootTable`, VMC-037n):
/// `death` is `{on_fire, baby, vehicle, killed_by_player, attacker,
/// direct_attacker, {type, properties, source}}`, each attacker `{type,
/// enchantments}` (its entity type or nil, its main-hand enchantments as
/// `[{id, level}]`) or nil, `type` the dead one's own or nil, `properties` its as
/// `[{name, value}]` (VMC-043c), `biome` where it is, if its table asks (VMC-034q:
/// a fishing hook's). The item tags of the drops. A gift's or shearing's
/// table reads the same entity.
type DamageTerm = (
    Vec<String>,
    Option<String>,
    Option<String>,
    bool,
    Vec<(String, String)>,
);
/// An attacker's type and its main-hand stack's enchantments.
type AttackerTerm = (Option<String>, Vec<EnchantmentLevel>);
type DeathTerm = (
    bool,
    bool,
    Option<String>,
    bool,
    Option<AttackerTerm>,
    Option<AttackerTerm>,
    // The victim's type and properties, and the killing damage (VMC-043d): its type's
    // tags, its direct and source entities' types, whether they are one, the
    // source entity's properties; or nil.
    (Option<String>, Vec<(String, String)>, Option<DamageTerm>),
);

#[rustler::nif]
fn loot_entity<'a>(
    env: Env<'a>,
    registry: ResourceArc<LootRegistry>,
    table: String,
    source: LootSource,
    at: Opening,
    death: DeathTerm,
    biome: Option<String>,
) -> NifResult<(Atom, Drawn<'a>)> {
    known(&registry, &table)?;
    let (
        on_fire,
        baby,
        vehicle,
        killed_by_player,
        attacker,
        direct_attacker,
        (entity_type, properties, damage),
    ) = death;
    let (attacker_type, attacker) = attacker.map_or((None, None), |(t, m)| (t, Some(m)));
    let (direct_attacker_type, direct_attacker) =
        direct_attacker.map_or((None, None), |(t, m)| (t, Some(m)));
    let mut world = LootAnswers::new(biome, vec![("*".to_string(), None)], None);
    reply(
        registry
            .loot
            .entity_items(
                &table,
                source.random(),
                at.luck as f32,
                at.origin(),
                valimc_core::loot::Death {
                    entity_type,
                    on_fire,
                    baby,
                    vehicle,
                    killed_by_player,
                    attacker,
                    direct_attacker,
                    attacker_type,
                    direct_attacker_type,
                    properties,
                    source: damage.map(|(tags, direct, source, is_direct, source_properties)| {
                        valimc_core::loot::DamageInfo {
                            tags,
                            direct,
                            source,
                            is_direct,
                            source_properties,
                        }
                    }),
                },
                &mut world,
            )
            .map(|items| drawn(env, &source, items)),
    )
}

/// A broken block's drops (`BlockBehaviour.getDrops`, VMC-029e): `block` is
/// `{name, properties, {tool, tool_enchantments}, entity, explosion_radius,
/// neighbours, dynamic}` with `properties` as `[{name, value}]`, the tool's
/// item (`minecraft:air` for an empty hand) and its `[{id, level}]` enchantments,
/// whether an entity broke it, an explosion's radius or nil, and the blocks a
/// location check may read as `[{{dx, dy, dz}, name, properties}]`, and the
/// dynamic drops as `[{name, [item]}]`. The item tags of the drops.
type BreakTerm = (
    String,
    Vec<(String, String)>,
    (String, Vec<EnchantmentLevel>),
    bool,
    Option<f64>,
    Vec<((i32, i32, i32), String, Vec<(String, String)>)>,
    Vec<(String, Vec<String>)>,
);

#[rustler::nif]
fn loot_block<'a>(
    env: Env<'a>,
    registry: ResourceArc<LootRegistry>,
    table: String,
    source: LootSource,
    origin: (f64, f64, f64),
    block: BreakTerm,
) -> NifResult<(Atom, Drawn<'a>)> {
    known(&registry, &table)?;
    let (name, properties, (tool, tool_enchantments), entity, radius, neighbours, dynamic) = block;
    let mut world = LootAnswers::new(None, vec![("*".to_string(), None)], None);
    reply(
        registry
            .loot
            .block_items(
                &table,
                source.random(),
                [origin.0, origin.1, origin.2],
                valimc_core::loot::BlockBreak {
                    block: name,
                    properties,
                    tool,
                    tool_enchantments,
                    entity,
                    explosion_radius: radius.map(|r| r as f32),
                    neighbours: neighbours
                        .into_iter()
                        .map(|((x, y, z), b, p)| ([x, y, z], b, p))
                        .collect(),
                    dynamic,
                },
                &mut world,
            )
            .map(|items| drawn(env, &source, items)),
    )
}

// ---- Villager trades (VMC-044b1) ----

/// An offer's cost as an item tag.
fn cost_tag<'a>(env: Env<'a>, cost: &valimc_core::loot::trades::Cost) -> Term<'a> {
    let mut fields = vec![
        ("id", nbt_string(env, &cost.item)),
        ("count", nbt_int(env, cost.count)),
    ];
    if let Some(p) = &cost.potion {
        fields.push((
            "components",
            nbt_compound(
                env,
                vec![(
                    "minecraft:potion_contents",
                    nbt_compound(env, vec![("potion", nbt_string(env, p))]),
                )],
            ),
        ));
    }
    nbt_compound(env, fields)
}

/// `RandomSequences.createSequence` of `id` (nil without it) for world seed
/// `seed` and `salt`: the Xoroshiro state `{lo, hi}` as signed longs.
#[rustler::nif]
fn loot_sequence(seed: i64, salt: i32, id: Option<String>) -> (i64, i64) {
    let (lo, hi) = valimc_core::loot::trades::sequence(seed, salt, id.as_deref());
    (lo as i64, hi as i64)
}

/// `addOffersFromTradeSet` of `set` for a merchant of `villager_type` at
/// `origin`, drawing from the sequence state `{lo, hi}`:
/// `{:offers, [{buy, buy_b, sell, max_uses, xp, price_multiplier}], {lo,
/// hi}, next_map}` (costs and result as item tags), or `{:locate, tag,
/// radius, skip_existing}` when an exploration map needs a structure `answers` does not
/// hold (nothing is drawn).
#[rustler::nif]
fn loot_trades<'a>(
    env: Env<'a>,
    registry: ResourceArc<LootRegistry>,
    set: String,
    state: (i64, i64),
    villager_type: String,
    origin: (f64, f64, f64),
    answers: AnswersTerm,
) -> NifResult<(Atom, Term<'a>)> {
    let mut world = LootAnswers::from(answers);
    let merchant = valimc_core::loot::trades::Merchant {
        villager_type,
        origin: [origin.0, origin.1, origin.2],
    };
    let mut random =
        valimc_core::worldgen::random::Random::xoroshiro128(state.0 as u64, state.1 as u64);
    let offers = match registry
        .loot
        .trade_offers(&set, &merchant, &mut random, &mut world)
    {
        Ok(offers) => offers,
        Err(message) => return reply(Err(message)),
    };
    if let Some(locate) = world.locate(env) {
        return reply(Ok(locate));
    }
    let nil = rustler::types::atom::nil().encode(env);
    let terms: Vec<Term<'a>> = offers
        .iter()
        .map(|o| {
            (
                cost_tag(env, &o.buy),
                o.buy_b.as_ref().map_or(nil, |b| cost_tag(env, b)),
                loot_stack(env, &o.sell),
                o.max_uses,
                o.xp,
                o.price_multiplier as f64,
            )
                .encode(env)
        })
        .collect();
    let (lo, hi) = random.xoroshiro_state().expect("a sequence is Xoroshiro");
    reply(Ok((
        rustler::types::atom::Atom::from_str(env, "offers")?,
        terms,
        (lo as i64, hi as i64),
        world.next_map,
    )
        .encode(env)))
}

/// The trade set a profession draws at `level`, the wandering trader's sets
/// (`profession` nil), and each set's random sequence: `[{set, sequence}]`.
#[rustler::nif]
fn loot_trade_sets(
    registry: ResourceArc<LootRegistry>,
    profession: Option<String>,
    level: i32,
) -> Vec<(String, Option<String>)> {
    let trades = registry.loot.trades();
    let sets: Vec<String> = match profession {
        Some(p) => trades
            .profession_set(&p, level)
            .map(|s| vec![s.to_string()])
            .unwrap_or_default(),
        None => trades.wandering_sets().to_vec(),
    };
    sets.into_iter()
        .map(|s| {
            let sequence = trades.set_sequence(&s).map(str::to_string);
            (s, sequence)
        })
        .collect()
}

/// The enchanting table's offers (VMC-038a): `{:ok, [{cost, clue}]}` for
/// its three slots, a clue `{enchantment, level}` or nil.
#[rustler::nif]
fn loot_table_offers(
    registry: ResourceArc<LootRegistry>,
    item: String,
    bookcases: i32,
    seed: i32,
) -> NifResult<(Atom, Vec<Offer>)> {
    reply(
        registry
            .loot
            .table_offers(&item, bookcases, seed)
            .map(|offers| offers.into_iter().collect()),
    )
}

/// The enchantments the table's button `slot` gives `item` at `cost`.
#[rustler::nif]
fn loot_table_enchant(
    registry: ResourceArc<LootRegistry>,
    item: String,
    seed: i32,
    slot: i32,
    cost: i32,
) -> NifResult<(Atom, Vec<EnchantmentLevel>)> {
    reply(registry.loot.table_enchant(&item, seed, slot, cost))
}

/// Enchantments and the state of what they were drawn from.
type Enchanted = (Vec<EnchantmentLevel>, Option<LootState>);

/// The enchantments `item`, which says how `enchantable` it is, gets at `cost`
/// out of `options` (all without), drawn from `source`, whose state after comes
/// with them (VMC-053r4a, `EnchantmentHelper.selectEnchantment`).
#[rustler::nif]
fn loot_enchant_options(
    registry: ResourceArc<LootRegistry>,
    source: LootSource,
    item: String,
    enchantable: i32,
    cost: i32,
    options: Option<Vec<String>>,
) -> NifResult<(Atom, Enchanted)> {
    let mut random = source.random();
    let chosen =
        registry
            .loot
            .enchant_options(&mut random, &item, enchantable, cost, options.as_deref());
    reply(chosen.map(|list| (list, source.after(&random))))
}
