//! Layer: 4 (pure) — the boot policy: its fields and defaults, the
//! `policy.toml` parser, the compiled-in floor and path matching.
//!
//! No firmware access, so the host test crate includes this file verbatim.
//! Reading the file from the ESP and choosing the default entry stay in
//! `policy.rs`.

#![allow(
    unreachable_pub,
    reason = "host tests need pub; lamboot-core treats items as crate-internal"
)]

use alloc::{string::String, vec::Vec};

// Defaults aligned with examples/policy.toml so a fresh install (or a
// delete-policy-and-reboot) matches documented behavior.
const DEFAULT_TIMEOUT_MS: u32 = 5000;
const DEFAULT_CRASH_THRESHOLD: u8 = 3;

// Compiled-in ceilings for security-critical fields. ESP-loaded policies
// more permissive than these get clamped at load time. Attacker with
// offline ESP write access cannot weaken LamBoot below this floor.
const MAX_CRASH_THRESHOLD: u8 = 10;
const MAX_WATCHDOG_GRACE_SECONDS: u32 = 300;
// The watchdog covers reading kernels and initrds through firmware block I/O,
// which takes tens of seconds on slow media. A shorter period resets a machine
// that's only slow, on every boot. Until 0.17 the key had no effect and the
// example policy shipped 15, so files in the field carry values far below
// this; they're raised, and the raise is reported like any other clamp.
const MIN_WATCHDOG_GRACE_SECONDS: u32 = 120;
const DEFAULT_WATCHDOG_GRACE_SECONDS: u32 = 300;
// Build-time hardening knobs. Flip these to `true` in a downstream
// hardened build to force the corresponding runtime posture regardless
// of what ESP policy.toml says. Default distribution leaves them off so
// SB-off and measured-boot-off remain valid operator choices.
const FLOOR_REQUIRE_SECURE_BOOT: bool = false;
const FLOOR_REQUIRE_MEASURED_BOOT: bool = false;

