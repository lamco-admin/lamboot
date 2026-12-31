// Physical volumes built in memory, for the cases a real `pvcreate` doesn't
// produce on request: a label in another of the first four sectors, a stale
// first metadata area, and the hidden origin of a writecache volume. The builder
// writes the checksums LVM2 does, so lamlvm opens these the way it opens a disk.

use super::*;
use crate::lvm_label_probe_pure::pv_label_sector;

const DATA_START: u64 = 1 << 20;
const IMAGE_SIZE: u64 = 2 << 20;
const EXTENT: usize = 4096;
const PV_UUID: &str = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";

fn crc(data: &[u8]) -> u32 {
    let mut c: u32 = 0xf597_a6cf;
    for &b in data {
        c ^= u32::from(b);
        for _ in 0..8 {
            c = (c >> 1) ^ (0xedb8_8320 * (c & 1));
        }
    }
    c
}

fn put(img: &mut [u8], at: usize, bytes: &[u8]) {
    img[at..at + bytes.len()].copy_from_slice(bytes);
}

/// A PV whose label sits in `label_sector` (0 to 3) and whose metadata areas are
/// `(start, size, text)`. Each extent of the data area is filled with its own
/// number so a read says which extent it came from.
fn pv_image(label_sector: usize, areas: &[(u64, u64, &str)]) -> Vec<u8> {
    let mut img = vec![0u8; IMAGE_SIZE as usize];
    let mut head = PV_UUID.as_bytes().to_vec();
    head.extend(IMAGE_SIZE.to_le_bytes());
    head.extend(DATA_START.to_le_bytes());
    head.extend(0u64.to_le_bytes());
    head.extend([0u8; 16]);
    for (start, size, _) in areas {
        head.extend(start.to_le_bytes());
        head.extend(size.to_le_bytes());
    }
    head.extend([0u8; 16]);
    let mut sector = [0u8; 512];
    put(&mut sector, 0, b"LABELONE");
    put(&mut sector, 8, &(label_sector as u64).to_le_bytes());
    put(&mut sector, 20, &32u32.to_le_bytes());
    put(&mut sector, 24, b"LVM2 001");
    put(&mut sector, 32, &head);
    let sum = crc(&sector[20..]);
    put(&mut sector, 16, &sum.to_le_bytes());
    put(&mut img, label_sector * 512, &sector);

    for (start, size, text) in areas {
        let mut header = [0u8; 512];
        put(&mut header, 4, b" LVM2 x[5A%r0N*>");
        put(&mut header, 20, &1u32.to_le_bytes());
        put(&mut header, 24, &start.to_le_bytes());
        put(&mut header, 32, &size.to_le_bytes());
        put(&mut header, 40, &512u64.to_le_bytes());
        put(&mut header, 48, &(text.len() as u64).to_le_bytes());
        put(&mut header, 56, &crc(text.as_bytes()).to_le_bytes());
        let sum = crc(&header[4..]);
        put(&mut header, 0, &sum.to_le_bytes());
        put(&mut img, *start as usize, &header);
        put(&mut img, *start as usize + 512, text.as_bytes());
    }
    for (n, extent) in img[DATA_START as usize..].chunks_mut(EXTENT).enumerate() {
        extent.fill(n as u8);
    }
    img
}

fn vg_text(seqno: u32, lvs: &str) -> String {
    format!(
        "vg0 {{\nid = \"vgid\"\nseqno = {seqno}\nextent_size = 8\nphysical_volumes {{\npv0 {{\n\
         id = \"{PV_UUID}\"\ndevice = \"/dev/x\"\npe_start = 2048\npe_count = 256\n}}\n}}\n\
         logical_volumes {{\n{lvs}}}\n}}\n"
    )
}

fn lv_text(name: &str, id: &str, segments: &str) -> String {
    format!(
        "{name} {{\nid = \"{id}\"\nstatus = [\"READ\"]\nflags = []\nsegment_count = 1\n{segments}}}\n"
    )
}

fn linear(count: u32, pe: u32) -> String {
    format!(
        "segment1 {{\nstart_extent = 0\nextent_count = {count}\ntype = \"striped\"\n\
         stripe_count = 1\nstripes = [\"pv0\", {pe}]\n}}\n"
    )
}

// The translator takes the boot path's error type; a refusal doesn't carry one.
fn refusal_to_fs_error(why: lamlvm::Refusal) -> FsError {
    crate::fs_backend_lvm::translate_open_lv_error(&lamlvm::OpenLvError::<
        crate::block_source::BlockIoError,
    >::Refused(why))
}

