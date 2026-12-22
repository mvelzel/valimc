//! A dimension's structure starts as live generation's state (VMC-077n):
//! vanilla's `STRUCTURE_STARTS`, made the first time a chunk within 8 of them
//! needs them (its terrain's beards, its decoration's pieces) and kept until
//! every chunk a start reaches is decorated. Placement changes a start in
//! place, as vanilla changes the start it saves: a temple's ground height
//! settles in the first chunk that places it, once-only pieces stay placed.
//!
//! Decorations that place the same piece always run one after the other (a
//! piece spans at most three chunks, and the generation scheduler orders
//! decorations within two chunks of each other), so a chunk's starts are
//! locked only while one decoration places one of them; decorations far
//! apart may place different pieces of one large start meanwhile.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use super::structure::{Start, StructureEnv};

/// Makes the starts of one chunk.
type Create<'a> = &'a dyn Fn(i32, i32) -> Result<Vec<Start>, String>;

/// A start and the chunks it reaches that are not decorated yet.
struct Live {
    start: Start,
    pending: BTreeSet<(i32, i32)>,
}

/// The starts of one chunk still to place.
struct ChunkStarts {
    /// Made without a start: it never gets one, so nobody need lock it.
    none: bool,
    live: Mutex<Vec<Live>>,
}

/// A chunk of the table: made once, by the first job that gets to it, while
/// others that need it wait. Neighbouring jobs run at the same time and need
/// nearly the same chunks, and one large start takes milliseconds to make.
#[derive(Default)]
struct Slot {
    /// A job is making it: others make what nobody makes yet first.
    claimed: AtomicBool,
    made: OnceLock<Result<ChunkStarts, String>>,
}

impl Slot {
    fn starts(&self) -> Option<&ChunkStarts> {
        self.made.get()?.as_ref().ok()
    }
}

/// What a snapshot keeps of a start: its structure, the chunks it still
/// reaches and each piece's placement state.
struct Saved {
    structure: usize,
    pending: Vec<(i32, i32)>,
    pieces: Vec<Vec<i32>>,
}

#[derive(Default)]
pub struct StartTable {
    chunks: Mutex<HashMap<(i32, i32), Arc<Slot>>>,
    /// Starts of a snapshot not made again yet.
    restored: Mutex<HashMap<(i32, i32), Vec<Saved>>>,
}

/// The chunks whose 16 × 16 columns a box reaches.
fn reached(start: &Start) -> BTreeSet<(i32, i32)> {
    let b = &start.bbox;
    let mut out = BTreeSet::new();
    for x in b.min_x >> 4..=b.max_x >> 4 {
        for z in b.min_z >> 4..=b.max_z >> 4 {
            out.insert((x, z));
        }
    }
    out
}

const SNAPSHOT_VERSION: u8 = 1;

impl StartTable {
    pub fn new() -> StartTable {
        StartTable::default()
    }

