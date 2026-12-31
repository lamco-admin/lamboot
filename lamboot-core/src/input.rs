//! Layer: 0 — Platform Introspection.

use core::time::Duration;

use uefi::{
    boot::{self, EventType, TimerTrigger, Tpl},
    proto::{console::pointer::AbsolutePointer, usb::io::UsbIo},
    system, Event, Handle,
};

use crate::terminal_keys_pure::{Push, Sequence, TerminalKey};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum InputEvent {
    KeyPress(Key),
    MouseMove { x: i32, y: i32 },
    MouseClick { x: i32, y: i32, button: MouseButton },
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Key {
    Up,
    Down,
    Left,
    Right,
    #[expect(
        dead_code,
        reason = "enter key is produced by Char('\\r') in UEFI SimpleTextInput"
    )]
    Enter,
    Escape,
    F1,
    F2,
    F12,
    Home,
    End,
    Delete,
    /// Delete as a serial terminal's own Delete key sends it. A plain
    /// [`Self::Delete`] there may be its Backspace key, which sends DEL.
    ForwardDelete,
    /// Ctrl or Alt with an arrow, as a serial terminal sends it
    WordLeft,
    WordRight,
    /// A special key the menus give no meaning to (Page Up, the other function
    /// keys). It is still a key press: the menu says any key
    /// stops the countdown, and these used to be dropped before a menu saw
    /// them.
    Other,
    Char(char),
    #[expect(dead_code, reason = "reserved for future shell input")]
    Tab,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum MouseButton {
    Left,
    #[expect(dead_code, reason = "reserved for context menu support")]
    Right,
    #[expect(dead_code, reason = "reserved for middle-click paste")]
    Middle,
}

/// How long after an Escape the rest of a terminal's escape sequence may take.
/// The firmware holds the Escape back until it has given up on the sequence, so
/// the characters are already waiting when it arrives; this covers a slow line.
const SEQUENCE_WAIT: Duration = Duration::from_millis(100);

impl From<TerminalKey> for Key {
    fn from(key: TerminalKey) -> Self {
        match key {
            TerminalKey::Up => Self::Up,
            TerminalKey::Down => Self::Down,
            TerminalKey::Left => Self::Left,
            TerminalKey::Right => Self::Right,
            TerminalKey::Home => Self::Home,
            TerminalKey::End => Self::End,
            TerminalKey::Delete => Self::ForwardDelete,
            TerminalKey::WordLeft => Self::WordLeft,
            TerminalKey::WordRight => Self::WordRight,
            TerminalKey::F1 => Self::F1,
            TerminalKey::F2 => Self::F2,
            TerminalKey::F12 => Self::F12,
            TerminalKey::Unknown => Self::Other,
        }
    }
}

/// QEMU USB tablet HID report format (6 bytes):
///   [0]     buttons (bit 0 = left, bit 1 = right, bit 2 = middle)
///   [1..3]  X absolute position (u16 LE, 0..0x7FFF)
///   [3..5]  Y absolute position (u16 LE, 0..0x7FFF)
///   [5]     Z wheel (i8, relative)
const TABLET_REPORT_SIZE: usize = 6;
const TABLET_MAX_COORD: i32 = 0x7FFF;

/// QEMU gives all its USB HID devices this vendor and product; the tablet is
/// the one whose interface isn't a boot keyboard or mouse.
const QEMU_USB_VENDOR: u16 = 0x0627;
const QEMU_USB_PRODUCT: u16 = 0x0001;
const USB_CLASS_HID: u8 = 0x03;
const USB_SUBCLASS_NONE: u8 = 0x00;
const USB_PROTOCOL_NONE: u8 = 0x00;
/// `EFI_OPEN_PROTOCOL_BY_DRIVER`: A driver manages the device.
const OPEN_BY_DRIVER: u32 = 0x10;

