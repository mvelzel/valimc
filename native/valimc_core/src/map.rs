//! What a held map draws of the terrain around its player (VMC-051d1,
//! `MapItem.update`): each tick every sixteenth column of the map within the
//! player's reach, and the columns after one that changed. A pixel shows the
//! most frequent map colour of the blocks it covers, seen from above, shaded
//! by its height against the pixel north of it, or by its water's depth.

use crate::column;
use crate::flags::{BlockFlags, WORLD_SURFACE};
use crate::section::{Storage, index};
use std::sync::atomic::{AtomicU32, Ordering::Relaxed};
use std::sync::{Arc, OnceLock};

pub const SIZE: i32 = 128;
pub const PIXELS: usize = (SIZE * SIZE) as usize;

// `MapColor` ids.
const NONE: u8 = 0;
const DIRT: u8 = 10;
const STONE: u8 = 11;
const WATER: u8 = 12;
const ORANGE: u8 = 15;
const BROWN: u8 = 26;

// `MapColor.Brightness` ids.
const LOW: u8 = 0;
const NORMAL: u8 = 1;
const HIGH: u8 = 2;
const LOWEST: u8 = 3;

/// Per block state, its own map colour and the one a map shows for it under
/// the sky: its fluid's when its top does not close.
pub struct MapColours(Vec<[u8; 2]>);

impl MapColours {
    /// Two bytes a state.
    pub fn new(bytes: &[u8]) -> Option<Self> {
        let (pairs, rest) = bytes.as_chunks::<2>();
        let valid = rest.is_empty() && pairs.iter().flatten().all(|&c| c < 64);
        valid.then(|| Self(pairs.to_vec()))
    }

    pub fn state_count(&self) -> usize {
        self.0.len()
    }
}

/// Where a map is and who draws on it.
pub struct Drawing {
    pub centre: (i32, i32),
    /// Blocks a pixel covers in each direction: 1, 2, 4, 8 or 16.
    pub scale: i32,
    /// The player's distance from the centre, rounded down to blocks.
    pub offset: (i32, i32),
    /// How often this player has drawn on it.
    pub step: i32,
    pub ceiling: bool,
    pub min_y: i32,
}

/// The changed rectangle, both corners included.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Changed {
    pub min: (u8, u8),
    pub max: (u8, u8),
}

/// What a chunk's columns show a map, kept with the snapshot they were read
/// of: maps look at the same columns every sixteenth tick. Filled as they
/// are looked at.
#[derive(Default)]
pub struct Seen(OnceLock<Box<[AtomicU32; 256]>>);

impl Seen {
    fn column(&self, (x, z): (i32, i32), read: impl FnOnce() -> (u8, i32, i32)) -> (u8, i32, i32) {
        let columns = self
            .0
            .get_or_init(|| Box::new(std::array::from_fn(|_| AtomicU32::new(0))));
        let cell = &columns[((x & 15) << 4 | (z & 15)) as usize];
        // A colour of 6 bits, a height and a depth of 10 each, and one for
        // having been read.
        let kept = cell.load(Relaxed);
        if kept != 0 {
            let y = (kept >> 10 & 1023) as i32 + column::MIN_Y;
            return ((kept >> 20 & 63) as u8, y, (kept & 1023) as i32);
        }
        let (colour, y, depth) = read();
        let height = (y - column::MIN_Y) as u32;
        cell.store(
            1 << 31 | (colour as u32) << 20 | height << 10 | depth as u32,
            Relaxed,
        );
        (colour, y, depth)
    }
}

/// A chunk as a map reads it.
#[derive(Clone, Copy)]
pub struct Chunk<'a> {
    pub sections: &'a [Arc<Storage>],
    pub seen: &'a Seen,
}

struct Pixel {
    colour: u8,
    height: f64,
    water: i32,
}

pub struct Terrain<'a> {
    pub flags: &'a BlockFlags,
    pub colours: &'a MapColours,
    pub min_y: i32,
}

