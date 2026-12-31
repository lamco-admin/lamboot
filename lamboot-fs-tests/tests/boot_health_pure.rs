//! Host tests for `lamboot-core/src/boot_health_pure.rs`: what a sequence of
//! boots does to the crash counter.

use lamboot_fs_tests::boot_health_pure::{counter_at_start, BootState};

#[derive(Clone, Copy)]
enum Boot {
    /// A Linux entry that never gets as far as marking itself good.
    Crash,
    Good,
    /// Another loader or Windows, which marks nothing.
    Handoff,
}

/// The counter each boot sees, then the state and counter left behind.
fn run(boots: &[Boot]) -> (Vec<u8>, BootState, u8) {
    let (mut state, mut counter, mut seen) = (BootState::Fresh, 0, Vec::new());
    for boot in boots {
        counter = counter_at_start(state, counter);
        seen.push(counter);
        state = match boot {
            Boot::Crash => BootState::Booting,
            Boot::Good => BootState::BootedOK,
            Boot::Handoff => BootState::Fresh,
        };
    }
    (seen, state, counter)
}

#[test]
fn handoffs_in_a_row_count_nothing() {
    let (seen, state, counter) = run(&[Boot::Handoff; 5]);
    assert_eq!(seen, [0; 5]);
    assert_eq!((state, counter), (BootState::Fresh, 0));
}

#[test]
fn handoffs_keep_the_crashes_around_them() {
    use Boot::{Crash, Handoff};
    let (seen, _, _) = run(&[Crash, Handoff, Handoff, Crash, Handoff, Crash, Handoff]);
    assert_eq!(seen, [0, 1, 1, 1, 2, 2, 3]);
}

#[test]
fn linux_boots_count_as_before() {
    use Boot::{Crash, Good};
    let (seen, _, _) = run(&[Crash, Crash, Crash, Good, Crash]);
    assert_eq!(seen, [0, 1, 2, 3, 0]);
}

#[test]
fn a_full_counter_stays_full() {
    assert_eq!(counter_at_start(BootState::Booting, u8::MAX), u8::MAX);
}
