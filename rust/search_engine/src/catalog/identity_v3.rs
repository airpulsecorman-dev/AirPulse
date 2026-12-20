use super::identity::{SourceId, SourceKind};

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct SourceIdentity(SourceId);

impl SourceIdentity {
    pub fn new(kind: SourceKind, value: impl Into<String>) -> Self {
        Self(SourceId::new(kind, value))
    }

    pub fn kind(&self) -> SourceKind {
        self.0.kind
    }

    pub fn value(&self) -> &str {
        &self.0.value
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.0.value.is_empty()
    }

    pub(crate) fn try_clone(&self) -> Result<Self, std::collections::TryReserveError> {
        let mut value = String::new();
        value.try_reserve_exact(self.0.value.len())?;
        value.push_str(&self.0.value);
        Ok(Self(SourceId::new(self.0.kind, value)))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct TrackIdV3(u64);

impl TrackIdV3 {
    pub fn get(self) -> u64 {
        self.0
    }

    pub(crate) fn new(value: u64) -> Self {
        Self(value)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IdentityResolutionV3 {
    Resolved(TrackIdV3),
    Ambiguous(Vec<TrackIdV3>),
    NotFound,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identity_equality_is_exact_and_includes_source_kind() {
        let same = SourceIdentity::new(SourceKind::FilePicker, "  Café ");
        assert_eq!(same, SourceIdentity::new(SourceKind::FilePicker, "  Café "));
        assert_ne!(same, SourceIdentity::new(SourceKind::MacOsFile, "  Café "));
        assert_ne!(same, SourceIdentity::new(SourceKind::FilePicker, "café"));
        assert_ne!(
            SourceIdentity::new(SourceKind::FilePicker, "é"),
            SourceIdentity::new(SourceKind::FilePicker, "e\u{301}")
        );
    }
}
