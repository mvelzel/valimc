//! Natural spawning (VMC-042a): vanilla's `NaturalSpawner` over a group's
//! sections or an oracle's scene. `facts` holds what it reads, `level` the
//! world access, `rules` the spawn rules and `spawner` the attempts, packs
//! and caps; `block_spawner` the spawner blocks' ticks and `structures` the
//! structures' spawn overrides (VMC-042b); `census` a mob section's
//! resident counts toward the caps (VMC-081g2); `patrol` where a pillager
//! patrol stands (VMC-044d6); `trial_spawner` whether a trial spawner's
//! next mob fits (VMC-034u); `reinforce` where a hurt zombie calls another
//! to (VMC-097j).

pub mod block_spawner;
pub mod census;
pub mod facts;
pub mod level;
pub mod patrol;
pub mod reinforce;
pub mod rules;
pub mod spawner;
pub mod structures;
pub mod trial_spawner;
