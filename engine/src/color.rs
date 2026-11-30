//! Color spaces (#10): the ICC profile that describes a PNG's colors, from whichever chunk
//! states them, and whether a profile is HDR.

use moxcms::{
    Chromaticity, CicpProfile, ColorPrimaries, ColorProfile, MatrixCoefficients, ToneReprCurve,
    TransferCharacteristics,
};

/// cICP's sRGB: BT.709 primaries with the sRGB transfer.
const CICP_SRGB: (u8, u8) = (1, 13);
/// PNG gAMA and cHRM values for sRGB, scaled by 100000, and how far a value may be from them.
const SRGB_GAMMA: u32 = 45455;
const SRGB_CHROMATICITIES: [u32; 8] = [31270, 32900, 64000, 33000, 30000, 60000, 15000, 6000];
const SRGB_TOLERANCE: u32 = 100;

/// The ICC profile for a PNG's colors, for another format to carry and for the quality search
/// to score in sRGB. In the order of precedence PNG 3 gives: cICP, iCCP, sRGB, then gAMA and
/// cHRM. None when the colors are sRGB, or nothing states them. cICP and gAMA/cHRM are made
/// into a profile with moxcms; an HDR cICP transfer (PQ, HLG) is not, as HDR images are never
/// converted or quantized.
pub(crate) fn png_profile(info: &png::Info) -> Option<Vec<u8>> {
    if let Some(cicp) = info.coding_independent_code_points {
        let code = (cicp.color_primaries, cicp.transfer_function);
        if code == CICP_SRGB {
            return None;
        }
        if let Some(profile) = cicp_profile(code.0, code.1) {
            return Some(profile);
        }
    }
    if let Some(icc) = &info.icc_profile {
        return Some(icc.to_vec());
    }
    if info.srgb.is_some() {
        return None;
    }
    gamma_chromaticities_profile(info.gama_chunk, info.chrm_chunk)
}

/// A profile for cICP primaries and transfer, when moxcms knows both and they are not HDR.
fn cicp_profile(primaries: u8, transfer: u8) -> Option<Vec<u8>> {
    let transfer = TransferCharacteristics::try_from(transfer).ok()?;
    if matches!(
        transfer,
        TransferCharacteristics::Smpte2084 | TransferCharacteristics::Hlg
    ) {
        return None;
    }
    let cicp = CicpProfile {
        color_primaries: primaries.try_into().ok()?,
        transfer_characteristics: transfer,
        matrix_coefficients: MatrixCoefficients::Identity,
        full_range: true,
    };
    // moxcms sets the primaries and then the curve only for codes it knows.
    let profile = ColorProfile::new_from_cicp(cicp);
    profile.cicp?;
    profile.red_trc.as_ref()?;
    profile.encode().ok()
}

/// A profile for PNG gAMA and cHRM values, scaled by 100000. A missing gAMA means the sRGB
/// curve, a missing cHRM the sRGB primaries. None when there are neither, or both say sRGB.
fn gamma_chromaticities_profile(
    gamma: Option<png::ScaledFloat>,
    chromaticities: Option<png::SourceChromaticities>,
) -> Option<Vec<u8>> {
    let near = |value: u32, srgb: u32| value.abs_diff(srgb) <= SRGB_TOLERANCE;
    let gamma_is_srgb = gamma.is_none_or(|g| near(g.into_scaled(), SRGB_GAMMA));
    let chromaticities_are_srgb = chromaticities.is_none_or(|c| {
        [c.white, c.red, c.green, c.blue]
            .iter()
            .flat_map(|&(x, y)| [x.into_scaled(), y.into_scaled()])
            .zip(SRGB_CHROMATICITIES)
            .all(|(value, srgb)| near(value, srgb))
    });
    if gamma_is_srgb && chromaticities_are_srgb {
        return None;
    }
    let mut profile = ColorProfile::new_srgb();
    if let Some(c) = chromaticities {
        let xy = |(x, y): (png::ScaledFloat, png::ScaledFloat)| {
            Chromaticity::new(x.into_value(), y.into_value())
        };
        let primaries = ColorPrimaries {
            red: xy(c.red),
            green: xy(c.green),
            blue: xy(c.blue),
        };
        profile.update_rgb_colorimetry(xy(c.white).to_xyyb(), primaries);
    }
    if let Some(gamma) = gamma {
        // gAMA is the encoding exponent; the curve decodes, with its inverse.
        let curve = ToneReprCurve::Parametric(vec![1.0 / gamma.into_value()]);
        profile.red_trc = Some(curve.clone());
        profile.green_trc = Some(curve.clone());
        profile.blue_trc = Some(curve);
    }
    profile.encode().ok()
}

/// An ICC profile whose cicp tag gives a PQ or HLG transfer: the pixels are HDR.
pub(crate) fn profile_is_hdr(profile: &[u8]) -> bool {
    ColorProfile::new_from_slice(profile)
        .ok()
        .and_then(|p| p.cicp)
        .is_some_and(|cicp| {
            matches!(
                cicp.transfer_characteristics,
                TransferCharacteristics::Smpte2084 | TransferCharacteristics::Hlg
            )
        })
}
