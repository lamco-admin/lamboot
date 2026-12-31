//! Layer: 6 — Presentation.
//!
//! Serial/text console fallback for environments without GOP (graphics).
//!
//! When GraphicsOutput protocol is unavailable (serial console, SOL, headless VMs),
//! falls back to UEFI SimpleTextOutput for a text-mode boot menu.

use alloc::{format, string::String, vec::Vec};
use core::sync::atomic::{AtomicUsize, Ordering};

use uefi::{prelude::*, proto::console::gop::GraphicsOutput, Result};

use crate::{
    boot_types::{BootEntry, Icon},
    health,
    input::{Countdown, InputEvent, InputManager, Key},
    line_editor_pure::LineEditor,
    menu_session::{editor_step, EditorStep, MenuPick, MenuSession},
    policy::Policy,
};

/// How long the text menu sleeps when there's no input before it polls again.
const POLL_INTERVAL: core::time::Duration = core::time::Duration::from_millis(100);

/// `LoaderConfigConsoleMode` plus one; 0 while the OS asked for none.
static PREFERRED_MODE: AtomicUsize = AtomicUsize::new(0);

/// The text mode the OS or an earlier loader chose. It applies where LamBoot
/// draws text: the text menu and the confirmation prompt.
pub(crate) fn set_preferred_mode(mode: Option<usize>) {
    PREFERRED_MODE.store(mode.map_or(0, |m| m.saturating_add(1)), Ordering::Relaxed);
}

/// Switch to it, if the console has that mode; otherwise leave the mode alone.
fn apply_preferred_mode() {
    // A text mode can bring its own graphics resolution with it, which would
    // undo `console_mode = "native"`.
    if crate::native_mode::is_set() {
        return;
    }
    let Some(wanted) = PREFERRED_MODE.load(Ordering::Relaxed).checked_sub(1) else {
        return;
    };
    uefi::system::with_stdout(|stdout| {
        let current = stdout.current_mode().ok().flatten().map(|m| m.index());
        if current == Some(wanted) {
            return;
        }
        let found = stdout.modes().find(|m| m.index() == wanted);
        if let Some(mode) = found {
            let _ = stdout.set_mode(mode);
        }
    });
}

/// Check if graphics mode is available
pub(crate) fn has_graphics() -> bool {
    uefi::boot::get_handle_for_protocol::<GraphicsOutput>().is_ok()
}

/// Text-mode boot menu for serial console environments
pub(crate) struct TextMenu {
    selected_index: usize,
    input: InputManager,
    /// v0.10 Bug 22 / Option I: cohort-split notice rendered as a
    /// single line above the menu when `Some`. Plain-text mirror of
    /// the GUI footer notice.
    cohort_notice: Option<String>,
    /// The answer to the last `e` or `d`, until the next key
    notice: Option<&'static str>,
}

impl TextMenu {
    pub(crate) fn new() -> Self {
        // Use a default resolution for input — doesn't matter for text mode
        let input = InputManager::new(80, 25);
        Self {
            selected_index: 0,
            input,
            cohort_notice: None,
            notice: None,
        }
    }

    pub(crate) fn set_cohort_notice(&mut self, notice: Option<&str>) {
        self.cohort_notice = notice.map(String::from);
    }

