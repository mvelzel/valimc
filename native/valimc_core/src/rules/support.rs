//! Vanilla `canSurvive` and the survival half of `updateShape`, from the
//! generated survival facts (`SupportOracle`). Two sets exist (VMC-029c,
//! VMC-077d): decoration's (`priv/worldgen/survival.json`), checked before
//! placement with the block's own cell read like a neighbour and unlit
//! chunks' light; and live play's (`priv/physics/support.json`), checked
//! after placement, where a rule that reads light has a table per band of raw
//! brightness, and each state also has a reaction per update direction
//! while it cannot survive (break at once, schedule its tick, or nothing) and
//! neighbour overrides (the other half of a door, bed or tall plant). A
//! state's rule reads a few cells, maps each to its class in a partition of
//! all states, and looks the class combination up in a table.

use crate::worldgen::json::Json;

/// A partition of all states into classes, from runs `[first state, class,
/// …]` (shared with the shape update facts), or from an object with the `runs`
/// and how many `classes` there are, where a data pack's tags leave the last
/// without a state.
pub(crate) struct Partition {
    /// Run starts and their classes.
    starts: Vec<u16>,
    classes: Vec<u8>,
    pub(crate) radix: usize,
}

impl Partition {
    pub(crate) fn parse(partition: &Json) -> Result<Partition, String> {
        let runs = partition.get("runs").unwrap_or(partition).as_array()?;
        let mut starts = Vec::with_capacity(runs.len() / 2);
        let mut classes = Vec::with_capacity(runs.len() / 2);
        for pair in runs.chunks(2) {
            starts.push(pair[0].as_i32()? as u16);
            classes.push(pair[1].as_i32()? as u8);
        }
        let radix = match partition.get("classes") {
            Some(classes) => classes.as_i32()? as usize,
            None => classes.iter().copied().max().unwrap_or(0) as usize + 1,
        };
        Ok(Partition {
            starts,
            classes,
            radix,
        })
    }

    pub(crate) fn class(&self, state: u16) -> usize {
        let run = self.starts.partition_point(|&s| s <= state) - 1;
        self.classes[run] as usize
    }
}

struct Rule {
    offsets: Vec<([i32; 3], usize)>,
    table: Vec<bool>,
    /// Of a rule that reads light: the table from each least raw brightness.
    light: Vec<(i32, Vec<bool>)>,
}

/// What an update reads: the cells around, and the raw brightness of the
/// state's own.
pub trait Around {
    fn state(&mut self, pos: [i32; 3]) -> u16;
    fn brightness(&mut self) -> i32;
}

/// Cells read through a function, where no rule reads light (decoration).
struct Unlit<'a>(&'a mut dyn FnMut([i32; 3]) -> u16);

impl Around for Unlit<'_> {
    fn state(&mut self, pos: [i32; 3]) -> u16 {
        (self.0)(pos)
    }

    fn brightness(&mut self) -> i32 {
        15
    }
}

/// What an override's neighbour class decides.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Code {
    Rule,
    Break,
    Keep,
}

struct Override {
    direction: usize,
    partition: usize,
    codes: Vec<Code>,
}

/// A dependent state's facts: its rule, and for live play its reactions
/// (0 nothing, -1 break, n > 0 a tick n ticks out) and overrides.
struct Profile {
    rule: Option<u32>,
    reactions: [i32; 6],
    overrides: Vec<Override>,
}

/// What an update from one direction does to a dependent state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reaction {
    Keep,
    Break,
    Tick(i32),
}

pub struct Support {
    partitions: Vec<Partition>,
    rules: Vec<Rule>,
    profiles: Vec<Profile>,
    /// Per state: its profile, if it has one.
    profile_of: Vec<Option<u32>>,
}

