//! What a mob is heard and seen doing that nobody but the players near it
//! need know (VMC-042d): `Entity.playSound` of a step or a landing, and
//! `ServerLevel.sendParticles`. A herd makes one every few ticks, so they
//! stay typed until they leave: a tick packs those a player is near enough
//! to get (`pack`) for the sessions (`Protocol.Cues`), the replays and the
//! calls between ticks get them as event terms (`value`).

use super::facts::MobFacts;
use super::random::LegacyRandom;
use super::term::Value;
use crate::wire::varint;

/// How far particles reach (`ServerLevel.sendParticles`, without
/// `overrideLimiter`).
const PARTICLES_REACH: f64 = 32.0;

#[derive(Clone, Debug, PartialEq)]
pub enum Cue {
    Sound(Noise),
    Particles(Box<Particles>),
}

/// A sound event by id, at `at`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Noise {
    pub sound: i32,
    pub source: i32,
    pub at: [f64; 3],
    pub volume: f32,
    pub pitch: f32,
}

/// `ClientboundLevelParticlesPacket`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Particles {
    pub kind: i32,
    pub option: Grain,
    pub at: [f64; 3],
    pub count: i32,
    pub spread: [f32; 3],
    pub speed: [f32; 3],
    pub mode: Mode,
}

/// A particle's own data (`ParticleOptions`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Grain {
    Plain,
    /// `BlockParticleOption`: a state.
    Block(u16),
    /// `ItemParticleOption`: one of an item.
    Item(i32),
    /// `SpellParticleOption`.
    Spell {
        color: i32,
        power: f32,
    },
}

/// `RandomizationType`: how the client spreads them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    Default = 0,
    Alternative = 1,
    AlternativeWithSpeed = 2,
}

impl Particles {
    /// `sendParticles(kind, at, count, spread, speed)`.
    pub fn new(
        kind: i32,
        option: Grain,
        at: [f64; 3],
        count: i32,
        spread: [f64; 3],
        speed: f64,
    ) -> Particles {
        Particles {
            kind,
            option,
            at,
            count,
            spread: spread.map(|v| v as f32),
            speed: [speed as f32; 3],
            mode: Mode::Default,
        }
    }

    fn option(&self) -> Vec<u8> {
        let mut out = Vec::new();
        match self.option {
            Grain::Plain => {}
            Grain::Block(state) => varint(&mut out, state.into()),
            // A template of one: the item, its count and no component.
            Grain::Item(item) => {
                varint(&mut out, item as u32);
                out.extend_from_slice(&[1, 0, 0]);
            }
            Grain::Spell { color, power } => {
                out.extend_from_slice(&color.to_be_bytes());
                out.extend_from_slice(&power.to_be_bytes());
            }
        }
        out
    }
}

impl Cue {
    pub fn particles(particles: Particles) -> Cue {
        Cue::Particles(Box::new(particles))
    }

    /// `sendParticles` of particle `name`.
    pub fn sent(
        facts: &MobFacts,
        name: &str,
        option: Grain,
        at: [f64; 3],
        count: i32,
        spread: [f64; 3],
        speed: f64,
    ) -> Option<Cue> {
        let kind = facts.sounds.particle(name)?;
        Some(Cue::particles(Particles::new(
            kind, option, at, count, spread, speed,
        )))
    }

    pub fn at(&self) -> [f64; 3] {
        match self {
            Cue::Sound(s) => s.at,
            Cue::Particles(p) => p.at,
        }
    }

    /// How far it reaches: a sound sixteen blocks, further the louder it is
    /// above 1 (`SoundEvent.getRange`).
    pub fn reach(&self) -> f64 {
        match self {
            Cue::Sound(s) => 16.0 * f64::from(s.volume.max(1.0)),
            Cue::Particles(_) => PARTICLES_REACH,
        }
    }

