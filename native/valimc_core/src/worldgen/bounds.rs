//! What a sampler's values over a volume lie between, found without sampling
//! the volume: where terrain can only be air, and where a surface rule's
//! choice is already made, nothing needs to be sampled. Bounds are never too
//! narrow; they are only too wide to tell.

use std::sync::Arc;

use super::beard::Beardifier;
use super::density::{Axis, Unary};
use super::noise::Stack;
use super::sampler::{Context, Field, GradientKind, Sampler, corners, gradient, unary};
use super::volume::{Volume, X, Y, Z};

/// The least and greatest value.
type Bounds = (f32, f32);

const UNKNOWN: Bounds = (f32::NEG_INFINITY, f32::INFINITY);

/// What was sampled to bound one sampler over several volumes.
pub struct Known {
    context: Context,
    /// By the sampler and the plane.
    planes: Vec<((*const Sampler, Volume), Bounds)>,
}

impl Known {
    pub fn new(beardifier: Option<Arc<Beardifier>>) -> Known {
        let mut context = Context::cached();
        context.beardifier = beardifier;
        Known {
            context,
            planes: Vec::new(),
        }
    }
}

fn of(values: impl IntoIterator<Item = f32>) -> Bounds {
    let mut bounds = (f32::INFINITY, f32::NEG_INFINITY);
    for value in values {
        if value.is_nan() {
            return UNKNOWN;
        }
        bounds = (bounds.0.min(value), bounds.1.max(value));
    }
    bounds
}

fn either(a: Bounds, b: Bounds) -> Bounds {
    (a.0.min(b.0), a.1.max(b.1))
}

/// Interpolating may pass the values it is between by a rounding.
fn interpolated((low, high): Bounds) -> Bounds {
    let slack = 0.001 * (1.0 + low.abs().max(high.abs()));
    of([low - slack, high + slack])
}

/// A noise is a weighted mean of dot products of two offsets, each at most
/// 1, so an octave stays within twice its amplitude.
fn noise(stack: &Stack) -> Bounds {
    let amplitude: f32 = stack.octaves.iter().map(|o| o.amplitude.abs()).sum();
    interpolated((-2.0 * amplitude, 2.0 * amplitude))
}

/// Between `first` (at an `alpha` of 0) and `second` (at 1).
fn lerped(
    alpha: Bounds,
    first: impl FnOnce() -> Bounds,
    second: impl FnOnce() -> Bounds,
) -> Bounds {
    match alpha {
        (0.0, 0.0) => first(),
        (1.0, 1.0) => second(),
        (low, high) if low >= 0.0 && high <= 1.0 => interpolated(either(first(), second())),
        _ => UNKNOWN,
    }
}

impl Sampler {
    /// The one value over all of `volume` (one block apart), when what its
    /// choices look at is all on one side of them. Asked of a few points, and
    /// `None` when they do not tell.
    pub fn settled(&self, volume: &Volume) -> Option<f32> {
        match self {
            Sampler::Constant(c) => Some(*c),
            Sampler::Cache { input, .. } => input.settled(volume),
            Sampler::RangeChoiceConst {
                input,
                min,
                max,
                in_range,
                out_of_range,
            } => {
                let within = within(input.sampled_bounds(volume), *min, *max)?;
                Some(if within { *in_range } else { *out_of_range })
            }
            Sampler::RangeChoice {
                input,
                min,
                max,
                in_range,
                out_of_range,
            } => {
                let within = within(input.sampled_bounds(volume), *min, *max)?;
                if within { in_range } else { out_of_range }.settled(volume)
            }
            _ => None,
        }
    }

    /// `bounds`, sampling the corners of what is interpolated.
    fn sampled_bounds(&self, volume: &Volume) -> Bounds {
        match self {
            Sampler::Cache { input, .. } => input.sampled_bounds(volume),
            Sampler::Interpolated { input, xz, y, .. } => {
                let (corners, _) = corners(volume, [*xz, *y, *xz]);
                let mut values = vec![0.0f32; corners.len()];
                input.fill(&mut Context::uncached(), &mut values, &corners);
                interpolated(of(values))
            }
            _ => match self.settled(volume) {
                Some(value) => (value, value),
                None => self.bounds(&mut Known::new(None), volume),
            },
        }
    }