#[derive(Debug, Clone)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "policy configuration is inherently boolean flags"
)]
pub struct Policy {
    pub version: u32,
    pub default_timeout_ms: u32,
    pub default_entry: Option<String>,
    /// Bug 22 / v0.10 — operator-set glob pattern. When set, the
    /// default-entry selector picks the highest-version entry whose
    /// `id` matches `default_pattern` instead of the first entry by
    /// sort order. Mirrors sd-boot's documented escape hatch (keszybz,
    /// systemd#23669) for distros that emit `sort-key` inconsistently
    /// across kernel-install package versions. Pattern matching is
    /// glob-style (`*` wildcard); see `path_matches_pattern`. Wins
    /// over `default_entry` when both are set and `default_pattern`
    /// has at least one match.
    pub default_pattern: Option<String>,
    /// The `default` line of `loader.conf`, not a key of `policy.toml`. Below
    /// every choice made in LamBoot.
    pub loader_conf_default: Option<String>,
    /// Bug 22 / v0.10 — when true, `bls_sort_compare` ignores the
    /// `sort-key` field entirely (skipping both the presence test and
    /// the value comparison) and falls through to version + filename
    /// ordering. Mirrors Fedora bootupd's design choice. Fixes BOTH
    /// the menu-display order AND the default-entry cursor for the
    /// cohort-split failure mode.
    /// Spec deviation when on; default false preserves the
    /// spec-faithful sort.
    pub bls_ignore_sort_key: bool,
    pub secure_boot_required: bool,
    pub measured_boot: bool,
    pub fallback_order: Vec<String>,
    pub allowlist: Vec<String>,
    pub denylist: Vec<String>,
    pub watchdog_enabled: bool,
    /// The firmware watchdog's period in seconds, between 120 and 300.
    pub watchdog_grace_seconds: u32,
    pub crash_threshold: u8,
    pub modules_enabled: bool,
    /// SDS-6: legacy UEFI filesystem driver load policy. Default Auto.
    /// Consumed by `drivers::load_drivers` to gate per-driver loading.
    pub drivers_legacy: DriversLegacyMode,
    /// SDS-3: native PE loader policy. Default Auto.
    /// Consumed by `boot.rs` to gate native-vs-firmware load path.
    pub loader_native_pe: LoaderNativePeMode,
    /// How Windows Boot Manager is started. Default Auto.
    pub windows_start: WindowsStart,
    /// Whether other disks' ESPs are searched for boot loaders.
    pub other_disks: bool,
    /// v0.11.0: gates the `diag::append` breadcrumbs throughout the boot
    /// path. Default false (no breadcrumbs written). Set
    /// `[diagnostics] verbose = true` in policy.toml to capture a full
    /// audit-log trace of the boot for troubleshooting.
    pub diagnostics_verbose: bool,
    /// Boot-from-ISO discovery gate (SPEC-BOOT-FROM-ISO §5). Default **false** —
    /// LamBoot does not scan volumes for `*.iso` boot candidates unless the
    /// operator opts in with `[boot-from-iso] enabled = true` in policy.toml.
    pub iso_enabled: bool,
    /// Optical-drive boot-from-ISO gate (SPEC-BOOT-FROM-ISO scenario d). Default
    /// **false** — LamBoot does not enumerate `BlockIO` handles for inserted
    /// CD/DVD/BD discs unless the operator opts in with
    /// `[boot-from-iso] optical = true`. Separate from `iso_enabled` because the
    /// optical scan touches firmware handles directly (a heavier probe than the
    /// file-scan), so each is enabled independently.
    pub iso_optical_enabled: bool,
    /// Bootloader-side NVRAM self-install of the persistent `LamBoot` `Boot####`
    /// entry. Default **true** — LamBoot ensures its own labeled boot entry
    /// exists from the UEFI environment (idempotent; never duplicates), the
    /// OS-independent pathway that also sidesteps RHEL/SELinux blocking the
    /// OS-side `efibootmgr` write. Set `[boot-entry] self_install = false` to opt
    /// out (operators who manage firmware boot order externally).
    pub self_install_boot_entry: bool,
    /// `[menu] editor`: when the menu lets the operator edit a Linux entry's
    /// command line for one start.
    pub editor: EditorRule,
    /// `[menu] snapshots`: whether the menu offers the btrfs snapshots of the
    /// installed system. Default true.
    pub snapshots: bool,
    /// `[menu] console_mode = "native"`: the resolution the display's EDID
    /// prefers, for the menu and on to the OS. Default false.
    pub native_resolution: bool,
}

/// When the menu's command line editor is offered.
///
/// An ESP policy may say `always`: whoever can write `policy.toml` can already
/// put any command line in a boot entry there, under Secure Boot too, so the
/// setting hands that person nothing. It does let whoever sits at the console
/// do the same, which is why the default withholds it under Secure Boot.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EditorRule {
    Off,
    WithoutSecureBoot,
    Always,
}

impl EditorRule {
    /// A value that isn't recognized turns the editor off: the person who wrote
    /// it meant to restrict or allow something, and only off is safe for both.
    pub fn parse(s: &str) -> Self {
        match s {
            "without-secure-boot" => Self::WithoutSecureBoot,
            "always" => Self::Always,
            "off" => Self::Off,
            other => {
                log::warn!(
                    "policy.toml [menu].editor = {other:?} not recognized \
                     (valid: \"off\" | \"without-secure-boot\" | \"always\"); the editor is off"
                );
                Self::Off
            }
        }
    }

    /// Why an entry of this kind can't be edited, or `None` when it can.
    ///
    /// A UKI's stub ignores a command line passed to it under Secure Boot, so
    /// `always` doesn't offer the editor there.
    pub fn refusal(self, secure_boot: bool, target: EditTarget) -> Option<EditRefusal> {
        match (self, target) {
            (_, EditTarget::Other) => Some(EditRefusal::NotLinux),
            (Self::Off, _) => Some(EditRefusal::PolicyOff),
            (_, EditTarget::Uki) if secure_boot => Some(EditRefusal::UkiUnderSecureBoot),
            (Self::WithoutSecureBoot, _) if secure_boot => Some(EditRefusal::SecureBoot),
            _ => None,
        }
    }
}

/// What the editor needs to know about an entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EditTarget {
    /// A kernel LamBoot passes the command line to
    Linux,
    Uki,
    /// Another loader, a tool or an ISO
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EditRefusal {
    NotLinux,
    /// Such as an entry that needs an add-on; the menu decides this itself
    CannotStart,
    PolicyOff,
    SecureBoot,
    UkiUnderSecureBoot,
}

