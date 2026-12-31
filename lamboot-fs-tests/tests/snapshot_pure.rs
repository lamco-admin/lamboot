//! Host tests for what a btrfs snapshot says about itself.

extern crate alloc;

#[path = "../../lamboot-core/src/snapshot_pure.rs"]
mod snapshot_pure;

use snapshot_pure::{
    boot_files, boot_is_mounted, clean_title, names_encryption, parameters, parse_snapper_info,
    parse_timeshift_info, snapper_number, snapshot_options, timeshift_date, MAX_INFO_BYTES,
    MAX_TITLE,
};

const SNAPPER: &str = r#"<?xml version="1.0"?>
<snapshot>
  <type>single</type>
  <num>5</num>
  <date>2026-03-04 05:06:07</date>
  <description>before &quot;zypper&quot; &amp; friends &#x41;&#66;</description>
  <cleanup>number</cleanup>
</snapshot>
"#;

const TIMESHIFT: &str = r#"{
  "created" : "1595000000",
  "sys-uuid" : "1234",
  "tags" : "D",
  "comments" : "before \"upgrade\" \u0041",
  "exclude" : ["comments", "x"],
  "type" : "btrfs"
}
"#;

#[test]
fn snapper_info_is_read() {
    let info = parse_snapper_info(SNAPPER.as_bytes()).unwrap();
    assert_eq!(info.date, "2026-03-04 05:06");
    assert_eq!(info.description, "before \"zypper\" & friends AB");
}

#[test]
fn what_isnt_a_snapper_snapshot_is_refused() {
    assert!(parse_snapper_info(b"").is_none());
    assert!(parse_snapper_info(b"<snapshot><date>x</date></snapshot>").is_none());
    assert!(parse_snapper_info(b"<snapshot><num>1</num>").is_none());
    assert!(parse_snapper_info(&[0xff; 40]).is_none());
    let large = format!(
        "<snapshot><num>1</num></snapshot>{}",
        " ".repeat(MAX_INFO_BYTES)
    );
    assert!(parse_snapper_info(large.as_bytes()).is_none());
}

#[test]
fn a_bad_date_or_entity_is_left_out() {
    let info = parse_snapper_info(
        "<snapshot><num>1</num><date>gestern, abends spät</date><description>a &nope; & b</description></snapshot>"
            .as_bytes(),
    )
    .unwrap();
    assert_eq!(info.date, "");
    assert_eq!(info.description, "a &nope; & b");
}

#[test]
fn timeshift_info_is_read() {
    let info = parse_timeshift_info(TIMESHIFT.as_bytes()).unwrap();
    assert_eq!(info.description, "before \"upgrade\" A");
}

#[test]
fn what_isnt_a_btrfs_timeshift_snapshot_is_refused() {
    assert!(parse_timeshift_info(b"").is_none());
    assert!(parse_timeshift_info(br#"{"type" : "rsync"}"#).is_none());
    assert!(parse_timeshift_info(br#"{"type" : "btrfs""#).is_none());
    assert!(parse_timeshift_info(br#"}{"type" : "btrfs"}"#).is_none());
    assert!(parse_timeshift_info(br#"{"a" : {"type" : "btrfs"}}"#).is_none());
    assert!(parse_timeshift_info(br#"{"type" : "btr\uzzzz"}"#).is_none());
}

#[test]
fn titles_are_cleaned_and_bounded() {
    assert_eq!(clean_title("  a\n\tb\u{1b}[2J\u{202e}c  "), "a b [2J c");
    assert_eq!(clean_title(&"é".repeat(500)).chars().count(), MAX_TITLE);
}

#[test]
fn only_a_tools_own_names_are_snapshots() {
    assert_eq!(snapper_number("12"), Some(12));
    for name in ["", "+1", "1 ro", "x", "99999999999999999999999"] {
        assert_eq!(snapper_number(name), None, "{name}");
    }
    assert_eq!(
        timeshift_date("2026-01-31_09-15-00").as_deref(),
        Some("2026-01-31 09:15")
    );
    for name in [
        "2026-01-31",
        "2026-01-31_09-15-0,",
        "2026-01-31 09-15-00",
        "",
    ] {
        assert!(timeshift_date(name).is_none(), "{name}");
    }
}

#[test]
fn a_mounted_boot_is_seen_in_fstab() {
    assert!(boot_is_mounted("UUID=1 /boot ext4 defaults 0 2\n"));
    assert!(boot_is_mounted(
        "UUID=1 / btrfs x\n\tUUID=1  /boot/  btrfs subvol=@boot\n"
    ));
    assert!(!boot_is_mounted(
        "# UUID=1 /boot ext4\nUUID=2 /boot/efi vfat\nUUID=3 / btrfs\n"
    ));
}

fn names(list: &[&str]) -> Vec<String> {
    list.iter().map(|&n| n.to_string()).collect()
}

#[test]
fn kernels_are_paired_with_their_initrds() {
    let found = boot_files(&names(&[
        "vmlinuz-6.8.0-1-generic",
        "initrd.img-6.8.0-1-generic",
        "vmlinuz-6.8.0-2-generic",
        "vmlinuz-0-rescue-abc",
        "initramfs-0-rescue-abc.img",
        "Image-6.4",
        "initrd-6.4",
        "vmlinuz-linux",
        "initramfs-linux.img",
        "initramfs-linux-fallback.img",
        "intel-ucode.img",
    ]));
    let kernels: Vec<&str> = found.iter().map(|f| f.kernel.as_str()).collect();
    assert_eq!(
        kernels,
        ["vmlinuz-6.8.0-1-generic", "Image-6.4", "vmlinuz-linux"]
    );
    assert_eq!(found[2].initrds, ["intel-ucode.img", "initramfs-linux.img"]);
    assert!(boot_files(&names(&["vmlinuz", "config-1"])).is_empty());
}

#[test]
fn the_command_line_points_at_the_snapshot() {
    assert_eq!(
        snapshot_options(
            "BOOT_IMAGE=/x root=UUID=1 ro rootflags=subvol=@,compress=zstd resume=UUID=2 resume_offset=5 quiet",
            "/@/.snapshots/3/snapshot"
        ),
        "root=UUID=1 ro quiet rootflags=compress=zstd,subvol=@/.snapshots/3/snapshot noresume"
    );
    assert_eq!(
        snapshot_options("root=UUID=1 rootflags=subvolid=256", "/@"),
        "root=UUID=1 rootflags=subvol=@ noresume"
    );
    // Only the last `rootflags=` counts, and what follows `--` is for init.
    assert_eq!(
        snapshot_options("rootflags=ro rootflags=subvol=@ -- resume=x", "/s"),
        "rootflags=subvol=s noresume -- resume=x"
    );
    assert_eq!(parameters("a=\"b c\"  d"), ["a=\"b c\"", "d"]);
}

#[test]
fn encryption_is_recognized() {
    assert!(names_encryption(
        "rd.luks.name=1=root root=/dev/mapper/root"
    ));
    assert!(names_encryption("cryptdevice=UUID=1:root"));
    assert!(!names_encryption(
        "root=/dev/mapper/vg-root rootflags=subvol=@"
    ));
}
