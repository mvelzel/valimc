//! Clean-room vanilla world generation (VMC-023 onward), from `javap -c` of the
//! pinned jar and oracle samples of vanilla's own classes.

// `coverage(off)`: the hot kernels, in the build that counts the functions checks run
// (`scripts/native_code.py`): its atomic counters, shared by
// every core, would multiply their time.
pub mod beard;
pub mod blocks;
pub mod bounds;
pub mod carver;
#[cfg_attr(valimc_coverage, coverage(off))]
pub mod climate;
pub mod compiler;
pub mod crevasse;
pub mod density;
pub mod end;
pub mod feature;
pub mod formations;
pub mod interval;
#[cfg_attr(valimc_coverage, coverage(off))]
pub mod java;
pub mod javahash;
pub mod json;
pub mod leaves;
pub mod multiface;
pub mod nether;
#[cfg_attr(valimc_coverage, coverage(off))]
pub mod noise;
pub mod ore;
pub mod placement;
pub mod plants;
pub mod predicate;
pub mod proto;
pub mod providers;
#[cfg_attr(valimc_coverage, coverage(off))]
pub mod random;
pub mod region;
#[cfg_attr(valimc_coverage, coverage(off))]
pub mod sampler;
pub mod sculk;
pub mod spawn;
pub mod speleothem;
pub mod starts;
pub mod state_provider;
pub mod structure;
#[cfg_attr(valimc_coverage, coverage(off))]
pub mod surface;
pub mod template;
#[cfg_attr(valimc_coverage, coverage(off))]
pub mod terrain;
pub mod trace;
pub mod tree;
#[cfg_attr(valimc_coverage, coverage(off))]
pub mod upscale;
#[cfg_attr(valimc_coverage, coverage(off))]
pub mod volume;
#[cfg_attr(valimc_coverage, coverage(off))]
pub mod zoom;