pub(crate) struct InputManager {
    mouse_x: i32,
    mouse_y: i32,
    mouse_button_down: bool,
    screen_width: i32,
    screen_height: i32,
    /// Handle to the USB tablet device (found during init, None if no tablet)
    tablet_handle: Option<Handle>,
    /// Interrupt IN endpoint address for the tablet
    tablet_endpoint: u8,
    /// All SimpleTextInput handles discovered at init. Firmware
    /// typically installs one per attached keyboard. The default
    /// ConIn handle (system::with_stdin) is one of these; on
    /// hardware where firmware-default ConIn is wired to the
    /// wrong device (observed on ASUS G10AJ), polling all handles
    /// catches the real keyboard.
    keyboard_handles: alloc::vec::Vec<Handle>,
    /// All SimplePointer handles discovered at init. Same rationale
    /// — an ASUS G10AJ shows 2 SimplePointer handles; the firmware default
    /// path via get_handle_for_protocol picks only the first.
    pointer_handles: alloc::vec::Vec<Handle>,
    /// AbsolutePointer (UEFI 2.4+) handles. Many USB HID drivers
    /// expose mice/touchscreens here instead of SimplePointer.
    /// Coordinates are absolute (mapped to screen on poll).
    absolute_pointer_handles: alloc::vec::Vec<Handle>,
    /// The timer `idle` sleeps on; `None` when the firmware wouldn't make one.
    idle_timer: Option<Event>,
    /// A key read while looking for the rest of an escape sequence
    held_key: Option<Key>,
}

impl InputManager {
    pub(crate) fn new(screen_width: usize, screen_height: usize) -> Self {
        use uefi::proto::console::{pointer::Pointer, text::Input};

        // ConnectController on every USB IO handle FIRST. UEFI defers
        // driver binding — without this, USB HID keyboards/mice may
        // have their controller handles enumerated but no actual driver
        // attached, so SimpleTextInput::read_key returns NOT_READY
        // forever. Connecting them BEFORE enumerating Input/Pointer
        // handles allows the HID driver to install those protocols.
        if let Ok(usb_handles) = boot::find_handles::<UsbIo>() {
            for handle in usb_handles {
                let _ = uefi::boot::connect_controller(handle, &[], None, true);
            }
        }

        // Re-enumerate AFTER connect — new SimpleTextInput / SimplePointer /
        // AbsolutePointer handles may have appeared as drivers attached.
        let keyboard_handles = boot::find_handles::<Input>().unwrap_or_default();
        let pointer_handles = boot::find_handles::<Pointer>().unwrap_or_default();
        let absolute_pointer_handles = boot::find_handles::<AbsolutePointer>().unwrap_or_default();
        // Recursive connect on each input handle too, in case the actual
        // device driver lives one layer below the protocol-holding handle.
        for &handle in keyboard_handles
            .iter()
            .chain(pointer_handles.iter())
            .chain(absolute_pointer_handles.iter())
        {
            let _ = uefi::boot::connect_controller(handle, &[], None, true);
        }

        // Reset each pointer device — many UEFI HID drivers refuse to
        // deliver state events until reset() has been called.
        use uefi::{
            boot::{OpenProtocolAttributes, OpenProtocolParams},
            proto::console::pointer::Pointer as PointerProto,
        };
        let image_h = boot::image_handle();
        for &handle in &pointer_handles {
            let params = OpenProtocolParams {
                handle,
                agent: image_h,
                controller: None,
            };
            if let Ok(mut p) = unsafe {
                boot::open_protocol::<PointerProto>(params, OpenProtocolAttributes::GetProtocol)
            } {
                let _ = p.reset(false);
            }
        }
        for &handle in &absolute_pointer_handles {
            let params = OpenProtocolParams {
                handle,
                agent: image_h,
                controller: None,
            };
            if let Ok(mut p) = unsafe {
                boot::open_protocol::<AbsolutePointer>(params, OpenProtocolAttributes::GetProtocol)
            } {
                let _ = p.reset(false);
            }
        }

        // After the connect pass, so a firmware driver that handles the tablet
        // has bound to it and the tablet is left to that driver.
        let (tablet_handle, tablet_endpoint) = find_usb_tablet();
        if tablet_handle.is_some() {
            log::info!("Input: QEMU USB tablet found (endpoint 0x{tablet_endpoint:02x})");
        }

        log::info!(
            "Input: {} SimpleTextInput, {} SimplePointer, {} AbsolutePointer handle(s) (post-connect, reset)",
            keyboard_handles.len(),
            pointer_handles.len(),
            absolute_pointer_handles.len(),
        );

        Self {
            mouse_x: (screen_width / 2) as i32,
            mouse_y: (screen_height / 2) as i32,
            mouse_button_down: false,
            screen_width: screen_width as i32,
            screen_height: screen_height as i32,
            tablet_handle,
            tablet_endpoint,
            keyboard_handles,
            pointer_handles,
            absolute_pointer_handles,
            idle_timer: create_timer(),
            held_key: None,
        }
    }

