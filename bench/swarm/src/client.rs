//! One scripted client: joins, answers what a client must answer, moves and acts at
//! twenty ticks a second, and times what comes back.
use crate::histogram::Histogram;
use crate::wire::{self, Fields, put_position, put_text, put_varint};
use crate::{Phase, Shared};
use miniz_oxide::inflate::core::DecompressorOxide;
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::io::{ErrorKind, Read, Write};
use std::net::TcpStream;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const TICK: Duration = Duration::from_millis(50);
/// Enough for every field read of a packet; more only of those `packet` unpacks whole.
const START: usize = 96;
/// No new chunk for so long: the view stays as it is, whole or not.
const VIEW_OVER: Duration = Duration::from_secs(20);

/// What one client saw, summed over its sessions.
#[derive(Default)]
pub struct Report {
    pub sessions: u32,
    /// From the connection until the game's first packet, and until every chunk was there.
    pub joined: Histogram,
    pub view: Histogram,
    /// Sessions whose view never became whole.
    pub partial_views: u32,
    /// Sessions with their whole view that a command never moved.
    pub unplaced: u32,
    /// The entities it was shown and not told to forget as it left, by type.
    pub sees: BTreeMap<i32, u32>,
    /// A block action until its acknowledgement: the answer of the game itself.
    pub answer: Histogram,
    /// A ping until its pong.
    pub ping: Histogram,
    /// Pings of a quarter second and more: when they came back, in milliseconds of the
    /// clock on the wall, and how long they took.
    pub slow_pings: Vec<(u64, u64)>,
    /// Another's swing until it arrives here.
    pub seen: Histogram,
    /// Between two clock packets, for twenty ticks of the game.
    pub second: Histogram,
    pub packets: u64,
    pub bytes: u64,
    pub chunks: u64,
    pub moves_seen: u64,
    pub corrections: u64,
    pub unanswered: u64,
    /// Ticks a client could not move for want of the terrain, and all it wanted to.
    pub held: u64,
    pub steps: u64,
    pub deaths: u32,
    pub late_ticks: u64,
    /// Why sessions ended that should not have.
    pub ends: Vec<String>,
    /// Where the server had this player as it joined, before any command.
    pub came: Option<[f64; 3]>,
    /// Where it was last by its own word, and the block it built with whether it stands;
    /// none while the server has not answered for it.
    pub left: Option<[f64; 3]>,
    pub block: Option<([i32; 3], bool)>,
}

pub struct Client<'a> {
    index: usize,
    shared: &'a Shared,
    report: Report,
    socket: TcpStream,
    names: &'a [String],
    phase: &'static str,
    compressed: bool,
    announced: bool,
    inflate: Box<DecompressorOxide>,
    input: Vec<u8>,
    output: Vec<u8>,
    entity: i32,
    started: Instant,
    joined: Option<Instant>,
    last_chunk: Option<Instant>,
    viewed: bool,
    chunks: HashSet<[i32; 2]>,
    /// Chunks came since the view was last looked over.
    more_chunks: bool,
    entities: HashMap<i32, i32>,
    accept: Vec<Vec<u8>>,
    placed: usize,
    placed_at: Instant,
    position: [f64; 3],
    base: [f64; 3],
    rotation: [f32; 2],
    tick: u64,
    sequence: i32,
    waiting: VecDeque<(i32, Instant)>,
    pinged: Option<Instant>,
    clock: Option<(i64, Instant)>,
    built: bool,
    silent: bool,
    read_budget: f64,
}

enum End {
    /// The workload is over, or this client left as it was meant to.
    Meant,
    Failed(String),
}

impl From<std::io::Error> for End {
    fn from(error: std::io::Error) -> End {
        End::Failed(format!("{:?}", error.kind()))
    }
}

