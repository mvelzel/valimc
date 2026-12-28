//! Many scripted clients against one Minecraft server of 26.3 or 26.4.1, whichever it is
//! (VMC-057b).
//!
//! `swarm WORKLOAD.json packets.json HOST:PORT` plays the workload and writes what the
//! clients saw as JSON to the standard output. `bench/swarm.py` starts the server, keeps
//! the records and explains the workloads.
mod client;
mod histogram;
mod wire;

use client::Report;
use histogram::Histogram;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU8, AtomicU64, AtomicUsize, Ordering::Relaxed};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    Joining,
    Measuring,
    Over,
}

pub struct Work {
    pub players: usize,
    pub name_prefix: String,
    pub view: i64,
    pub join_per_second: f64,
    /// The longest wait for everyone to have joined, and then for the world to calm down.
    pub join_seconds: f64,
    pub warm_seconds: f64,
    pub seconds: f64,
    pub commands: Vec<String>,
    /// How many of the commands move the player.
    pub places: usize,
    /// Where each client stands, for `{x}`, `{y}` and `{z}`.
    pub spots: Vec<[f64; 3]>,
    pub spacing: f64,
    pub motion: String,
    pub speed: f64,
    pub radius: f64,
    pub build_every: u64,
    pub stone: i32,
    pub slow_readers: usize,
    pub slow_bytes_per_second: f64,
    pub churn_seconds: f64,
    pub silent: usize,
    pub reset: bool,
    pub rejoin: bool,
}

impl Work {
    fn read(path: &str) -> Work {
        let text = std::fs::read_to_string(path).expect("workload");
        let all: Value = serde_json::from_str(&text).expect("workload");
        let number = |key: &str, default: f64| all[key].as_f64().unwrap_or(default);
        let text = |key: &str, default: &str| all[key].as_str().unwrap_or(default).to_string();
        Work {
            players: number("players", 1.0) as usize,
            name_prefix: text("name_prefix", "Swarm"),
            view: number("view", 10.0) as i64,
            join_per_second: number("join_per_second", 0.0),
            join_seconds: number("join_seconds", 120.0),
            warm_seconds: number("warm_seconds", 10.0),
            seconds: number("seconds", 30.0),
            commands: all["commands"]
                .as_array()
                .map(|all| all.iter().map(|c| c.as_str().unwrap().into()).collect())
                .unwrap_or_default(),
            places: all["commands"].as_array().map_or(0, |commands| {
                let moves = ["tp ", "spreadplayers "];
                let moving = |c: &&Value| moves.iter().any(|m| c.as_str().unwrap().starts_with(m));
                commands.iter().filter(moving).count()
            }),
            spots: serde_json::from_value(all["spots"].clone()).unwrap_or_default(),
            spacing: number("spacing", 2.0),
            motion: text("motion", "stand"),
            speed: number("speed", 4.0),
            radius: number("radius", 3.0),
            build_every: number("build_every", 0.0) as u64,
            stone: number("stone_item", 1.0) as i32,
            slow_readers: number("slow_readers", 0.0) as usize,
            slow_bytes_per_second: number("slow_bytes_per_second", 20_000.0),
            churn_seconds: number("churn_seconds", 0.0),
            silent: number("silent", 0.0) as usize,
            reset: all["reset"].as_bool().unwrap_or(false),
            rejoin: all["rejoin"].as_bool().unwrap_or(false),
        }
    }
}

const SWINGS: usize = 1 << 16;

pub struct Shared {
    pub work: Work,
    pub protocol: wire::Protocol,
    pub address: String,
    pub epoch: Instant,
    phase: AtomicU8,
    playing: AtomicUsize,
    most: AtomicUsize,
    pub lost: AtomicUsize,
    /// Clients that have had their whole view once.
    pub viewed: AtomicUsize,
    /// When each entity last swung, in microseconds since `epoch`, beside its id.
    swings: Vec<AtomicU64>,
}

impl Shared {
    pub fn phase(&self) -> Phase {
        [Phase::Joining, Phase::Measuring, Phase::Over][self.phase.load(Relaxed) as usize]
    }

    pub fn joined(&self) {
        let playing = self.playing.fetch_add(1, Relaxed) + 1;
        self.most.fetch_max(playing, Relaxed);
    }

    pub fn left(&self, joined: bool) {
        if joined {
            self.playing.fetch_sub(1, Relaxed);
        }
    }

    pub fn swing(&self, entity: i32) {
        let at = self.epoch.elapsed().as_micros() as u64;
        let id = entity as u32 as usize;
        self.swings[id % SWINGS].store((at << 16) | ((id / SWINGS) & 0xffff) as u64, Relaxed);
    }

    /// When that entity last swung, if it is one of these clients.
    pub fn swung(&self, entity: i32) -> Option<u64> {
        let id = entity as u32 as usize;
        let kept = self.swings[id % SWINGS].load(Relaxed);
        (kept != 0 && kept & 0xffff == ((id / SWINGS) & 0xffff) as u64).then_some(kept >> 16)
    }
}

fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let [workload, packets, address] = &arguments[..] else {
        eprintln!("swarm WORKLOAD.json packets.json HOST:PORT");
        std::process::exit(2);
    };
    let shared = Shared {
        work: Work::read(workload),
        protocol: wire::Protocol::read(packets),
        address: address.clone(),
        epoch: Instant::now(),
        phase: AtomicU8::new(0),
        playing: AtomicUsize::new(0),
        most: AtomicUsize::new(0),
        lost: AtomicUsize::new(0),
        viewed: AtomicUsize::new(0),
        swings: (0..SWINGS).map(|_| AtomicU64::new(0)).collect(),
    };
    let (reports, timing) = std::thread::scope(|scope| {
        let shared = &shared;
        let clients: Vec<_> = (0..shared.work.players)
            .map(|index| {
                std::thread::Builder::new()
                    .stack_size(256 << 10)
                    .spawn_scoped(scope, move || client::run(index, shared))
                    .expect("a thread for each client")
            })
            .collect();
        let timing = conduct(shared);
        let reports: Vec<Report> = clients.into_iter().map(|c| c.join().unwrap()).collect();
        (reports, timing)
    });
    println!("{}", summary(&shared, &reports, timing));
}

/// Take the clients through the phases; `bench/swarm.py` reads the lines this writes to
/// know when to sample the server.
fn conduct(shared: &Shared) -> Value {
    let work = &shared.work;
    let playing = || shared.playing.load(Relaxed);
    let pause = Duration::from_millis(100);
    let latest = Duration::from_secs_f64(work.join_seconds);
    while playing() + shared.lost.load(Relaxed) < work.players && shared.epoch.elapsed() < latest {
        std::thread::sleep(pause);
    }
    let joined = shared.epoch.elapsed().as_secs_f64();
    let players = playing();
    eprintln!("joined {players}");
    while shared.viewed.load(Relaxed) < playing() && shared.epoch.elapsed() < latest {
        std::thread::sleep(pause);
    }
    let viewed = shared.epoch.elapsed().as_secs_f64();
    eprintln!("viewed {}", shared.viewed.load(Relaxed));
    std::thread::sleep(Duration::from_secs_f64(work.warm_seconds));
    shared.phase.store(1, Relaxed);
    eprintln!("measuring");
    let from = shared.epoch.elapsed().as_secs_f64();
    std::thread::sleep(Duration::from_secs_f64(work.seconds));
    let at_end = playing();
    eprintln!("over");
    // The server is sampled while all still play.
    std::thread::sleep(Duration::from_millis(500));
    shared.phase.store(2, Relaxed);
    json!({
        "all_joined_s": joined, "all_viewed_s": viewed, "joined": players, "playing_at_end": at_end,
        "measured_from_s": from, "measured_s": work.seconds,
    })
}

fn summary(shared: &Shared, reports: &[Report], timing: Value) -> Value {
    let merged = |of: fn(&Report) -> &Histogram| {
        let mut all = Histogram::default();
        reports.iter().for_each(|report| all.merge(of(report)));
        all.json()
    };
    let sum = |of: fn(&Report) -> u64| reports.iter().map(of).sum::<u64>();
    let mut ends: BTreeMap<&str, usize> = BTreeMap::new();
    for end in reports.iter().flat_map(|report| &report.ends) {
        *ends.entry(end).or_default() += 1;
    }
    let mut sees: BTreeMap<String, u32> = BTreeMap::new();
    for (kind, count) in reports.iter().flat_map(|report| &report.sees) {
        *sees.entry(kind.to_string()).or_default() += count;
    }
    // Slow readers see everything late by their own doing.
    let slow = shared.work.slow_readers.min(reports.len());
    let mut answer_of_others = Histogram::default();
    for report in &reports[slow..] {
        answer_of_others.merge(&report.answer);
    }
    json!({
        "timing": timing,
        "most_playing": shared.most.load(Relaxed),
        "sessions": sum(|r| r.sessions.into()),
        "ends": ends,
        "joined": merged(|r| &r.joined),
        "view_complete": merged(|r| &r.view),
        "partial_views": sum(|r| r.partial_views.into()),
        "unplaced": sum(|r| r.unplaced.into()),
        "sees": sees,
        "answer": merged(|r| &r.answer),
        "answer_of_others": if slow > 0 { answer_of_others.json() } else { Value::Null },
        "ping": merged(|r| &r.ping),
        "swing_seen": merged(|r| &r.seen),
        "twenty_ticks": merged(|r| &r.second),
        "held_share": sum(|r| r.held) as f64 / sum(|r| r.steps).max(1) as f64,
        "unanswered": sum(|r| r.unanswered),
        "corrections": sum(|r| r.corrections),
        "deaths": sum(|r| r.deaths.into()),
        "chunks": sum(|r| r.chunks),
        "moves_seen": sum(|r| r.moves_seen),
        "packets": sum(|r| r.packets),
        "bytes": sum(|r| r.bytes),
        "late_client_ticks": sum(|r| r.late_ticks),
        "players": reports.iter().map(|r| json!({"came": r.came, "left": r.left, "block": r.block, "slow_pings": r.slow_pings})).collect::<Vec<_>>(),
    })
}