    /// Sleep until a key arrives or `limit` passes.
    ///
    /// `boot::stall` busy-waits (OVMF spins reading the ACPI PM timer), so a
    /// menu that polled with it kept a CPU core at 100% for as long as it was
    /// up, and a held menu can be up for days. `wait_for_event` lets the
    /// firmware halt the CPU until its next timer tick. Only ConIn's key event
    /// is waited on: it belongs to the console splitter, which lasts as long as
    /// boot services do, while a USB device's own events close when it's
    /// unplugged. Pointers and the other keyboards are read by `poll` after
    /// every wake, as before.
    pub(crate) fn idle(&self, limit: Duration) {
        let Some(timer) = &self.idle_timer else {
            boot::stall(limit);
            return;
        };
        let key = system::with_stdin(|stdin| stdin.wait_for_key_event().ok());
        let slept = boot::set_timer(timer, TimerTrigger::Relative(limit)).is_ok() && {
            // SAFETY: The copy is used only for this wait; `timer` stays open
            // until Drop.
            let timer = unsafe { timer.unsafe_clone() };
            match key {
                Some(key) => boot::wait_for_event(&[timer, key]).is_ok(),
                None => boot::wait_for_event(&[timer]).is_ok(),
            }
        };
        if !slept {
            boot::stall(limit);
        }
    }

    /// Poll for input: USB tablet first (QEMU/VNC), then standard UEFI
    /// pointer protocols on every discovered handle (physical hardware,
    /// multi-mouse desktops), then keyboard via both ConIn and every
    /// enumerated SimpleTextInput handle.
    pub(crate) fn poll(&mut self) -> InputEvent {
        if let Some(event) = self.poll_usb_tablet() {
            return event;
        }
        if let Some(event) = self.poll_standard_pointer() {
            return event;
        }
        if let Some(event) = self.poll_absolute_pointer() {
            return event;
        }
        self.poll_keyboard()
    }

    /// Poll AbsolutePointer handles (UEFI 2.4+). Many USB HID mice
    /// expose themselves here instead of SimplePointer. Coordinates
    /// are absolute in the device's own range — we scale to screen.
    fn poll_absolute_pointer(&mut self) -> Option<InputEvent> {
        use uefi::boot::{OpenProtocolAttributes, OpenProtocolParams};
        let image = boot::image_handle();
        let handles: alloc::vec::Vec<Handle> = self.absolute_pointer_handles.clone();
        for handle in handles {
            let params = OpenProtocolParams {
                handle,
                agent: image,
                controller: None,
            };
            let Ok(mut p) = (unsafe {
                boot::open_protocol::<AbsolutePointer>(params, OpenProtocolAttributes::GetProtocol)
            }) else {
                continue;
            };
            let Ok(Some(state)) = p.read_state() else {
                continue;
            };
            let mode = *p.mode();
            // Scale device coordinates to screen pixels.
            let range_x = mode
                .absolute_max_x
                .saturating_sub(mode.absolute_min_x)
                .max(1);
            let range_y = mode
                .absolute_max_y
                .saturating_sub(mode.absolute_min_y)
                .max(1);
            let rel_x = state.current_x.saturating_sub(mode.absolute_min_x);
            let rel_y = state.current_y.saturating_sub(mode.absolute_min_y);
            let new_x = (rel_x as u128 * self.screen_width as u128 / range_x as u128) as i32;
            let new_y = (rel_y as u128 * self.screen_height as u128 / range_y as u128) as i32;
            self.mouse_x = new_x.max(0).min(self.screen_width - 1);
            self.mouse_y = new_y.max(0).min(self.screen_height - 1);
            let pressed = state.active_buttons & 1 != 0;
            if pressed && !self.mouse_button_down {
                self.mouse_button_down = true;
                return Some(InputEvent::MouseClick {
                    x: self.mouse_x,
                    y: self.mouse_y,
                    button: MouseButton::Left,
                });
            } else if !pressed && self.mouse_button_down {
                self.mouse_button_down = false;
            }
            return Some(InputEvent::MouseMove {
                x: self.mouse_x,
                y: self.mouse_y,
            });
        }
        None
    }

    /// One key press, a terminal key's whole escape sequence counting as one.
    fn poll_keyboard(&mut self) -> InputEvent {
        let key = match self.held_key.take() {
            Some(key) => key,
            None => match self.read_keyboard() {
                InputEvent::KeyPress(key) => key,
                other => return other,
            },
        };
        InputEvent::KeyPress(match key {
            Key::Escape => self.read_sequence(),
            key => key,
        })
    }

