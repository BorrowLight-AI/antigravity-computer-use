use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EngineError {
    PermissionDenied(String),
    NotFound(String),
    InvalidArguments(String),
    SafetyBlocked(String),
    ExecutionFailed(String),
}

impl fmt::Display for EngineError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            EngineError::PermissionDenied(msg)
            | EngineError::NotFound(msg)
            | EngineError::InvalidArguments(msg)
            | EngineError::SafetyBlocked(msg)
            | EngineError::ExecutionFailed(msg) => write!(f, "{msg}"),
        }
    }
}

impl std::error::Error for EngineError {}