    /// The packet's payload (`level_particles`, or `sound` with the client's
    /// `seed`).
    pub fn payload(&self, seed: i64) -> Vec<u8> {
        let mut out = Vec::with_capacity(80);
        match self {
            Cue::Sound(s) => {
                varint(&mut out, s.sound as u32 + 1);
                varint(&mut out, s.source as u32);
                for v in s.at {
                    out.extend_from_slice(&((v * 8.0) as i32).to_be_bytes());
                }
                out.extend_from_slice(&s.volume.to_be_bytes());
                out.extend_from_slice(&s.pitch.to_be_bytes());
                out.extend_from_slice(&seed.to_be_bytes());
            }
            Cue::Particles(p) => {
                varint(&mut out, p.kind as u32);
                out.extend(p.option());
                out.extend_from_slice(&[0, 0]);
                for v in p.at {
                    out.extend_from_slice(&v.to_be_bytes());
                }
                for v in p.spread.iter().chain(&p.speed) {
                    out.extend_from_slice(&v.to_be_bytes());
                }
                varint(&mut out, p.count as u32);
                out.push(p.mode as u8);
            }
        }
        out
    }

    /// It for the sessions: `x, y, z, reach` (doubles), 0 for a sound and 1
    /// for particles, the payload's size (16 bits) and the payload.
    pub fn pack(&self, seed: i64, out: &mut Vec<u8>) {
        for v in self.at() {
            out.extend_from_slice(&v.to_be_bytes());
        }
        out.extend_from_slice(&self.reach().to_be_bytes());
        out.push(matches!(self, Cue::Particles(_)) as u8);
        let payload = self.payload(seed);
        out.extend_from_slice(&(payload.len() as u16).to_be_bytes());
        out.extend(payload);
    }

    /// Whether one of `ears` is near enough to get it.
    pub fn heard(&self, ears: &[[f64; 3]]) -> bool {
        let (at, reach) = (self.at(), self.reach());
        ears.iter().any(|e| {
            let d = [e[0] - at[0], e[1] - at[1], e[2] - at[2]];
            d[0] * d[0] + d[1] * d[1] + d[2] * d[2] < reach * reach
        })
    }

    /// It as `Body.event_packet/3` takes it: `{:sound, id, source, volume,
    /// pitch, seed}` from the mob, or `{:particles, {id, option}, at, spread,
    /// speeds, count, mode}`.
    pub fn value(&self, seed: i64) -> Value {
        let int = |v: i32| Value::Int(v.into());
        match self {
            Cue::Sound(s) => Value::Tuple(vec![
                Value::atom("sound"),
                int(s.sound),
                int(s.source),
                Value::Float(s.volume.into()),
                Value::Float(s.pitch.into()),
                Value::Int(seed),
            ]),
            Cue::Particles(p) => Value::Tuple(vec![
                Value::atom("particles"),
                Value::tuple([int(p.kind), Value::Binary(p.option())]),
                Value::vec3(p.at),
                Value::vec3(p.spread.map(f64::from)),
                Value::vec3(p.speed.map(f64::from)),
                int(p.count),
                int(p.mode as i32),
            ]),
        }
    }
}

/// `Entity.sendBubbleColumnParticles` over the column that ends in `top`.
pub fn bubbles(
    facts: &MobFacts,
    top: [i32; 3],
    random: &mut LegacyRandom,
    mut send: impl FnMut(Cue),
) {
    for _ in 0..2 {
        for (name, spread, speed) in [("splash", [0.0; 3], 1.0), ("bubble", [0.0, 0.01, 0.0], 0.2)]
        {
            let [x, y, z] = top.map(f64::from);
            let at = [x + random.double(), y + 1.0, z + random.double()];
            if let Some(kind) = facts.sounds.particle(&format!("minecraft:{name}")) {
                send(Cue::particles(Particles::new(
                    kind,
                    Grain::Plain,
                    at,
                    1,
                    spread,
                    speed,
                )));
            }
        }
    }
}

