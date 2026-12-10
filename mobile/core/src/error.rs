use thiserror::Error;

#[derive(Debug, Error, uniffi::Error)]
pub enum ChronicleError {
    #[error("Invalid URL: {message}")]
    InvalidUrl { message: String },

    #[error("Invalid QR pairing payload: {message}")]
    InvalidPairingPayload { message: String },

    #[error("Authentication failed: {message}")]
    AuthenticationFailed { message: String },

    #[error("Network error: {message}")]
    Network { message: String },

    #[error("Server returned HTTP {status}: {message}")]
    HttpStatus { status: u16, message: String },

    #[error("Audio protocol error: {message}")]
    Protocol { message: String },

    #[error("Unsupported wearable codec: {message}")]
    UnsupportedCodec { message: String },

    #[error("Invalid state: {message}")]
    InvalidState { message: String },
}

impl ChronicleError {
    pub fn protocol(msg: impl Into<String>) -> Self {
        Self::Protocol {
            message: msg.into(),
        }
    }

    pub fn network(msg: impl Into<String>) -> Self {
        Self::Network {
            message: msg.into(),
        }
    }
}
