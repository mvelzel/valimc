//! How a keyframe moves toward the next (`EasingType`, VMC-053r8): `alpha`, the
//! share of the way in time, becomes the share of the way in value.

use crate::mobs::mth::{cos, sin};

/// An easing, read from its name or its control points.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Ease {
    Constant,
    Linear,
    Curve(Way, Curve),
    /// `cubic_bezier`: x1, y1, x2, y2.
    Bezier([f32; 4]),
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Way {
    In,
    InOut,
    Out,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Curve {
    Back,
    Bounce,
    Circ,
    Cubic,
    Elastic,
    Expo,
    Quad,
    Quart,
    Quint,
    Sine,
}

use Curve::*;
use Way::*;

const PI: f32 = std::f32::consts::PI;
/// How far `back` goes the wrong way first.
const BACK: f32 = 1.70158;
const BACK_IN_OUT: f32 = 2.594_909_4;
const THIRD: f32 = (std::f64::consts::PI * 2.0 / 3.0) as f32;
const NEAR: f32 = 1.0e-5;

impl Ease {
    pub fn named(name: &str) -> Option<Ease> {
        let (way, curve) = match name {
            "constant" => return Some(Ease::Constant),
            "linear" => return Some(Ease::Linear),
            _ => match name.strip_prefix("in_out_") {
                Some(curve) => (InOut, curve),
                None => match name.strip_prefix("in_") {
                    Some(curve) => (In, curve),
                    None => (Out, name.strip_prefix("out_")?),
                },
            },
        };
        let curve = match curve {
            "back" => Back,
            "bounce" => Bounce,
            "circ" => Circ,
            "cubic" => Cubic,
            "elastic" => Elastic,
            "expo" => Expo,
            "quad" => Quad,
            "quart" => Quart,
            "quint" => Quint,
            "sine" => Sine,
            _ => return None,
        };
        Some(Ease::Curve(way, curve))
    }

    pub fn apply(self, x: f32) -> f32 {
        match self {
            Ease::Constant => 0.0,
            Ease::Linear => x,
            Ease::Curve(In, curve) => ease_in(curve, x),
            Ease::Curve(Out, curve) => ease_out(curve, x),
            Ease::Curve(InOut, curve) => ease_in_out(curve, x),
            Ease::Bezier(points) => bezier(points, x),
        }
    }
}

fn square(x: f32) -> f32 {
    x * x
}

fn cube(x: f32) -> f32 {
    x * x * x
}

fn wide(x: f32) -> f64 {
    f64::from(x)
}

fn ease_in(curve: Curve, x: f32) -> f32 {
    match curve {
        Back => square(x) * ((BACK + 1.0) * x - BACK),
        Bounce => 1.0 - bounce(1.0 - x),
        Circ => (-wide(1.0 - x * x).sqrt()) as f32 + 1.0,
        Cubic => cube(x),
        Elastic | Expo if x == 0.0 => 0.0,
        Elastic if x == 1.0 => 1.0,
        Elastic => {
            let turn = ((wide(x) * 10.0 - 10.75) * wide(THIRD)).sin();
            (-(2f64.powf(10.0 * wide(x) - 10.0)) * turn) as f32
        }
        Expo => 2f64.powf(10.0 * wide(x) - 10.0) as f32,
        Quad => x * x,
        Quart => square(square(x)),
        Quint => square(square(x)) * x,
        Sine => 1.0 - cos(wide(x * (PI / 2.0))),
    }
}

fn ease_out(curve: Curve, x: f32) -> f32 {
    match curve {
        Back => 1.0 + (BACK + 1.0) * cube(x - 1.0) + BACK * square(x - 1.0),
        Bounce => bounce(x),
        Circ => wide(1.0 - square(x - 1.0)).sqrt() as f32,
        Cubic => 1.0 - cube(1.0 - x),
        Elastic if x == 0.0 => 0.0,
        Elastic | Expo if x == 1.0 => 1.0,
        Elastic => {
            let turn = ((wide(x) * 10.0 - 0.75) * wide(THIRD)).sin();
            (2f64.powf(-10.0 * wide(x)) * turn + 1.0) as f32
        }
        Expo => 1.0 - 2f64.powf(-10.0 * wide(x)) as f32,
        Quad => 1.0 - square(1.0 - x),
        Quart => 1.0 - square(square(1.0 - x)),
        Quint => 1.0 - (1.0 - wide(x)).powf(5.0) as f32,
        Sine => sin(wide(x * (PI / 2.0))),
    }
}

fn ease_in_out(curve: Curve, x: f32) -> f32 {
    let first = x < 0.5;
    // The way left over, from both ends.
    let left = |power: f64| (1.0 - (-2.0 * wide(x) + 2.0).powf(power) / 2.0) as f32;
    match curve {
        Back if first => 4.0 * x * x * ((2.0 * (BACK_IN_OUT + 1.0)) * x - BACK_IN_OUT) / 2.0,
        Back => {
            let back = 2.0 * x - 2.0;
            (back * back * ((BACK_IN_OUT + 1.0) * back + BACK_IN_OUT) + 2.0) / 2.0
        }
        Bounce if first => (1.0 - bounce(1.0 - 2.0 * x)) / 2.0,
        Bounce => (1.0 + bounce(2.0 * x - 1.0)) / 2.0,
        Circ if first => ((1.0 - (1.0 - (2.0 * wide(x)).powf(2.0)).sqrt()) / 2.0) as f32,
        Circ => (((1.0 - (-2.0 * wide(x) + 2.0).powf(2.0)).sqrt() + 1.0) / 2.0) as f32,
        Cubic if first => 4.0 * cube(x),
        Cubic => left(3.0),
        Elastic | Expo if x == 0.0 => 0.0,
        Elastic | Expo if x == 1.0 => 1.0,
        Elastic => {
            let turn = (((20.0 * wide(x) - 11.125) * wide(PI)) * 4.0 / 9.0).sin();
            if first {
                (-(2f64.powf(20.0 * wide(x) - 10.0) * turn) / 2.0) as f32
            } else {
                (2f64.powf(-20.0 * wide(x) + 10.0) * turn / 2.0 + 1.0) as f32
            }
        }
        Expo if first => (2f64.powf(20.0 * wide(x) - 10.0) / 2.0) as f32,
        Expo => ((2.0 - 2f64.powf(-20.0 * wide(x) + 10.0)) / 2.0) as f32,
        Quad if first => 2.0 * square(x),
        Quad => left(2.0),
        Quart if first => 8.0 * square(square(x)),
        Quart => left(4.0),
        Quint if first => 16.0 * x * x * x * x * x,
        Quint => left(5.0),
        Sine => -(cos(wide(PI * x)) - 1.0) / 2.0,
    }
}

/// `Ease.outBounce`: four hops, each lower.
fn bounce(x: f32) -> f32 {
    const HOP: f32 = 7.5625;
    if x < 0.363_636_37 {
        HOP * square(x)
    } else if x < 0.727_272_75 {
        HOP * square(x - 0.545_454_56) + 0.75
    } else if wide(x) < 10.0 / 11.0 {
        HOP * square(x - 0.818_181_8) + 0.9375
    } else {
        HOP * square(x - 0.954_545_44) + 0.984_375
    }
}

/// `EasingType.CubicBezier`: the curve's height where its x is `x`, looked for
/// with four Newton steps and then by halves.
fn bezier([x1, y1, x2, y2]: [f32; 4], x: f32) -> f32 {
    let curve = |a: f32, b: f32| [3.0 * a - 3.0 * b + 1.0, -6.0 * a + 3.0 * b, 3.0 * a];
    let sample = |[a, b, c]: [f32; 3], t: f32| ((a * t + b) * t + c) * t;
    let across = curve(x1, x2);
    let up = curve(y1, y2);
    let mut t = x;
    for _ in 0..4 {
        let error = sample(across, t) - x;
        if error.abs() < NEAR {
            return sample(up, t);
        }
        let slope = (3.0 * across[0] * t + 2.0 * across[1]) * t + across[2];
        if slope < NEAR {
            break;
        }
        t -= (error / slope).clamp(-0.25, 0.25);
    }
    let (mut low, mut high) = (0.0f32, 1.0f32);
    while low < high {
        let error = sample(across, t) - x;
        if error.abs() < NEAR {
            break;
        }
        // Halves of neighbouring floats go nowhere.
        let before = (low, high, t);
        if error < 0.0 {
            low = t;
        } else {
            high = t;
        }
        t = (high + low) / 2.0;
        if before == (low, high, t) {
            break;
        }
    }
    sample(up, t)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_ease_starts_at_nothing_and_ends_at_all() {
        for way in ["in", "in_out", "out"] {
            for curve in [
                "back", "bounce", "circ", "cubic", "elastic", "expo", "quad", "quart", "quint",
                "sine",
            ] {
                let ease = Ease::named(&format!("{way}_{curve}")).unwrap();
                assert!(ease.apply(0.0).abs() < 1.0e-3, "{ease:?}");
                assert!((ease.apply(1.0) - 1.0).abs() < 1.0e-3, "{ease:?}");
            }
        }
        assert_eq!(Ease::named("in_out"), None);
        assert_eq!(Ease::Constant.apply(0.9), 0.0);
        let even = Ease::Bezier([0.25, 0.25, 0.75, 0.75]);
        assert!((even.apply(0.3) - 0.3).abs() < 1.0e-4);
    }
}
