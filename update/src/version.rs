//! Dotted numeric versions: `X.Y.Z`, non-negative integers compared numerically, a missing part
//! counts as 0 (`1.2` == `1.2.0`, `1.10.0` > `1.9.9`). OS versions compare the same way.

use std::cmp::Ordering;

#[derive(Clone, Debug)]
pub struct Version(Vec<u64>);

impl Version {
    /// Parses one or more dot-separated decimal integers. Anything else (empty parts, signs,
    /// suffixes such as `-beta`, surrounding spaces) is rejected.
    pub fn parse(s: &str) -> Result<Version, String> {
        let mut parts = Vec::new();
        for part in s.split('.') {
            if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
                return Err(format!("not a version (X.Y.Z): {s:?}"));
            }
            parts.push(part.parse::<u64>().map_err(|_| format!("version part too large: {s:?}"))?);
        }
        Ok(Version(parts))
    }

    fn part(&self, i: usize) -> u64 {
        self.0.get(i).copied().unwrap_or(0)
    }
}

impl Ord for Version {
    fn cmp(&self, other: &Self) -> Ordering {
        let n = self.0.len().max(other.0.len());
        for i in 0..n {
            match self.part(i).cmp(&other.part(i)) {
                Ordering::Equal => continue,
                o => return o,
            }
        }
        Ordering::Equal
    }
}

impl PartialOrd for Version {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq for Version {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl Eq for Version {}

#[cfg(test)]
mod tests {
    use super::*;

    fn v(s: &str) -> Version {
        Version::parse(s).unwrap()
    }

    #[test]
    fn ordering() {
        assert!(v("1.10.0") > v("1.9.9"));
        assert!(v("1.2.3") > v("1.2.2"));
        assert!(v("2.0.0") > v("1.99.99"));
        assert_eq!(v("1.2"), v("1.2.0"));
        assert_eq!(v("1"), v("1.0.0"));
        assert!(v("26.1") > v("26.0"));
        assert!(v("27.0") > v("26.10"));
        assert!(v("0.0.0") < v("0.0.1"));
        assert_eq!(v("01.2.3"), v("1.2.3"));
    }

    #[test]
    fn rejects_garbage() {
        for s in ["", ".", "1..2", "1.2.", "v1.2.3", "1.2.3-beta", " 1.2.3", "-1.0", "1.a"] {
            assert!(Version::parse(s).is_err(), "{s:?}");
        }
    }
}