fn writecache_image() -> Vec<u8> {
    let cached = "segment1 {\nstart_extent = 0\nextent_count = 4\ntype = \"writecache\"\n\
                  writecache = \"wc_cvol\"\norigin = \"wc_wcorig\"\nwritecache_block_size = 4096\n}\n";
    let text = vg_text(
        1,
        &[
            lv_text("wc", "wc-id", cached),
            lv_text("wc_wcorig", "orig-id", &linear(4, 0)),
            lv_text("wc_cvol", "cvol-id", &linear(4, 8)),
        ]
        .concat(),
    );
    pv_image(1, &[(4096, DATA_START - 4096, &text)])
}

#[test]
fn the_origin_of_a_writecache_volume_is_skipped_as_unsupported() {
    let img = writecache_image();
    let lvm = lamlvm::Lvm2::open(MemSource::new(img.clone())).unwrap();
    let err = lvm
        .open_lv_owned_by_name("wc_wcorig", MemSource::new(img))
        .err()
        .expect("the hidden origin holds bytes the volume has replaced");
    assert!(
        matches!(
            err,
            lamlvm::OpenLvError::Refused(lamlvm::Refusal::CachedOrigin)
        ),
        "{err:?}"
    );
    let lamlvm::OpenLvError::Refused(why) = err else {
        unreachable!()
    };
    let fs = refusal_to_fs_error(why);
    assert!(
        matches!(fs, FsError::Unsupported(msg) if msg.contains("cache origin")),
        "{}",
        fs.as_log_token()
    );
}

#[test]
fn every_refusal_is_an_unsupported_skip_that_names_what_it_found() {
    use lamlvm::Refusal::{
        CachedOrigin, MergePending, SegmentCountMismatch, SegmentsNotContiguous, SnapshotStore,
    };
    for (refusal, word) in [
        (CachedOrigin, "cache origin"),
        (SnapshotStore, "snapshot"),
        (MergePending, "merge"),
        (SegmentCountMismatch, "segment"),
        (SegmentsNotContiguous, "segment"),
    ] {
        let fs = refusal_to_fs_error(refusal);
        assert!(
            matches!(fs, FsError::Unsupported(msg) if msg.contains(word)),
            "{word}: {}",
            fs.as_log_token()
        );
    }
}

// What a damaged label or damaged metadata logs, after lamlvm 0.2.0 changed two
// outcomes: metadata that parses to no volume group, and two LVs with one id,
// are Parse now, which the adapter reports as corrupt.
#[test]
fn metadata_with_no_volume_group_or_a_repeated_id_is_corrupt() {
    let empty = pv_image(1, &[(4096, DATA_START - 4096, "# no volume group here\n")]);
    let err = lamlvm::Lvm2::open(MemSource::new(empty)).err().unwrap();
    let fs = crate::fs_backend_lvm::translate_lvm_error(&err);
    assert!(
        matches!(fs, FsError::Corrupt(_)),
        "{err:?} -> {}",
        fs.as_log_token()
    );

    let twice = vg_text(
        1,
        &[
            lv_text("a", "same-id", &linear(1, 0)),
            lv_text("b", "same-id", &linear(1, 1)),
        ]
        .concat(),
    );
    let img = pv_image(1, &[(4096, DATA_START - 4096, &twice)]);
    let err = lamlvm::Lvm2::open(MemSource::new(img)).err().unwrap();
    let fs = crate::fs_backend_lvm::translate_lvm_error(&err);
    assert!(
        matches!(fs, FsError::Corrupt(_)),
        "{err:?} -> {}",
        fs.as_log_token()
    );
}

fn one_lv_image(label_sector: usize) -> Vec<u8> {
    let text = vg_text(1, &lv_text("boot", "boot-id", &linear(2, 0)));
    pv_image(label_sector, &[(4096, DATA_START - 4096, &text)])
}

#[test]
fn a_label_in_any_of_the_first_four_sectors_is_found() {
    for sector in 0..4 {
        let img = one_lv_image(sector);
        assert_eq!(
            pv_label_sector(&img[..2048]),
            Some(sector),
            "sector {sector}"
        );
        lamlvm::Lvm2::open(MemSource::new(img))
            .unwrap_or_else(|e| panic!("lamlvm refuses the sector-{sector} label: {e:?}"));
    }
}

#[test]
fn a_probe_buffer_longer_than_the_label_area_reads_the_same() {
    let img = one_lv_image(3);
    assert_eq!(pv_label_sector(&img[..4096]), Some(3));
}

