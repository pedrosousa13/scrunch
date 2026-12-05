//! The HDR JPEG tests (#171) with zenjpeg: the "Pure-Rust JPEG encoder" setting on (#186). All
//! three gain map variants (ISO 21496-1, Ultra HDR, Apple) rebuild and pass as with it off.
mod common;
mod hdr_cases;

const PURE_RUST_JPEG: bool = true;
