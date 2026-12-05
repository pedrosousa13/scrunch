//! WebP: libwebp (current) against pure-Rust encoders. Lossy through the engine's quality
//! search, lossless as one encode at each encoder's best effort.

use std::ffi::c_int;

use crate::common::Image;

/// A lossy WebP encoder: the image and the quality.
pub struct Lossy {
    pub name: &'static str,
    pub run: fn(&Image, u8) -> Option<Vec<u8>>,
}

pub const LOSSY: [Lossy; 5] = [
    Lossy {
        name: "libwebp (current)",
        run: |image, q| libwebp(image, Mode::Lossy(q)),
    },
    Lossy {
        name: "zenwebp",
        run: |image, q| crate::zen::zenwebp_lossy(image, q, 4),
    },
    Lossy {
        name: "webpkit",
        run: webpkit_lossy,
    },
    Lossy {
        name: "webp-rust",
        run: webp_rust_lossy,
    },
    Lossy {
        name: "tola-webp",
        run: |image, q| tola_webp::encode_rgba(&image.rgba, image.width, image.height, q).ok(),
    },
];

/// A lossless WebP encoder.
pub struct Lossless {
    pub name: &'static str,
    pub run: fn(&Image) -> Option<Vec<u8>>,
}

pub const LOSSLESS: [Lossless; 5] = [
    Lossless {
        name: "libwebp (current)",
        run: |image| libwebp(image, Mode::Lossless),
    },
    Lossless {
        name: "zenwebp",
        run: |image| crate::zen::zenwebp_lossless(image, 6),
    },
    Lossless {
        name: "webpkit",
        run: webpkit_lossless,
    },
    Lossless {
        name: "webp-rust",
        run: webp_rust_lossless,
    },
    Lossless {
        name: "image-webp",
        run: image_webp_lossless,
    },
];

fn webpkit_lossy(image: &Image, quality: u8) -> Option<Vec<u8>> {
    let dims = webpkit::Dimensions::new(image.width, image.height).ok()?;
    let img = webpkit::ImageRef::new(dims, webpkit::PixelLayout::Rgba8, &image.rgba).ok()?;
    webpkit::Encoder::lossy()
        .quality(quality)
        .effort(webpkit::Effort::Best)
        .encode_ref(img)
        .ok()
}

fn webpkit_lossless(image: &Image) -> Option<Vec<u8>> {
    let dims = webpkit::Dimensions::new(image.width, image.height).ok()?;
    let img = webpkit::ImageRef::new(dims, webpkit::PixelLayout::Rgba8, &image.rgba).ok()?;
    webpkit::Encoder::lossless()
        .effort(webpkit::Effort::Best)
        .encode_ref(img)
        .ok()
}

fn webp_rust_buffer(image: &Image) -> webp_rust::ImageBuffer {
    webp_rust::ImageBuffer {
        width: image.width as usize,
        height: image.height as usize,
        rgba: image.rgba.clone(),
    }
}

fn webp_rust_lossy(image: &Image, quality: u8) -> Option<Vec<u8>> {
    let config = webp_rust::LossyEncodingConfig {
        quality: f32::from(quality),
        method: 4,
        ..Default::default()
    };
    webp_rust::encode_lossy_with_config(&webp_rust_buffer(image), &config, None).ok()
}

fn webp_rust_lossless(image: &Image) -> Option<Vec<u8>> {
    let config = webp_rust::LosslessEncodingConfig { z_level: 9 };
    webp_rust::encode_lossless_with_config(&webp_rust_buffer(image), &config, None).ok()
}

fn image_webp_lossless(image: &Image) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    image_webp::WebPEncoder::new(&mut out)
        .encode(
            &image.rgba,
            image.width,
            image.height,
            image_webp::ColorType::Rgba8,
        )
        .ok()?;
    Some(out)
}

/// What libwebp encodes.
#[derive(Clone, Copy)]
enum Mode {
    /// Lossless at level 6, exact, as the engine.
    Lossless,
    /// Lossy at a quality, method 2, as the engine.
    Lossy(u8),
}

/// libwebp with the engine's settings (`engine/src/webp.rs`, no time budget).
fn libwebp(image: &Image, mode: Mode) -> Option<Vec<u8>> {
    use libwebp_sys as ffi;
    let (w, h) = (
        c_int::try_from(image.width).ok()?,
        c_int::try_from(image.height).ok()?,
    );
    let stride = w.checked_mul(4)?;
    // SAFETY: as in engine/src/webp.rs: every struct is initialized by its init function, the
    // picture copies the pixels, and the writer outlives WebPEncode.
    unsafe {
        let mut config = std::mem::zeroed::<ffi::WebPConfig>();
        let version = ffi::WEBP_ENCODER_ABI_VERSION as c_int;
        let preset = ffi::WebPPreset::WEBP_PRESET_DEFAULT;
        if ffi::WebPConfigInitInternal(&mut config, preset, 75.0, version) == 0 {
            return None;
        }
        match mode {
            Mode::Lossless => {
                if ffi::WebPConfigLosslessPreset(&mut config, 6) == 0 {
                    return None;
                }
                config.exact = 1;
            }
            Mode::Lossy(quality) => {
                config.quality = f32::from(quality);
                config.method = 2;
            }
        }
        config.thread_level = 1;
        if ffi::WebPValidateConfig(&config) == 0 {
            return None;
        }
        let mut picture = std::mem::zeroed::<ffi::WebPPicture>();
        if ffi::WebPPictureInitInternal(&mut picture, version) == 0 {
            return None;
        }
        picture.use_argb = c_int::from(matches!(mode, Mode::Lossless));
        picture.width = w;
        picture.height = h;
        let mut writer = std::mem::zeroed::<ffi::WebPMemoryWriter>();
        ffi::WebPMemoryWriterInit(&mut writer);
        picture.writer = Some(ffi::WebPMemoryWrite);
        picture.custom_ptr = (&raw mut writer).cast();
        let encoded = ffi::WebPPictureImportRGBA(&mut picture, image.rgba.as_ptr(), stride) != 0
            && ffi::WebPEncode(&config, &mut picture) != 0;
        let result = encoded.then(|| std::slice::from_raw_parts(writer.mem, writer.size).to_vec());
        ffi::WebPMemoryWriterClear(&mut writer);
        ffi::WebPPictureFree(&mut picture);
        result
    }
}
