//! macOS port (`WINMAC_SLEEP_DIRECT`; off in the code, the Mac launcher sets `1`): the title's `Sleep`
//! without Wine's yield.
//!
//! Wine's `NtDelayExecution` calls `sched_yield` before every sleep, and for
//! `Sleep(0)` does nothing else. On macOS a yield with every core busy
//! depresses the thread's priority for up to a scheduler quantum (10 ms),
//! real-time threads included. The title's mixer paces its 5.33 ms blocks
//! with `Sleep(2)` and its output thread calls `Sleep(0)` between the 10 ms
//! periods it writes: under CPU load those calls were measured
//! (`WINMAC_FRAME_WAITS=1`) at exactly 10.0 ms again and again, the mixer
//! fell from 187.5 to 155-176 blocks a second and the sound stuttered.
//!
//! With the switch a timed sleep is a wait with a time limit on an event
//! nobody sets (no yield on the way), and `Sleep(0)` on an audio thread
//! returns at once. `audio`: the title's audio threads only. `1`: timed
//! sleeps of every thread; `Sleep(0)` still only on audio threads, since
//! other threads spin on it and would hold a core.
//! `native` uses the macOS clock for `Sleep(2)` and keeps `1` for the rest.
#![allow(non_snake_case)]

use std::cell::Cell;
use std::sync::OnceLock;

use crate::{HleModule, hle_export};

/// The switch.
pub(crate) const SWITCH: &str = "WINMAC_SLEEP_DIRECT";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Mode {
    Off,
    Audio,
    All,
    Native,
}

pub(crate) fn parse(value: Option<&str>) -> Mode {
    match value {
        Some("audio") => Mode::Audio,
        Some("1") | Some("all") => Mode::All,
        Some("native") => Mode::Native,
        _ => Mode::Off,
    }
}

pub(crate) fn mode() -> Mode {
    static MODE: OnceLock<Mode> = OnceLock::new();
    *MODE.get_or_init(|| {
        let mode = parse(std::env::var(SWITCH).ok().as_deref());
        if mode != Mode::Off {
            tracing::info!(?mode, "{SWITCH}: the title's Sleep waits without Wine's yield");
        }
        mode
    })
}

pub(crate) fn on() -> bool {
    mode() != Mode::Off
}

thread_local! {
    static AUDIO: Cell<bool> = const { Cell::new(false) };
    #[cfg(windows)]
    static MIXER: Cell<bool> = const { Cell::new(false) };
}

/// The calling thread mixes, decodes or writes the title's sound.
pub(crate) fn mark_audio_thread() {
    AUDIO.with(|a| a.set(true));
}

#[cfg(windows)]
pub(crate) fn mark_mixer_thread() {
    MIXER.with(|m| m.set(true));
}

#[cfg(any(windows, test))]
#[derive(Default)]
struct SleepSample {
    calls: u64,
    total_us: u64,
    max_us: u64,
    over_6ms: u64,
    over_10ms: u64,
}

#[cfg(any(windows, test))]
impl SleepSample {
    fn record(&mut self, us: u64) {
        self.calls += 1;
        self.total_us += us;
        self.max_us = self.max_us.max(us);
        self.over_6ms += u64::from(us > 6_000);
        self.over_10ms += u64::from(us > 10_000);
    }
}

#[cfg(windows)]
fn record_mixer_sleep(start: std::time::Instant) {
    use std::cell::RefCell;
    use std::time::{Duration, Instant};
    use windows_sys::Win32::System::Threading::GetCurrentThreadId;

    thread_local! {
        static SAMPLE: RefCell<Option<(Instant, SleepSample)>> = const { RefCell::new(None) };
    }
    let us = start.elapsed().as_micros().min(u128::from(u64::MAX)) as u64;
    SAMPLE.with(|cell| {
        let mut sample = cell.borrow_mut();
        let (window_start, s) = sample.get_or_insert_with(|| (start, SleepSample::default()));
        s.record(us);
        if window_start.elapsed() >= Duration::from_millis(2500) {
            // SAFETY: querying the calling thread ID requires no arguments.
            let tid = unsafe { GetCurrentThreadId() };
            tracing::info!(tid, calls = s.calls, total_us = s.total_us, max_us = s.max_us,
                over6 = s.over_6ms, over10 = s.over_10ms, "native mixer sleep diag");
            *sample = None;
        }
    });
}

/// What a `Sleep(ms)` on this thread does.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Action {
    Host,
    Return,
    Wait,
    NativeWait,
}