impl Terrain<'_> {
    /// The colour, height and water depth of a column seen from above.
    fn column(&self, sections: &[Arc<Storage>], x: i32, z: i32) -> (u8, i32, i32) {
        let (x, z) = ((x & 15) as usize, (z & 15) as usize);
        let state = |y: i32| {
            let local = (y - column::MIN_Y) as usize;
            sections[local >> 4].get(index(x, local & 15, z))
        };
        let top = column::height(sections, x, z, self.flags, WORLD_SURFACE) as i32;
        let mut y = (column::MIN_Y + top).max(self.min_y);
        if y <= self.min_y {
            return (STONE, y, 0);
        }
        let mut shown;
        loop {
            y -= 1;
            shown = self.colours.0[state(y) as usize];
            if shown[0] != NONE || y <= self.min_y {
                break;
            }
        }
        let fluid = |s: u16| self.flags.get(s) & crate::flags::FLUID != 0;
        if y <= self.min_y || !fluid(state(y)) {
            return (shown[0], y, 0);
        }
        let (mut below, mut depth) = (y - 1, 0);
        loop {
            let wet = fluid(state(below));
            below -= 1;
            depth += 1;
            if below <= self.min_y || !wet {
                return (shown[1], y, depth);
            }
        }
    }

    fn pixel(
        &self,
        chunk: Chunk,
        (x, z): (i32, i32),
        scale: i32,
        visit: &mut impl FnMut(i32, i32),
    ) -> Pixel {
        // Few colours meet in a pixel: a list in the order they came up.
        let mut counts: Vec<(u8, u32)> = Vec::with_capacity(8);
        let (mut height, mut water) = (0.0, 0);
        for dx in 0..scale {
            for dz in 0..scale {
                let at = (x + dx, z + dz);
                let read = || self.column(chunk.sections, at.0, at.1);
                let (colour, y, depth) = chunk.seen.column(at, read);
                visit(x + dx, z + dz);
                height += y as f64 / (scale * scale) as f64;
                water += depth;
                match counts.iter_mut().find(|(c, _)| *c == colour) {
                    Some((_, n)) => *n += 1,
                    None => counts.push((colour, 1)),
                }
            }
        }
        // Of the most frequent ones, the first that came up.
        let mut most = (NONE, 0);
        for count in counts {
            if count.1 > most.1 {
                most = count;
            }
        }
        Pixel {
            colour: most.0,
            height,
            water: water / (scale * scale),
        }
    }
}

/// Under a ceiling a map shows noise.
fn ceiling(x: i32, z: i32) -> Pixel {
    let noise = x.wrapping_add(z.wrapping_mul(231_871));
    let noise = noise
        .wrapping_mul(noise)
        .wrapping_mul(31_287_121)
        .wrapping_add(noise.wrapping_mul(11));
    Pixel {
        colour: if (noise >> 20) & 1 == 0 { DIRT } else { STONE },
        height: 100.0,
        water: 0,
    }
}

fn brightness(pixel: &Pixel, north: f64, scale: i32, odd: bool) -> u8 {
    let odd = if odd { 1.0 } else { 0.0 };
    if pixel.colour == WATER {
        let deep = pixel.water as f64 * 0.1 + odd * 0.2;
        if deep < 0.5 {
            HIGH
        } else if deep > 0.9 {
            LOW
        } else {
            NORMAL
        }
    } else {
        let slope = (pixel.height - north) * 4.0 / (scale + 4) as f64 + (odd - 0.5) * 0.4;
        if slope > 0.6 {
            HIGH
        } else if slope < -0.6 {
            LOW
        } else {
            NORMAL
        }
    }
}

