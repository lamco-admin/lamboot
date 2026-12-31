//! Layer: 4 — what a menu may do besides picking an entry: edit a command line
//! for one start, and store the default entry.
//!
//! Both menus go through here, so the rules are in one place.

use alloc::{format, string::String, vec::Vec};

use uefi::{
    boot, cstr16,
    runtime::{self, VariableAttributes},
    CString16,
};

use crate::{
    bli,
    boot_types::{BootEntry, EntryKind, Icon},
    default_pick_pure::without_suffix,
    fs::Volume,
    input::{InputManager, Key},
    line_editor_pure::{char_command, CharCommand, EditKey, LineEditor},
    policy::{EditRefusal, EditTarget, EditorRule},
    snapshot_shelf::SnapshotShelf,
    trust_log::{TrustEvent, TrustLog},
};

/// What the menu chose to start.
pub(crate) struct MenuPick {
    pub entry: BootEntry,
    /// The command line as the operator left it, when it differs from the
    /// entry's own. It holds for this start only.
    pub edited: Option<String>,
    /// Set when `entry` is a snapshot from the submenu, not one of the menu's
    pub snapshot: Option<SnapshotPick>,
}

/// What starting a snapshot records besides what any entry does.
pub(crate) struct SnapshotPick {
    pub subvolume: String,
    /// The text of the entry inside the snapshot, when it came from one
    pub entry_text: Option<String>,
}

impl MenuPick {
    pub(crate) fn unedited(entry: BootEntry) -> Self {
        Self {
            entry,
            edited: None,
            snapshot: None,
        }
    }
}

/// Where a key leaves an open editor.
pub(crate) enum EditorStep {
    Editing,
    Start,
    Cancel,
}

/// Wait for one key press and give it to the editor.
///
/// `delete_is_backspace` is for the text menu: a serial terminal's Backspace
/// key sends DEL, which the firmware reports as Delete. Such a terminal's own
/// Delete key sends a sequence, which is still forward delete.
pub(crate) fn editor_step(
    input: &mut InputManager,
    editor: &mut LineEditor,
    delete_is_backspace: bool,
) -> EditorStep {
    let edit = match input.wait_for_key() {
        Key::Escape => return EditorStep::Cancel,
        Key::Enter => return EditorStep::Start,
        Key::Left => EditKey::Left,
        Key::Right => EditKey::Right,
        // Firmware's plain keyboard input drops Ctrl, so Up and Down, free in
        // a one-line editor, do the word jumps.
        Key::Up | Key::WordLeft => EditKey::WordLeft,
        Key::Down | Key::WordRight => EditKey::WordRight,
        Key::Home => EditKey::Home,
        Key::End => EditKey::End,
        Key::Delete if delete_is_backspace => EditKey::Backspace,
        Key::Delete | Key::ForwardDelete => EditKey::Delete,
        Key::Char(c) => match char_command(c) {
            Some(CharCommand::Edit(edit)) => edit,
            Some(CharCommand::Start) => return EditorStep::Start,
            Some(CharCommand::Cancel) => return EditorStep::Cancel,
            None => return EditorStep::Editing,
        },
        Key::F1 | Key::F2 | Key::F12 | Key::Tab | Key::Other => return EditorStep::Editing,
    };
    editor.apply(edit);
    EditorStep::Editing
}

/// The firmware watchdog, which resets a machine that hangs. A person reading
/// the menu or answering a prompt isn't a hang, so it's off while LamBoot
/// waits for one and armed again before anything is loaded. Everything that
/// sets it after `efi_main` goes through here.
#[derive(Clone, Copy)]
pub(crate) struct Watchdog {
    /// The policy's `[watchdog] grace_seconds`; `None` when it's turned off
    period: Option<usize>,
}

impl Watchdog {
    pub(crate) fn new(enabled: bool, grace_seconds: u32) -> Self {
        Self {
            period: enabled.then_some(grace_seconds as usize),
        }
    }