    /// Makes the starts of `slot`'s chunk unless they are made; waits for a
    /// job that is making them.
    fn make<'a>(
        &self,
        slot: &'a Slot,
        chunk: (i32, i32),
        create: Create,
    ) -> Result<&'a ChunkStarts, String> {
        let (mut first, mut used) = (false, false);
        let made = slot.made.get_or_init(|| {
            first = true;
            let mut live: Vec<Live> = create(chunk.0, chunk.1)?
                .into_iter()
                .map(|start| Live {
                    pending: reached(&start),
                    start,
                })
                .collect();
            let restored = self.restored.lock().map_err(|_| "start table poisoned")?;
            if let Some(saved) = restored.get(&chunk) {
                used = true;
                live = restore(live, saved)?;
            }
            Ok(ChunkStarts {
                none: live.is_empty(),
                live: Mutex::new(live),
            })
        });
        if used {
            // Only now: a snapshot reads the starts there until they are made.
            let mut restored = self.restored.lock().map_err(|_| "start table poisoned")?;
            restored.remove(&chunk);
        }
        if first && made.is_err() {
            // The next job that needs the chunk tries again.
            let mut chunks = self.chunks.lock().map_err(|_| "start table poisoned")?;
            chunks.remove(&chunk);
        }
        let starts = made.as_ref().map_err(String::clone)?;
        Ok(starts)
    }

    /// The starts of every chunk within 8 of the chunks from `(x0, z0)` to
    /// `(x1, z1)`: all that can reach them.
    pub fn around(
        &self,
        env: &StructureEnv,
        from: (i32, i32),
        to: (i32, i32),
    ) -> Result<Around, String> {
        self.gather(from, to, &|x, z| Ok(env.create_structures(x, z)?.0))
    }

    fn gather(
        &self,
        (x0, z0): (i32, i32),
        (x1, z1): (i32, i32),
        create: Create,
    ) -> Result<Around, String> {
        let mut starts = HashMap::new();
        let mut missing = Vec::new();
        {
            let mut chunks = self.chunks.lock().map_err(|_| "start table poisoned")?;
            for x in x0 - 8..=x1 + 8 {
                for z in z0 - 8..=z1 + 8 {
                    let slot = chunks.entry((x, z)).or_default();
                    match slot.starts() {
                        Some(made) if made.none => {}
                        Some(_) => {
                            starts.insert((x, z), slot.clone());
                        }
                        None => missing.push(((x, z), slot.clone())),
                    }
                }
            }
        }
        let mut keep = |chunk, slot: Arc<Slot>| -> Result<(), String> {
            if !self.make(&slot, chunk, create)?.none {
                starts.insert(chunk, slot);
            }
            Ok(())
        };
        let mut others = Vec::new();
        for (chunk, slot) in missing {
            if slot.claimed.swap(true, Ordering::Relaxed) {
                others.push((chunk, slot));
            } else {
                keep(chunk, slot)?;
            }
        }
        for (chunk, slot) in others {
            keep(chunk, slot)?;
        }
        Ok(Around { starts })
    }

    /// Chunks with starts left to place and the starts among them.
    pub fn len(&self) -> (usize, usize) {
        let chunks = self
            .chunks
            .lock()
            .map_or_else(|_| HashMap::new(), |c| c.clone());
        let made = chunks.values().filter_map(|slot| slot.starts());
        made.fold((0, 0), |(chunks, starts), c| {
            (chunks + 1, starts + c.live.lock().map_or(0, |l| l.len()))
        })
    }

    pub fn is_empty(&self) -> bool {
        self.len().1 == 0
    }

    /// Approximate bytes the table holds.
    pub fn heap_bytes(&self) -> usize {
        let chunks = self
            .chunks
            .lock()
            .map_or_else(|_| HashMap::new(), |c| c.clone());
        chunks
            .values()
            .filter_map(|slot| slot.starts())
            .map(|c| {
                64 + c.live.lock().map_or(0, |live| {
                    live.iter()
                        .map(|l| 256 + l.start.pieces.len() * 256 + l.pending.len() * 16)
                        .sum()
                })
            })
            .sum()
    }

    /// The starts left to place, for a snapshot: per chunk, per start its
    /// structure, the chunks it still reaches and its pieces' placement
    /// state (VMC-077n); chunks without starts are made again when needed.
    pub fn encode(&self) -> Result<Vec<u8>, String> {
        // First: a restored chunk made from here on keeps its entry meanwhile.
        let restored = self.restored.lock().map_err(|_| "start table poisoned")?;
        let chunks = self
            .chunks
            .lock()
            .map_err(|_| "start table poisoned")?
            .clone();
        let mut made = HashSet::new();
        let mut entries: Vec<((i32, i32), Vec<Saved>)> = Vec::new();
        for (&chunk, slot) in &chunks {
            let Some(starts) = slot.starts() else {
                continue;
            };
            made.insert(chunk);
            let live = starts.live.lock().map_err(|_| "start table poisoned")?;
            if !live.is_empty() {
                entries.push((
                    chunk,
                    live.iter()
                        .map(|l| Saved {
                            structure: l.start.structure,
                            pending: l.pending.iter().copied().collect(),
                            pieces: l.start.pieces.iter().map(|p| p.placement_state()).collect(),
                        })
                        .collect(),
                ));
            }
        }
        for (&chunk, saved) in restored.iter().filter(|(chunk, _)| !made.contains(chunk)) {
            entries.push((
                chunk,
                saved
                    .iter()
                    .map(|s| Saved {
                        structure: s.structure,
                        pending: s.pending.clone(),
                        pieces: s.pieces.clone(),
                    })
                    .collect(),
            ));
        }
        entries.sort_by_key(|(chunk, _)| *chunk);
        let mut out = vec![SNAPSHOT_VERSION];
        let int = |out: &mut Vec<u8>, v: i32| out.extend(v.to_be_bytes());
        int(&mut out, entries.len() as i32);
        for ((x, z), saved) in entries {
            int(&mut out, x);
            int(&mut out, z);
            int(&mut out, saved.len() as i32);
            for s in saved {
                int(&mut out, s.structure as i32);
                int(&mut out, s.pending.len() as i32);
                for (px, pz) in s.pending {
                    int(&mut out, px);
                    int(&mut out, pz);
                }
                int(&mut out, s.pieces.len() as i32);
                for piece in s.pieces {
                    int(&mut out, piece.len() as i32);
                    for v in piece {
                        int(&mut out, v);
                    }
                }
            }
        }
        Ok(out)
    }

    /// A table holding `encode`'s starts, to be made again on first need.
    pub fn decode(bytes: &[u8]) -> Result<StartTable, String> {
        let mut input = bytes;
        let bad = || "bad start table snapshot".to_string();
        let (&version, rest) = input.split_first().ok_or_else(bad)?;
        if version != SNAPSHOT_VERSION {
            return Err(format!("start table snapshot version {version}"));
        }
        input = rest;
        let mut int = || -> Result<i32, String> {
            let (head, rest) = input.split_at_checked(4).ok_or_else(bad)?;
            input = rest;
            Ok(i32::from_be_bytes(head.try_into().map_err(|_| bad())?))
        };
        let count = |v: i32| -> Result<usize, String> {
            usize::try_from(v)
                .ok()
                .filter(|&n| n <= 1 << 24)
                .ok_or_else(bad)
        };
        let mut restored = HashMap::new();
        for _ in 0..count(int()?)? {
            let chunk = (int()?, int()?);
            let mut saved = Vec::new();
            for _ in 0..count(int()?)? {
                let structure = count(int()?)?;
                let mut pending = Vec::new();
                for _ in 0..count(int()?)? {
                    pending.push((int()?, int()?));
                }
                let mut pieces = Vec::new();
                for _ in 0..count(int()?)? {
                    let mut state = Vec::new();
                    for _ in 0..count(int()?)? {
                        state.push(int()?);
                    }
                    pieces.push(state);
                }
                saved.push(Saved {
                    structure,
                    pending,
                    pieces,
                });
            }
            restored.insert(chunk, saved);
        }
        if !input.is_empty() {
            return Err(bad());
        }
        Ok(StartTable {
            chunks: Mutex::new(HashMap::new()),
            restored: Mutex::new(restored),
        })
    }
}