    /// What its values over `volume` lie between. Only what does not depend on
    /// the height is sampled, once for all volumes with the same columns.
    pub fn bounds(&self, known: &mut Known, volume: &Volume) -> Bounds {
        let v = volume;
        match self {
            Sampler::Field(Field::Beardifier, c) => match &known.context.beardifier {
                Some(beard) if beard.reaches(v) => UNKNOWN,
                Some(_) => (0.0, 0.0),
                None => (*c, *c),
            },
            Sampler::Constant(c) | Sampler::Field(_, c) => (*c, *c),
            Sampler::Noise { noise: stack, .. }
            | Sampler::ShiftedXz { noise: stack, .. }
            | Sampler::ShiftedXyz { noise: stack, .. } => noise(stack),
            Sampler::Gradient {
                axis: Axis::Y,
                kind: kind @ GradientKind::Clamped { .. },
                from,
                from_value,
                factor,
            } => of([v.min[Y], v.block(Y, v.size[Y] - 1)]
                .map(|y| gradient(*kind, *from, *from_value, *factor, y))),
            Sampler::Unary(op, input) => {
                let (low, high) = input.bounds(known, v);
                match op {
                    Unary::Cube
                    | Unary::HalfNegative
                    | Unary::QuarterNegative
                    | Unary::Squeeze
                    | Unary::Negate => of([unary(*op, low), unary(*op, high)]),
                    Unary::Abs | Unary::Square => {
                        let (_, most) = of([unary(*op, low), unary(*op, high)]);
                        (0.0, most)
                    }
                    _ => UNKNOWN,
                }
            }
            Sampler::Add(l, r) => {
                let (l, r) = (l.bounds(known, v), r.bounds(known, v));
                of([l.0 + r.0, l.1 + r.1])
            }
            Sampler::ConstAdd(l, c) => {
                let l = l.bounds(known, v);
                of([l.0 + c, l.1 + c])
            }
            Sampler::Sub(l, r) => {
                let (l, r) = (l.bounds(known, v), r.bounds(known, v));
                of([l.0 - r.1, l.1 - r.0])
            }
            Sampler::ConstSub(c, r) => {
                let r = r.bounds(known, v);
                of([c - r.1, c - r.0])
            }
            Sampler::Mul(l, r) => {
                let (l, r) = (l.bounds(known, v), r.bounds(known, v));
                of([l.0 * r.0, l.0 * r.1, l.1 * r.0, l.1 * r.1])
            }
            Sampler::ConstMul(l, c) => {
                let l = l.bounds(known, v);
                of([l.0 * c, l.1 * c])
            }
            Sampler::Min(l, r, _) => {
                let (l, r) = (l.bounds(known, v), r.bounds(known, v));
                (l.0.min(r.0), l.1.min(r.1))
            }
            Sampler::ConstMin(l, c) => {
                let l = l.bounds(known, v);
                (l.0.min(*c), l.1.min(*c))
            }
            Sampler::Max(l, r, _) => {
                let (l, r) = (l.bounds(known, v), r.bounds(known, v));
                (l.0.max(r.0), l.1.max(r.1))
            }
            Sampler::ConstMax(l, c) => {
                let l = l.bounds(known, v);
                (l.0.max(*c), l.1.max(*c))
            }
            Sampler::Clamp(input, min, max) => {
                let (low, high) = input.bounds(known, v);
                (low.clamp(*min, *max), high.clamp(*min, *max))
            }
            Sampler::Lerp(args) => {
                let alpha = args[0].bounds(known, v);
                let first = args[1].bounds(known, v);
                lerped(alpha, || first, || args[2].bounds(known, v))
            }
            Sampler::LerpConstFirst(alpha, first, second) => {
                let alpha = alpha.bounds(known, v);
                lerped(alpha, || (*first, *first), || second.bounds(known, v))
            }
            Sampler::LerpConstSecond(alpha, first, second) => {
                let alpha = alpha.bounds(known, v);
                lerped(alpha, || first.bounds(known, v), || (*second, *second))
            }
            Sampler::RangeChoiceConst {
                input,
                min,
                max,
                in_range,
                out_of_range,
            } => match within(input.bounds(known, v), *min, *max) {
                Some(true) => (*in_range, *in_range),
                Some(false) => (*out_of_range, *out_of_range),
                None => of([*in_range, *out_of_range]),
            },
            Sampler::RangeChoice {
                input,
                min,
                max,
                in_range,
                out_of_range,
            } => match within(input.bounds(known, v), *min, *max) {
                Some(true) => in_range.bounds(known, v),
                Some(false) => out_of_range.bounds(known, v),
                None => either(in_range.bounds(known, v), out_of_range.bounds(known, v)),
            },
            Sampler::Cache { input, .. } => input.bounds(known, v),
            Sampler::BlendDensity(input) => input.bounds(known, v),
            Sampler::Interpolated { input, xz, y, .. } if v.step == [1, 1, 1] => {
                let (corners, _) = corners(v, [*xz, *y, *xz]);
                interpolated(input.bounds(known, &corners))
            }
            Sampler::SliceY(input, y) => {
                let plane = Volume {
                    size: [v.size[X], 1, v.size[Z]],
                    min: [v.min[X], *y, v.min[Z]],
                    step: v.step,
                };
                let place = (std::ptr::from_ref(&**input), plane);
                if let Some((_, bounds)) = known.planes.iter().find(|(at, _)| *at == place) {
                    return *bounds;
                }
                let mut values = vec![0.0f32; plane.len()];
                input.fill(&mut known.context, &mut values, &plane);
                let bounds = of(values);
                known.planes.push((place, bounds));
                bounds
            }
            _ => UNKNOWN,
        }
    }
}