    /// Start a full period, or take the watchdog off when the policy does.
    /// Best-effort, like the first arming in `efi_main`.
    pub(crate) fn arm(self) {
        let Some(seconds) = self.period else {
            self.off();
            return;
        };
        if let Err(e) = boot::set_watchdog_timer(seconds, 0x10000, None) {
            log::warn!("arming the watchdog for {seconds} s failed ({e:?}); continuing without it");
        }
    }

    #[expect(
        clippy::unused_self,
        reason = "every change to the watchdog goes through the one value"
    )]
    pub(crate) fn off(self) {
        let _ = boot::set_watchdog_timer(0, 0x10000, None);
    }
}

pub(crate) struct MenuSession<'a> {
    pub editor_rule: EditorRule,
    /// Secure Boot is on, or the policy requires it
    pub secure_boot: bool,
    /// `LoaderEntryDefault` as it stands
    pub stored_default: &'a mut Option<String>,
    /// The volume UKIs and the trust log are on
    pub esp: &'a mut Volume,
    /// The other volumes, in the order `BootEntry::source_volume_index` counts
    pub extras: &'a mut [Volume],
    pub trust_log: &'a mut TrustLog,
    /// False on firmware where an extra FAT write before the handoff hangs
    pub flush_trust_log: bool,
    pub watchdog: Watchdog,
    pub snapshots: &'a mut SnapshotShelf,
}