#[test]
fn no_label_in_the_first_four_sectors_is_not_a_pv() {
    assert_eq!(pv_label_sector(&[0u8; 2048]), None);
    assert_eq!(pv_label_sector(&[]), None);
    assert_eq!(pv_label_sector(b"LABELONE"), Some(0));
    assert_eq!(pv_label_sector(&[0u8; 511]), None);

    // A label past the fourth sector is not one lamlvm reads either.
    let mut late = vec![0u8; 4096];
    late[2048..2056].copy_from_slice(b"LABELONE");
    assert_eq!(pv_label_sector(&late), None);

    // The magic has to start on a sector boundary.
    let mut unaligned = vec![0u8; 2048];
    unaligned[520..528].copy_from_slice(b"LABELONE");
    assert_eq!(pv_label_sector(&unaligned), None);
}

fn lv_names(img: Vec<u8>) -> Vec<String> {
    let lvm = lamlvm::Lvm2::open(MemSource::new(img)).unwrap_or_else(|e| panic!("{e:?}"));
    let mut names: Vec<String> = lvm.lvs().map(|l| String::from(l.name())).collect();
    names.sort();
    names
}

// D1: a PV with two metadata areas where the first missed an update. lamlvm
// 0.1.3 read the first valid area and stopped, so the boot path saw the older
// volume group: here an LV missing and another one extent short.
#[test]
fn a_stale_first_metadata_area_shows_the_newer_volumes() {
    let old = vg_text(1, &lv_text("boot", "boot-id", &linear(1, 0)));
    let new = vg_text(
        2,
        &[
            lv_text("boot", "boot-id", &linear(2, 0)),
            lv_text("root", "root-id", &linear(1, 2)),
        ]
        .concat(),
    );
    let img = pv_image(1, &[(4096, 262_144, &old), (524_288, 262_144, &new)]);
    assert_eq!(lv_names(img.clone()), ["boot", "root"]);

    let lvm = lamlvm::Lvm2::open(MemSource::new(img.clone())).unwrap();
    let boot = lvm
        .open_lv_owned_by_name("boot", MemSource::new(img))
        .unwrap()
        .expect("boot is in the newer metadata");
    assert_eq!(
        boot.len(),
        2 * 8 * 512,
        "the newer revision has two extents"
    );
}

#[test]
fn the_first_metadata_area_wins_a_tie() {
    let first = vg_text(5, &lv_text("first", "a-id", &linear(1, 0)));
    let second = vg_text(5, &lv_text("second", "b-id", &linear(1, 0)));
    let img = pv_image(1, &[(4096, 262_144, &first), (524_288, 262_144, &second)]);
    assert_eq!(lv_names(img), ["first"]);
}

// What the trust log's `reason=` says for each way an LV fails to open. Every
// error below comes out of lamlvm 0.2.0 reading an image, so a reworded message
// or a changed refusal fails here instead of turning into `unsupported_other`
// on a machine nobody is watching.
fn open_failure_reason(img: Vec<u8>, name: &str) -> &'static str {
    let lvm = lamlvm::Lvm2::open(MemSource::new(img.clone())).unwrap();
    let fs = match lvm.open_lv_owned_by_name(name, MemSource::new(img)) {
        Ok(None) => FsError::Unsupported(crate::lv_open_reason_pure::NO_SUCH_LV),
        Ok(Some(_)) => panic!("LV {name} opened"),
        Err(lamlvm::OpenLvError::Unsupported(msg)) => {
            crate::fs_backend_lvm::translate_open_lv_error(&lamlvm::OpenLvError::<
                crate::block_source::BlockIoError,
            >::Unsupported(msg))
        }
        Err(lamlvm::OpenLvError::Refused(why)) => refusal_to_fs_error(why),
        Err(other) => panic!("LV {name}: {other:?}"),
    };
    fs.as_lv_open_reason()
}

fn lv_with_segments(name: &str, id: &str, segment_count: u32, segments: &str) -> String {
    format!(
        "{name} {{\nid = \"{id}\"\nstatus = [\"READ\"]\nflags = []\n\
         segment_count = {segment_count}\n{segments}}}\n"
    )
}

fn one_lv_open_failure(segments: &str, name: &str) -> &'static str {
    let text = vg_text(1, &lv_text(name, "lv-id", segments));
    open_failure_reason(pv_image(1, &[(4096, DATA_START - 4096, &text)]), name)
}

#[test]
fn a_striped_logical_volume_is_not_linear() {
    let two_stripes = "segment1 {\nstart_extent = 0\nextent_count = 4\ntype = \"striped\"\n\
                       stripe_count = 2\nstripe_size = 128\nstripes = [\"pv0\", 0, \"pv0\", 4]\n}\n";
    assert_eq!(one_lv_open_failure(two_stripes, "root"), "not_linear");
}

