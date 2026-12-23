//! What a display's `transformation` says (VMC-051c3, vanilla's
//! `Transformation`): rotations written as quaternions or as an angle about
//! an axis, and a whole transformation written as a matrix, taken apart into
//! a rotation, a scale and another rotation as `MatrixUtil.svdDecompose`
//! does. All in 32-bit floats, in JOML's order of operations, so a client is
//! sent the very values vanilla sends.

/// `[x, y, z, w]`.
pub type Quaternion = [f32; 4];

/// Columns of rows, as JOML names them (`m<column><row>`).
#[derive(Clone, Copy)]
struct Matrix([[f32; 3]; 3]);

const PI2: f32 = (std::f64::consts::PI * 2.0) as f32;
const HALF_PI: f32 = (std::f64::consts::PI / 2.0) as f32;
/// Below this a part of a matrix counts as gone.
const TINY: f32 = 1.0e-6;
/// How many sweeps `svdDecompose` takes to bring the matrix to its axes.
const SWEEPS: usize = 5;

/// What a matrix does: `right` first, then `scale`, `left`, `translation`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Parts {
    pub translation: [f32; 3],
    pub left: Quaternion,
    pub scale: [f32; 3],
    pub right: Quaternion,
}

impl Parts {
    pub fn finite(&self) -> bool {
        let all = |v: &[f32]| v.iter().all(|v| v.is_finite());
        all(&self.translation) && all(&self.left) && all(&self.scale) && all(&self.right)
    }
}

fn inverse_root(v: f32) -> f32 {
    1.0 / v.sqrt()
}

/// `Math.cosFromSin`.
fn cos_from_sin(sin: f32, angle: f32) -> f32 {
    let cos = (1.0 - sin * sin).sqrt();
    let a = angle + HALF_PI;
    let mut b = a - (a / PI2) as i32 as f32 * PI2;
    if b < 0.0 {
        b += PI2;
    }
    if b >= std::f32::consts::PI {
        -cos
    } else {
        cos
    }
}

/// `Quaternionf.normalize`.
pub fn normalized([x, y, z, w]: Quaternion) -> Quaternion {
    let by = inverse_root(x * x + (y * y + (z * z + w * w)));
    [x * by, y * by, z * by, w * by]
}

/// The turn by `angle` about `axis` (`AxisAngle4f`), whose length counts.
pub fn about(angle: f32, axis: [f32; 3]) -> Quaternion {
    let angle = if angle < 0.0 {
        PI2 + angle % PI2
    } else {
        angle
    } % PI2;
    let sin = ((angle * 0.5) as f64).sin() as f32;
    let [x, y, z] = axis.map(|v| v * sin);
    [x, y, z, cos_from_sin(sin, angle * 0.5)]
}

/// `Quaternionf.mul`.
fn product([x, y, z, w]: Quaternion, [qx, qy, qz, qw]: Quaternion) -> Quaternion {
    [
        w * qx + (x * qw + (y * qz + -z * qy)),
        w * qy + (-x * qz + (y * qw + z * qx)),
        w * qz + (x * qy + (-y * qx + z * qw)),
        w * qw + (-x * qx + (-y * qy + -z * qz)),
    ]
}

impl Matrix {
    fn times(&self, right: &Matrix) -> Matrix {
        let (m, r) = (&self.0, &right.0);
        let mut out = [[0.0; 3]; 3];
        for (c, column) in out.iter_mut().enumerate() {
            for (row, v) in column.iter_mut().enumerate() {
                *v = m[0][row] * r[c][0] + (m[1][row] * r[c][1] + m[2][row] * r[c][2]);
            }
        }
        Matrix(out)
    }

    fn transposed(&self) -> Matrix {
        let m = &self.0;
        Matrix([0, 1, 2].map(|c| [0, 1, 2].map(|r| m[r][c])))
    }