    /// What an Escape that has just arrived stands for.
    fn read_sequence(&mut self) -> Key {
        let next = self.key_within(SEQUENCE_WAIT);
        let started = match next {
            Some(Key::Char(c)) => Sequence::start(c),
            _ => None,
        };
        let Some(mut sequence) = started else {
            self.held_key = next;
            return Key::Escape;
        };
        loop {
            match self.key_within(SEQUENCE_WAIT) {
                Some(Key::Char(c)) => match sequence.push(c) {
                    Push::More => {}
                    Push::Done(key) => return key.into(),
                    Push::NotPart => {
                        self.held_key = Some(Key::Char(c));
                        break;
                    }
                },
                other => {
                    self.held_key = other;
                    break;
                }
            }
        }
        sequence.key().into()
    }

    /// The next key the firmware has, if one comes within `limit`.
    fn key_within(&self, limit: Duration) -> Option<Key> {
        const STEP: Duration = Duration::from_millis(10);
        let mut waited = Duration::ZERO;
        loop {
            if let InputEvent::KeyPress(key) = self.read_keyboard() {
                return Some(key);
            }
            if waited >= limit {
                return None;
            }
            self.idle(STEP);
            waited += STEP;
        }
    }

    fn read_keyboard(&self) -> InputEvent {
        // ConIn first — works on QEMU/OVMF and most embedded firmware.
        let stdin_result = system::with_stdin(|stdin| stdin.read_key().ok().flatten());
        if let Some(ev) = stdin_result.and_then(uefi_key_to_event) {
            return ev;
        }
        // Multi-handle keyboard probe via NON-DISTURBING access (GetProtocol).
        // open_protocol_exclusive on firmware with BY_DRIVER opens cascades a
        // driver disconnect — same root cause as the BlockIO bug we hit during
        // LVM probe. GetProtocol just hands us the protocol pointer without
        // claiming or kicking off existing agents.
        //
        // On an ASUS G10AJ, firmware-default ConIn is not wired to the
        // actual USB keyboard. The real key events arrive on one of the
        // other enumerated SimpleTextInput handles, hence the iteration.
        use uefi::{
            boot::{OpenProtocolAttributes, OpenProtocolParams},
            proto::console::text::Input,
        };
        let image = boot::image_handle();
        for &handle in &self.keyboard_handles {
            let params = OpenProtocolParams {
                handle,
                agent: image,
                controller: None,
            };
            let Ok(mut input) = (unsafe {
                boot::open_protocol::<Input>(params, OpenProtocolAttributes::GetProtocol)
            }) else {
                continue;
            };
            if let Ok(Some(key)) = input.read_key() {
                if let Some(ev) = uefi_key_to_event(key) {
                    return ev;
                }
            }
        }
        InputEvent::None
    }

    /// Poll the USB HID tablet for position and button state.
    /// Uses synchronous interrupt transfer with a 1ms timeout (non-blocking).
    fn poll_usb_tablet(&mut self) -> Option<InputEvent> {
        use uefi::boot::{OpenProtocolAttributes, OpenProtocolParams};
        let handle = self.tablet_handle?;
        let params = OpenProtocolParams {
            handle,
            agent: boot::image_handle(),
            controller: None,
        };
        // SAFETY: No driver had the tablet when it was found, so no one else
        // transfers on its endpoint, and the open closes before this returns.
        // An exclusive open would stop any driver that has bound since.
        let mut usb_io =
            unsafe { boot::open_protocol::<UsbIo>(params, OpenProtocolAttributes::GetProtocol) }
                .ok()?;

        let mut report = [0u8; TABLET_REPORT_SIZE];
        let result = usb_io.sync_interrupt_receive(self.tablet_endpoint, &mut report, 1);

        match result {
            Ok(len) if len >= TABLET_REPORT_SIZE => {}
            _ => return None, // No data or timeout — no new input
        }

        // Parse QEMU tablet HID report
        let buttons = report[0];
        let raw_x = u16::from_le_bytes([report[1], report[2]]) as i32;
        let raw_y = u16::from_le_bytes([report[3], report[4]]) as i32;

        // Scale absolute coordinates to screen pixels
        let new_x = raw_x * self.screen_width / TABLET_MAX_COORD;
        let new_y = raw_y * self.screen_height / TABLET_MAX_COORD;

        self.mouse_x = new_x.max(0).min(self.screen_width - 1);
        self.mouse_y = new_y.max(0).min(self.screen_height - 1);

        // Button state tracking
        let left_pressed = buttons & 1 != 0;
        if left_pressed && !self.mouse_button_down {
            self.mouse_button_down = true;
            return Some(InputEvent::MouseClick {
                x: self.mouse_x,
                y: self.mouse_y,
                button: MouseButton::Left,
            });
        } else if !left_pressed && self.mouse_button_down {
            self.mouse_button_down = false;
        }

        Some(InputEvent::MouseMove {
            x: self.mouse_x,
            y: self.mouse_y,
        })
    }

