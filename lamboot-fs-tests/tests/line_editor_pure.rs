//! Host tests for the menu's command line editor in
//! `lamboot-core/src/line_editor_pure.rs`, included verbatim via `#[path]`,
//! and for the policy rule that says when it's offered.

use lamboot_fs_tests::{
    line_editor_pure::{char_command, CharCommand, EditKey, LineEditor, MAX_LINE},
    policy_pure::{parse_policy_toml, EditRefusal, EditTarget, EditorRule},
};

fn at(line: &str, keys: &[EditKey]) -> (String, usize) {
    let mut editor = LineEditor::new(line);
    for &key in keys {
        editor.apply(key);
    }
    (editor.line(), editor.cursor())
}

#[test]
fn opens_with_the_cursor_at_the_end() {
    assert_eq!(
        at("root=/dev/sda1 ro", &[]),
        ("root=/dev/sda1 ro".into(), 17)
    );
}

#[test]
fn inserts_and_removes_around_the_cursor() {
    use EditKey::{Backspace, Delete, Home, Insert, Left, Right};
    assert_eq!(at("ac", &[Left, Insert('b')]), ("abc".into(), 2));
    assert_eq!(at("abc", &[Left, Backspace]), ("ac".into(), 1));
    assert_eq!(at("abc", &[Home, Delete]), ("bc".into(), 0));
    assert_eq!(at("abc", &[Home, Right, Delete]), ("ac".into(), 1));
}

#[test]
fn the_ends_of_the_line_hold() {
    use EditKey::{Backspace, Delete, Home, Left, Right};
    assert_eq!(
        at("", &[Backspace, Delete, Left, Right]),
        (String::new(), 0)
    );
    assert_eq!(at("ab", &[Home, Backspace, Left]), ("ab".into(), 0));
    assert_eq!(at("ab", &[Right, Delete]), ("ab".into(), 2));
}

#[test]
fn word_jumps_stop_at_word_starts() {
    use EditKey::{Home, WordLeft, WordRight};
    let line = "ro  quiet splash ";
    assert_eq!(at(line, &[WordLeft]).1, 10);
    assert_eq!(at(line, &[WordLeft, WordLeft]).1, 4);
    assert_eq!(at(line, &[WordLeft, WordLeft, WordLeft, WordLeft]).1, 0);
    assert_eq!(at(line, &[Home, WordRight]).1, 4);
    assert_eq!(at(line, &[Home, WordRight, WordRight]).1, 10);
    assert_eq!(at(line, &[Home, WordRight, WordRight, WordRight]).1, 17);
}

#[test]
fn clears_to_the_end() {
    use EditKey::{Home, KillToEnd, WordLeft};
    assert_eq!(at("ro quiet", &[WordLeft, KillToEnd]), ("ro ".into(), 3));
    assert_eq!(at("ro quiet", &[Home, KillToEnd]), (String::new(), 0));
}

#[test]
fn only_printable_ascii_is_inserted() {
    for c in ['\0', '\t', '\u{1b}', '\u{80}', 'ü', '€', '\u{ffff}'] {
        assert_eq!(at("a", &[EditKey::Insert(c)]), ("a".into(), 1), "{c:?}");
    }
    assert_eq!(at("a", &[EditKey::Insert(' ')]).0, "a ");
}

#[test]
fn text_already_there_is_kept_as_it_is() {
    assert_eq!(
        at(
            "root=LABEL=Daten-ü",
            &[EditKey::Backspace, EditKey::Insert('u')]
        )
        .0,
        "root=LABEL=Daten-u"
    );
}

#[test]
fn typing_stops_at_the_limit() {
    let mut editor = LineEditor::new("");
    for _ in 0..MAX_LINE + 10 {
        editor.apply(EditKey::Insert('a'));
    }
    assert_eq!(editor.len(), MAX_LINE);
    let longer = "b".repeat(MAX_LINE + 5);
    let mut editor = LineEditor::new(&longer);
    editor.apply(EditKey::Insert('a'));
    assert_eq!(editor.line(), longer);
    editor.apply(EditKey::Backspace);
    assert_eq!(editor.len(), MAX_LINE + 4);
}

