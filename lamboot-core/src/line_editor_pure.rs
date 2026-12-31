//! Layer: 3 (pure) — editing one line of kernel command line from key presses.
//!
//! No firmware access, so the host test crate and the fuzz target include this
//! file verbatim. The menus translate firmware keys and draw what
//! [`LineEditor::window`] returns.

#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::{string::String, vec::Vec};

/// Typing stops here. x86 Linux keeps 2048 bytes of command line, so this
/// leaves room for any line a kernel can use. A longer line that was already
/// there is kept and can still be edited.
pub const MAX_LINE: usize = 4096;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EditKey {
    Insert(char),
    Backspace,
    Delete,
    Left,
    Right,
    WordLeft,
    WordRight,
    Home,
    End,
    KillToEnd,
}

/// What a key that arrived as a character asks of the editor.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CharCommand {
    Edit(EditKey),
    Start,
    Cancel,
}

/// The command a character stands for, or `None` for one the editor ignores.
///
/// UEFI reports Enter and Backspace as characters, and a serial terminal sends
/// Ctrl+letter as its control code. Only printable ASCII is inserted.
pub fn char_command(c: char) -> Option<CharCommand> {
    let key = match c {
        '\r' | '\n' => return Some(CharCommand::Start),
        '\u{1b}' => return Some(CharCommand::Cancel),
        '\u{8}' | '\u{7f}' => EditKey::Backspace,
        '\u{1}' => EditKey::Home,
        '\u{5}' => EditKey::End,
        '\u{b}' => EditKey::KillToEnd,
        ' '..='~' => EditKey::Insert(c),
        _ => return None,
    };
    Some(CharCommand::Edit(key))
}

/// The part of the line that fits on screen.
#[derive(Debug, PartialEq, Eq)]
pub struct Window<'a> {
    pub visible: &'a [char],
    /// Where the cursor is within `visible`; `visible.len()` is past the end.
    pub cursor: usize,
    pub more_left: bool,
    pub more_right: bool,
}

#[derive(Debug, Clone)]
pub struct LineEditor {
    chars: Vec<char>,
    cursor: usize,
    scroll: usize,
}

impl LineEditor {
    /// An editor over `line` with the cursor at its end.
    pub fn new(line: &str) -> Self {
        let chars: Vec<char> = line.chars().collect();
        let cursor = chars.len();
        Self {
            chars,
            cursor,
            scroll: 0,
        }
    }

    pub fn line(&self) -> String {
        self.chars.iter().collect()
    }

    pub fn len(&self) -> usize {
        self.chars.len()
    }

    pub fn is_empty(&self) -> bool {
        self.chars.is_empty()
    }

    pub fn cursor(&self) -> usize {
        self.cursor
    }

    pub fn apply(&mut self, key: EditKey) {
        match key {
            EditKey::Insert(c) => {
                if (c == ' ' || c.is_ascii_graphic()) && self.chars.len() < MAX_LINE {
                    self.chars.insert(self.cursor, c);
                    self.cursor += 1;
                }
            }
            EditKey::Backspace => {
                if self.cursor > 0 {
                    self.cursor -= 1;
                    self.chars.remove(self.cursor);
                }
            }
            EditKey::Delete => {
                if self.cursor < self.chars.len() {
                    self.chars.remove(self.cursor);
                }
            }
            EditKey::Left => self.cursor = self.cursor.saturating_sub(1),
            EditKey::Right => self.cursor = (self.cursor + 1).min(self.chars.len()),
            EditKey::WordLeft => self.cursor = self.word_start_before(),
            EditKey::WordRight => self.cursor = self.word_start_after(),
            EditKey::Home => self.cursor = 0,
            EditKey::End => self.cursor = self.chars.len(),
            EditKey::KillToEnd => self.chars.truncate(self.cursor),
        }
    }

    fn word_start_before(&self) -> usize {
        let mut i = self.cursor;
        while i > 0 && self.chars[i - 1] == ' ' {
            i -= 1;
        }
        while i > 0 && self.chars[i - 1] != ' ' {
            i -= 1;
        }
        i
    }

    fn word_start_after(&self) -> usize {
        let len = self.chars.len();
        let mut i = self.cursor;
        while i < len && self.chars[i] != ' ' {
            i += 1;
        }
        while i < len && self.chars[i] == ' ' {
            i += 1;
        }
        i
    }

    /// The `width` columns to draw, scrolled no further than it takes to keep
    /// the cursor among them. The cursor needs a column of its own when it's
    /// past the last character.
    pub fn window(&mut self, width: usize) -> Window<'_> {
        let width = width.max(1);
        let len = self.chars.len();
        self.scroll = self
            .scroll
            .min((len + 1).saturating_sub(width))
            .min(self.cursor)
            .max((self.cursor + 1).saturating_sub(width));
        let end = len.min(self.scroll + width);
        Window {
            visible: &self.chars[self.scroll..end],
            cursor: self.cursor - self.scroll,
            more_left: self.scroll > 0,
            more_right: end < len,
        }
    }
}