    /// Run the text-mode boot menu
    pub(crate) fn run_menu(
        &mut self,
        entries: &[BootEntry],
        policy: &Policy,
        session: &mut MenuSession<'_>,
    ) -> Result<MenuPick> {
        // The snapshot line, when there is one, sits between the entries and
        // the two system actions.
        let snapshot_line = session.has_snapshots().then_some(entries.len());
        let first_action = entries.len() + usize::from(snapshot_line.is_some());
        let total_selectable = first_action + 2;
        apply_preferred_mode();

        let has_bootable = entries.iter().any(|e| e.icon != Icon::Tools);
        let timeout_ms = if has_bootable {
            policy.default_timeout_ms
        } else {
            0
        };
        let mut user_interacted = false;
        let mut countdown = Countdown::start(timeout_ms);
        // Input is read once before the timeout can boot, so a key held from
        // power-on still stops even a 1 ms timeout (bli_pure::timeout_ms).
        let mut polled = false;
        let mut drawn_second = None;

        // v0.10 Bug 22 / Option E: select_default_entry honors
        // policy.default_pattern > default_entry > fallback, mirroring
        // gui.rs. boot_eligible here is "every entry's index" because the
        // console UI doesn't filter entries the way the GUI does; the
        // has_bootable check above is the only filter. The menu starts on
        // that entry, so Enter and the timeout boot the same one.
        let all_indices: Vec<usize> = (0..entries.len()).collect();
        if let Some(idx) = crate::policy::select_default_entry(entries, &all_indices, policy) {
            self.selected_index = idx;
        }

        self.draw_menu(entries, session, None);

        loop {
            if !user_interacted && timeout_ms > 0 {
                if polled && countdown.expired() {
                    // Nothing has moved the selection off the default: a key
                    // would have set user_interacted.
                    if self.selected_index < entries.len() {
                        println_console(&format!(
                            "\nAuto-booting: {}",
                            entries[self.selected_index].name
                        ));
                        return Ok(MenuPick::unedited(entries[self.selected_index].clone()));
                    }
                }

                let remaining = countdown.remaining_secs();
                if drawn_second != Some(remaining) {
                    self.draw_menu(entries, session, Some(remaining));
                    drawn_second = Some(remaining);
                }
            }

            let event = self.input.poll();
            polled = true;
            match event {
                InputEvent::KeyPress(key) => {
                    user_interacted = true;
                    session.operator_present();
                    if self.notice.take().is_some() {
                        self.draw_menu(entries, session, None);
                    }
                    match key {
                        Key::Up => {
                            if self.selected_index > 0 {
                                self.selected_index -= 1;
                            }
                            self.draw_menu(entries, session, None);
                        }
                        Key::Down => {
                            if self.selected_index < total_selectable - 1 {
                                self.selected_index += 1;
                            }
                            self.draw_menu(entries, session, None);
                        }
                        Key::Enter | Key::Char('\r') => {
                            if self.selected_index < entries.len() {
                                return Ok(MenuPick::unedited(
                                    entries[self.selected_index].clone(),
                                ));
                            }
                            if snapshot_line == Some(self.selected_index) {
                                if let Some(pick) = self.snapshot_menu(session) {
                                    return Ok(pick);
                                }
                                self.draw_menu(entries, session, None);
                                continue;
                            }
                            // System action
                            let action = self.selected_index - first_action;
                            if action == 0 {
                                println_console("\nRebooting to firmware setup...");
                                health::reboot_to_firmware_setup();
                            }
                            println_console("\nRebooting...");
                            health::reboot();
                        }
                        Key::F2 => {
                            println_console("\nRebooting to firmware setup...");
                            health::reboot_to_firmware_setup();
                        }
                        Key::F12 => {
                            println_console("\nRebooting...");
                            health::reboot();
                        }
                        Key::Char('e' | 'E') => {
                            if let Some(entry) = entries.get(self.selected_index) {
                                if let Some(pick) = self.edit(entry, session) {
                                    return Ok(pick);
                                }
                            }
                            self.draw_menu(entries, session, None);
                        }
                        Key::Char('d' | 'D') => {
                            if let Some(entry) = entries.get(self.selected_index) {
                                self.notice = Some(session.toggle_default(entry));
                            }
                            self.draw_menu(entries, session, None);
                        }
                        Key::Char('s' | 'S') if snapshot_line.is_some() => {
                            if let Some(pick) = self.snapshot_menu(session) {
                                return Ok(pick);
                            }
                            self.draw_menu(entries, session, None);
                        }
                        Key::Char(c) if c.is_ascii_digit() => {
                            let idx = (c as u8 - b'0') as usize;
                            if idx < entries.len() {
                                self.selected_index = idx;
                                return Ok(MenuPick::unedited(
                                    entries[self.selected_index].clone(),
                                ));
                            }
                        }
                        _ => {}
                    }
                }
                InputEvent::None => {
                    self.input.idle(POLL_INTERVAL);
                    countdown.note_idle(POLL_INTERVAL);
                }
                _ => {}
            }
        }
    }

    /// The submenu of snapshots. `None` when it's left without a start.
    fn snapshot_menu(&mut self, session: &mut MenuSession<'_>) -> Option<MenuPick> {
        uefi::system::with_stdout(|stdout| {
            let _ = stdout.clear();
        });
        println_console("Reading snapshots...");
        let (rows, notes) = session.snapshot_rows();
        let columns = uefi::system::with_stdout(|stdout| {
            stdout
                .current_mode()
                .ok()
                .flatten()
                .map_or(80, |mode| mode.columns())
        });
        let mut selected = 0;
        let mut refused = false;
        loop {
            uefi::system::with_stdout(|stdout| {
                let _ = stdout.clear();
            });
            println_console("=== Snapshots, newest first ===");
            println_console("");
            for (i, row) in rows.iter().enumerate() {
                let marker = if i == selected { ">" } else { " " };
                println_console(&printable(
                    &format!(" {marker} {row}"),
                    columns.saturating_sub(1),
                ));
            }
            if !rows.is_empty() {
                println_console("");
            }
            for note in &notes {
                println_console(&printable(note, columns.saturating_sub(1)));
            }
            println_console("");
            if refused {
                println_console("A snapshot can't be the default.");
            }
            println_console(if rows.is_empty() {
                "Esc: Back"
            } else {
                "Up/Down: Navigate  Enter: Start once  Esc: Back"
            });
            refused = false;
            match self.input.wait_for_key() {
                Key::Escape => return None,
                Key::Up => selected = selected.saturating_sub(1),
                Key::Down if selected + 1 < rows.len() => selected += 1,
                Key::Enter | Key::Char('\r') => {
                    if let Some(pick) = session.pick_snapshot(selected) {
                        return Some(pick);
                    }
                }
                Key::Char('d' | 'D') => refused = true,
                _ => {}
            }
        }
    }

