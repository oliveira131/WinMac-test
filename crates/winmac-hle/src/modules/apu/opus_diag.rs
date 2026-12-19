use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};

pub(super) struct OpusDiag {
    commands: AtomicU64,
    total_us: AtomicU64,
    max_us: AtomicU64,
    tid: AtomicU32,
}

impl OpusDiag {
    pub(super) const fn new() -> Self {
        Self {
            commands: AtomicU64::new(0),
            total_us: AtomicU64::new(0),
            max_us: AtomicU64::new(0),
            tid: AtomicU32::new(0),
        }
    }

    pub(super) fn record(&self, us: u64, tid: u32) {
        self.commands.fetch_add(1, Ordering::Relaxed);
        self.total_us.fetch_add(us, Ordering::Relaxed);
        self.max_us.fetch_max(us, Ordering::Relaxed);
        self.tid.store(tid, Ordering::Relaxed);
    }

    pub(super) fn take(&self) -> (u64, u64, u64, u32) {
        // Fields may straddle adjacent reporting windows when a producer runs concurrently.
        (
            self.commands.swap(0, Ordering::Relaxed),
            self.total_us.swap(0, Ordering::Relaxed),
            self.max_us.swap(0, Ordering::Relaxed),
            self.tid.load(Ordering::Relaxed),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn collects_concurrent_commands_without_the_mixer_lock() {
        let metrics = OpusDiag::new();
        std::thread::scope(|scope| {
            for tid in 1..=4 {
                let metrics = &metrics;
                scope.spawn(move || {
                    for _ in 0..1_000 {
                        metrics.record(u64::from(tid), tid);
                    }
                });
            }
        });
        let (commands, total_us, max_us, tid) = metrics.take();
        assert_eq!((commands, total_us, max_us), (4_000, 10_000, 4));
        assert!((1..=4).contains(&tid));
        assert_eq!(metrics.take(), (0, 0, 0, tid));
    }
}
