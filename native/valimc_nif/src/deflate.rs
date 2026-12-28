//! Compressing packets (VMC-100): a chunk took zlib some 560 µs, and takes 120
//! here for packets 6 % larger. Each thread keeps its compressor.

use rustler::{Binary, Env, NifResult, Term};
use std::cell::RefCell;

use flate2::{Compress, Compression, FlushCompress, Status};

/// How hard it is tried: the next levels take half as long again for 3 % less.
const LEVEL: u32 = 4;

thread_local! {
    static COMPRESSOR: RefCell<Compress> =
        RefCell::new(Compress::new(Compression::new(LEVEL), true));
}

fn compress(input: &[u8]) -> Option<Vec<u8>> {
    COMPRESSOR.with_borrow_mut(|c| {
        c.reset();
        let mut out = Vec::with_capacity(input.len() / 4 + 64);
        loop {
            let read = c.total_in() as usize;
            let status = c.compress_vec(&input[read..], &mut out, FlushCompress::Finish);
            match status.ok()? {
                Status::StreamEnd => return Some(out),
                Status::Ok | Status::BufError => out.reserve(out.capacity()),
            }
        }
    })
}

fn compressed<'a>(env: Env<'a>, data: Term<'a>) -> NifResult<Binary<'a>> {
    let data = Binary::from_iolist(data)?;
    let out = compress(&data).ok_or(rustler::Error::BadArg)?;
    Ok(crate::bytes(env, out))
}

/// `data` (iodata) as a zlib stream (`Valimc.Native.dispatch/3` picks this or
/// the dirty twin).
#[rustler::nif]
fn zlib_compress<'a>(env: Env<'a>, data: Term<'a>) -> NifResult<Binary<'a>> {
    compressed(env, data)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn zlib_compress_dirty<'a>(env: Env<'a>, data: Term<'a>) -> NifResult<Binary<'a>> {
    compressed(env, data)
}