/// Starts made again for a snapshot's: each saved one (matched by structure
/// in order) gets its pieces' placement state and the chunks it still
/// reaches; one the snapshot lacks was finished.
fn restore(made: Vec<Live>, saved: &[Saved]) -> Result<Vec<Live>, String> {
    let mut saved = saved.iter().peekable();
    let mut out = Vec::new();
    for mut live in made {
        let Some(s) = saved.next_if(|s| s.structure == live.start.structure) else {
            continue;
        };
        if s.pieces.len() != live.start.pieces.len() {
            return Err("a snapshot's start differs from the start made again".into());
        }
        for (piece, state) in live.start.pieces.iter_mut().zip(&s.pieces) {
            piece.restore_placement_state(state)?;
        }
        live.pending = s.pending.iter().copied().collect();
        out.push(live);
    }
    if saved.next().is_some() {
        return Err("a snapshot's start is not made again".into());
    }
    Ok(out)
}

/// The starts within 8 chunks of a job's chunks, by the chunk they start in;
/// chunks made without starts are left out.
pub struct Around {
    starts: HashMap<(i32, i32), Arc<Slot>>,
}

impl Around {
    /// The starts as they are now, by chunk, for references and beards
    /// (which read nothing placement changes).
    pub fn view(&self) -> Result<HashMap<(i32, i32), Vec<Start>>, String> {
        self.starts
            .iter()
            .filter_map(|(&chunk, slot)| Some((chunk, slot.starts()?)))
            .map(|(chunk, starts)| {
                let live = starts.live.lock().map_err(|_| "start table poisoned")?;
                Ok((chunk, live.iter().map(|l| l.start.clone()).collect()))
            })
            .collect()
    }

    /// Run `f` on chunk `source`'s start of `structure`, locked meanwhile.
    pub fn with_start(
        &self,
        source: (i32, i32),
        structure: usize,
        f: &mut dyn FnMut(&mut Start) -> Result<(), String>,
    ) -> Result<(), String> {
        let Some(starts) = self.starts.get(&source).and_then(|slot| slot.starts()) else {
            return Ok(());
        };
        let mut live = starts.live.lock().map_err(|_| "start table poisoned")?;
        match live.iter_mut().find(|l| l.start.structure == structure) {
            Some(l) => f(&mut l.start),
            None => Ok(()),
        }
    }