impl MenuSession<'_> {
    /// A key or a click: Someone is there, however long they take from now.
    pub(crate) fn operator_present(&self) {
        self.watchdog.off();
    }

    pub(crate) fn refusal(&self, entry: &BootEntry) -> Option<EditRefusal> {
        let broken =
            matches!(&entry.kind, EntryKind::Uki { conf: Some(c), .. } if c.broken.is_some());
        if entry.needs_addon || broken {
            return Some(EditRefusal::CannotStart);
        }
        let target = match entry.kind {
            _ if entry.icon == Icon::Tools => EditTarget::Other,
            EntryKind::LinuxLegacy { .. } => EditTarget::Linux,
            EntryKind::Uki { .. } => EditTarget::Uki,
            EntryKind::Chainload { .. } | EntryKind::Iso { .. } => EditTarget::Other,
        };
        self.editor_rule.refusal(self.secure_boot, target)
    }

    /// Open the editor on `entry`, or give the line that says why not.
    pub(crate) fn open_editor(&mut self, entry: &BootEntry) -> Result<LineEditor, &'static str> {
        if let Some(refusal) = self.refusal(entry) {
            return Err(refusal.line());
        }
        let line = self
            .command_line(entry)
            .ok_or("The entry's command line couldn't be read.")?;
        Ok(LineEditor::new(&line))
    }

    fn command_line(&mut self, entry: &BootEntry) -> Option<String> {
        match &entry.kind {
            EntryKind::LinuxLegacy { options, .. } => Some(options.clone()),
            EntryKind::Uki {
                path,
                profile,
                conf,
                ..
            } => {
                // As the stub will read it: A `.conf` entry names the profile,
                // may replace the image's line, and is on its own volume.
                if let Some(options) = conf.as_ref().and_then(|c| c.options.clone()) {
                    return Some(options);
                }
                let listed = profile.as_ref().map(|p| p.selector);
                let selector = conf.as_ref().map_or(listed, |c| c.selector);
                let volume = match entry.source_volume_index.checked_sub(1) {
                    Some(extra) => self.extras.get_mut(extra)?,
                    None => &mut *self.esp,
                };
                let image = volume.read_str(path).ok()?;
                Some(crate::uki::embedded_cmdline(&image, selector))
            }
            EntryKind::Chainload { .. } | EntryKind::Iso { .. } => None,
        }
    }

    /// The pick for `entry` with the line the editor holds. A line left as it
    /// was is a plain pick, so nothing records an edit that didn't happen.
    pub(crate) fn pick_edited(&mut self, entry: &BootEntry, editor: &LineEditor) -> MenuPick {
        let line = editor.line();
        // A UKI's stub takes an empty line as none at all and uses its own.
        let unchanged = self.command_line(entry).as_deref() == Some(line.as_str())
            || (matches!(entry.kind, EntryKind::Uki { .. }) && line.trim().is_empty());
        MenuPick {
            entry: entry.clone(),
            edited: (!unchanged).then_some(line),
            snapshot: None,
        }
    }

    /// Whether `LoaderEntryDefault` names this entry: by its published
    /// identifier, as `d` and `bootctl set-default` write it, with or without
    /// the suffix, or by LamBoot's own id.
    pub(crate) fn is_stored_default(&self, entry: &BootEntry) -> bool {
        self.stored_default.as_deref().is_some_and(|stored| {
            stored.eq_ignore_ascii_case(&entry.listed)
                || stored.eq_ignore_ascii_case(&without_suffix(&entry.listed))
                || stored.eq_ignore_ascii_case(&entry.id)
        })
    }

    /// Whether the menu has a "Snapshots" line.
    pub(crate) fn has_snapshots(&self) -> bool {
        self.snapshots.offered()
    }

    /// The submenu's rows and the notes under them, read on the first call.
    pub(crate) fn snapshot_rows(&mut self) -> (Vec<String>, Vec<String>) {
        let listing = self.snapshots.listing(self.extras, self.trust_log);
        let rows = listing.snapshots.iter().map(|s| s.row.clone()).collect();
        let notes = listing.notes.clone();
        if self.flush_trust_log {
            self.trust_log.flush(self.esp);
        }
        (rows, notes)
    }

    /// The pick for the `n`th row of the submenu.
    pub(crate) fn pick_snapshot(&self, n: usize) -> Option<MenuPick> {
        let snapshot = self.snapshots.snapshot(n)?;
        Some(MenuPick {
            entry: snapshot.entry.clone(),
            edited: None,
            snapshot: Some(SnapshotPick {
                subvolume: snapshot.subvolume.clone(),
                entry_text: snapshot.entry_text.clone(),
            }),
        })
    }

    /// Store `entry` in `LoaderEntryDefault`, or remove the variable when it
    /// already names `entry`. Returns the line the menu shows.
    pub(crate) fn toggle_default(&mut self, entry: &BootEntry) -> &'static str {
        if entry.icon == Icon::Tools {
            return "A tool can't be the default.";
        }
        if entry.needs_addon {
            return "This entry can't start, so it wasn't stored.";
        }
        let id = entry.listed.clone();
        let clear = self.is_stored_default(entry);
        let stored = if clear {
            runtime::delete_variable(cstr16!("LoaderEntryDefault"), bli::LOADER_VENDOR).is_ok()
        } else {
            write_default(&id)
        };
        if !stored {
            return "The firmware didn't store the default.";
        }
        *self.stored_default = (!clear).then(|| id.clone());
        // Each name is a literal in its own call: The trust event list that
        // lamboot-inspect reads is generated from those.
        let (event, line) = if clear {
            (
                TrustEvent::new("bli_default_cleared"),
                "Stored default removed. policy.toml decides again.",
            )
        } else {
            (
                TrustEvent::new("bli_default_set"),
                "Stored as the default for later starts. Press d again to undo.",
            )
        };
        self.trust_log
            .record(event.with_note(&format!("entry_id={id}")));
        if self.flush_trust_log {
            self.trust_log.flush(self.esp);
        }
        line
    }
}

fn write_default(id: &str) -> bool {
    let Ok(wide) = CString16::try_from(id) else {
        return false;
    };
    let data: Vec<u8> = wide
        .to_u16_slice_with_nul()
        .iter()
        .flat_map(|c| c.to_le_bytes())
        .collect();
    runtime::set_variable(
        cstr16!("LoaderEntryDefault"),
        bli::LOADER_VENDOR,
        VariableAttributes::NON_VOLATILE
            | VariableAttributes::BOOTSERVICE_ACCESS
            | VariableAttributes::RUNTIME_ACCESS,
        &data,
    )
    .is_ok()
}