    /// The editor on `entry`. `None` when it's left without a start.
    fn edit(&mut self, entry: &BootEntry, session: &mut MenuSession<'_>) -> Option<MenuPick> {
        let mut editor = match session.open_editor(entry) {
            Ok(editor) => editor,
            Err(why) => {
                self.notice = Some(why);
                return None;
            }
        };
        let (columns, cursor_was_visible) = uefi::system::with_stdout(|stdout| {
            let _ = stdout.clear();
            let columns = stdout
                .current_mode()
                .ok()
                .flatten()
                .map_or(80, |mode| mode.columns());
            let visible = stdout.cursor_visible();
            let _ = stdout.enable_cursor(true);
            (columns, visible)
        });
        println_console("=== Edit kernel command line ===");
        println_console(&printable(&entry.name, columns.saturating_sub(1)));
        println_console("For this start only; nothing is saved.");
        println_console("");
        println_console("");
        println_console("");
        println_console("Enter: Start once  Esc: Back  Up/Down: Word  Ctrl+A/E: Home/End");
        println_console("Home  End  Backspace (or Ctrl+H)  Del  Ctrl+K: Cut to the end");

        let start = loop {
            draw_line(&mut editor, columns);
            match editor_step(&mut self.input, &mut editor, true) {
                EditorStep::Editing => {}
                EditorStep::Start => break true,
                EditorStep::Cancel => break false,
            }
        };
        uefi::system::with_stdout(|stdout| {
            let _ = stdout.enable_cursor(cursor_was_visible);
            let _ = stdout.clear();
        });
        start.then(|| session.pick_edited(entry, &editor))
    }

    fn draw_menu(
        &self,
        entries: &[BootEntry],
        session: &MenuSession<'_>,
        timeout_remaining: Option<u32>,
    ) {
        uefi::system::with_stdout(|stdout| {
            let _ = stdout.clear();
        });

        println_console(&format!(
            "=== LamBoot v{} ({}) ===",
            crate::VERSION,
            crate::BUILD_TARGET
        ));
        println_console("");

        // v0.10 Bug 22 / Option I: cohort-split notice line above
        // the entry list when discovery flagged the anomaly.
        if let Some(ref notice) = self.cohort_notice {
            println_console(&format!("[!] {notice}"));
            println_console("");
        }

        if entries.is_empty() {
            println_console("  No bootable entries found.");
            println_console("  LamBoot searched: BLS entries, UKIs, Windows, GRUB, rEFInd");
            println_console("");
        } else {
            for (i, entry) in entries.iter().enumerate() {
                let marker = if i == self.selected_index { ">" } else { " " };
                let status = match entry.preflight.as_ref().map(|p| p.status) {
                    Some(crate::boot_types::PreflightStatus::Warning) => " [!]",
                    Some(crate::boot_types::PreflightStatus::Error) => " [X]",
                    _ => "",
                };
                let stored = if session.is_stored_default(entry) {
                    " (default)"
                } else {
                    ""
                };
                println_console(&format!(" {marker} {i}) {}{stored}{status}", entry.name));
            }
        }

        let first_action = entries.len() + usize::from(session.has_snapshots());
        if session.has_snapshots() {
            let marker = if self.selected_index == entries.len() {
                ">"
            } else {
                " "
            };
            println_console(&format!(" {marker} s) Snapshots"));
        }

        // System actions
        println_console("");
        println_console("--- System Actions ---");
        let fw_marker = if self.selected_index == first_action {
            ">"
        } else {
            " "
        };
        let rb_marker = if self.selected_index == first_action + 1 {
            ">"
        } else {
            " "
        };
        println_console(&format!(" {fw_marker} F2) Reboot to Firmware Setup"));
        println_console(&format!(" {rb_marker} F12) Reboot"));

        println_console("");
        if let Some(notice) = self.notice {
            println_console(notice);
        }
        // Only the keys that do something for the selected entry
        if let Some(entry) = entries.get(self.selected_index) {
            let mut keys = String::new();
            if session.refusal(entry).is_none() {
                keys.push_str("e: Edit command line  ");
            }
            if session.is_stored_default(entry) {
                keys.push_str("d: Remove the stored default");
            } else if entry.icon != Icon::Tools {
                keys.push_str("d: Make default");
            }
            println_console(&keys);
        }
        if let Some(secs) = timeout_remaining {
            println_console(&format!("Auto-boot in {secs}s... Press any key to stop."));
        } else {
            println_console("Up/Down: Navigate  Enter: Select  F2: Firmware  F12: Reboot");
        }
    }
}