impl EditRefusal {
    /// The one line the menu shows.
    pub fn line(self) -> &'static str {
        match self {
            Self::NotLinux => "This entry has no command line to edit.",
            Self::CannotStart => "This entry can't start, so there's nothing to edit.",
            Self::PolicyOff => "Editing is off (policy.toml [menu] editor).",
            Self::SecureBoot => "Editing is off under Secure Boot (policy.toml [menu] editor).",
            Self::UkiUnderSecureBoot => {
                "Secure Boot is on: This UKI's stub ignores a changed command line."
            }
        }
    }
}

/// Legacy UEFI-filesystem-driver load policy (SDS-6).
///
/// Controls whether `drivers::load_drivers` loads `.efi` filesystem
/// drivers from `\EFI\LamBoot\drivers\`. As native backends cover
/// more filesystems, the default `Auto` mode eliminates more driver
/// loads — each load is a surface that interacts with shim 15.8's
/// ShimLock-uninstall behavior, so skipping is a security win.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DriversLegacyMode {
    /// Load drivers only for filesystems LamBoot does NOT natively
    /// support. Default. Currently skips `ext4_x64.efi` and
    /// `ext2_x64.efi` because `Ext4Backend` (SDS-2) covers ext2/3/4.
    Auto,
    /// Load every driver present in the drivers directory, unconditional.
    /// v0.8.3 behavior. Useful during transitional testing or if the
    /// native backend hits an edge case and the operator wants to fall
    /// back to the UEFI driver temporarily.
    Always,
    /// Load no drivers. Skip all, regardless of coverage. Security-
    /// conscious posture for systems whose filesystems are all natively
    /// covered — asserts LamBoot will never `LoadImage` a third-party
    /// UEFI binary at boot.
    Never,
}

impl DriversLegacyMode {
    /// Parse a policy.toml string value. Case-insensitive. Unknown
    /// values fall back to `Auto` with a log warning.
    pub fn parse(s: &str) -> Self {
        match s.to_lowercase().as_str() {
            "auto" => Self::Auto,
            "always" => Self::Always,
            "never" => Self::Never,
            other => {
                log::warn!(
                    "policy.toml [drivers].legacy_uefi_drivers = {other:?} not recognized \
                     (valid: \"auto\" | \"always\" | \"never\"); defaulting to \"auto\""
                );
                Self::Auto
            }
        }
    }
}

/// How Windows Boot Manager is started (`[loader] windows_start`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowsStart {
    /// By the firmware when there's a TPM, so that BitLocker finds the
    /// measurements it was set up with; directly otherwise.
    Auto,
    /// Always by the firmware, through `BootNext` and a restart
    BootNext,
    /// Always directly
    Direct,
}

impl WindowsStart {
    pub fn parse(s: &str) -> Self {
        match s.to_lowercase().as_str() {
            "auto" => Self::Auto,
            "bootnext" => Self::BootNext,
            "direct" => Self::Direct,
            other => {
                log::warn!(
                    "policy.toml [loader].windows_start = {other:?} not recognized \
                     (valid: \"auto\" | \"bootnext\" | \"direct\"); defaulting to \"auto\""
                );
                Self::Auto
            }
        }
    }

    pub fn by_firmware(self, has_tpm: bool) -> bool {
        match self {
            Self::Auto => has_tpm,
            Self::BootNext => true,
            Self::Direct => false,
        }
    }
}

/// Native PE loader policy (SDS-3 v1.1 amendment #2).
///
/// Controls whether `boot.rs` routes image loads through LamBoot's
/// own `pe_loader::load_pe` or falls back to `uefi::boot::load_image`.
/// Native path bypasses firmware's Security2Arch hook — the root
/// cause of the v0.8.3 shim-15.8 ShimLock-uninstall failure mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LoaderNativePeMode {
    /// Use native PE loader when ShimLock::Verify verified the bytes
    /// pre-load. Default for v0.9.0 release. Fall back to firmware
    /// load_image if verification couldn't happen (no shim + SB off,
    /// for instance — in which case the firmware path is safe too).
    Auto,
    /// Always use native loader. Fail boot if byte verification
    /// wasn't performed. For security-conscious operators who want
    /// to assert LamBoot's own PE loader is the only image-load path.
    Always,
    /// Fall back entirely to `uefi::boot::load_image`. v0.8.3
    /// behavior. Available as a one-keystroke rollback if the native
    /// loader ever hits an unexpected firmware quirk during v0.9.0
    /// release validation.
    Never,
}