impl Support {
    /// Either set of facts: live play's carries `profiles`, decoration's
    /// names a rule per state run.
    pub fn parse(json: &Json) -> Result<Support, String> {
        let partitions = json
            .field("partitions")?
            .as_array()?
            .iter()
            .map(Partition::parse)
            .collect::<Result<Vec<_>, String>>()?;
        let bits = |text: &str| text.bytes().map(|b| b == b'1').collect::<Vec<bool>>();
        let rules = json
            .field("rules")?
            .as_array()?
            .iter()
            .map(|rule| {
                let offsets = rule.field("offsets")?.as_array()?;
                let parts = rule.field("partitions")?.as_array()?;
                let offsets = offsets
                    .iter()
                    .zip(parts)
                    .map(|(o, p)| {
                        let o = o.as_array()?;
                        Ok((
                            [o[0].as_i32()?, o[1].as_i32()?, o[2].as_i32()?],
                            p.as_i32()? as usize,
                        ))
                    })
                    .collect::<Result<Vec<_>, String>>()?;
                let table = bits(rule.field("table")?.as_str()?);
                let light = match rule.get("light") {
                    None => Vec::new(),
                    Some(bands) => bands
                        .as_array()?
                        .iter()
                        .map(|band| {
                            let band = band.as_array()?;
                            Ok((band[0].as_i32()?, bits(band[1].as_str()?)))
                        })
                        .collect::<Result<Vec<_>, String>>()?,
                };
                Ok(Rule {
                    offsets,
                    table,
                    light,
                })
            })
            .collect::<Result<Vec<_>, String>>()?;
        let profiles = match json.get("profiles") {
            None => (0..rules.len())
                .map(|rule| Profile {
                    rule: Some(rule as u32),
                    reactions: [0; 6],
                    overrides: Vec::new(),
                })
                .collect(),
            Some(profiles) => profiles
                .as_array()?
                .iter()
                .map(|profile| {
                    let rule = match profile.get("rule") {
                        Some(Json::Null) | None => None,
                        Some(rule) => Some(rule.as_i32()? as u32),
                    };
                    let reactions = profile.field("reactions")?.as_array()?;
                    let mut directions = [0; 6];
                    for (d, reaction) in reactions.iter().enumerate().take(6) {
                        directions[d] = reaction.as_i32()?;
                    }
                    let overrides = profile
                        .field("overrides")?
                        .as_array()?
                        .iter()
                        .map(|o| {
                            let o = o.as_array()?;
                            let codes = o[2]
                                .as_array()?
                                .iter()
                                .map(|c| match c.as_i32()? {
                                    0 => Ok(Code::Rule),
                                    1 => Ok(Code::Break),
                                    2 => Ok(Code::Keep),
                                    code => Err(format!("override code {code}")),
                                })
                                .collect::<Result<Vec<_>, String>>()?;
                            Ok(Override {
                                direction: o[0].as_i32()? as usize,
                                partition: o[1].as_i32()? as usize,
                                codes,
                            })
                        })
                        .collect::<Result<Vec<_>, String>>()?;
                    Ok(Profile {
                        rule,
                        reactions: directions,
                        overrides,
                    })
                })
                .collect::<Result<Vec<_>, String>>()?,
        };
        let count = json.field("state_count")?.as_i32()? as usize;
        let mut profile_of = vec![None; count];
        for run in json.field("states")?.as_array()? {
            let run = run.as_array()?;
            let (first, last, profile) = (
                run[0].as_i32()? as usize,
                run[1].as_i32()? as usize,
                run[2].as_i32()? as u32,
            );
            if profile as usize >= profiles.len() {
                return Err("survival state run names no profile".into());
            }
            for slot in &mut profile_of[first..=last] {
                *slot = Some(profile);
            }
        }
        Ok(Support {
            partitions,
            rules,
            profiles,
            profile_of,
        })
    }

    fn profile(&self, state: u16) -> Option<&Profile> {
        self.profile_of[state as usize].map(|p| &self.profiles[p as usize])
    }

    /// Whether the state has survival facts.
    pub fn dependent(&self, state: u16) -> bool {
        self.profile_of[state as usize].is_some()
    }

    fn class(&self, partition: usize, state: u16) -> usize {
        self.partitions[partition].class(state)
    }

    fn rule_survives(&self, rule: Option<u32>, pos: [i32; 3], around: &mut dyn Around) -> bool {
        let Some(rule) = rule else {
            return true;
        };
        let rule = &self.rules[rule as usize];
        let mut index = 0usize;
        for (offset, partition) in &rule.offsets {
            let neighbour =
                around.state([pos[0] + offset[0], pos[1] + offset[1], pos[2] + offset[2]]);
            index = index * self.partitions[*partition].radix + self.class(*partition, neighbour);
        }
        if rule.light.is_empty() {
            return rule.table[index];
        }
        let brightness = around.brightness();
        let band = rule.light.iter().rfind(|(least, _)| *least <= brightness);
        band.is_some_and(|(_, table)| table[index])
    }

    /// `state.canSurvive(level, pos)`, reading neighbours through `read`.
    pub fn survives(
        &self,
        state: u16,
        pos: [i32; 3],
        read: &mut dyn FnMut([i32; 3]) -> u16,
    ) -> bool {
        self.survives_in(state, pos, &mut Unlit(read))
    }

    /// `state.canSurvive(level, pos)` in the light of what is around it.
    pub fn survives_in(&self, state: u16, pos: [i32; 3], around: &mut dyn Around) -> bool {
        self.profile(state)
            .is_none_or(|p| self.rule_survives(p.rule, pos, around))
    }

    fn override_code(
        &self,
        profile: &Profile,
        pos: [i32; 3],
        d: usize,
        around: &mut dyn Around,
    ) -> Code {
        match profile.overrides.iter().find(|o| o.direction == d) {
            Some(o) => o.codes[self.class(o.partition, around.state(super::at(pos, d)))],
            None => Code::Rule,
        }
    }

    /// The survival half of `updateShape` after the neighbour in direction
    /// `d` changed (live play's facts).
    pub fn update(&self, state: u16, pos: [i32; 3], d: usize, around: &mut dyn Around) -> Reaction {
        let Some(profile) = self.profile(state) else {
            return Reaction::Keep;
        };
        match self.override_code(profile, pos, d, around) {
            Code::Break => Reaction::Break,
            Code::Keep => Reaction::Keep,
            Code::Rule => match profile.reactions[d] {
                0 => Reaction::Keep,
                _ if self.rule_survives(profile.rule, pos, around) => Reaction::Keep,
                -1 => Reaction::Break,
                delay => Reaction::Tick(delay),
            },
        }
    }

    /// At the state's scheduled tick: whether it can no longer survive or a
    /// neighbour override breaks it (live play's facts).
    pub fn breaks(&self, state: u16, pos: [i32; 3], around: &mut dyn Around) -> bool {
        let Some(profile) = self.profile(state) else {
            return false;
        };
        !self.rule_survives(profile.rule, pos, around)
            || profile
                .overrides
                .iter()
                .any(|o| self.override_code(profile, pos, o.direction, around) == Code::Break)
    }
}
