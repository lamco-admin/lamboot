//! Host tests for `lamboot-core/src/terminal_keys_pure.rs`, included verbatim
//! via `#[path]`: a terminal key's escape sequence is one key, and none of its
//! characters is left over to be taken as a key of its own.

use lamboot_fs_tests::terminal_keys_pure::{Push, Sequence, TerminalKey};

/// The key for `bytes` after an Escape; every character must be taken.
fn read(bytes: &str) -> TerminalKey {
    let mut chars = bytes.chars();
    let mut sequence = Sequence::start(chars.next().unwrap()).expect(bytes);
    while let Some(c) = chars.next() {
        match sequence.push(c) {
            Push::More => {}
            Push::Done(key) => {
                assert_eq!(chars.next(), None, "{bytes} ended early");
                return key;
            }
            Push::NotPart => panic!("{bytes}: {c:?} left over"),
        }
    }
    sequence.key()
}

#[test]
fn known_sequences_are_their_keys() {
    use TerminalKey::{Delete, Down, End, Home, Left, Right, Up, WordLeft, WordRight, F1, F12, F2};
    for (bytes, key) in [
        ("[A", Up),
        ("[B", Down),
        ("[C", Right),
        ("OD", Left),
        ("[H", Home),
        ("OH", Home),
        ("[1~", Home),
        ("[F", End),
        ("[4~", End),
        ("[3~", Delete),
        ("[1;5D", WordLeft),
        ("[1;5C", WordRight),
        ("OP", F1),
        ("[[A", F1),
        ("OQ", F2),
        ("[12~", F2),
        ("[24~", F12),
    ] {
        assert_eq!(read(bytes), key, "{bytes}");
    }
}

#[test]
fn unknown_sequences_are_taken_whole() {
    // Insert, Page Up, F5, shifted and rxvt forms, one far too long
    for bytes in [
        "[2~",
        "[5~",
        "[6~",
        "[15~",
        "[3;5~",
        "[[E",
        "OR",
        "[200~",
        "[?1;2c",
        "[1;2;3;4;5;6;7;8;9~",
        "[",
        "[3",
    ] {
        assert_eq!(read(bytes), TerminalKey::Unknown, "{bytes}");
    }
}

#[test]
fn escape_before_anything_else_stands_alone() {
    for first in ['e', 'd', '3', '\r', ' ', '\u{1b}'] {
        assert!(Sequence::start(first).is_none(), "{first:?}");
    }
}

#[test]
fn a_control_character_is_not_part_of_a_sequence() {
    let mut sequence = Sequence::start('[').unwrap();
    assert_eq!(sequence.push('\r'), Push::NotPart);
    assert_eq!(sequence.push('\u{fc}'), Push::NotPart);
}