    /// `Matrix3f.rotate`.
    fn rotated(&self, [x, y, z, w]: Quaternion) -> Matrix {
        let (w2, x2, y2, z2) = (w * w, x * x, y * y, z * z);
        let twice = |v: f32| v + v;
        let (zw, xy, xz) = (twice(z * w), twice(x * y), twice(x * z));
        let (yw, yz, xw) = (twice(y * w), twice(y * z), twice(x * w));
        let r = [
            [w2 + x2 - z2 - y2, xy + zw, xz - yw],
            [xy - zw, y2 - z2 + w2 - x2, yz + xw],
            [yw + xz, yz - xw, z2 - y2 - x2 + w2],
        ];
        let m = &self.0;
        Matrix(
            r.map(|r| [0, 1, 2].map(|row| m[0][row] * r[0] + m[1][row] * r[1] + m[2][row] * r[2])),
        )
    }
}

/// A turn about one of the axes by its half angle (`GivensParameters`).
#[derive(Clone, Copy)]
struct Turn {
    sin: f32,
    cos: f32,
}

#[derive(Clone, Copy)]
enum Axis {
    X,
    Y,
    Z,
}

impl Turn {
    fn of(sin: f32, cos: f32) -> Turn {
        let by = inverse_root(sin * sin + cos * cos);
        Turn {
            sin: by * sin,
            cos: by * cos,
        }
    }

    fn eighth() -> Turn {
        let half = (std::f64::consts::PI / 4.0) as f32 / 2.0;
        let sin = (half as f64).sin() as f32;
        Turn {
            sin,
            cos: cos_from_sin(sin, half),
        }
    }

    fn back(self) -> Turn {
        Turn {
            sin: -self.sin,
            ..self
        }
    }

    /// `approxGivensQuat`: nearly what clears `a12` of a symmetric part.
    fn clearing(a11: f32, a12: f32, a22: f32) -> Turn {
        let g = 3.0 + 2.0 * 2.0f32.sqrt();
        let (cos, sin) = (2.0 * (a11 - a22), a12);
        if g * sin * sin < cos * cos {
            Turn::of(sin, cos)
        } else {
            Turn::eighth()
        }
    }

    /// `qrGivensQuat`: what turns `a2` into `a1`.
    fn folding(a1: f32, a2: f32) -> Turn {
        let length = (a1 as f64).hypot(a2 as f64) as f32;
        let sin = if length > TINY { a2 } else { 0.0 };
        let cos = a1.abs() + length.max(TINY);
        if a1 < 0.0 {
            Turn::of(cos, sin)
        } else {
            Turn::of(sin, cos)
        }
    }

    fn quaternion(self, axis: Axis) -> Quaternion {
        match axis {
            Axis::X => [self.sin, 0.0, 0.0, self.cos],
            Axis::Y => [0.0, self.sin, 0.0, self.cos],
            Axis::Z => [0.0, 0.0, self.sin, self.cos],
        }
    }

    fn matrix(self, axis: Axis) -> Matrix {
        let c = self.cos * self.cos - self.sin * self.sin;
        let s = 2.0 * self.sin * self.cos;
        Matrix(match axis {
            Axis::X => [[1.0, 0.0, 0.0], [0.0, c, s], [0.0, -s, c]],
            Axis::Y => [[c, 0.0, -s], [0.0, 1.0, 0.0], [s, 0.0, c]],
            Axis::Z => [[c, s, 0.0], [-s, c, 0.0], [0.0, 0.0, 1.0]],
        })
    }
}

