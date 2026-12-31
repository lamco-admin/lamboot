//! Layer: 0 (pure) — the key a terminal's escape sequence stands for.
//!
//! Firmware's terminal driver reads the arrows, but with its usual terminal
//! type not what xterm and its kin send for Delete, Insert, Home, Page Up or
//! the function keys. Those arrive as Escape and then ordinary characters, and
//! a menu that took them one by one left itself on the Escape and started an
//! entry on the digit (`ESC [ 3 ~` is Delete). The input layer gathers them
//! here instead.
//!
//! No firmware access, so the host test crate and the fuzz target include this
//! file verbatim.

#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::string::String;

/// No sequence with a meaning here is longer. A longer one is read to its end
/// all the same and then dropped.
const MAX_KEPT: usize = 8;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TerminalKey {
    Up,
    Down,
    Left,
    Right,
    Home,
    End,
    Delete,
    WordLeft,
    WordRight,
    F1,
    F2,
    F12,
    /// A key with no meaning here, such as Insert or Page Up
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Push {
    /// The character was taken; more belong to the sequence.
    More,
    /// The character was the last one.
    Done(TerminalKey),
    /// The character can't be part of a sequence; it's a key of its own.
    NotPart,
}

/// A sequence being read, from the character after the Escape.
#[derive(Debug)]
pub struct Sequence {
    text: String,
    overlong: bool,
}

impl Sequence {
    /// A sequence whose first character after the Escape is `first`, or `None`
    /// when no sequence starts that way, so the Escape stands alone.
    pub fn start(first: char) -> Option<Self> {
        matches!(first, '[' | 'O').then(|| Self {
            text: String::from(first),
            overlong: false,
        })
    }

    pub fn push(&mut self, c: char) -> Push {
        if !(' '..='~').contains(&c) {
            return Push::NotPart;
        }
        // The Linux console sends F1 to F5 as `ESC [ [ A` to `E`.
        let linux_function_key = c == '[' && self.text == "[";
        if self.text.len() < MAX_KEPT {
            self.text.push(c);
        } else {
            self.overlong = true;
        }
        if ('@'..='~').contains(&c) && !linux_function_key {
            Push::Done(self.key())
        } else {
            Push::More
        }
    }

    /// The key for what has been read.
    pub fn key(&self) -> TerminalKey {
        if self.overlong {
            return TerminalKey::Unknown;
        }
        match self.text.as_str() {
            "[A" | "OA" => TerminalKey::Up,
            "[B" | "OB" => TerminalKey::Down,
            "[C" | "OC" => TerminalKey::Right,
            "[D" | "OD" => TerminalKey::Left,
            "[H" | "OH" | "[1~" | "[7~" => TerminalKey::Home,
            "[F" | "OF" | "[4~" | "[8~" => TerminalKey::End,
            "[3~" => TerminalKey::Delete,
            "[1;5D" | "[1;3D" => TerminalKey::WordLeft,
            "[1;5C" | "[1;3C" => TerminalKey::WordRight,
            "OP" | "[11~" | "[[A" => TerminalKey::F1,
            "OQ" | "[12~" | "[[B" => TerminalKey::F2,
            "[24~" => TerminalKey::F12,
            _ => TerminalKey::Unknown,
        }
    }
}
