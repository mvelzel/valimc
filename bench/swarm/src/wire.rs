//! Framing, compression and the few packet layouts the clients need.
use miniz_oxide::inflate::core::{DecompressorOxide, decompress, inflate_flags as flags};
use std::collections::HashMap;

pub fn put_varint(out: &mut Vec<u8>, value: i32) {
    let mut value = value as u32;
    while value >= 128 {
        out.push(value as u8 | 128);
        value >>= 7;
    }
    out.push(value as u8);
}

pub fn put_text(out: &mut Vec<u8>, text: &str) {
    put_varint(out, text.len() as i32);
    out.extend_from_slice(text.as_bytes());
}

pub fn put_position(out: &mut Vec<u8>, [x, y, z]: [i32; 3]) {
    let packed =
        ((x as i64 & 0x3ff_ffff) << 38) | ((z as i64 & 0x3ff_ffff) << 12) | (y as i64 & 0xfff);
    out.extend_from_slice(&packed.to_be_bytes());
}

/// The varint at the start of `bytes` and its length, or None when it is not all there.
pub fn varint(bytes: &[u8]) -> Option<(i32, usize)> {
    let mut value = 0u32;
    for (at, byte) in bytes.iter().take(5).enumerate() {
        value |= u32::from(byte & 127) << (7 * at);
        if byte & 128 == 0 {
            return Some((value as i32, at + 1));
        }
    }
    None
}

/// Reads fields one after another; past the end every field is zero.
pub struct Fields<'a>(pub &'a [u8]);

impl Fields<'_> {
    pub fn varint(&mut self) -> i32 {
        let (value, length) = varint(self.0).unwrap_or((0, self.0.len()));
        self.0 = &self.0[length..];
        value
    }
    fn array<const N: usize>(&mut self) -> [u8; N] {
        let Some((head, tail)) = self.0.split_first_chunk::<N>() else {
            self.0 = &[];
            return [0; N];
        };
        self.0 = tail;
        *head
    }
    pub fn int(&mut self) -> i32 {
        i32::from_be_bytes(self.array())
    }
    pub fn long(&mut self) -> i64 {
        i64::from_be_bytes(self.array())
    }
    pub fn float(&mut self) -> f32 {
        f32::from_be_bytes(self.array())
    }
    pub fn double(&mut self) -> f64 {
        f64::from_be_bytes(self.array())
    }
}

/// Packet ids by name and names by id, from `priv/protocol/packets.json`.
pub struct Protocol {
    pub number: i32,
    serverbound: HashMap<(String, String), i32>,
    clientbound: HashMap<String, Vec<String>>,
}

impl Protocol {
    pub fn read(path: &str) -> Protocol {
        let json = |path: &std::path::Path| -> serde_json::Value {
            let text = std::fs::read_to_string(path).expect("packet facts");
            serde_json::from_str(&text).expect("packet facts")
        };
        let path = std::path::Path::new(path);
        let all = json(path);
        let version = json(&path.with_file_name("../version.json"));
        let number = version["protocol"].as_i64().expect("a protocol") as i32;
        let mut protocol = Protocol {
            number,
            serverbound: HashMap::new(),
            clientbound: HashMap::new(),
        };
        for (phase, directions) in all.as_object().unwrap() {
            for (direction, packets) in directions.as_object().unwrap() {
                let mut names = vec![String::new(); 256];
                for (name, facts) in packets.as_object().unwrap() {
                    let id = facts.as_i64().or(facts["protocol_id"].as_i64()).unwrap() as i32;
                    let name = name.trim_start_matches("minecraft:").to_string();
                    if direction == "serverbound" {
                        protocol.serverbound.insert((phase.clone(), name), id);
                    } else {
                        names[id as usize] = name;
                    }
                }
                if direction == "clientbound" {
                    protocol.clientbound.insert(phase.clone(), names);
                }
            }
        }
        protocol
    }

    pub fn id(&self, phase: &str, name: &str) -> i32 {
        *self
            .serverbound
            .get(&(phase.to_string(), name.to_string()))
            .unwrap_or_else(|| panic!("no packet {phase}/{name}"))
    }

    pub fn names(&self, phase: &str) -> &[String] {
        &self.clientbound[phase]
    }
}

/// The start of what `bytes` (zlib) unpack to: as much as fits in `out`.
pub fn unpack<'a>(state: &mut DecompressorOxide, bytes: &[u8], out: &'a mut [u8]) -> &'a [u8] {
    state.init();
    let how = flags::TINFL_FLAG_PARSE_ZLIB_HEADER | flags::TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF;
    let (_, _, written) = decompress(state, bytes, out, 0, how);
    &out[..written]
}

/// One framed packet as the client sends it. Clients never need to compress: below the
/// threshold vanilla refuses it, and nothing they send is above.
pub fn frame(out: &mut Vec<u8>, compressed: bool, id: i32, payload: &[u8]) {
    let mut head = Vec::with_capacity(8);
    if compressed {
        head.push(0);
    }
    put_varint(&mut head, id);
    put_varint(out, (head.len() + payload.len()) as i32);
    out.extend_from_slice(&head);
    out.extend_from_slice(payload);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn varints_and_positions_are_vanillas() {
        for value in [0, 1, 127, 128, 25565, i32::MAX, -1] {
            let mut out = Vec::new();
            put_varint(&mut out, value);
            assert_eq!(varint(&out), Some((value, out.len())));
        }
        let mut out = Vec::new();
        put_position(&mut out, [18357644, 831, -20882616]);
        assert_eq!(out, 0x4607_632c_15b4_833f_u64.to_be_bytes());
    }

    #[test]
    fn a_packets_start_is_unpacked_without_the_rest() {
        let body: Vec<u8> = (0..20_000u32).map(|n| ((n * n) >> 3) as u8).collect();
        let packed = miniz_oxide::deflate::compress_to_vec_zlib(&body, 6);
        let mut out = [0; 64];
        let start = unpack(&mut DecompressorOxide::new(), &packed, &mut out);
        assert_eq!(start, &body[..64]);
    }
}