/// `eigenvalueJacobi`: `m` turned to its axes, and the turn.
fn to_axes(mut m: Matrix) -> (Matrix, Quaternion) {
    let mut turned = [0.0, 0.0, 0.0, 1.0];
    for _ in 0..SWEEPS {
        for (a, b, axis) in [(0, 1, Axis::Z), (0, 2, Axis::Y), (1, 2, Axis::X)] {
            let v = &m.0;
            if v[a][b] * v[a][b] + v[b][a] * v[b][a] > TINY {
                let turn = Turn::clearing(v[a][a], 0.5 * (v[a][b] + v[b][a]), v[b][b]);
                let turn = if matches!(axis, Axis::Y) {
                    turn.back()
                } else {
                    turn
                };
                turned = product(turned, turn.quaternion(axis));
                let q = turn.matrix(axis);
                m = q.transposed().times(&m.times(&q));
            }
        }
    }
    (m, normalized(turned))
}

/// A 4×4 matrix, row after row, taken apart (`MatrixUtil.svdDecompose`).
pub fn parts(rows: &[f32; 16]) -> Parts {
    let by = 1.0 / rows[15];
    let m = Matrix([0, 1, 2].map(|c| [0, 1, 2].map(|r| rows[r * 4 + c] * by)));
    let translation = [rows[3] * by, rows[7] * by, rows[11] * by];
    let (squares, right) = to_axes(m.transposed().times(&m));
    let gone = |v: f32| (v as f64) < 1.0e-6;
    let (first, second) = (gone(squares.0[0][0]), gone(squares.0[1][1]));

    let mut left = [0.0, 0.0, 0.0, 1.0];
    let mut rest = m.rotated(right);
    let fold = |rest: &mut Matrix, left: &mut Quaternion, turn: Turn, axis: Axis| {
        *left = product(*left, turn.quaternion(axis));
        *rest = turn.matrix(axis).transposed().times(rest);
    };

    let v = rest.0;
    let turn = if first {
        Turn::folding(v[1][1], -v[1][0])
    } else {
        Turn::folding(v[0][0], v[0][1])
    };
    fold(&mut rest, &mut left, turn, Axis::Z);

    let v = rest.0;
    let turn = if first {
        Turn::folding(v[2][2], -v[2][0])
    } else {
        Turn::folding(v[0][0], v[0][2])
    };
    fold(&mut rest, &mut left, turn.back(), Axis::Y);

    let v = rest.0;
    let turn = if second {
        Turn::folding(v[2][2], -v[2][1])
    } else {
        Turn::folding(v[1][1], v[1][2])
    };
    fold(&mut rest, &mut left, turn, Axis::X);

    let [x, y, z, w] = right;
    Parts {
        translation,
        left,
        scale: [rest.0[0][0], rest.0[1][1], rest.0[2][2]],
        right: [-x, -y, -z, w],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_matrix_comes_apart_and_goes_together_again() {
        let left = about(0.7, [0.0, 0.6, 0.8]);
        let right = about(-0.4, [1.0, 0.0, 0.0]);
        let scaled = |[x, y, z]: [f32; 3]| Matrix([[x, 0.0, 0.0], [0.0, y, 0.0], [0.0, 0.0, z]]);
        let one = scaled([1.0; 3]);
        let m = one
            .rotated(left)
            .times(&scaled([2.0, 0.5, 3.0]))
            .rotated(right);
        let mut rows = [0.0; 16];
        for r in 0..3 {
            for c in 0..3 {
                rows[r * 4 + c] = m.0[c][r];
            }
        }
        (rows[3], rows[7], rows[11], rows[15]) = (4.0, 5.0, -6.0, 1.0);
        let parts = parts(&rows);
        assert_eq!(parts.translation, [4.0, 5.0, -6.0]);
        let again = one
            .rotated(parts.left)
            .times(&scaled(parts.scale))
            .rotated(parts.right);
        for (a, b) in m.0.as_flattened().iter().zip(again.0.as_flattened()) {
            assert!((a - b).abs() < 1.0e-3, "{a} {b}");
        }
    }

    #[test]
    fn what_has_no_length_is_no_rotation() {
        assert!(normalized([0.0; 4]).iter().any(|v| v.is_nan()));
        assert!(!parts(&[0.0; 16]).finite());
    }
}