impl LoaderNativePeMode {
    pub fn parse(s: &str) -> Self {
        match s.to_lowercase().as_str() {
            "auto" => Self::Auto,
            "always" => Self::Always,
            "never" => Self::Never,
            other => {
                log::warn!(
                    "policy.toml [loader].native_pe = {other:?} not recognized \
                     (valid: \"auto\" | \"always\" | \"never\"); defaulting to \"auto\""
                );
                Self::Auto
            }
        }
    }

    /// Stable string token for trust-log `note` fields. Matches the
    /// policy.toml literal so audit consumers can grep for the exact
    /// operator-set value.
    pub fn as_log_token(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Always => "always",
            Self::Never => "never",
        }
    }
}

impl Default for Policy {
    fn default() -> Self {
        Self {
            version: 1,
            default_timeout_ms: DEFAULT_TIMEOUT_MS,
            default_entry: None,
            default_pattern: None,
            loader_conf_default: None,
            bls_ignore_sort_key: false,
            // SB-required stays opt-in since SB-off is a valid homelab
            // posture; measured_boot defaults on because it's free
            // when a TPM exists and a no-op when it doesn't.
            secure_boot_required: false,
            measured_boot: true,
            fallback_order: Vec::new(),
            allowlist: Vec::new(),
            denylist: Vec::new(),
            watchdog_enabled: true,
            watchdog_grace_seconds: DEFAULT_WATCHDOG_GRACE_SECONDS,
            crash_threshold: DEFAULT_CRASH_THRESHOLD,
            modules_enabled: true,
            drivers_legacy: DriversLegacyMode::Auto,
            loader_native_pe: LoaderNativePeMode::Auto,
            windows_start: WindowsStart::Auto,
            other_disks: true,
            diagnostics_verbose: false,
            iso_enabled: false,
            iso_optical_enabled: false,
            self_install_boot_entry: true,
            editor: EditorRule::WithoutSecureBoot,
            snapshots: true,
            native_resolution: false,
        }
    }
}

impl Policy {
    /// Check if an EFI path is allowed by policy
    pub fn allowed(&self, path: &str) -> bool {
        // If no allowlist, everything is allowed (unless denied)
        if self.allowlist.is_empty() {
            return !self.is_denied(path);
        }

        // Check allowlist
        let allowed = self.allowlist.iter().any(|pattern| {
            if pattern.contains('*') {
                path_matches_pattern(path, pattern)
            } else {
                path.eq_ignore_ascii_case(pattern)
            }
        });

        allowed && !self.is_denied(path)
    }

    fn is_denied(&self, path: &str) -> bool {
        self.denylist.iter().any(|pattern| {
            if pattern.contains('*') {
                path_matches_pattern(path, pattern)
            } else {
                path.eq_ignore_ascii_case(pattern)
            }
        })
    }
}

/// Record emitted by [`apply_policy_floor`] for each clamped field.
/// Consumed by the trust-log writer so offline audits can see that the
/// ESP policy.toml tried to weaken a security-critical field.
#[derive(Debug, Clone)]
pub struct PolicyClampReport {
    pub field: &'static str,
    pub esp_value: String,
    pub floor_value: String,
}

