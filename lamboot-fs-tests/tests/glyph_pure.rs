//! Host tests for the menu font's character table in
//! `lamboot-core/src/glyph_pure.rs`, included verbatim via `#[path]`.

use lamboot_fs_tests::glyph_pure::glyph_index;

#[test]
fn ascii_is_drawn_as_itself() {
    for b in 0..0x80u8 {
        assert_eq!(glyph_index(char::from(b)), usize::from(b));
    }
}

#[test]
fn characters_the_font_has_are_found_in_its_order() {
    for (ch, at) in [
        ('\u{c7}', 0x80),
        ('\u{e9}', 0x82),
        ('\u{e4}', 0x84),
        ('\u{df}', 0xE1),
        ('\u{b0}', 0xF8),
        ('\u{b7}', 0xFA),
        ('\u{2588}', 0xDB),
        ('\u{a0}', 0xFF),
    ] {
        assert_eq!(glyph_index(ch), at, "{ch}");
    }
}

#[test]
fn a_letter_the_font_lacks_loses_only_its_accent() {
    let drawn: String = "Česká Łódź – “ok”…"
        .chars()
        .map(|c| u8::try_from(glyph_index(c)).unwrap())
        .map(|g| {
            if g == 0xA0 {
                'a'
            } else if g == 0xA2 {
                'o'
            } else {
                char::from(g)
            }
        })
        .collect();
    assert_eq!(drawn, "Ceska Lodz - \"ok\".");
}

#[test]
fn anything_else_is_the_filled_square_and_stays_inside_the_font() {
    assert_eq!(glyph_index('\u{65e5}'), 0xFE);
    assert_eq!(glyph_index('\u{1f411}'), 0xFE);
    for c in (0..=0x10_FFFFu32).filter_map(char::from_u32) {
        assert!(glyph_index(c) < 256);
    }
}