    /// Poll every enumerated SimplePointer handle non-disturbingly
    /// (GetProtocol mode — does not cascade-disconnect existing
    /// BY_DRIVER opens on the handle, unlike open_protocol_exclusive).
    fn poll_standard_pointer(&mut self) -> Option<InputEvent> {
        use uefi::{
            boot::{OpenProtocolAttributes, OpenProtocolParams},
            proto::console::pointer::Pointer,
        };
        let image = boot::image_handle();
        // Copy out to break the borrow against &self.pointer_handles since
        // process_pointer_state needs &mut self.
        let handles: alloc::vec::Vec<Handle> = self.pointer_handles.clone();
        for handle in handles {
            let params = OpenProtocolParams {
                handle,
                agent: image,
                controller: None,
            };
            let Ok(mut mouse) = (unsafe {
                boot::open_protocol::<Pointer>(params, OpenProtocolAttributes::GetProtocol)
            }) else {
                continue;
            };
            let Ok(Some(state)) = mouse.read_state() else {
                continue;
            };
            if let Some(ev) = self.process_pointer_state(&state) {
                return Some(ev);
            }
        }
        None
    }

    fn process_pointer_state(
        &mut self,
        state: &uefi::proto::console::pointer::PointerState,
    ) -> Option<InputEvent> {
        let dx = state.relative_movement_x;
        let dy = state.relative_movement_y;
        self.mouse_x += dx;
        self.mouse_y += dy;
        self.mouse_x = self.mouse_x.max(0).min(self.screen_width - 1);
        self.mouse_y = self.mouse_y.max(0).min(self.screen_height - 1);

        // uefi 0.41 exposes the firmware's BOOLEAN as-is: any value but 0 or 1
        // was undefined behaviour as a Rust bool.
        let left = bool::from(state.left_button);
        if left && !self.mouse_button_down {
            self.mouse_button_down = true;
            return Some(InputEvent::MouseClick {
                x: self.mouse_x,
                y: self.mouse_y,
                button: MouseButton::Left,
            });
        } else if !left && self.mouse_button_down {
            self.mouse_button_down = false;
        }

        if dx != 0 || dy != 0 {
            return Some(InputEvent::MouseMove {
                x: self.mouse_x,
                y: self.mouse_y,
            });
        }

        None
    }

    #[expect(dead_code, reason = "public API for GUI hit-testing")]
    pub(crate) fn mouse_pos(&self) -> (i32, i32) {
        (self.mouse_x, self.mouse_y)
    }

    pub(crate) fn wait_for_key(&mut self) -> Key {
        loop {
            if let InputEvent::KeyPress(key) = self.poll() {
                return key;
            }
            self.idle(Duration::from_millis(10));
        }
    }
}

impl Drop for InputManager {
    fn drop(&mut self) {
        if let Some(timer) = self.idle_timer.take() {
            let _ = boot::close_event(timer);
        }
    }
}

/// A menu's auto-boot countdown, kept by firmware timers.
///
/// The menus used to count loop passes as 16 or 100 ms each, which ran the
/// countdown slow by however long polling and redraws took, and stopped it
/// while the mouse moved. Without firmware timers it counts the waits the menu
/// reports, as before.
pub(crate) struct Countdown {
    timeout_ms: u32,
    /// One-shot timer at the timeout.
    deadline: Option<Event>,
    /// Fires every second, for the seconds shown.
    second: Option<Event>,
    seconds_elapsed: u32,
    expired: bool,
    idled_ms: u32,
}