/// Apply compiled-in security ceilings to an in-memory policy. ESP
/// policies more permissive than the floor get silently adjusted here.
/// Each adjustment produces a [`PolicyClampReport`] for trust-log emission.
pub fn apply_policy_floor(policy: &mut Policy) -> Vec<PolicyClampReport> {
    let mut reports = Vec::new();

    if policy.crash_threshold > MAX_CRASH_THRESHOLD {
        reports.push(PolicyClampReport {
            field: "crash_threshold",
            esp_value: alloc::format!("{}", policy.crash_threshold),
            floor_value: alloc::format!("{MAX_CRASH_THRESHOLD}"),
        });
        policy.crash_threshold = MAX_CRASH_THRESHOLD;
    }

    if policy.watchdog_grace_seconds > MAX_WATCHDOG_GRACE_SECONDS {
        reports.push(PolicyClampReport {
            field: "watchdog_grace_seconds",
            esp_value: alloc::format!("{}", policy.watchdog_grace_seconds),
            floor_value: alloc::format!("{MAX_WATCHDOG_GRACE_SECONDS}"),
        });
        policy.watchdog_grace_seconds = MAX_WATCHDOG_GRACE_SECONDS;
    }

    if policy.watchdog_grace_seconds < MIN_WATCHDOG_GRACE_SECONDS {
        reports.push(PolicyClampReport {
            field: "watchdog_grace_seconds",
            esp_value: alloc::format!("{}", policy.watchdog_grace_seconds),
            floor_value: alloc::format!("{MIN_WATCHDOG_GRACE_SECONDS}"),
        });
        policy.watchdog_grace_seconds = MIN_WATCHDOG_GRACE_SECONDS;
    }

    if FLOOR_REQUIRE_SECURE_BOOT && !policy.secure_boot_required {
        reports.push(PolicyClampReport {
            field: "secure_boot_required",
            esp_value: String::from("false"),
            floor_value: String::from("true"),
        });
        policy.secure_boot_required = true;
    }

    if FLOOR_REQUIRE_MEASURED_BOOT && !policy.measured_boot {
        reports.push(PolicyClampReport {
            field: "measured_boot",
            esp_value: String::from("false"),
            floor_value: String::from("true"),
        });
        policy.measured_boot = true;
    }

    reports
}

/// Parse policy from TOML string with section awareness
pub fn parse_policy_toml(toml: &str) -> Policy {
    let mut policy = Policy::default();
    let mut current_section = String::new();

    for line in toml.lines() {
        let line = line.trim();

        // Skip comments and empty lines
        if line.is_empty() || line.starts_with('#') {
            continue;
        }

        // Parse section headers: [section_name]
        if line.starts_with('[') {
            if let Some(end) = line.rfind(']') {
                current_section = String::from(line[1..end].trim());
            }
            continue;
        }

        // Parse key = value
        if let Some((key, value)) = line.split_once('=') {
            let key = key.trim();
            let value = value.trim();

            // Build qualified key: "section.key" or just "key" for root
            let qualified = if current_section.is_empty() {
                String::from(key)
            } else {
                alloc::format!("{current_section}.{key}")
            };

            apply_config_value(&mut policy, &qualified, value);
        }
    }

    policy
}

