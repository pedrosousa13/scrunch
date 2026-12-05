use zenflate::{CompressionError, CompressionLevel, Compressor, Unstoppable};

use crate::{PngError, PngResult, StopToken};

/// zlib-compresses `data` with zenflate in its libdeflate-compatible mode, which writes the same
/// bytes as libdeflate at `level`. Stops at its next check once `stop` says so.
pub fn deflate(
    data: &[u8],
    level: u8,
    max_size: Option<usize>,
    stop: Option<&StopToken>,
) -> PngResult<Vec<u8>> {
    let mut compressor = Compressor::new(CompressionLevel::libdeflate(level.into()));
    let capacity = max_size.unwrap_or_else(|| Compressor::zlib_compress_bound(data.len()));
    let mut dest = vec![0; capacity];
    let result = match stop {
        Some(stop) => compressor.zlib_compress(data, &mut dest, stop),
        None => compressor.zlib_compress(data, &mut dest, Unstoppable),
    };
    let len = result.map_err(|err| match err {
        CompressionError::InsufficientSpace => PngError::DeflatedDataTooLong(capacity),
        CompressionError::Stopped(reason) => PngError::Other(format!("{reason}").into()),
        _ => PngError::Other(format!("{err}").into()),
    })?;
    dest.truncate(len);
    Ok(dest)
}