/// Whether values within `bounds` are in `min..max`, when that goes for all of
/// them or for none.
fn within((low, high): Bounds, min: f32, max: f32) -> Option<bool> {
    if low >= min && high < max {
        Some(true)
    } else if high < min || low >= max {
        Some(false)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::super::noise::BlendedParameters;
    use super::super::random::Random;
    use super::*;

    #[test]
    fn values_lie_within_the_bounds() {
        let mut random = Random::legacy(3);
        let mut noise = |y: f64| {
            let blended = BlendedParameters {
                xz_scale: 0.25,
                y_scale: 0.125,
                xz_factor: 80.0,
                y_factor: 160.0,
                smear_scale_multiplier: 8.0,
            };
            Box::new(Sampler::Noise {
                noise: Arc::new(blended.fbm_set(&mut random).min_limit),
                xz: 171.103,
                y,
            })
        };
        let height = |from_value: f32, factor: f32| {
            Box::new(Sampler::Gradient {
                axis: Axis::Y,
                kind: GradientKind::Clamped { min: -64, max: 64 },
                from: -64,
                from_value,
                factor,
            })
        };
        // The ground of the overworld in small: a noise on a slope, what is
        // cut from it, squeezed between corners, and flattened at the top.
        let slope = Sampler::Mul(
            Box::new(Sampler::Add(
                height(1.0, -0.08),
                Box::new(Sampler::SliceY(noise(0.0), 0)),
            )),
            Box::new(Sampler::Constant(4.0)),
        );
        let ground = Sampler::Add(
            Box::new(Sampler::Unary(Unary::QuarterNegative, Box::new(slope))),
            noise(85.5),
        );
        let cut = Sampler::RangeChoice {
            input: height(0.0, 1.0),
            min: 20.0,
            max: 50.0,
            in_range: Box::new(Sampler::Sub(noise(85.5), height(0.0, 0.01))),
            out_of_range: Box::new(Sampler::Unary(Unary::Abs, noise(85.5))),
        };
        let both = Sampler::Min(Box::new(ground), Box::new(cut), f32::NEG_INFINITY);
        let top = Sampler::LerpConstSecond(height(0.0, 0.0078125), Box::new(both), -0.1);
        let density = Sampler::Unary(
            Unary::Squeeze,
            Box::new(Sampler::Interpolated {
                input: Box::new(top),
                xz: 4,
                y: 8,
                xz_inv: 0.25,
                y_inv: 0.125,
            }),
        );
        let mut air = 0;
        for x in 0..16 {
            for y in -4..4 {
                let volume = Volume::new([16, 16, 16], [x * 16, y * 16, 0], [1; 3]).unwrap();
                let mut values = vec![0.0; volume.len()];
                density.fill(&mut Context::cached(), &mut values, &volume);
                let (low, high) = density.bounds(&mut Known::new(None), &volume);
                assert!(values.iter().all(|&v| low <= v && v <= high));
                air += i32::from(high <= 0.0);
            }
        }
        assert!(air > 0, "some of it is surely air");
    }
}