/// Apply a single configuration value to the policy
fn apply_config_value(policy: &mut Policy, qualified_key: &str, raw_value: &str) {
    // Strip quotes from string values
    let value = raw_value.trim_matches('"');

    match qualified_key {
        // Root-level keys
        "version" => {
            if let Ok(v) = value.parse() {
                policy.version = v;
            }
        }
        "default_timeout_ms" => {
            if let Ok(v) = value.parse() {
                policy.default_timeout_ms = v;
            }
        }
        "default_entry" => {
            policy.default_entry = Some(String::from(value));
        }
        // Bug 22 / v0.10 — two cohort-split levers (root-level).
        "default_pattern" => {
            policy.default_pattern = Some(String::from(value));
        }
        "bls_ignore_sort_key" => {
            policy.bls_ignore_sort_key = value == "true";
        }

        // [security] section
        "security.secure_boot_required" => {
            policy.secure_boot_required = value == "true";
        }
        "security.measured_boot" => {
            policy.measured_boot = value == "true";
        }
        "security.crash_threshold" => {
            if let Ok(v) = value.parse() {
                policy.crash_threshold = v;
            }
        }
        "security.fallback_order" => {
            policy.fallback_order = parse_toml_array(raw_value);
        }
        "security.allowlist" => {
            policy.allowlist = parse_toml_array(raw_value);
        }
        "security.denylist" => {
            policy.denylist = parse_toml_array(raw_value);
        }

        // [watchdog] section
        "watchdog.enabled" => {
            policy.watchdog_enabled = value == "true";
        }
        "watchdog.grace_seconds" => {
            if let Ok(v) = value.parse() {
                policy.watchdog_grace_seconds = v;
            }
        }

        // [modules] section
        "modules.enabled" => {
            policy.modules_enabled = value == "true";
        }

        // [drivers] section — SDS-6
        "drivers.legacy_uefi_drivers" => {
            policy.drivers_legacy = DriversLegacyMode::parse(value);
        }

        // [loader] section — SDS-3
        "loader.native_pe" => {
            policy.loader_native_pe = LoaderNativePeMode::parse(value);
        }

        "loader.windows_start" => {
            policy.windows_start = WindowsStart::parse(value);
        }

        "discovery.other_disks" => {
            policy.other_disks = value != "false";
        }

        // [diagnostics] section — v0.11.0
        "diagnostics.verbose" => {
            policy.diagnostics_verbose = value == "true";
        }
        "boot-from-iso.enabled" => {
            policy.iso_enabled = value == "true";
        }
        "boot-from-iso.optical" => {
            policy.iso_optical_enabled = value == "true";
        }
        // [boot-entry] section — (b) NVRAM self-install. Opt-out: only the
        // literal `false` disables it, so a malformed value fails safe to on.
        "boot-entry.self_install" => {
            policy.self_install_boot_entry = value != "false";
        }
        // Only the literal `false` turns it off, as with `self_install`.
        "menu.snapshots" => {
            policy.snapshots = value != "false";
        }
        "menu.console_mode" => match value {
            "native" => policy.native_resolution = true,
            "keep" => policy.native_resolution = false,
            other => {
                log::warn!(
                    "policy.toml [menu].console_mode = {other:?} not recognized \
                     (valid: \"keep\" | \"native\"); the mode is kept"
                );
                policy.native_resolution = false;
            }
        },
        "menu.editor" => {
            policy.editor = EditorRule::parse(value);
        }
        _ => {
            log::debug!("Unknown config key: {qualified_key}");
        }
    }
}

/// Parse a TOML inline array: `["value1", "value2", "value3"]`
pub fn parse_toml_array(raw: &str) -> Vec<String> {
    let raw = raw.trim();
    // Strip outer brackets
    let inner = if raw.starts_with('[') && raw.ends_with(']') {
        &raw[1..raw.len() - 1]
    } else {
        raw
    };

    inner
        .split(',')
        .map(|s| s.trim().trim_matches('"').trim_matches('\''))
        .filter(|s| !s.is_empty())
        .map(String::from)
        .collect()
}

/// The entry a `loader.conf` names as its default: The last `default` line, as
/// in systemd-boot. `@saved` and other `@` words name no entry.
pub fn loader_conf_default(text: &str) -> Option<String> {
    text.lines()
        .filter_map(|line| line.trim().split_once(char::is_whitespace))
        .filter(|(key, _)| *key == "default")
        .map(|(_, value)| value.trim())
        .next_back()
        .filter(|value| !value.is_empty() && !value.starts_with('@'))
        .map(String::from)
}

/// Match a path against a pattern in which `*` stands for any run of
/// characters, wherever it appears and however often. Case is ignored, as FAT
/// ignores it. Used for the allowlist and denylist, and by
/// `select_default_entry` for `default_pattern`.
///
/// Up to 0.16 a star counted only at the start or the end of a pattern, so a
/// denylist rule such as `/EFI/*/grubx64.efi` matched nothing.
pub fn path_matches_pattern(path: &str, pattern: &str) -> bool {
    let p: Vec<char> = pattern.to_lowercase().chars().collect();
    let t: Vec<char> = path.to_lowercase().chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    // Where the last star was, and how much of the path it has taken so far.
    let mut star: Option<(usize, usize)> = None;
    while ti < t.len() {
        if pi < p.len() && p[pi] == '*' {
            star = Some((pi, ti));
            pi += 1;
        } else if pi < p.len() && p[pi] == t[ti] {
            pi += 1;
            ti += 1;
        } else if let Some((sp, st)) = star {
            pi = sp + 1;
            ti = st + 1;
            star = Some((sp, st + 1));
        } else {
            return false;
        }
    }
    p[pi..].iter().all(|&c| c == '*')
}