/// Where and how much dust a landing on block `cell` raises after `fall`,
/// `safe` of it harmless; none within that.
pub fn dust(cell: [i32; 3], fall: f64, safe: f64, at: [f64; 3]) -> Option<([f64; 3], i32)> {
    let power = (fall + 1.0e-6 - safe).floor();
    if power <= 0.0 {
        return None;
    }
    let [mut x, y, mut z] = at;
    if cell[0] != x.floor() as i32 || cell[2] != z.floor() as i32 {
        let middle = [f64::from(cell[0]) + 0.5, f64::from(cell[2]) + 0.5];
        let (dx, dz) = (x - f64::from(cell[0]) - 0.5, z - f64::from(cell[2]) - 0.5);
        let most = dx.abs().max(dz.abs());
        x = middle[0] + dx / most * 0.5;
        z = middle[1] + dz / most * 0.5;
    }
    let scale = (f64::from(0.2_f32) + power / 15.0).min(2.5);
    Some(([x, y, z], (150.0 * scale) as i32))
}

/// `playAmethystStepSound`, `since` ticks after the last one as `loud`: how
/// loud it is now, and the volume and pitch of its chime.
pub fn chime(loud: f32, since: i64, draw: f32) -> (f32, f32, f32) {
    let loud = loud * 0.997_f64.powf(since as f64) as f32;
    let loud = (loud + 0.07).min(1.0);
    (loud, 0.1 + loud * 1.2, 0.5 + loud * draw * 1.2)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dust_grows_with_the_fall_and_keeps_to_the_edge_of_its_block() {
        let at = [0.5, 1.0, 0.5];
        assert_eq!(dust([0, 0, 0], 3.9, 3.0, at), None);
        assert_eq!(dust([0, 0, 0], 4.0, 3.0, at), Some((at, 40)));
        assert_eq!(dust([0, 0, 0], 100.0, 3.0, at), Some((at, 375)));
        // It hangs over the block's side: at that side, as far along.
        let hanging = [1.2, 1.0, 0.7];
        let (at, _) = dust([0, 0, 0], 4.0, 3.0, hanging).unwrap();
        assert!((at[0] - 1.0).abs() < 1e-9 && at[1] == 1.0);
        assert!((at[2] - (0.5 + 0.2 / 0.7 * 0.5)).abs() < 1e-9);
    }

    #[test]
    fn a_walk_on_crystal_chimes_louder() {
        let (first, volume, pitch) = chime(0.0, 40, 0.5);
        assert_eq!(first, 0.07);
        assert!((volume - 0.184).abs() < 1e-6 && (pitch - 0.542).abs() < 1e-6);
        let (second, ..) = chime(first, 20, 0.5);
        assert!((second - (0.07 * 0.941_68 + 0.07)).abs() < 1e-5);
        assert_eq!(chime(1.0, 20, 0.0).0, 1.0);
    }

    #[test]
    fn a_cue_reaches_only_those_near() {
        let step = |volume| {
            Cue::Sound(Noise {
                sound: 4,
                source: 6,
                at: [0.0; 3],
                volume,
                pitch: 1.0,
            })
        };
        assert!(step(0.15).heard(&[[15.9, 0.0, 0.0]]));
        assert!(!step(0.15).heard(&[[16.0, 0.0, 0.0], [0.0, 90.0, 0.0]]));
        assert!(step(10.0).heard(&[[150.0, 0.0, 0.0]]));
        let puff = Particles::new(300, Grain::Block(200), [0.0; 3], 4, [0.0; 3], 0.15);
        let puff = Cue::particles(puff);
        assert!(puff.heard(&[[0.0, 31.0, 0.0]]) && !puff.heard(&[[0.0, 33.0, 0.0]]));
        assert!(!puff.heard(&[]));
        let mut out = Vec::new();
        puff.pack(7, &mut out);
        let size = u16::from_be_bytes([out[33], out[34]]) as usize;
        assert_eq!(
            (out[32], size, out.len()),
            (1, puff.payload(7).len(), 35 + size)
        );
    }
}