impl Countdown {
    /// A countdown of `timeout_ms`; 0 never expires.
    pub(crate) fn start(timeout_ms: u32) -> Self {
        let mut countdown = Self {
            timeout_ms,
            deadline: None,
            second: None,
            seconds_elapsed: 0,
            expired: false,
            idled_ms: 0,
        };
        if timeout_ms == 0 {
            return countdown;
        }
        let deadline = armed_timer(TimerTrigger::Relative(Duration::from_millis(
            timeout_ms.into(),
        )));
        let second = armed_timer(TimerTrigger::Periodic(Duration::from_secs(1)));
        // Both or neither: a deadline with no ticks would show the full timeout
        // until it boots.
        match (deadline, second) {
            (Some(deadline), Some(second)) => {
                countdown.deadline = Some(deadline);
                countdown.second = Some(second);
            }
            (deadline, second) => {
                for timer in deadline.into_iter().chain(second) {
                    let _ = boot::close_event(timer);
                }
            }
        }
        countdown
    }

    pub(crate) fn expired(&mut self) -> bool {
        if self.timeout_ms == 0 || self.expired {
            return self.expired;
        }
        // check_event resets the event it reports, so the answer is kept.
        self.expired = match &self.deadline {
            Some(deadline) => boot::check_event(deadline).unwrap_or(false),
            None => self.idled_ms >= self.timeout_ms,
        };
        self.expired
    }

    /// Whole seconds left, as the menus show them.
    pub(crate) fn remaining_secs(&mut self) -> u32 {
        let elapsed_ms = match &self.second {
            Some(second) => {
                if boot::check_event(second).unwrap_or(false) {
                    self.seconds_elapsed += 1;
                }
                self.seconds_elapsed.saturating_mul(1000)
            }
            None => self.idled_ms,
        };
        self.timeout_ms.saturating_sub(elapsed_ms) / 1000
    }

    /// Count a wait the menu made, which is the clock when there are no timers.
    pub(crate) fn note_idle(&mut self, waited: Duration) {
        if self.deadline.is_none() {
            let ms = u32::try_from(waited.as_millis()).unwrap_or(u32::MAX);
            self.idled_ms = self.idled_ms.saturating_add(ms);
        }
    }
}

impl Drop for Countdown {
    fn drop(&mut self) {
        for timer in self.deadline.take().into_iter().chain(self.second.take()) {
            let _ = boot::close_event(timer);
        }
    }
}

/// A timer event to wait on, or `None` when the firmware won't create one.
fn create_timer() -> Option<Event> {
    // SAFETY: No notify function, so nothing runs at the notify TPL and there's
    // no context pointer to keep alive.
    unsafe { boot::create_event(EventType::TIMER, Tpl::APPLICATION, None, None) }.ok()
}

/// A timer event already set to `trigger`, closed again if setting it fails.
fn armed_timer(trigger: TimerTrigger) -> Option<Event> {
    let timer = create_timer()?;
    if boot::set_timer(&timer, trigger).is_ok() {
        Some(timer)
    } else {
        let _ = boot::close_event(timer);
        None
    }
}

/// Find QEMU's USB tablet among the UsbIo handles.
/// Returns (handle, interrupt_endpoint) or (None, 0) if not found.
///
/// OVMF has no driver for it, so its pointer protocols never report, and
/// LamBoot reads its reports itself. They're parsed in QEMU's own format, so
/// only QEMU's tablet is taken, and only while no firmware driver has it. Any
/// other HID device is left to the firmware, whose pointer protocols LamBoot
/// polls.
fn find_usb_tablet() -> (Option<Handle>, u8) {
    use uefi::boot::{OpenProtocolAttributes, OpenProtocolParams};
    let Ok(handles) = boot::find_handles::<UsbIo>() else {
        return (None, 0);
    };

    for handle in handles {
        let params = OpenProtocolParams {
            handle,
            agent: boot::image_handle(),
            controller: None,
        };
        // SAFETY: Only the descriptors UsbIo caches are read, and the open
        // closes at the end of the iteration. An exclusive open here would
        // stop the driver of every USB device it looked at.
        let Ok(mut usb_io) =
            (unsafe { boot::open_protocol::<UsbIo>(params, OpenProtocolAttributes::GetProtocol) })
        else {
            continue;
        };

        let (Ok(device), Ok(iface)) = (usb_io.device_descriptor(), usb_io.interface_descriptor())
        else {
            continue;
        };
        let is_qemu_tablet = { device.id_vendor } == QEMU_USB_VENDOR
            && { device.id_product } == QEMU_USB_PRODUCT
            && iface.interface_class == USB_CLASS_HID
            && iface.interface_subclass == USB_SUBCLASS_NONE
            && iface.interface_protocol == USB_PROTOCOL_NONE;
        if !is_qemu_tablet || usb_driver_bound(handle) {
            continue;
        }

        // Find interrupt IN endpoint
        for ep_idx in 0..iface.num_endpoints {
            let Ok(ep) = usb_io.endpoint_descriptor(ep_idx) else {
                continue;
            };

            // Interrupt endpoint (type bits [1:0] = 0x03) with IN direction (bit 7)
            let is_interrupt = (ep.attributes & 0x03) == 0x03;
            let is_in = (ep.endpoint_address & 0x80) != 0;

            if is_interrupt && is_in {
                let endpoint = ep.endpoint_address & 0x0F; // strip direction bit
                log::info!(
                    "USB tablet: {:04x}:{:04x} ep=0x{:02x} maxpkt={}",
                    { device.id_vendor },
                    { device.id_product },
                    ep.endpoint_address,
                    { ep.max_packet_size },
                );
                return (Some(handle), endpoint);
            }
        }
    }

    (None, 0)
}

