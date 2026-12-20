#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct TrackId(pub u64);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[repr(u32)]
pub enum SourceKind {
    AndroidMediaStore = 1,
    MacOsFile = 2,
    FilePicker = 3,
    Other = 4,
}

impl TryFrom<u32> for SourceKind {
    type Error = ();

    fn try_from(value: u32) -> Result<Self, Self::Error> {
        match value {
            1 => Ok(Self::AndroidMediaStore),
            2 => Ok(Self::MacOsFile),
            3 => Ok(Self::FilePicker),
            4 => Ok(Self::Other),
            _ => Err(()),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct SourceId {
    pub kind: SourceKind,
    pub value: String,
}

impl SourceId {
    pub fn new(kind: SourceKind, value: impl Into<String>) -> Self {
        Self {
            kind,
            value: value.into(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrackSource {
    pub primary: SourceId,
    pub aliases: Vec<SourceId>,
}

impl TrackSource {
    pub fn new(primary: SourceId, aliases: Vec<SourceId>) -> Self {
        Self { primary, aliases }
    }

    pub(crate) fn identities(&self) -> impl Iterator<Item = &SourceId> {
        std::iter::once(&self.primary).chain(self.aliases.iter())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IdentityResolution {
    Resolved(TrackId),
    Ambiguous(Vec<TrackId>),
    NotFound,
}
