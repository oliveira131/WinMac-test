//! Pro Look render-target pool sizing for standard Series X 16:9 modes.

// Series X, heap 2, matching the table in `winmac-ultrawide`. Standard 16:9
// modes (including default 4K with `WINMAC_OUTPUT` unset) never enter the
// ultrawide pool planner. Extra Pro Look targets share this 32-bit allocator.
#[cfg(any(windows, test))]
const TARGET: usize = 0x6186250 + 0x50 + 8 + 2 * 8;
#[cfg(any(windows, test))]
const STOCK: u64 = 2199 << 20;
#[cfg(any(windows, test))]
const PRO_TARGET_BYTES: u64 = 3 << 30;
#[cfg(any(windows, test))]
const PRO_PAGE_COUNT: u32 = 16384; // 1024 MiB in 64 KiB pages (stock Series X is 0x2c60 / 710 MiB).

#[cfg(any(windows, test))]
fn capacity(size: usize, series_s: bool, output: Option<(u32, u32)>, ultrawide: bool) -> Option<u64> {
    if series_s || ultrawide || size < TARGET + 8 {
        return None;
    }
    // `None` means `WINMAC_OUTPUT` is unset, which uses Series X's own 4K output.
    if !matches!(output, None | Some((3840, 2160) | (2560, 1440))) {
        return None;
    }
    Some(PRO_TARGET_BYTES)
}

#[cfg(windows)]
pub fn pro_targets(
    base: usize,
    size: usize,
    series_s: bool,
    output: Option<(u32, u32)>,
    ultrawide: bool,
) -> anyhow::Result<()> {
    let Some(bytes) = capacity(size, series_s, output, ultrawide) else {
        return Ok(());
    };
    let mut edits = winmac_ultrawide::series_x_pages(base, size, PRO_PAGE_COUNT)
        .ok_or_else(|| anyhow::anyhow!("could not reserve the Pro Look page table"))?;
    edits.push((TARGET, STOCK.to_le_bytes().to_vec(), bytes.to_le_bytes().to_vec()));
    for (at, old, _) in &edits {
        anyhow::ensure!(*at + old.len() <= size, "render pool site outside image");
        // SAFETY: the title image is mapped and range-checked above, before title startup.
        let found = unsafe { std::slice::from_raw_parts((base + at) as *const u8, old.len()) };
        anyhow::ensure!(found == old, "render pool image mismatch at {at:#x}");
    }
    for (at, old, new) in edits {
        anyhow::ensure!(
            winmac_loader::patch_code(base as u64, at as u32, &old, &new),
            "render pool write failed at {at:#x}"
        );
    }
    println!(
        "pro targets    Series X render-target heap {} -> {} MiB, page pool 710 -> {} MiB",
        STOCK >> 20,
        bytes >> 20,
        (PRO_PAGE_COUNT as u64 * 64) >> 10,
    );
    Ok(())
}

#[test]
fn standard_target_limits() {
    // Cover the observed 0x320d-page request without overflowing the 32-bit byte count.
    assert!((0x320d..=u32::MAX >> 16).contains(&PRO_PAGE_COUNT));
    for mode in [None, Some((3840, 2160)), Some((2560, 1440))] {
        let bytes = capacity(TARGET + 8, false, mode, false).unwrap();
        assert!(bytes > STOCK && bytes <= u32::MAX as u64 && bytes.is_multiple_of(2 << 20));
    }
    assert_eq!(capacity(TARGET + 7, false, None, false), None);
    assert_eq!(capacity(TARGET + 8, true, None, false), None);
    assert_eq!(capacity(TARGET + 8, false, Some((3840, 2160)), true), None);
    assert_eq!(capacity(TARGET + 8, false, Some((1920, 1080)), false), None);
}
