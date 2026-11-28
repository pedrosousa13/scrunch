//! Scrunch engine: optimizes image bytes. It never touches files, the clipboard or the network.

uniffi::setup_scaffolding!();

/// Options for [`optimize`].
#[derive(Debug, Clone, uniffi::Record)]
pub struct OptimizeOptions {
    /// oxipng preset, 0 (fastest) to 6 (smallest).
    pub level: u8,
}

impl Default for OptimizeOptions {
    fn default() -> Self {
        Self { level: 2 }
    }
}

/// What [`optimize`] did.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct OptimizeReport {
    pub input_size: u64,
    pub output_size: u64,
    /// False when the output is the input, byte for byte.
    pub changed: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct OptimizeResult {
    pub bytes: Vec<u8>,
    pub report: OptimizeReport,
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum EngineError {
    #[error("input is not a valid PNG: {reason}")]
    InvalidPng { reason: String },
}

/// Optimizes a PNG losslessly. Returns the input unchanged when the result would not be smaller.
#[uniffi::export]
pub fn optimize(input: Vec<u8>, options: OptimizeOptions) -> Result<OptimizeResult, EngineError> {
    let opts = oxipng::Options::from_preset(options.level);
    let output =
        oxipng::optimize_from_memory(&input, &opts).map_err(|e| EngineError::InvalidPng {
            reason: e.to_string(),
        })?;
    let input_size = input.len() as u64;
    let bytes = if output.len() < input.len() {
        output
    } else {
        input
    };
    let output_size = bytes.len() as u64;
    Ok(OptimizeResult {
        bytes,
        report: OptimizeReport {
            input_size,
            output_size,
            changed: output_size < input_size,
        },
    })
}