#[test]
fn characters_from_the_keyboard_and_a_serial_terminal() {
    let edit = |key| Some(CharCommand::Edit(key));
    assert_eq!(char_command('\r'), Some(CharCommand::Start));
    assert_eq!(char_command('\n'), Some(CharCommand::Start));
    assert_eq!(char_command('\u{1b}'), Some(CharCommand::Cancel));
    assert_eq!(char_command('\u{8}'), edit(EditKey::Backspace));
    assert_eq!(char_command('\u{7f}'), edit(EditKey::Backspace));
    assert_eq!(char_command('\u{1}'), edit(EditKey::Home));
    assert_eq!(char_command('\u{5}'), edit(EditKey::End));
    assert_eq!(char_command('\u{b}'), edit(EditKey::KillToEnd));
    assert_eq!(char_command('='), edit(EditKey::Insert('=')));
    assert_eq!(char_command('é'), None);
    assert_eq!(char_command('\t'), None);
}

#[test]
fn a_long_line_scrolls_no_further_than_the_cursor_needs() {
    let text = |w: &[char]| w.iter().collect::<String>();
    let mut editor = LineEditor::new("0123456789");
    let w = editor.window(4);
    assert_eq!((text(w.visible).as_str(), w.cursor), ("789", 3));
    assert!(w.more_left && !w.more_right);
    editor.apply(EditKey::Home);
    let w = editor.window(4);
    assert_eq!((text(w.visible).as_str(), w.cursor), ("0123", 0));
    assert!(!w.more_left && w.more_right);
    for _ in 0..5 {
        editor.apply(EditKey::Right);
    }
    let w = editor.window(4);
    assert_eq!((text(w.visible).as_str(), w.cursor), ("2345", 3));
    assert!(w.more_left && w.more_right);
    editor.apply(EditKey::Left);
    let w = editor.window(4);
    assert_eq!((text(w.visible).as_str(), w.cursor), ("2345", 2));
    // A wider screen shows the whole line again.
    let w = editor.window(40);
    assert_eq!(w.visible.len(), 10);
    assert!(!w.more_left && !w.more_right);
}

#[test]
fn a_zero_width_window_still_holds_the_cursor() {
    let mut editor = LineEditor::new("ab");
    let w = editor.window(0);
    assert!(w.cursor == 0 && w.visible.is_empty());
}

#[test]
fn the_editor_is_off_under_secure_boot_unless_the_policy_allows_it() {
    use EditRefusal::{NotLinux, PolicyOff, SecureBoot, UkiUnderSecureBoot};
    use EditorRule::{Always, Off, WithoutSecureBoot};
    let table = [
        // rule, secure boot, Linux, UKI, other
        (Off, false, Some(PolicyOff), Some(PolicyOff)),
        (Off, true, Some(PolicyOff), Some(PolicyOff)),
        (WithoutSecureBoot, false, None, None),
        (
            WithoutSecureBoot,
            true,
            Some(SecureBoot),
            Some(UkiUnderSecureBoot),
        ),
        (Always, false, None, None),
        (Always, true, None, Some(UkiUnderSecureBoot)),
    ];
    for (rule, sb, linux, uki) in table {
        assert_eq!(rule.refusal(sb, EditTarget::Linux), linux, "{rule:?} {sb}");
        assert_eq!(rule.refusal(sb, EditTarget::Uki), uki, "{rule:?} {sb}");
        assert_eq!(rule.refusal(sb, EditTarget::Other), Some(NotLinux));
    }
}

#[test]
fn the_policy_key_has_three_values_and_anything_else_is_off() {
    let rule = |toml: &str| parse_policy_toml(toml).editor;
    assert_eq!(rule(""), EditorRule::WithoutSecureBoot);
    assert_eq!(rule("[menu]\neditor = \"off\""), EditorRule::Off);
    assert_eq!(rule("[menu]\neditor = \"always\""), EditorRule::Always);
    assert_eq!(
        rule("[menu]\neditor = \"without-secure-boot\""),
        EditorRule::WithoutSecureBoot
    );
    for wrong in ["\"Always\"", "true", "false", "\"\"", "no", "\"alway\""] {
        assert_eq!(
            rule(&format!("[menu]\neditor = {wrong}")),
            EditorRule::Off,
            "{wrong}"
        );
    }
    // Outside its section the key means nothing.
    assert_eq!(rule("editor = \"always\""), EditorRule::WithoutSecureBoot);
}
