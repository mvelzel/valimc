//! The controls a mob's AI runs itself: vanilla's `LookControl` and
//! `BodyRotationControl` (`look`, `Valimc.AI.Look`), the smooth swimmers'
//! move and look controls (`smooth_swimming`) and the fliers' move control
//! (`flying`). The move and jump
//! controls' settings are the turn's (`Turn::move_to`, `wait`, `strafe`,
//! `jump`); the physics kernel runs them after the AI.

pub mod flying;
pub mod look;
pub mod smooth_swimming;