/// Whether a driver has `handle`'s UsbIo open, as a firmware HID driver would.
/// `true` when the firmware can't say, so the device is left alone.
fn usb_driver_bound(handle: Handle) -> bool {
    use uefi::Identify;
    use uefi_raw::table::boot::OpenProtocolInformationEntry;

    let Some(systab) = uefi::table::system_table_raw() else {
        return true;
    };
    // SAFETY: The system table is valid while boot services run.
    let bs = unsafe { (*systab.as_ptr()).boot_services };
    if bs.is_null() {
        return true;
    }
    let mut entries: *mut OpenProtocolInformationEntry = core::ptr::null_mut();
    let mut count = 0usize;
    // SAFETY: OpenProtocolInformation as the spec defines it: the firmware
    // fills `entries` with a pool buffer of `count` entries.
    let status = unsafe {
        ((*bs).open_protocol_information)(
            handle.as_ptr().cast(),
            &UsbIo::GUID,
            &raw mut entries,
            &raw mut count,
        )
    };
    if !status.is_success() {
        return true;
    }
    let Some(buffer) = core::ptr::NonNull::new(entries) else {
        return count != 0;
    };
    // SAFETY: On success the firmware wrote `count` entries at `entries`.
    let bound = unsafe { core::slice::from_raw_parts(entries, count) }
        .iter()
        .any(|entry| entry.attributes & OPEN_BY_DRIVER != 0);
    // SAFETY: The firmware allocated the buffer from pool for this call.
    let _ = unsafe { boot::free_pool(buffer.cast()) };
    bound
}

/// Translate a UEFI SimpleTextInput key into our InputEvent. Returns
/// `None` only for the null scan code, which is no key at all.
fn uefi_key_to_event(key: uefi::proto::console::text::Key) -> Option<InputEvent> {
    use uefi::proto::console::text::{Key as UefiKey, ScanCode};
    match key {
        UefiKey::Printable(c) => {
            let ch: char = c.into();
            Some(InputEvent::KeyPress(Key::Char(ch)))
        }
        UefiKey::Special(scan_code) => match scan_code {
            ScanCode::UP => Some(InputEvent::KeyPress(Key::Up)),
            ScanCode::DOWN => Some(InputEvent::KeyPress(Key::Down)),
            ScanCode::LEFT => Some(InputEvent::KeyPress(Key::Left)),
            ScanCode::RIGHT => Some(InputEvent::KeyPress(Key::Right)),
            ScanCode::HOME => Some(InputEvent::KeyPress(Key::Home)),
            ScanCode::END => Some(InputEvent::KeyPress(Key::End)),
            ScanCode::DELETE => Some(InputEvent::KeyPress(Key::Delete)),
            ScanCode::ESCAPE => Some(InputEvent::KeyPress(Key::Escape)),
            ScanCode::FUNCTION_1 => Some(InputEvent::KeyPress(Key::F1)),
            ScanCode::FUNCTION_2 => Some(InputEvent::KeyPress(Key::F2)),
            ScanCode::FUNCTION_12 => Some(InputEvent::KeyPress(Key::F12)),
            ScanCode::NULL => None,
            _ => Some(InputEvent::KeyPress(Key::Other)),
        },
    }
}
