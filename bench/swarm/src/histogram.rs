//! Durations counted in buckets, sixteen to each doubling, so at most 7% apart.
use serde_json::{Value, json};

#[derive(Clone)]
pub struct Histogram {
    buckets: Vec<u64>,
    count: u64,
    max: u64,
}

fn bucket(us: u64) -> usize {
    if us < 32 {
        return us as usize;
    }
    let top = 63 - us.leading_zeros() as usize;
    (top - 3) * 16 + ((us >> (top - 4)) & 15) as usize
}

fn limit(bucket: usize) -> u64 {
    if bucket < 32 {
        return bucket as u64;
    }
    let top = bucket / 16 + 3;
    ((16 + (bucket % 16) as u64 + 1) << (top - 4)) - 1
}

impl Default for Histogram {
    fn default() -> Self {
        Histogram {
            buckets: vec![0; 640],
            count: 0,
            max: 0,
        }
    }
}

impl Histogram {
    pub fn add(&mut self, us: u64) {
        let last = self.buckets.len() - 1;
        self.buckets[bucket(us).min(last)] += 1;
        self.count += 1;
        self.max = self.max.max(us);
    }

    pub fn merge(&mut self, other: &Histogram) {
        for (mine, theirs) in self.buckets.iter_mut().zip(&other.buckets) {
            *mine += theirs;
        }
        self.count += other.count;
        self.max = self.max.max(other.max);
    }

    fn at(&self, share: f64) -> f64 {
        let wanted = ((self.count as f64 * share).ceil() as u64).max(1);
        let mut seen = 0;
        for (n, count) in self.buckets.iter().enumerate() {
            seen += count;
            if seen >= wanted {
                return limit(n).min(self.max) as f64 / 1000.0;
            }
        }
        0.0
    }

    /// In milliseconds.
    pub fn json(&self) -> Value {
        if self.count == 0 {
            return json!({"count": 0});
        }
        json!({
            "count": self.count,
            "p50_ms": self.at(0.5), "p95_ms": self.at(0.95), "p99_ms": self.at(0.99),
            "max_ms": self.max as f64 / 1000.0,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_duration_is_in_the_first_bucket_that_reaches_it() {
        for us in (0..5000).chain([1 << 20, (1 << 30) + 12345]) {
            let n = bucket(us);
            assert!(us <= limit(n) && (n == 0 || us > limit(n - 1)), "{us}");
            assert!(limit(n) as f64 <= us as f64 * 1.07);
        }
    }
}
