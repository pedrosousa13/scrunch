//! WAV headers as recording and streaming tools write them (#139): a placeholder or too large
//! RIFF size, a placeholder `data` size and a last chunk with an odd size and no pad byte are
//! read; a file whose sound data is cut short is still refused.
use scrunch_engine::{MetadataPolicy, read_audio};

/// 100 frames of 16-bit mono PCM: 200 bytes.
const FRAMES: u64 = 100;

fn fmt_chunk() -> Vec<u8> {
    let mut chunk = b"fmt ".to_vec();
    chunk.extend(16u32.to_le_bytes());
    chunk.extend(1u16.to_le_bytes()); // PCM
    chunk.extend(1u16.to_le_bytes()); // one channel
    chunk.extend(44_100u32.to_le_bytes());
    chunk.extend(88_200u32.to_le_bytes()); // bytes per second
    chunk.extend(2u16.to_le_bytes()); // block size
    chunk.extend(16u16.to_le_bytes()); // bits per sample
    chunk
}

fn data_chunk(size: u32) -> Vec<u8> {
    let mut chunk = b"data".to_vec();
    chunk.extend(size.to_le_bytes());
    chunk.extend((0..FRAMES * 2).map(|i| i as u8));
    chunk
}

/// A LIST INFO chunk with the title "Odd", whose size, 15, is odd; with no pad byte after it.
fn odd_info_chunk() -> Vec<u8> {
    let mut chunk = b"LIST".to_vec();
    chunk.extend(15u32.to_le_bytes());
    chunk.extend(b"INFO");
    chunk.extend(b"INAM");
    chunk.extend(3u32.to_le_bytes());
    chunk.extend(b"Odd");
    chunk
}

/// A WAV of `chunks` whose RIFF size is `riff_size`, or the true size when None.
fn wav(riff_size: Option<u32>, chunks: &[Vec<u8>]) -> Vec<u8> {
    let body: Vec<u8> = chunks.concat();
    let size = riff_size.unwrap_or(4 + body.len() as u32);
    [b"RIFF".as_slice(), &size.to_le_bytes(), b"WAVE", &body].concat()
}

fn read(input: Vec<u8>) -> Result<scrunch_engine::AudioFile, scrunch_engine::EngineError> {
    read_audio(input, MetadataPolicy::default())
}

#[test]
fn a_wav_with_true_sizes_is_read() {
    let file = read(wav(None, &[fmt_chunk(), data_chunk(200)])).unwrap();
    assert_eq!(file.frames, Some(FRAMES));
}

#[test]
fn a_placeholder_or_too_large_riff_size_is_read_to_the_end_of_the_file() {
    let body = [fmt_chunk(), data_chunk(200)];
    let true_size = wav(None, &body).len() as u32 - 8;
    for size in [0, 0xFFFF_FFFF, true_size + 1000] {
        let file = read(wav(Some(size), &body)).unwrap_or_else(|e| panic!("RIFF size {size}: {e}"));
        assert_eq!(file.frames, Some(FRAMES), "RIFF size {size}");
    }
}

#[test]
fn a_last_chunk_with_an_odd_size_and_no_pad_byte_is_read() {
    let body = [fmt_chunk(), data_chunk(200), odd_info_chunk()];
    // The RIFF size counts the pad byte the file does not have, as a writer that pads would.
    let size = wav(None, &body).len() as u32 - 8 + 1;
    for riff_size in [None, Some(size)] {
        let file = read(wav(riff_size, &body)).unwrap();
        assert_eq!(file.frames, Some(FRAMES), "RIFF size {riff_size:?}");
        assert_eq!(
            file.tags.title.as_deref(),
            Some("Odd"),
            "RIFF size {riff_size:?}"
        );
    }
}

#[test]
fn a_placeholder_data_size_runs_to_the_end_of_the_file() {
    for data_size in [0, 0xFFFF_FFFF] {
        for riff_size in [None, Some(0), Some(0xFFFF_FFFF)] {
            let file = read(wav(riff_size, &[fmt_chunk(), data_chunk(data_size)]))
                .unwrap_or_else(|e| panic!("data size {data_size}, RIFF size {riff_size:?}: {e}"));
            assert_eq!(
                file.frames,
                Some(FRAMES),
                "data size {data_size}, RIFF size {riff_size:?}"
            );
        }
    }
}

#[test]
fn a_wav_whose_sound_data_is_cut_short_is_refused() {
    let whole = wav(None, &[fmt_chunk(), data_chunk(200)]);
    // Cut in the data, in the data chunk's header, in the format chunk and in the RIFF header.
    for cut in [whole.len() - 1, whole.len() - 150, 40, 30, 14, 12] {
        for riff_size in [None, Some(0u32), Some(0xFFFF_FFFF)] {
            let mut input = whole[..cut].to_vec();
            if let Some(size) = riff_size {
                input[4..8].copy_from_slice(&size.to_le_bytes());
            }
            assert!(
                read(input).is_err(),
                "cut at {cut}, RIFF size {riff_size:?}"
            );
        }
    }
}

#[test]
fn a_chunk_larger_than_the_file_is_refused() {
    let mut huge = fmt_chunk();
    huge[4..8].copy_from_slice(&0xFFFF_FFF0u32.to_le_bytes());
    for riff_size in [None, Some(0), Some(0xFFFF_FFFF)] {
        assert!(read(wav(riff_size, &[huge.clone(), data_chunk(200)])).is_err());
    }
}