pub fn run(index: usize, shared: &Shared) -> Report {
    let work = &shared.work;
    let mut report = Report::default();
    if work.join_per_second > 0.0 {
        std::thread::sleep(Duration::from_secs_f64(index as f64 / work.join_per_second));
    }
    while shared.phase() != Phase::Over {
        report.sessions += 1;
        let started = Instant::now();
        let end = match TcpStream::connect(&shared.address) {
            Err(error) => End::Failed(format!("connect: {:?}", error.kind())),
            Ok(socket) => {
                let mut client = Client::new(index, shared, report, socket, started);
                let end = client.play().err().unwrap_or(End::Meant);
                client.leave(&end);
                report = client.report;
                end
            }
        };
        if let End::Failed(why) = end {
            if shared.phase() != Phase::Over {
                shared
                    .lost
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                report.ends.push(why);
            }
            if !work.rejoin {
                break;
            }
            std::thread::sleep(Duration::from_secs(2));
        }
    }
    report
}

impl<'a> Client<'a> {
    fn new(
        index: usize,
        shared: &'a Shared,
        report: Report,
        socket: TcpStream,
        started: Instant,
    ) -> Client<'a> {
        Client {
            index,
            shared,
            report,
            socket,
            names: shared.protocol.names("login"),
            phase: "login",
            compressed: false,
            announced: false,
            inflate: Box::default(),
            input: Vec::with_capacity(1 << 16),
            output: Vec::new(),
            entity: 0,
            started,
            joined: None,
            last_chunk: None,
            viewed: false,
            chunks: HashSet::new(),
            more_chunks: false,
            entities: HashMap::new(),
            accept: Vec::new(),
            placed: 0,
            placed_at: started,
            position: [0.0; 3],
            base: [0.0; 3],
            rotation: [0.0; 2],
            tick: 0,
            sequence: 0,
            waiting: VecDeque::new(),
            pinged: None,
            clock: None,
            built: false,
            silent: false,
            read_budget: 0.0,
        }
    }

    fn send(&mut self, name: &str, payload: &[u8]) {
        let id = self.shared.protocol.id(self.phase, name);
        wire::frame(&mut self.output, self.compressed, id, payload);
    }

    fn flush(&mut self) -> Result<(), End> {
        if !self.output.is_empty() {
            self.socket.write_all(&self.output)?;
            self.output.clear();
        }
        Ok(())
    }

    /// Whether this client is one of the first `count`, which the workload treats apart.
    fn among(&self, count: usize) -> bool {
        self.index < count
    }

    fn play(&mut self) -> Result<(), End> {
        let work = &self.shared.work;
        self.socket.set_nodelay(true)?;
        self.socket
            .set_write_timeout(Some(Duration::from_secs(20)))?;
        self.hello();
        self.flush()?;
        let slow = self.among(work.slow_readers);
        let mut next = Instant::now() + TICK;
        let mut chunk = vec![0; if slow { 4096 } else { 1 << 16 }];
        // Churning clients leave one after another through each period.
        let leave_after = (work.churn_seconds > 0.0)
            .then(|| Duration::from_secs_f64(work.churn_seconds * (1.0 + self.random(1) * 0.5)));

        loop {
            let now = Instant::now();
            if now >= next {
                match self.shared.phase() {
                    Phase::Over => return Ok(()),
                    _ if self.silent => {
                        std::thread::sleep(TICK);
                        next = Instant::now();
                        continue;
                    }
                    _ => {}
                }
                if self.joined.is_some() {
                    self.act(now);
                    self.flush()?;
                }
                next += TICK;
                if next < now {
                    self.report.late_ticks += 1;
                    next = now + TICK;
                }
                let gone = self
                    .joined
                    .is_some_and(|joined| leave_after.is_some_and(|after| now - joined > after));
                if gone {
                    if self.among(work.silent) {
                        self.silent = true;
                    } else {
                        return Ok(());
                    }
                }
                self.read_budget = (self.read_budget + work.slow_bytes_per_second / 20.0)
                    .min(work.slow_bytes_per_second);
            }
            let left = next.saturating_duration_since(Instant::now());
            if slow && self.joined.is_some() && self.read_budget <= 0.0 {
                std::thread::sleep(left);
                continue;
            }
            self.socket
                .set_read_timeout(Some(left.max(Duration::from_millis(1))))?;
            match self.socket.read(&mut chunk) {
                Ok(0) => return Err(End::Failed("closed".into())),
                Ok(size) => {
                    self.report.bytes += size as u64;
                    self.read_budget -= size as f64;
                    self.input.extend_from_slice(&chunk[..size]);
                    self.packets()?;
                    self.flush()?;
                }
                Err(error)
                    if matches!(error.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {}
                Err(error) => return Err(error.into()),
            }
        }
    }

    fn hello(&mut self) {
        let name = format!("{}{}", self.shared.work.name_prefix, self.index);
        let (host, port) = self.shared.address.rsplit_once(':').unwrap();
        let mut body = Vec::new();
        put_varint(&mut body, self.shared.protocol.number);
        put_text(&mut body, host);
        body.extend_from_slice(&port.parse::<u16>().unwrap().to_be_bytes());
        body.push(2);
        self.phase = "handshake";
        self.send("intention", &body);
        self.phase = "login";
        body.clear();
        put_text(&mut body, &name);
        body.extend_from_slice(&[0; 16]);
        self.send("hello", &body);
    }

    fn packets(&mut self) -> Result<(), End> {
        let input = std::mem::take(&mut self.input);
        let mut at = 0;
        while let Some((length, size)) = wire::varint(&input[at..]) {
            let body = at + size;
            let end = body + length as usize;
            if end > input.len() {
                break;
            }
            self.packet(&input[body..end])?;
            at = end;
        }
        self.input = input;
        self.input.drain(..at);
        Ok(())
    }

    fn packet(&mut self, framed: &[u8]) -> Result<(), End> {
        let mut start = [0; START];
        let mut body = framed;
        let mut inflate = std::mem::take(&mut self.inflate);
        let mut packed = None;
        if self.compressed {
            let (size, length) = wire::varint(framed).unwrap_or((0, 0));
            body = &framed[length..];
            if size > 0 {
                packed = Some(&framed[length..]);
                body = wire::unpack(&mut inflate, &framed[length..], &mut start);
            }
        }
        self.inflate = inflate;
        let (id, length) = wire::varint(body).unwrap_or((0, 0));
        self.report.packets += 1;
        let name: &'a str = &self.names[id as usize];
        if name == "disconnect" || name == "login_disconnect" {
            let whole = packed.map(miniz_oxide::inflate::decompress_to_vec_zlib);
            let text = match &whole {
                Some(Ok(bytes)) => bytes,
                _ => body,
            };
            return Err(End::Failed(format!("disconnected: {}", readable(text))));
        }
        if let ("remove_entities", Some(packed)) = (name, packed) {
            let whole = miniz_oxide::inflate::decompress_to_vec_zlib(packed).unwrap_or_default();
            self.handle(name, whole.get(length..).unwrap_or_default());
        } else {
            self.handle(name, &body[length..]);
        }
        Ok(())
    }

    fn handle(&mut self, name: &str, body: &[u8]) {
        let mut fields = Fields(body);
        match (self.phase, name) {
            ("login", "login_compression") => self.compressed = fields.varint() >= 0,
            // Since 26.4 it only names the threshold, and begins after the acknowledgement.
            ("login", "setup_compression") => self.announced = fields.varint() >= 0,
            ("login", "login_finished") => {
                self.send("login_acknowledged", &[]);
                self.compressed |= self.announced;
                self.enter("configuration");
                let mut settings = Vec::new();
                put_text(&mut settings, "en_us");
                let view = self.shared.work.view as u8;
                settings.extend_from_slice(&[view, 0, 1, 127, 1, 0, 1, 0]);
                self.send("client_information", &settings);
            }
            ("configuration", "select_known_packs") => self.send(name, body),
            ("configuration", "ping") => self.send("pong", body),
            (_, "keep_alive") => self.send(name, body),
            ("configuration", "finish_configuration") => {
                self.send(name, &[]);
                self.enter("play");
            }
            ("play", _) => self.game(name, fields, body),
            _ => {}
        }
    }

    fn enter(&mut self, phase: &'static str) {
        self.phase = phase;
        self.names = self.shared.protocol.names(phase);
    }

    fn game(&mut self, name: &str, mut fields: Fields, body: &[u8]) {
        let now = Instant::now();
        let measuring = self.shared.phase() == Phase::Measuring;
        match name {
            "login" => {
                self.entity = fields.int();
                self.joined = Some(now);
                self.report.joined.add(micros(now - self.started));
                self.shared.joined();
                self.send("player_loaded", &[]);
                for command in &self.shared.work.commands {
                    let command = self.fill(command);
                    let mut text = Vec::new();
                    put_text(&mut text, &command);
                    self.send("chat_command", &text);
                }
            }
            "player_position" => self.teleported(fields, now),
            "chunk_batch_finished" => self.send("chunk_batch_received", &25f32.to_be_bytes()),
            "level_chunk_with_light" => {
                self.report.chunks += 1;
                self.last_chunk = Some(now);
                self.more_chunks = true;
                self.chunks.insert([fields.int(), fields.int()]);
            }
            "forget_level_chunk" => {
                // One long, x in its lower half.
                let at = fields.long();
                self.chunks.remove(&[at as i32, (at >> 32) as i32]);
            }
            "respawn" => {
                self.chunks.clear();
                self.entities.clear();
            }
            "add_entity" => {
                let entity = fields.varint();
                fields.long();
                fields.long();
                self.entities.insert(entity, fields.varint());
            }
            "remove_entities" => {
                for _ in 0..fields.varint() {
                    self.entities.remove(&fields.varint());
                }
            }
            "set_time" => {
                let time = fields.long();
                if let Some((before, at)) = self.clock {
                    // Vanilla sends it every twenty ticks, others more often.
                    if time - before < 20 && time >= before {
                        return;
                    }
                    if measuring && time > before {
                        let ticks = (time - before) as u32;
                        self.report
                            .second
                            .add(micros(now - at) * 20 / u64::from(ticks));
                    }
                }
                self.clock = Some((time, now));
            }
            "block_changed_ack" => {
                let last = fields.varint();
                while let Some((sequence, sent)) = self.waiting.front().copied() {
                    if sequence > last {
                        break;
                    }
                    self.waiting.pop_front();
                    if measuring {
                        self.report.answer.add(micros(now - sent));
                    }
                }
            }
            "pong_response" => {
                if let Some(sent) = self.pinged.take().filter(|_| measuring) {
                    let took = micros(now - sent);
                    self.report.ping.add(took);
                    if took >= 250_000 {
                        let at = SystemTime::now().duration_since(UNIX_EPOCH);
                        let at = at.map_or(0, |at| at.as_millis() as u64);
                        self.report.slow_pings.push((at, took / 1000));
                    }
                }
            }
            "swing_animation" => {
                let entity = fields.varint();
                if let Some(at) = self.shared.swung(entity).filter(|_| measuring) {
                    self.report
                        .seen
                        .add(micros(now - self.shared.epoch).saturating_sub(at));
                }
            }
            "move_entity_pos" | "move_entity_pos_rot" | "entity_position_sync" => {
                self.report.moves_seen += u64::from(measuring);
            }
            "set_health" if fields.float() <= 0.0 => {
                self.report.deaths += 1;
                self.send("client_command", &[0]);
            }
            "ping" => self.send("pong", body),
            // What the server answers to the workload's commands.
            "system_chat" if self.index == 0 && std::env::var_os("SWARM_TRACE").is_some() => {
                eprintln!("told {}", readable(body));
            }
            _ => {}
        }
    }

    fn teleported(&mut self, mut fields: Fields, now: Instant) {
        let id = fields.varint();
        let mut to = [fields.double(), fields.double(), fields.double()];
        for _ in 0..3 {
            fields.double();
        }
        let mut turn = [fields.float(), fields.float()];
        let relative = fields.int();
        for (axis, at) in to.iter_mut().enumerate() {
            if relative & (1 << axis) != 0 {
                *at += self.position[axis];
            }
        }
        for (axis, angle) in turn.iter_mut().enumerate() {
            if relative & (8 << axis) != 0 {
                *angle += self.rotation[axis];
            }
        }
        let before = self.position;
        self.position = to;
        self.rotation = turn;
        let mut answer = Vec::new();
        put_varint(&mut answer, id);
        put_pose(&mut answer, to, turn);
        // At its next tick, as a client that draws frames; vanilla refuses an answer that
        // comes before the server's own next tick.
        self.accept.push(answer);
        if self.shared.phase() == Phase::Measuring && self.settled(now) {
            self.report.corrections += 1;
            if std::env::var_os("SWARM_TRACE").is_some() {
                eprintln!(
                    "corrected {} to {to:?} from {before:?}, {:.1} s after joining",
                    self.index,
                    (now - self.started).as_secs_f64()
                );
            }
        }
        self.placed += 1;
        self.placed_at = now;
        self.more_chunks = true;
        self.report.came.get_or_insert(to);
        // The walk goes on around where the server wants the player.
        self.base = to;
        self.tick = 0;
        self.built = false;
    }

    /// Placed by the server and then by its commands, a moment ago, and it has the whole
    /// view; what moves it later is a correction or a respawn.
    fn settled(&self, now: Instant) -> bool {
        self.viewed
            && self.placed > self.shared.work.places
            && now - self.placed_at > Duration::from_secs(1)
    }

    /// Whether every chunk within the view distance of where it stands is there
    /// (`ChunkTrackingView.isInViewDistance`).
    fn whole_view(&self) -> bool {
        self.lacking().next().is_none()
    }

    fn lacking(&self) -> impl Iterator<Item = [i32; 2]> + '_ {
        let [x, z] = [self.position[0], self.position[2]].map(|at| at.floor() as i32 >> 4);
        let view = self.shared.work.view as i32;
        let beyond = |d: i32| (d.abs() - 1).max(0);
        (-view..=view)
            .flat_map(move |dx| (-view..=view).map(move |dz| [dx, dz]))
            .filter(move |[dx, dz]| beyond(*dx).pow(2) + beyond(*dz).pow(2) < view * view)
            .map(move |[dx, dz]| [x + dx, z + dz])
            .filter(|at| !self.chunks.contains(at))
    }

    /// `{x}` and `{z}` in a command: this client's place on a square of `spacing`, or its own
    /// of `spots`, which also gives `{y}`; `{count}` differs from its neighbours'.
    fn fill(&self, command: &str) -> String {
        let work = &self.shared.work;
        let side = (work.players as f64).sqrt().ceil() as usize;
        let place = |n: usize| (n as f64 - (side - 1) as f64 / 2.0) * work.spacing;
        if let Some([x, y, z]) = work.spots.get(self.index) {
            return command
                .replace("{x}", &x.to_string())
                .replace("{y}", &y.to_string())
                .replace("{z}", &z.to_string());
        }
        let (x, z) = (place(self.index % side), place(self.index / side));
        command
            .replace("{x}", &format!("{:.1}", x.floor() + 0.5))
            .replace("{z}", &format!("{:.1}", z.floor() + 0.5))
            .replace("{count}", &(self.index % 64 + 1).to_string())
    }

    /// The same for the same client and `salt`, from 0 to 1.
    fn random(&self, salt: u64) -> f64 {
        let mut n = (self.index as u64 + 1).wrapping_mul(0x9E37_79B9_7F4A_7C15) ^ (salt << 32);
        n = (n ^ (n >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        n = (n ^ (n >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        (n >> 40) as f64 / (1u64 << 24) as f64
    }

    /// One tick of a client.
    fn act(&mut self, now: Instant) {
        // Vanilla and ValiMC wait for the last one only, and Pumpkin ends a connection that
        // answers an earlier one.
        if let Some(answer) = std::mem::take(&mut self.accept).pop() {
            self.send("accept_teleportation", &answer);
        }
        if !self.viewed {
            let placed = self.placed > self.shared.work.places;
            let whole = placed && std::mem::take(&mut self.more_chunks) && self.whole_view();
            let last = self.last_chunk.unwrap_or(self.started);
            if whole || now - last > VIEW_OVER {
                self.viewed = true;
                if whole {
                    self.report
                        .view
                        .add(micros(last.max(self.placed_at) - self.started));
                } else if self.whole_view() {
                    self.report.unplaced += 1;
                } else {
                    self.report.partial_views += 1;
                    if std::env::var_os("SWARM_TRACE").is_some() {
                        eprintln!(
                            "client {} at {:?} has {} chunks, the last {:.1} s after joining, and lacks {:?}",
                            self.index,
                            self.position,
                            self.chunks.len(),
                            (last - self.started).as_secs_f64(),
                            self.lacking().collect::<Vec<_>>()
                        );
                    }
                }
                if self.report.sessions == 1 {
                    self.shared
                        .viewed
                        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                }
            }
        }
        if self.settled(now) {
            self.report.steps += 1;
            // As the real client, which stands still in a chunk it does not have.
            let here = [self.position[0], self.position[2]].map(|at| at.floor() as i32 >> 4);
            if !self.chunks.contains(&here) {
                self.report.held += 1;
                self.send("client_tick_end", &[]);
                return;
            }
            self.tick += 1;
            self.walk();
            // Each client in its own tick of the second.
            let turn = (self.tick + (self.random(2) * 20.0) as u64) % 20;
            if turn == 0 {
                self.ask(now);
            }
            // A builder's blocks make the server swing its arm as well, which would be
            // taken for this.
            if turn == 10 && self.shared.work.build_every == 0 {
                self.shared.swing(self.entity);
                self.send("punch", &[]);
            }
            let work = &self.shared.work;
            if work.build_every > 0 && self.tick % work.build_every == turn % work.build_every {
                self.build(now);
            }
        }
        self.send("client_tick_end", &[]);
    }

    fn walk(&mut self) {
        let work = &self.shared.work;
        let angle = self.random(3) * std::f64::consts::TAU;
        let step = self.tick as f64 * work.speed / 20.0;
        let ground = work.motion != "fly";
        match work.motion.as_str() {
            "walk" => {
                // A circle through where it began, which vanilla's checks let pass on
                // even ground.
                let radius = work.radius;
                let now = angle + step / radius;
                self.position[0] = self.base[0] + (now.cos() - angle.cos()) * radius;
                self.position[2] = self.base[2] + (now.sin() - angle.sin()) * radius;
                self.rotation = [now.to_degrees() as f32 % 360.0, 0.0];
            }
            "fly" => {
                if self.tick == 1 {
                    self.send("player_abilities", &[2]);
                }
                self.position[0] = self.base[0] + angle.cos() * step;
                self.position[2] = self.base[2] + angle.sin() * step;
                self.rotation = [(angle.to_degrees() - 90.0) as f32, 0.0];
            }
            // Who stands still tells its place once a second.
            _ if !self.tick.is_multiple_of(20) => return,
            _ => {}
        }
        let mut pose = Vec::new();
        put_pose(&mut pose, self.position, self.rotation);
        pose.push(u8::from(ground));
        self.send("move_player_pos_rot", &pose);
    }

    fn block(&self) -> [i32; 3] {
        self.position.map(|at| at.floor() as i32)
    }

    /// A ping, and the end of a dig that never began: it changes nothing, but is acknowledged.
    fn ask(&mut self, now: Instant) {
        if self.pinged.replace(now).is_some() {
            self.report.unanswered += 1;
        }
        self.send("ping_request", &[0; 8]);
        // Away from the edges of a 16-block cube, where ValiMC holds its answer back for
        // the client's sake (VMC-097l).
        let at = self.block().map(|at| (at & !15) + (at & 15).clamp(1, 14));
        self.dig(3, at, now);
    }

    fn acknowledged(&mut self, body: &mut Vec<u8>, now: Instant) {
        self.sequence += 1;
        put_varint(body, self.sequence);
        self.waiting.push_back((self.sequence, now));
    }

    fn dig(&mut self, action: i32, at: [i32; 3], now: Instant) {
        let mut body = Vec::new();
        put_varint(&mut body, action);
        put_position(&mut body, at);
        body.push(1);
        self.acknowledged(&mut body, now);
        self.send("player_action", &body);
    }

    /// Place a stone two blocks beside where it began, and the next time take it away.
    fn build(&mut self, now: Instant) {
        if self.tick < 20 {
            return;
        }
        let [x, y, z] = self.base.map(|at| at.floor() as i32);
        if self.built {
            self.dig(0, [x + 2, y, z], now);
        } else {
            // Slot 36 is the first of the hotbar; one stone, no components.
            let mut slot = vec![0, 36, 1];
            put_varint(&mut slot, self.shared.work.stone);
            slot.extend_from_slice(&[0, 0]);
            self.send("set_creative_mode_slot", &slot);
            let mut body = vec![0];
            put_position(&mut body, [x + 2, y - 1, z]);
            body.push(1);
            for at in [0.5f32, 1.0, 0.5] {
                body.extend_from_slice(&at.to_be_bytes());
            }
            body.extend_from_slice(&[0, 0]);
            self.acknowledged(&mut body, now);
            self.send("use_item_on", &body);
        }
        self.built = !self.built;
    }

    /// Close the socket: as a client does, or all at once as one that broke.
    fn leave(&mut self, _end: &End) {
        self.report.unanswered += self.waiting.len() as u64;
        self.report.left = self.joined.map(|_| self.position);
        for kind in std::mem::take(&mut self.entities).into_values() {
            *self.report.sees.entry(kind).or_default() += 1;
        }
        let [x, y, z] = self.base.map(|at| at.floor() as i32);
        self.report.block = (self.shared.work.build_every > 0 && self.waiting.is_empty())
            .then_some(([x + 2, y, z], self.built));
        self.shared.left(self.joined.is_some());
        if self.shared.work.reset {
            // Unread bytes in the socket make the close a reset.
            let _ = self.socket.shutdown(std::net::Shutdown::Read);
        } else {
            let _ = self.socket.shutdown(std::net::Shutdown::Both);
        }
    }
}

fn put_pose(out: &mut Vec<u8>, position: [f64; 3], rotation: [f32; 2]) {
    for at in position {
        out.extend_from_slice(&at.to_be_bytes());
    }
    for angle in rotation {
        out.extend_from_slice(&angle.to_be_bytes());
    }
}

fn micros(time: Duration) -> u64 {
    time.as_micros() as u64
}

/// The words in a disconnect's text component.
fn readable(bytes: &[u8]) -> String {
    let text: String = bytes
        .iter()
        .map(|byte| {
            if (32..127).contains(byte) {
                *byte as char
            } else {
                ' '
            }
        })
        .collect();
    let words: Vec<&str> = text
        .split_whitespace()
        .filter(|word| word.len() > 2)
        .collect();
    words.join(" ").chars().take(200).collect()
}