#[test]
fn a_thin_root_is_not_linear_and_says_so() {
    let thin = "segment1 {\nstart_extent = 0\nextent_count = 4\ntype = \"thin\"\n\
                thin_pool = \"pool\"\ntransaction_id = 1\ndevice_id = 1\n}\n";
    assert_eq!(one_lv_open_failure(thin, "root"), "not_linear");
}

#[test]
fn a_volume_whose_data_is_on_another_pv_says_other_pv() {
    let elsewhere = "segment1 {\nstart_extent = 0\nextent_count = 4\ntype = \"striped\"\n\
                     stripe_count = 1\nstripes = [\"pv1\", 0]\n}\n";
    assert_eq!(one_lv_open_failure(elsewhere, "root"), "other_pv");
}

#[test]
fn a_name_that_isnt_in_the_group_says_no_such_lv() {
    let img = one_lv_image(1);
    let lvm = lamlvm::Lvm2::open(MemSource::new(img.clone())).unwrap();
    assert!(lvm
        .open_lv_owned_by_name("pve-root", MemSource::new(img.clone()))
        .unwrap_or_else(|e| panic!("{e:?}"))
        .is_none());
    assert_eq!(open_failure_reason(img, "pve-root"), "no_such_lv");
}

#[test]
fn each_way_lamlvm_refuses_a_volume_has_its_own_code() {
    assert_eq!(
        open_failure_reason(writecache_image(), "wc_wcorig"),
        "refused_cache_origin"
    );

    let snapshot = |store_key: &str| {
        let seg = format!(
            "segment1 {{\nstart_extent = 0\nextent_count = 4\ntype = \"snapshot\"\n\
             chunk_size = 8\norigin = \"org\"\n{store_key} = \"snap\"\n}}\n"
        );
        let text = vg_text(
            1,
            &[
                lv_text("org", "org-id", &linear(4, 0)),
                lv_text("snap", "snap-id", &linear(2, 4)),
                lv_text("snapshot0", "snapshot0-id", &seg),
            ]
            .concat(),
        );
        pv_image(1, &[(4096, DATA_START - 4096, &text)])
    };
    assert_eq!(
        open_failure_reason(snapshot("cow_store"), "snap"),
        "refused_snapshot_store"
    );
    assert_eq!(
        open_failure_reason(snapshot("merging_store"), "org"),
        "refused_merge_pending"
    );
}

#[test]
fn segments_that_dont_add_up_say_refused_segments() {
    let one_of_two = lv_with_segments("root", "root-id", 2, &linear(2, 0));
    let text = vg_text(1, &one_of_two);
    assert_eq!(
        open_failure_reason(pv_image(1, &[(4096, DATA_START - 4096, &text)]), "root"),
        "refused_segments"
    );

    let gap = "segment1 {\nstart_extent = 0\nextent_count = 2\ntype = \"striped\"\n\
               stripe_count = 1\nstripes = [\"pv0\", 0]\n}\n\
               segment2 {\nstart_extent = 3\nextent_count = 2\ntype = \"striped\"\n\
               stripe_count = 1\nstripes = [\"pv0\", 3]\n}\n";
    let text = vg_text(1, &lv_with_segments("root", "root-id", 2, gap));
    assert_eq!(
        open_failure_reason(pv_image(1, &[(4096, DATA_START - 4096, &text)]), "root"),
        "refused_segments"
    );
}

#[test]
fn an_error_that_isnt_unsupported_repeats_its_class_token() {
    for err in [
        FsError::NotFound,
        FsError::Corrupt("LV has no segments"),
        FsError::IntegrityFailed("x"),
        FsError::InvalidPath("x"),
        FsError::FileTooLarge { size: 2, max: 1 },
    ] {
        assert_eq!(err.as_lv_open_reason(), err.as_log_token());
    }
}

#[test]
fn the_translators_label_the_errors_they_make() {
    use crate::fs_backend_lvm::{translate_lvm_error, translate_open_lv_error};
    let pv_error = |e| translate_lvm_error(&e).as_lv_open_reason();
    assert_eq!(pv_error(lamlvm::Error::WrongMagic), "unsupported_other");
    assert_eq!(pv_error(lamlvm::Error::MultipleVGs), "unsupported_other");
    assert_eq!(pv_error(lamlvm::Error::MissingMetadata), "fs_corrupt");

    let lv_error = |e: lamlvm::OpenLvError<crate::block_source::BlockIoError>| {
        translate_open_lv_error(&e).as_lv_open_reason()
    };
    assert_eq!(lv_error(lamlvm::OpenLvError::NoSegment), "fs_corrupt");
    assert_eq!(lv_error(lamlvm::OpenLvError::SeekOverflow), "fs_corrupt");
    assert_eq!(
        FsError::Unsupported("segment is not linear").as_log_token(),
        "unsupported"
    );
}
