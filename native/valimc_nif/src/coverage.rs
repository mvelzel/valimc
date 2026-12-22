//! What the checks ran of the native code, in the build `check_vanilla.py` runs
//! them on (`-Cinstrument-coverage`, `scripts/native_code.py`; VMC-087).

/// LLVM's record of an instrumented function (`INSTR_PROF_DATA`, raw profile
/// version 11).
#[repr(C)]
struct Function {
    name: u64,
    structure: u64,
    /// The counters' address less this record's.
    counters: isize,
    bitmap: isize,
    uniform_counters: isize,
    address: *const u8,
    values: *const u8,
    counter_count: u32,
    value_sites: [u16; 3],
    bitmap_bytes: u32,
}

const VERSION: u64 = 11;

unsafe extern "C" {
    fn __llvm_profile_get_version() -> u64;
    fn __llvm_profile_begin_data() -> *const Function;
    fn __llvm_profile_end_data() -> *const Function;
    fn __llvm_profile_begin_counters() -> *const u64;
    fn __llvm_profile_end_counters() -> *const u64;
}

/// The functions run since the library loaded, each the low half of its symbol's
/// MD5; nil when this compiler lays its records out otherwise.
#[rustler::nif(schedule = "DirtyCpu")]
fn native_functions_run() -> Option<Vec<u64>> {
    // SAFETY: the profile runtime's own bounds of the records and counters the
    // compiler wrote; every counter read lies within them, and all are integers.
    unsafe {
        if __llvm_profile_get_version() & 0xffff_ffff != VERSION {
            return None;
        }
        let (first, end) = (__llvm_profile_begin_data(), __llvm_profile_end_data());
        if (end.addr() - first.addr()) % size_of::<Function>() != 0 {
            return None;
        }
        let counters =
            __llvm_profile_begin_counters().addr()..=__llvm_profile_end_counters().addr();
        let mut run = Vec::new();
        for i in 0..end.offset_from_unsigned(first) {
            let at = first.add(i);
            let count = (*at).counter_count as usize;
            let start = at.wrapping_byte_offset((*at).counters).cast::<u64>();
            if !counters.contains(&start.addr())
                || !counters.contains(&start.wrapping_add(count).addr())
            {
                return None;
            }
            if (0..count).any(|k| start.add(k).read_volatile() != 0) {
                run.push((*at).name);
            }
        }
        Some(run)
    }
}
