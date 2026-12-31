//! Layer: 3 (pure) — which picture of the menu's font stands for a character.
//!
//! The Terminus bitmaps come in the IBM PC order (code page 437), while titles
//! are Unicode. Used as an index, a character past ASCII drew somebody else's
//! glyph: `é` a lone stroke, `·` a box corner.

#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

/// Glyphs 0x80 to 0xFF, in the font's order.
const UPPER_HALF: &str = "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐\
└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{a0}";

/// Characters the font lacks, each with what's drawn instead.
const STAND_INS: [(&str, u8); 38] = [
    ("‐‑‒–—―−", b'-'),
    ("‘’‚′", b'\''),
    ("“”„″", b'"'),
    ("•‧", 0xF9),
    ("…", b'.'),
    ("×", b'x'),
    ("ÀÁÂÃĀĂĄ", b'A'),
    ("ãāăą", b'a'),
    ("ĆĈĊČ", b'C'),
    ("ćĉċč", b'c'),
    ("ĎĐÐ", b'D'),
    ("ďđð", b'd'),
    ("ÈÊËĒĖĘĚ", b'E'),
    ("ēėęě", b'e'),
    ("ĞĢ", b'G'),
    ("ğģ", b'g'),
    ("ÌÍÎÏĪĮİ", b'I'),
    ("īįı", b'i'),
    ("ĹĽŁ", b'L'),
    ("ĺľł", b'l'),
    ("ŃŅŇ", b'N'),
    ("ńņň", b'n'),
    ("ÒÓÔÕØŌŐ", b'O'),
    ("õøōő", b'o'),
    ("ŔŘ", b'R'),
    ("ŕř", b'r'),
    ("ŚŞŠȘ", b'S'),
    ("śşšș", b's'),
    ("ŢŤȚ", b'T'),
    ("ţťț", b't'),
    ("ÙÚÛŪŮŰŲ", b'U'),
    ("ūůűų", b'u'),
    ("ÝŸ", b'Y'),
    ("ý", b'y'),
    ("ŹŻŽ", b'Z'),
    ("źżž", b'z'),
    ("´", b'\''),
    ("μ", 0xE6),
];

/// Drawn for a character the font has nothing for.
const UNKNOWN: usize = 0xFE;

/// The position of the glyph for `ch` in the font, always below 256.
pub fn glyph_index(ch: char) -> usize {
    if ch.is_ascii() {
        return ch as usize;
    }
    if let Some(at) = UPPER_HALF.chars().position(|known| known == ch) {
        return 0x80 + at;
    }
    STAND_INS
        .iter()
        .find(|(from, _)| from.contains(ch))
        .map_or(UNKNOWN, |(_, glyph)| usize::from(*glyph))
}
