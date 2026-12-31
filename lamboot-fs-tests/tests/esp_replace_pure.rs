//! Power cuts during a replace of a file on the ESP, against a file system model
//! that stops after every single step.
//!
//! In the model, data isn't durable until it's flushed: a cut before the flush
//! leaves half of it. Creating, deleting and renaming are one step each.

extern crate alloc;

#[path = "../../lamboot-core/src/esp_replace_pure.rs"]
mod esp_replace_pure;

use std::collections::BTreeMap;

use esp_replace_pure::{recover_replace, replace_file, ReplaceOps};

const PATH: &str = "/EFI/LamBoot/reports/boot.json";
const OLD: &[u8] = b"the old content, all of it";
const NEW: &[u8] = b"the new content, which is longer than the old one";

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
enum Fault {
    PowerCut,
    NoSpace,
    ReadOnly,
    CantRename,
}

#[derive(Default, Clone)]
struct Model {
    files: BTreeMap<String, Vec<u8>>,
    /// Steps that still succeed before the power goes.
    fuel: usize,
    full: bool,
    read_only: bool,
    /// U-Boot before 2025.07 refuses every rename.
    cant_rename: bool,
    steps: usize,
}

impl Model {
    fn with_old() -> Self {
        let mut model = Self {
            fuel: usize::MAX,
            ..Self::default()
        };
        model.files.insert(PATH.into(), OLD.to_vec());
        model
    }

    fn step(&mut self) -> Result<(), Fault> {
        if self.read_only {
            return Err(Fault::ReadOnly);
        }
        if self.fuel == 0 {
            return Err(Fault::PowerCut);
        }
        self.fuel -= 1;
        self.steps += 1;
        Ok(())
    }

    fn reboot(&mut self) {
        self.fuel = usize::MAX;
    }
}

impl ReplaceOps for Model {
    type Error = Fault;

    fn exists(&mut self, path: &str) -> bool {
        self.files.contains_key(path)
    }

    fn write_new(&mut self, path: &str, data: &[u8]) -> Result<(), Fault> {
        assert!(!self.files.contains_key(path), "write_new over {path}");
        self.step()?;
        self.files.insert(path.into(), Vec::new());
        if self.full {
            self.files
                .insert(path.into(), data[..data.len() / 3].to_vec());
            return Err(Fault::NoSpace);
        }
        // Written but not flushed: a cut now leaves half.
        self.files
            .insert(path.into(), data[..data.len() / 2].to_vec());
        self.step()?;
        self.step()?;
        self.files.insert(path.into(), data.to_vec());
        Ok(())
    }

    fn delete(&mut self, path: &str) -> Result<(), Fault> {
        self.step()?;
        self.files.remove(path).expect("delete of a missing file");
        Ok(())
    }

    fn rename(&mut self, from: &str, to: &str) -> Result<(), Fault> {
        if self.cant_rename {
            return Err(Fault::CantRename);
        }
        self.step()?;
        assert!(!self.files.contains_key(to), "rename over {to}");
        let data = self.files.remove(from).expect("rename of a missing file");
        self.files.insert(to.into(), data);
        Ok(())
    }
}

/// What the next boot can read: the file, or what recovery makes of a leftover.
fn after_reboot(model: &Model) -> Option<Vec<u8>> {
    let mut model = model.clone();
    model.reboot();
    recover_replace(&mut model, PATH).unwrap();
    model.files.get(PATH).cloned()
}

fn whole(content: Option<&Vec<u8>>) -> bool {
    matches!(content, Some(c) if c == OLD || c == NEW)
}

/// The number of cuts that leave neither the old nor the new content.
fn broken_cuts(mut replace: impl FnMut(&mut Model) -> Result<(), Fault>) -> (usize, usize) {
    let mut broken = 0;
    for fuel in 0.. {
        let mut model = Model::with_old();
        model.fuel = fuel;
        let done = replace(&mut model).is_ok();
        if !whole(after_reboot(&model).as_ref()) {
            broken += 1;
        }
        if done {
            return (broken, fuel);
        }
    }
    unreachable!()
}

