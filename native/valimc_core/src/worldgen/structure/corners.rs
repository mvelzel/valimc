//! What a pool element asks of the terrain at its corners
//! (`CornerConstraint`): density functions in range at so many of them.

use std::collections::HashMap;
use std::sync::Arc;

use super::super::json::Json;
use super::super::sampler::{Context, Sampler};
use super::piece::BoundingBox;

/// The density functions the constraints read, by name.
pub type CornerSamplers = HashMap<String, Arc<Sampler>>;

/// `CornerConstraint.DensityPredicate`.
#[derive(Debug)]
pub struct DensityPredicate {
    pub function: String,
    density: (f64, f64),
    padding: i32,
    /// Which corners count: those at the top, those at the bottom.
    top: bool,
    bottom: bool,
    /// How many of them have such a density.
    required: (i32, i32),
}

/// `InclusiveRange.codec`: a value, a pair or its bounds.
fn range<T: Copy>(json: &Json, value: fn(&Json) -> Result<T, String>) -> Result<(T, T), String> {
    match json {
        Json::Array(ends) if ends.len() == 2 => Ok((value(&ends[0])?, value(&ends[1])?)),
        Json::Object(_) => Ok((
            value(json.field("min_inclusive")?)?,
            value(json.field("max_inclusive")?)?,
        )),
        single => value(single).map(|v| (v, v)),
    }
}

/// An element's `corner_constraint`.
pub fn parse(json: &Json) -> Result<Vec<DensityPredicate>, String> {
    let Some(predicates) = json.get("corner_constraint") else {
        return Ok(Vec::new());
    };
    let parse = |json: &Json| {
        let corners = json.get("corners").map_or(Ok("all"), Json::as_str)?;
        Ok(DensityPredicate {
            function: json.field("density_function")?.as_str()?.to_string(),
            density: range(json.field("acceptable_density")?, Json::as_f64)?,
            padding: json.get("padding").map_or(Ok(0), Json::as_i32)?,
            top: corners != "bottom",
            bottom: corners != "top",
            required: range(json.field("required_corners")?, Json::as_i32)?,
        })
    };
    predicates.as_array()?.iter().map(parse).collect()
}

impl DensityPredicate {
    pub fn test(&self, bounds: &BoundingBox, samplers: &CornerSamplers) -> Result<bool, String> {
        let sampler = samplers
            .get(&self.function)
            .ok_or_else(|| format!("no density function {}", self.function))?;
        let b = bounds.inflated(self.padding, self.padding, self.padding);
        let heights = [(self.top, b.max_y), (self.bottom, b.min_y)];
        let mut ctx = Context::uncached();
        let mut accepted = 0;
        for (_, y) in heights.into_iter().filter(|(counts, _)| *counts) {
            for x in [b.min_x, b.max_x] {
                for z in [b.min_z, b.max_z] {
                    let density = sampler.value(&mut ctx, x, y, z) as f64;
                    accepted += (self.density.0..=self.density.1).contains(&density) as i32;
                }
            }
        }
        Ok((self.required.0..=self.required.1).contains(&accepted))
    }
}
