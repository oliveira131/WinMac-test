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
//!
//! `WINMAC_SPIN_BACKOFF` (off in the code; the Mac launcher sets `1` on the
//! base M3 and M4, Apple family 9): a title thread other than an audio thread
//! that calls `Sleep(0)` or `SwitchToThread` back to back for longer than the
//! window (500 us, or the number of microseconds given) naps 100 us per call
//! until it does something else for over 1 ms. Each of those calls is only a
//! yield, which returns at once when no other thread waits for the core, so
//! a thread waiting that way kept a core busy and drew power the GPU shares
//! on a Mac without a fan. Audio threads keep their calls as they are.
#![allow(non_snake_case)]

use std::cell::Cell;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use crate::{HleModule, hle_export};

/// The switch.
pub(crate) const SWITCH: &str = "WINMAC_SLEEP_DIRECT";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Mode {
    Off,
    Audio,
    All,
}

pub(crate) fn parse(value: Option<&str>) -> Mode {
    match value {
        Some("audio") => Mode::Audio,
        Some("1") | Some("all") => Mode::All,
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

/// The backoff switch.
pub(crate) const BACKOFF: &str = "WINMAC_SPIN_BACKOFF";

/// A yield called more than this after the thread's last one returned starts a new run.
const RUN_GAP: Duration = Duration::from_millis(1);

/// `WINMAC_SPIN_BACKOFF`: how long a run of yields spins before it naps; `None` when off.
pub(crate) fn parse_backoff(value: Option<&str>) -> Option<Duration> {
    match value.map(str::trim)? {
        "" | "0" | "off" => None,
        "1" | "on" => Some(Duration::from_micros(500)),
        us => us
            .parse::<u64>()
            .ok()
            .filter(|us| (50..=100_000).contains(us))
            .map(Duration::from_micros),
    }
}

pub(crate) fn backoff() -> Option<Duration> {
    static WINDOW: OnceLock<Option<Duration>> = OnceLock::new();
    *WINDOW.get_or_init(|| {
        let window = parse_backoff(std::env::var(BACKOFF).ok().as_deref());
        if let Some(window) = window {
            tracing::info!(
                window_us = window.as_micros() as u64,
                "{BACKOFF}: the title's Sleep(0) and SwitchToThread loops nap 100 us per call \
                 past the window"
            );
        }
        window
    })
}

/// A thread's run of back-to-back yields: when it began, and when its last call returned.
pub(crate) type Run = Option<(Instant, Instant)>;

/// The run after a yield called at `now`, and whether this call naps.
pub(crate) fn step(run: Run, now: Instant, window: Duration) -> (Run, bool) {
    let start = match run {
        Some((start, last)) if now.saturating_duration_since(last) <= RUN_GAP => start,
        _ => now,
    };
    (Some((start, now)), now.saturating_duration_since(start) >= window)
}

thread_local! {
    static AUDIO: Cell<bool> = const { Cell::new(false) };
    static RUN: Cell<Run> = const { Cell::new(None) };
}

/// The calling thread mixes, decodes or writes the title's sound.
pub(crate) fn mark_audio_thread() {
    AUDIO.with(|a| a.set(true));
}

/// What a `Sleep(ms)` on this thread does.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Action {
    Host,
    Return,
    Wait,
}

pub(crate) fn action(mode: Mode, audio: bool, ms: u32) -> Action {
    match (mode, audio, ms) {
        (Mode::Off, ..) | (Mode::Audio, false, _) | (Mode::All, false, 0) => Action::Host,
        // INFINITE: a thread parking itself for good.
        (_, _, u32::MAX) => Action::Host,
        (_, true, 0) => Action::Return,
        _ => Action::Wait,
    }
}

/// `Sleep(ms)` for the title: the host's, or the one without the yield.
#[cfg(windows)]
pub(crate) fn sleep(ms: u32) {
    use windows_sys::Win32::System::Threading::{CreateEventW, Sleep, WaitForSingleObject};
    let audio = AUDIO.with(Cell::get);
    match action(mode(), audio, ms) {
        Action::Host => match backoff() {
            Some(window) if ms == 0 && !audio => {
                // SAFETY: the title's call, passed on.
                yield_or_nap(window, "Sleep(0)", || unsafe { Sleep(0) })
            }
            // SAFETY: as above.
            _ => unsafe { Sleep(ms) },
        },
        Action::Return => std::hint::spin_loop(),
        Action::Wait => {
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

/// A yield of a title thread that is not an audio thread: `yield_now` while the thread's run
/// is inside the window, a 100 us nap past it.
#[cfg(windows)]
fn yield_or_nap(window: Duration, call: &'static str, yield_now: impl FnOnce()) {
    use std::sync::atomic::{AtomicBool, Ordering};
    let (run, napping) = step(RUN.with(Cell::get), Instant::now(), window);
    if napping && nap() {
        static NAPPED: AtomicBool = AtomicBool::new(false);
        if !NAPPED.load(Ordering::Relaxed) && !NAPPED.swap(true, Ordering::Relaxed) {
            tracing::info!(
                call,
                "{BACKOFF}: a title thread yielded back to back past the window, napping 100 us \
                 per call"
            );
        }
    } else {
        yield_now();
    }
    RUN.with(|r| r.set(run.map(|(start, _)| (start, Instant::now()))));
}

/// Sleeps 100 us. Wine's `NtDelayExecution` takes a relative time in 100 ns units (negative)
/// and sleeps with a microsecond timer, where a timed `Sleep` or wait goes to whole
/// milliseconds. False when ntdll lacks it.
#[cfg(windows)]
fn nap() -> bool {
    type Delay = unsafe extern "system" fn(u8, *const i64) -> i32;
    let Some(address) = delay_address() else { return false };
    // SAFETY: ntdll's NtDelayExecution(BOOLEAN alertable, const LARGE_INTEGER *interval)
    // returns an NTSTATUS.
    let delay = unsafe { std::mem::transmute::<usize, Delay>(address) };
    let interval: i64 = -1000;
    // SAFETY: not alertable; the interval outlives the call.
    unsafe { delay(0, &interval) };
    true
}

/// ntdll's `NtDelayExecution`, looked up once: first while the modules are made, so a title
/// thread's first nap takes no loader lock.
#[cfg(windows)]
fn delay_address() -> Option<usize> {
    static DELAY: OnceLock<Option<usize>> = OnceLock::new();
    *DELAY.get_or_init(|| crate::host::function("ntdll.dll", "NtDelayExecution"))
}

/// The title's `SwitchToThread`, backed off as `Sleep(0)` is (`WINMAC_SPIN_BACKOFF`).
#[cfg(windows)]
extern "system" fn SwitchToThread() -> windows_sys::core::BOOL {
    use windows_sys::Win32::System::Threading::SwitchToThread as host_switch;
    match backoff() {
        Some(window) if !AUDIO.with(Cell::get) => {
            // A nap gave the core up as a switch would.
            let mut switched = 1;
            // SAFETY: the title's call, passed on.
            yield_or_nap(window, "SwitchToThread", || switched = unsafe { host_switch() });
            switched
        }
        // SAFETY: as above.
        _ => unsafe { host_switch() },
    }
}

#[cfg(windows)]
pub(crate) fn backoff_module() -> HleModule {
    if delay_address().is_none() {
        tracing::warn!("{BACKOFF}: ntdll has no NtDelayExecution, the title's yields stay");
    }
    HleModule {
        name: "spin_backoff",
        dlls: &["kernel32.dll", "kernelbase.dll", "api-ms-win-core-processthreads-*"],
        exports: vec![hle_export!(SwitchToThread)],
    }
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
    fn backoff_values() {
        for off in [None, Some(""), Some("0"), Some("off"), Some("49"), Some("100001"), Some("x")] {
            assert_eq!(parse_backoff(off), None, "{off:?}");
        }
        assert_eq!(parse_backoff(Some("1")), Some(Duration::from_micros(500)));
        assert_eq!(parse_backoff(Some(" 2000 ")), Some(Duration::from_micros(2000)));
    }

    #[test]
    fn a_run_naps_only_past_the_window_and_ends_after_a_gap() {
        let window = Duration::from_micros(500);
        let t0 = Instant::now();
        let at = |us| t0 + Duration::from_micros(us);
        let (run, nap) = step(None, at(0), window);
        assert!(!nap);
        // Back to back, each call returning a few microseconds later.
        let (run, nap) = step(run.map(|(s, _)| (s, at(5))), at(10), window);
        assert!(!nap);
        let (run, nap) = step(run.map(|(s, _)| (s, at(495))), at(500), window);
        assert!(nap, "500 us into the run");
        // A gap over 1 ms since the last call returned: a new run, spinning again.
        let (run, nap) = step(run.map(|(s, _)| (s, at(600))), at(1700), window);
        assert!(!nap);
        assert_eq!(run.map(|(s, _)| s), Some(at(1700)));
    }
}
