mod deflater;
use std::{fmt, fmt::Display};

pub use deflater::{crc32, deflate, inflate};

use crate::{Deadline, PngError, PngResult};

#[cfg(feature = "zenflate")]
mod zenflate_oxipng;
#[cfg(feature = "zopfli")]
mod zopfli_oxipng;
#[cfg(feature = "zopfli")]
pub use zopfli::Options as ZopfliOptions;
#[cfg(feature = "zopfli")]
pub use zopfli_oxipng::deflate as zopfli_deflate;

/// DEFLATE algorithms supported by oxipng (for use in [`Options`][crate::Options])
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Deflater {
    /// Use libdeflater.
    Libdeflater {
        /// Which compression level to use on the file (0-12)
        compression: u8,
    },
    #[cfg(feature = "zenflate")]
    /// Use zenflate, a pure Rust port of libdeflate. Writes the same bytes as `Libdeflater` at
    /// the same level, and stops mid-compression when [`Options::stop`][crate::Options::stop]
    /// says so.
    Zenflate {
        /// Which compression level to use on the file (0-12)
        compression: u8,
    },
    #[cfg(feature = "zopfli")]
    /// Use the better but slower Zopfli implementation
    Zopfli(ZopfliOptions),
}

impl Deflater {
    /// The libdeflate level of a libdeflate-compatible deflater, `None` for Zopfli.
    pub(crate) const fn level(self) -> Option<u8> {
        match self {
            Self::Libdeflater { compression } => Some(compression),
            #[cfg(feature = "zenflate")]
            Self::Zenflate { compression } => Some(compression),
            #[cfg(feature = "zopfli")]
            Self::Zopfli(_) => None,
        }
    }

    /// The same libdeflate-compatible deflater at another level: Zenflate stays Zenflate, and
    /// everything else uses libdeflater.
    pub(crate) const fn at_level(self, compression: u8) -> Self {
        match self {
            #[cfg(feature = "zenflate")]
            Self::Zenflate { .. } => Self::Zenflate { compression },
            _ => Self::Libdeflater { compression },
        }
    }

    pub(crate) fn deflate(self, data: &[u8], max_size: Option<usize>) -> PngResult<Vec<u8>> {
        self.deflate_until(data, max_size, None)
    }

    /// Like `deflate`, but a deflater that can stop mid-compression stops when the stop token of
    /// `deadline` says so.
    #[cfg_attr(not(feature = "zenflate"), allow(unused_variables))]
    pub(crate) fn deflate_until(
        self,
        data: &[u8],
        max_size: Option<usize>,
        deadline: Option<&Deadline>,
    ) -> PngResult<Vec<u8>> {
        let compressed = match self {
            Self::Libdeflater { compression } => deflate(data, compression, max_size)?,
            #[cfg(feature = "zenflate")]
            Self::Zenflate { compression } => zenflate_oxipng::deflate(
                data,
                compression,
                max_size,
                deadline.and_then(Deadline::stop),
            )?,
            #[cfg(feature = "zopfli")]
            Self::Zopfli(options) => zopfli_deflate(data, options)?,
        };
        if let Some(max) = max_size
            && compressed.len() > max
        {
            return Err(PngError::DeflatedDataTooLong(max));
        }
        Ok(compressed)
    }
}

impl Display for Deflater {
    #[inline]
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Libdeflater { compression } => write!(f, "zc = {compression}"),
            #[cfg(feature = "zenflate")]
            Self::Zenflate { compression } => write!(f, "zenflate, zc = {compression}"),
            #[cfg(feature = "zopfli")]
            Self::Zopfli(options) => write!(f, "zopfli, zi = {}", options.iteration_count),
        }
    }
}