/// Draw one tick of a holder on `colours`: the changed rectangle, if any.
/// `chunks` gives a chunk, nothing where it is not loaded: such a
/// pixel keeps its colour, and so does the one south of it, whose shade
/// depends on it. `visit` hears of every block column looked at.
pub fn draw<'a>(
    colours: &mut [u8; PIXELS],
    drawing: &Drawing,
    flags: &BlockFlags,
    facts: &MapColours,
    chunks: impl Fn((i32, i32)) -> Option<Chunk<'a>>,
    mut visit: impl FnMut(i32, i32),
) -> Option<Changed> {
    let scale = drawing.scale;
    let terrain = Terrain {
        flags,
        colours: facts,
        min_y: drawing.min_y,
    };
    let half = SIZE / 2;
    let player = (
        drawing.offset.0 / scale + half,
        drawing.offset.1 / scale + half,
    );
    let radius = SIZE / scale / if drawing.ceiling { 2 } else { 1 };
    let mut changed: Option<Changed> = None;
    let mut again = false;
    for x in player.0.saturating_sub(radius) + 1..player.0.saturating_add(radius) {
        if (x & 15) != (drawing.step & 15) && !again {
            continue;
        }
        again = false;
        if !(0..SIZE).contains(&x) {
            continue;
        }
        let mut north = Some(0.0);
        let rows = player.1.saturating_sub(radius) - 1..player.1.saturating_add(radius);
        for y in rows.start.max(-1)..rows.end.min(SIZE) {
            let at = (
                (drawing.centre.0 / scale + x - half).wrapping_mul(scale),
                (drawing.centre.1 / scale + y - half).wrapping_mul(scale),
            );
            let Some(chunk) = chunks((at.0 >> 4, at.1 >> 4)) else {
                north = None;
                continue;
            };
            let pixel = if drawing.ceiling {
                ceiling(at.0, at.1)
            } else {
                terrain.pixel(chunk, at, scale, &mut visit)
            };
            let odd = (x + y) & 1 != 0;
            let shade = north.map(|north| brightness(&pixel, north, scale, odd));
            north = Some(pixel.height);
            let distance = (x - player.0).pow(2) + (y - player.1).pow(2);
            let rim = distance > (radius - 2).pow(2);
            let (Some(shade), true) =
                (shade, y >= 0 && distance < radius * radius && (!rim || odd))
            else {
                continue;
            };
            let cell = &mut colours[(x + y * SIZE) as usize];
            let colour = pixel.colour << 2 | shade;
            if *cell != colour {
                *cell = colour;
                again = true;
                let (x, y) = (x as u8, y as u8);
                let c = changed.get_or_insert(Changed {
                    min: (x, y),
                    max: (x, y),
                });
                c.min = (c.min.0.min(x), c.min.1.min(y));
                c.max = (c.max.0.max(x), c.max.1.max(y));
            }
        }
    }
    changed
}

