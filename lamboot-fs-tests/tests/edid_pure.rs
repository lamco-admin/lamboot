//! Host tests for `lamboot-core/src/edid_pure.rs`, included verbatim via
//! `#[path]`. The blocks are written from VESA E-EDID release A: header,
//! version, four 18-byte descriptors and a checksum that brings the sum to 0.
//! The detailed timings are the published CEA-861 and CVT reduced-blanking
//! ones of common panels.
//!
//! Dual contract: the display's preferred resolution is found (flexibility),
//! and a damaged or unusable block names none, so the mode is left alone
//! (never a black screen).

use lamboot_fs_tests::edid_pure::{
    choose_mode, preferred_resolution, EdidError, ModeChoice, ModeShape,
};

const FHD: [u8; 18] = [
    0x02, 0x3A, 0x80, 0x18, 0x71, 0x38, 0x2D, 0x40, 0x58, 0x2C, 0x45, 0x00, 0x09, 0x25, 0x21, 0x00,
    0x00, 0x1E,
];
const WXGA: [u8; 18] = [
    0x66, 0x21, 0x56, 0xAA, 0x51, 0x00, 0x1E, 0x30, 0x46, 0x8F, 0x33, 0x00, 0x58, 0xC2, 0x10, 0x00,
    0x00, 0x1E,
];
const QHD: [u8; 18] = [
    0x56, 0x5E, 0x00, 0xA0, 0xA0, 0xA0, 0x29, 0x50, 0x30, 0x20, 0x35, 0x00, 0x55, 0x50, 0x21, 0x00,
    0x00, 0x1A,
];
const UHD: [u8; 18] = [
    0x04, 0x74, 0x00, 0x30, 0xF2, 0x70, 0x5A, 0x80, 0xB0, 0x58, 0x8A, 0x00, 0x55, 0x50, 0x21, 0x00,
    0x00, 0x1A,
];

fn seal(block: &mut [u8]) {
    let sum = block[..127].iter().fold(0u8, |s, &b| s.wrapping_add(b));
    block[127] = 0u8.wrapping_sub(sum);
}

fn edid(timing: &[u8; 18]) -> Vec<u8> {
    let mut block = vec![0u8; 128];
    block[1..7].fill(0xFF);
    block[18] = 1;
    block[19] = 4;
    block[54..72].copy_from_slice(timing);
    seal(&mut block);
    block
}

#[test]
fn the_first_detailed_timing_is_the_preferred_resolution() {
    for (timing, size) in [
        (FHD, (1920, 1080)),
        (WXGA, (1366, 768)),
        (QHD, (2560, 1440)),
        (UHD, (3840, 2160)),
    ] {
        assert_eq!(preferred_resolution(&edid(&timing)), Ok(size));
    }
}

#[test]
fn extension_blocks_after_the_base_block_are_not_needed() {
    let mut long = edid(&FHD);
    long.extend_from_slice(&[0x5A; 128]);
    assert_eq!(preferred_resolution(&long), Ok((1920, 1080)));
}

#[test]
fn a_damaged_block_names_nothing() {
    assert_eq!(preferred_resolution(&[]), Err(EdidError::Short));
    assert_eq!(
        preferred_resolution(&edid(&FHD)[..127]),
        Err(EdidError::Short)
    );

    let mut header = edid(&FHD);
    header[0] = 1;
    assert_eq!(preferred_resolution(&header), Err(EdidError::Header));

    let mut sum = edid(&FHD);
    sum[56] ^= 1;
    assert_eq!(preferred_resolution(&sum), Err(EdidError::Checksum));

    let mut version = edid(&FHD);
    version[18] = 2;
    seal(&mut version);
    assert_eq!(preferred_resolution(&version), Err(EdidError::Version));
}

#[test]
fn a_timing_that_names_no_picture_is_refused() {
    let mut name = [0u8; 18];
    name[3] = 0xFC;
    assert_eq!(preferred_resolution(&edid(&name)), Err(EdidError::NoTiming));

    let mut interlaced = FHD;
    interlaced[17] |= 0x80;
    assert_eq!(
        preferred_resolution(&edid(&interlaced)),
        Err(EdidError::Interlaced)
    );

    let mut empty = FHD;
    empty[2] = 0;
    empty[4] &= 0x0F;
    assert_eq!(
        preferred_resolution(&edid(&empty)),
        Err(EdidError::EmptyTiming)
    );
}

fn modes(sizes: &[(u32, u32)]) -> Vec<ModeShape> {
    sizes
        .iter()
        .map(|&(width, height)| ModeShape {
            width,
            height,
            framebuffer: true,
        })
        .collect()
}

#[test]
fn only_a_mode_of_exactly_that_size_is_chosen() {
    let list = modes(&[(800, 600), (1920, 1200), (1920, 1080)]);
    assert_eq!(
        choose_mode(&list, (800, 600), (1920, 1080)),
        ModeChoice::Switch(2)
    );
    assert_eq!(
        choose_mode(&list, (800, 600), (1366, 768)),
        ModeChoice::NotOffered
    );
    assert_eq!(
        choose_mode(&list, (1920, 1080), (1920, 1080)),
        ModeChoice::AlreadyThere
    );
}

#[test]
fn a_mode_without_a_framebuffer_would_leave_the_kernel_blind() {
    let mut list = modes(&[(1920, 1080)]);
    list[0].framebuffer = false;
    assert_eq!(
        choose_mode(&list, (800, 600), (1920, 1080)),
        ModeChoice::NotOffered
    );
}

#[test]
fn a_screen_too_small_for_the_menu_is_not_switched_to() {
    let list = modes(&[(480, 272), (640, 480)]);
    assert_eq!(
        choose_mode(&list, (800, 600), (480, 272)),
        ModeChoice::TooSmallForMenu
    );
    assert_eq!(
        choose_mode(&list, (800, 600), (640, 480)),
        ModeChoice::Switch(1)
    );
}