pub(crate) fn action(mode: Mode, audio: bool, ms: u32) -> Action {
    match (mode, audio, ms) {
        (Mode::Off, ..) | (Mode::Audio, false, _) | (Mode::All | Mode::Native, false, 0) => Action::Host,
        // INFINITE: a thread parking itself for good.
        (_, _, u32::MAX) => Action::Host,
        (_, true, 0) => Action::Return,
        // The pacing thread need not have called an audio export yet.
        (Mode::Native, _, 2) => Action::NativeWait,
        _ => Action::Wait,
    }
}

/// `Sleep(ms)` for the title: the host's, or the one without the yield.
#[cfg(windows)]
pub(crate) fn sleep(ms: u32) {
    use windows_sys::Win32::System::Threading::{CreateEventW, Sleep, WaitForSingleObject};
    match action(mode(), AUDIO.with(Cell::get), ms) {
        // SAFETY: the title's call, passed on.
        Action::Host => unsafe { Sleep(ms) },
        Action::Return => std::hint::spin_loop(),
        action @ (Action::Wait | Action::NativeWait) => {
            if action == Action::NativeWait {
                static ACTIVE: OnceLock<()> = OnceLock::new();
                static FAILED: OnceLock<()> = OnceLock::new();
                let start = (super::apu::audio_diag_on() && MIXER.with(Cell::get))
                    .then(std::time::Instant::now);
                let result = winmac_gpu::native_audio_sleep();
                if let Some(start) = start {
                    record_mixer_sleep(start);
                }
                match result {
                    Ok(()) => {
                        ACTIVE.get_or_init(|| tracing::info!("native 2 ms audio pacing wait active"));
                        return;
                    }
                    Err(status) => {
                        FAILED.get_or_init(|| tracing::warn!(status, "native audio pacing wait failed; using Wine's event wait"));
                    }
                }
            }
            static NEVER: OnceLock<usize> = OnceLock::new();
            // SAFETY: an unnamed manual-reset event that nothing sets, kept for the life of the process.
            let event = *NEVER.get_or_init(|| unsafe { CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()) } as usize);
            if event == 0 {
                // SAFETY: as above.
                unsafe { Sleep(ms) }
            } else {
                // SAFETY: a wait on our own live handle; it ends at the time limit.
                unsafe { WaitForSingleObject(event as _, ms) };
            }
        }
    }
}

#[cfg(windows)]
extern "system" fn Sleep(ms: u32) {
    sleep(ms);
}

#[cfg(windows)]
pub(crate) fn module() -> HleModule {
    HleModule {
        name: "sleep_direct",
        dlls: &["kernel32.dll", "kernelbase.dll", "api-ms-win-core-synch-*"],
        exports: vec![hle_export!(Sleep)],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn switch_values() {
        assert_eq!(parse(None), Mode::Off);
        assert_eq!(parse(Some("0")), Mode::Off);
        assert_eq!(parse(Some("audio")), Mode::Audio);
        assert_eq!(parse(Some("1")), Mode::All);
        assert_eq!(parse(Some("native")), Mode::Native);
    }

    #[test]
    fn only_asked_for_sleeps_change() {
        for ms in [0, 1, 2, 10, u32::MAX] {
            assert_eq!(action(Mode::Off, true, ms), Action::Host);
            assert_eq!(action(Mode::Audio, false, ms), Action::Host);
        }
        assert_eq!(action(Mode::Audio, true, 0), Action::Return);
        assert_eq!(action(Mode::Audio, true, 2), Action::Wait);
        assert_eq!(action(Mode::All, false, 2), Action::Wait);
        // Other threads spin on Sleep(0): it stays the host's yield.
        assert_eq!(action(Mode::All, false, 0), Action::Host);
        assert_eq!(action(Mode::All, true, 0), Action::Return);
        assert_eq!(action(Mode::All, true, u32::MAX), Action::Host);
        assert_eq!(action(Mode::All, false, u32::MAX), Action::Host);
    }

    #[test]
    fn native_only_changes_two_millisecond_waits() {
        for audio in [false, true] {
            assert_eq!(action(Mode::Native, audio, 2), Action::NativeWait);
            for ms in [0, 1, 3, 10, u32::MAX] {
                assert_eq!(action(Mode::Native, audio, ms), action(Mode::All, audio, ms));
            }
        }
    }

    #[test]
    fn mixer_sleep_sample_counts_slow_waits() {
        let mut sample = SleepSample::default();
        for us in [2_000, 6_000, 6_001, 10_000, 10_001] {
            sample.record(us);
        }
        assert_eq!((sample.calls, sample.total_us, sample.max_us), (5, 34_002, 10_001));
        assert_eq!((sample.over_6ms, sample.over_10ms), (3, 1));
    }
}