/// The editor's row, below the three heading lines.
const EDIT_ROW: usize = 4;

/// Redraw the edited line in place, with `<` and `>` where it runs on.
fn draw_line(editor: &mut LineEditor, columns: usize) {
    // A marker and a space on each side, so that a marker isn't read as part
    // of the line, and the last column left free so that the terminal doesn't
    // wrap.
    let width = columns.saturating_sub(5).max(1);
    let window = editor.window(width);
    let mut row = String::with_capacity(columns);
    row.push(if window.more_left { '<' } else { ' ' });
    row.push(' ');
    row.extend(window.visible.iter().map(|&c| screen_char(c)));
    for _ in window.visible.len()..width {
        row.push(' ');
    }
    row.push(' ');
    row.push(if window.more_right { '>' } else { ' ' });
    let cursor = window.cursor;
    uefi::system::with_stdout(|stdout| {
        let _ = stdout.set_cursor_position(0, EDIT_ROW);
        let _ = stdout.output_string(&uefi::CString16::try_from(row.as_str()).unwrap_or_default());
        let _ = stdout.set_cursor_position(cursor + 2, EDIT_ROW);
    });
}

/// A character of a line as the text console can show it.
fn screen_char(c: char) -> char {
    if c == ' ' || c.is_ascii_graphic() {
        c
    } else {
        '?'
    }
}

fn printable(text: &str, max: usize) -> String {
    text.chars().take(max).map(screen_char).collect()
}

/// A profile's `CONFIRM=` prompt, as systemd-boot shows it: the message, then
/// the operator types `YES` and Enter to go on, and Escape (or anything else
/// typed) cancels. Reads the keyboard itself, so it works after either menu has
/// closed. The message comes from the UKI's `.profile`, which isn't verified
/// yet, so it's printed as sanitized text only.
pub(crate) fn confirm_by_typing(message: &str) -> bool {
    const MAX_TYPED: usize = 16;
    let mut input = InputManager::new(80, 25);
    apply_preferred_mode();
    uefi::system::with_stdout(|stdout| {
        let _ = stdout.clear();
    });
    println_console(message);
    println_console("");
    print_console("Type YES and press Enter to continue, or press Escape to cancel: ");

    let mut typed = String::new();
    loop {
        match input.wait_for_key() {
            Key::Escape => {
                println_console("");
                return false;
            }
            Key::Enter | Key::Char('\r' | '\n') => {
                println_console("");
                return typed == "YES";
            }
            // UEFI reports Backspace as U+0008
            Key::Char('\u{8}') if typed.pop().is_some() => print_console("\u{8} \u{8}"),
            Key::Char(c) if c.is_ascii_graphic() && typed.len() < MAX_TYPED => {
                typed.push(c);
                print_console(&String::from(c));
            }
            _ => {}
        }
    }
}

/// Show `prompt` and wait, however long, for `y` or `n`; Escape means no.
pub(crate) fn ask_yes_no(prompt: &str) -> bool {
    let mut input = InputManager::new(80, 25);
    apply_preferred_mode();
    uefi::system::with_stdout(|stdout| {
        let _ = stdout.clear();
    });
    print_console(prompt);
    loop {
        match input.wait_for_key() {
            Key::Char('y' | 'Y') => {
                println_console("y");
                return true;
            }
            Key::Char('n' | 'N') | Key::Escape => {
                println_console("n");
                return false;
            }
            _ => {}
        }
    }
}

fn print_console(msg: &str) {
    uefi::system::with_stdout(|stdout| {
        let buf = uefi::CString16::try_from(msg).unwrap_or_default();
        let _ = stdout.output_string(&buf);
    });
}

/// Print a line to the UEFI console
fn println_console(msg: &str) {
    uefi::system::with_stdout(|stdout| {
        let buf = uefi::CString16::try_from(msg).unwrap_or_default();
        let _ = stdout.output_string(&buf);
        let newline = cstr16!("\r\n");
        let _ = stdout.output_string(newline);
    });
}