/// The outline of the land and water an explorer map starts with
/// (`MapItem.renderBiomePreviewMap`, VMC-051d4): `wet` says whether the biome
/// at a pixel is watery. Water is orange, hatched away from the shore, and the
/// land along it brown.
pub fn outline(colours: &mut [u8; PIXELS], wet: impl Fn(i32, i32) -> bool) {
    let wet: Vec<bool> = (0..SIZE * SIZE).map(|i| wet(i % SIZE, i / SIZE)).collect();
    let wet = |x: i32, y: i32| wet[(x + y * SIZE) as usize];
    for y in 1..SIZE - 1 {
        for x in 1..SIZE - 1 {
            let around = (-1..2)
                .flat_map(|dx| (-1..2).map(move |dy| (dx, dy)))
                .filter(|&at| at != (0, 0) && wet(x + at.0, y + at.1))
                .count();
            let colour = match (wet(x, y), around) {
                (true, 8) if y % 2 == 0 => {
                    let wave = x + (crate::mobs::mth::sin(y as f64) * 7.0) as i32;
                    let shade = match wave / 8 % 5 {
                        0 | 4 => LOW,
                        2 => HIGH,
                        _ => NORMAL,
                    };
                    ORANGE << 2 | shade
                }
                (true, 8) => continue,
                (true, 6..) => ORANGE << 2 | NORMAL,
                (true, 2..) => ORANGE << 2 | LOW,
                (true, _) => ORANGE << 2 | LOWEST,
                (false, 0) => continue,
                (false, 4..) => BROWN << 2 | NORMAL,
                (false, _) => BROWN << 2 | LOWEST,
            };
            colours[(x + y * SIZE) as usize] = colour;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::column::{Column, HEIGHT, MIN_Y};
    use crate::flags::{AIR, FLUID};

    // Air, stone, water, glass and a fence in water.
    fn facts() -> (BlockFlags, MapColours) {
        let flags = vec![AIR, WORLD_SURFACE, WORLD_SURFACE | FLUID, WORLD_SURFACE];
        let mut colours = vec![0, 0, STONE, STONE, WATER, WATER, 0, 0];
        let flags = [flags, vec![WORLD_SURFACE | FLUID]].concat();
        colours.extend([13, WATER]);
        (
            BlockFlags::new(flags).unwrap(),
            MapColours::new(&colours).unwrap(),
        )
    }

    // A chunk whose columns hold `layers` (count and state) from the bottom up.
    fn chunk(layers: &[(usize, u16)]) -> Vec<Arc<Storage>> {
        let mut states: Vec<u16> = layers
            .iter()
            .flat_map(|&(n, s)| std::iter::repeat_n(s, n))
            .collect();
        states.resize(HEIGHT, 0);
        Column::from_layers(&states.try_into().unwrap()).sections
    }

    fn whole<'a>(sections: &'a [Arc<Storage>], seen: &'a Seen) -> Chunk<'a> {
        Chunk { sections, seen }
    }

    fn at(offset: (i32, i32), step: i32) -> Drawing {
        Drawing {
            centre: (0, 0),
            scale: 1,
            offset,
            step,
            ceiling: false,
            min_y: MIN_Y,
        }
    }

    #[test]
    fn a_column_shows_its_first_coloured_block_and_its_waters_depth() {
        let (flags, colours) = facts();
        let terrain = Terrain {
            flags: &flags,
            colours: &colours,
            min_y: MIN_Y,
        };
        let see = |layers: &[(usize, u16)]| terrain.column(&chunk(layers), 3, 5);
        assert_eq!(see(&[(70, 1)]), (STONE, 5, 0));
        assert_eq!(see(&[(70, 1), (2, 3)]), (STONE, 5, 0));
        assert_eq!(see(&[(70, 1), (4, 2)]), (WATER, 9, 4));
        // What stands in water shows it unless its top closes.
        assert_eq!(see(&[(70, 1), (1, 4)]), (WATER, 6, 1));
        // The void shows bedrock's colour, glass alone nothing.
        assert_eq!(see(&[]), (STONE, MIN_Y, 0));
        assert_eq!(see(&[(3, 3)]), (NONE, MIN_Y, 0));
    }

    #[test]
    fn a_step_draws_its_columns_until_nothing_changes() {
        let (flags, colours) = facts();
        let ground = chunk(&[(70, 1)]);
        let seen = Seen::default();
        let mut map = [0; PIXELS];
        let mut draw = |step| {
            super::draw(
                &mut map,
                &at((0, 0), step),
                &flags,
                &colours,
                |_| Some(whole(&ground, &seen)),
                |_, _| {},
            )
        };
        // The first column that changes takes every one after it along.
        let first = draw(1).unwrap();
        assert_eq!((first.min.0, first.max.0), (1, 127));
        assert_eq!(draw(1), None);
        // Then only the columns before it are left.
        let last = draw(0).unwrap();
        assert_eq!((last.min.0, last.max.0), (0, 0));
        // Flat ground is of one shade; its rim is dithered.
        assert_eq!(map[64 + 64 * 128], STONE << 2 | NORMAL);
    }

    #[test]
    fn what_is_not_loaded_keeps_its_colours_and_shades_nothing() {
        let (flags, colours) = facts();
        let ground = chunk(&[(70, 1)]);
        let seen = Seen::default();
        let mut map = [7; PIXELS];
        for step in 0..32 {
            super::draw(
                &mut map,
                &at((0, 0), step),
                &flags,
                &colours,
                |(_, z)| (z >= 0).then_some(whole(&ground, &seen)),
                |_, _| {},
            );
        }
        // Chunk z 0 begins at row 64: its first row needs the one north of it.
        assert_eq!(map[64 + 63 * 128], 7);
        assert_eq!(map[64 + 64 * 128], 7);
        assert_eq!(map[64 + 65 * 128], STONE << 2 | NORMAL);
    }

    #[test]
    fn a_ceiling_halves_the_reach_and_shows_noise() {
        let (flags, colours) = facts();
        let ground = chunk(&[(70, 1)]);
        let seen = Seen::default();
        let mut map = [0; PIXELS];
        for step in 0..32 {
            let drawing = Drawing {
                ceiling: true,
                ..at((0, 0), step)
            };
            super::draw(
                &mut map,
                &drawing,
                &flags,
                &colours,
                |_| Some(whole(&ground, &seen)),
                |_, _| {},
            );
        }
        assert_eq!(map[64 + 128 * 32 - 64], 0);
        let shown: Vec<u8> = map.iter().map(|c| c >> 2).filter(|&c| c != 0).collect();
        assert!(shown.contains(&DIRT) && shown.contains(&STONE));
    }

    #[test]
    fn a_column_is_read_once() {
        let seen = Seen::default();
        for found in [(WATER, MIN_Y, 0), (63, 319, 384), (NONE, 5, 1)] {
            let at = (found.1, found.2);
            assert_eq!(seen.column(at, || found), found);
            assert_eq!(seen.column(at, || unreachable!()), found);
        }
    }
}