#[test]
fn a_cut_at_any_step_leaves_a_whole_version() {
    let (broken, steps) = broken_cuts(|m| replace_file(m, PATH, NEW));
    assert_eq!(broken, 0);
    assert!(steps >= 6, "only {steps} steps were cut");
}

/// The write LamBoot used to make: delete, create, write, no flush. This is what
/// the test above has to be able to catch.
#[test]
fn delete_then_write_loses_the_file() {
    let (broken, _) = broken_cuts(|m| {
        m.delete(PATH)?;
        m.write_new(PATH, NEW)
    });
    assert!(broken >= 3, "{broken}");
}

#[test]
fn a_second_cut_during_the_next_replace_keeps_a_whole_version() {
    for first in 0..10 {
        for second in 0..12 {
            let mut model = Model::with_old();
            model.fuel = first;
            let _ = replace_file(&mut model, PATH, NEW);
            model.fuel = second;
            let _ = replace_file(&mut model, PATH, NEW);
            assert!(
                whole(after_reboot(&model).as_ref()),
                "cuts after {first} and {second} steps"
            );
        }
    }
}

#[test]
fn leftovers_are_gone_after_a_replace_that_finishes() {
    for first in 0..10 {
        let mut model = Model::with_old();
        model.fuel = first;
        let _ = replace_file(&mut model, PATH, NEW);
        model.reboot();
        replace_file(&mut model, PATH, NEW).unwrap();
        assert_eq!(
            model.files.keys().collect::<Vec<_>>(),
            [PATH],
            "cut {first}"
        );
        assert_eq!(model.files[PATH], NEW);
    }
}

#[test]
fn a_first_write_cut_short_is_never_taken_for_a_file() {
    for fuel in 0..6 {
        let mut model = Model {
            fuel,
            ..Model::default()
        };
        let _ = replace_file(&mut model, PATH, NEW);
        let left = after_reboot(&model);
        assert!(left.is_none() || left.as_deref() == Some(NEW), "cut {fuel}");
    }
}

#[test]
fn a_full_volume_keeps_the_old_content_and_no_partial_file() {
    let mut model = Model::with_old();
    model.full = true;
    assert_eq!(replace_file(&mut model, PATH, NEW), Err(Fault::NoSpace));
    assert_eq!(model.files.keys().collect::<Vec<_>>(), [PATH]);
    assert_eq!(model.files[PATH], OLD);
}

#[test]
fn a_read_only_volume_changes_nothing() {
    let mut model = Model::with_old();
    model.read_only = true;
    assert_eq!(replace_file(&mut model, PATH, NEW), Err(Fault::ReadOnly));
    assert_eq!(model.files[PATH], OLD);
}

#[test]
fn firmware_that_cant_rename_still_gets_the_new_content() {
    for old in [true, false] {
        let mut model = Model::with_old();
        model.cant_rename = true;
        if !old {
            model.files.clear();
        }
        for data in [NEW, OLD, NEW] {
            replace_file(&mut model, PATH, data).unwrap();
            assert_eq!(model.files.keys().collect::<Vec<_>>(), [PATH]);
            assert_eq!(model.files[PATH], data);
        }
    }
}

#[test]
fn without_renames_a_full_or_read_only_volume_keeps_the_old_content() {
    for (full, read_only) in [(true, false), (false, true)] {
        let mut model = Model::with_old();
        model.cant_rename = true;
        model.full = full;
        model.read_only = read_only;
        replace_file(&mut model, PATH, NEW).unwrap_err();
        assert_eq!(model.files.keys().collect::<Vec<_>>(), [PATH]);
        assert_eq!(model.files[PATH], OLD);
    }
}

#[test]
fn a_cut_without_renames_never_stops_the_next_replace() {
    for fuel in 0..10 {
        let mut model = Model::with_old();
        model.cant_rename = true;
        model.fuel = fuel;
        let _ = replace_file(&mut model, PATH, NEW);
        model.reboot();
        replace_file(&mut model, PATH, NEW).unwrap();
        assert_eq!(model.files.keys().collect::<Vec<_>>(), [PATH], "cut {fuel}");
        assert_eq!(model.files[PATH], NEW);
    }
}