    /// `chunk` is decorated: starts that reached it no longer wait for it,
    /// and those that reach no undecorated chunk are done.
    pub fn decorated(&self, chunk: (i32, i32)) -> Result<(), String> {
        for starts in self.starts.values().filter_map(|slot| slot.starts()) {
            let mut live = starts.live.lock().map_err(|_| "start table poisoned")?;
            live.retain_mut(|l| {
                l.pending.remove(&chunk);
                !l.pending.is_empty()
            });
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A chunk's one start: its structure, pending chunks and piece states.
    type Entry<'a> = ((i32, i32), usize, &'a [(i32, i32)], &'a [&'a [i32]]);

    fn snapshot(entries: &[Entry]) -> Vec<u8> {
        let mut out = vec![SNAPSHOT_VERSION];
        let int = |out: &mut Vec<u8>, v: i32| out.extend(v.to_be_bytes());
        int(&mut out, entries.len() as i32);
        for &((x, z), structure, pending, pieces) in entries {
            int(&mut out, x);
            int(&mut out, z);
            int(&mut out, 1);
            int(&mut out, structure as i32);
            int(&mut out, pending.len() as i32);
            for &(px, pz) in pending {
                int(&mut out, px);
                int(&mut out, pz);
            }
            int(&mut out, pieces.len() as i32);
            for piece in pieces {
                int(&mut out, piece.len() as i32);
                for &v in *piece {
                    int(&mut out, v);
                }
            }
        }
        out
    }

    #[test]
    fn a_snapshot_reads_back_as_it_was_written() {
        let bytes = snapshot(&[
            ((-4, 3), 2, &[(-4, 3)], &[&[1, 2, 3, 4, 5, 6, 0]]),
            (
                (3, -4),
                7,
                &[(3, -4), (4, -4)],
                &[&[1, 60, 3, 16, 69, 18, 64, 1, 0, 0, 1]],
            ),
        ]);
        let table = StartTable::decode(&bytes).unwrap();
        assert!(table.is_empty(), "restored starts wait until made again");
        assert_eq!(table.encode().unwrap(), bytes);
    }

    #[test]
    fn jobs_at_once_make_each_chunk_once() {
        let table = StartTable::new();
        let calls = Mutex::new(HashMap::new());
        std::thread::scope(|scope| {
            for job in 0..8 {
                let (table, calls) = (&table, &calls);
                scope.spawn(move || {
                    let create = |x, z| {
                        *calls.lock().unwrap().entry((x, z)).or_insert(0) += 1;
                        std::thread::yield_now();
                        Ok(Vec::new())
                    };
                    let around = table.gather((job % 3, 0), (job % 3, 1), &create).unwrap();
                    assert!(
                        around.starts.is_empty(),
                        "chunks without starts are left out"
                    );
                });
            }
        });
        let calls = calls.into_inner().unwrap();
        assert_eq!(calls.len(), 19 * 18);
        assert!(calls.values().all(|&n| n == 1));
        assert_eq!(table.len(), (19 * 18, 0));
    }

    #[test]
    fn a_restored_chunk_stays_in_the_snapshot_until_it_is_made() {
        let bytes = snapshot(&[((0, 0), 1, &[(0, 0)], &[&[1, 2, 3, 4, 5, 6]])]);
        let table = StartTable::decode(&bytes).unwrap();
        let failing = |x, z| match (x, z) {
            (0, 0) => Err("not now".to_string()),
            _ => Ok(Vec::new()),
        };
        assert!(table.gather((0, 0), (0, 0), &failing).is_err());
        assert_eq!(table.encode().unwrap(), bytes);
        // The next job tries again, and finds that the start is no longer made.
        let without = |_, _| Ok(Vec::new());
        assert!(table.gather((0, 0), (0, 0), &without).is_err());
        assert!(table.gather((0, 0), (0, 0), &without).is_ok());
    }

    #[test]
    fn a_damaged_snapshot_is_refused() {
        let bytes = snapshot(&[((0, 0), 1, &[(0, 0)], &[&[1, 2, 3, 4, 5, 6]])]);
        let mut other = bytes.clone();
        other[0] = SNAPSHOT_VERSION + 1;
        assert!(StartTable::decode(&other).is_err());
        assert!(StartTable::decode(&bytes[..bytes.len() - 1]).is_err());
        let mut longer = bytes.clone();
        longer.push(0);
        assert!(StartTable::decode(&longer).is_err());
    }
}
