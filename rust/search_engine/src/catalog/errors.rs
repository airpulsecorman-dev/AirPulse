#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CatalogError {
    InvalidSource,
    AlreadyExists,
    NotFound,
    DuplicateSource,
    IdExhausted,
    StaleRevision,
}
