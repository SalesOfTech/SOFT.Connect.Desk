use std::time::{Duration, Instant};

const SCOPED_LIMIT: Duration = Duration::from_secs(2 * 60);

pub(crate) enum InputBlockMode {
    Manual,
    Scoped { expires: Instant },
}

impl InputBlockMode {
    pub(crate) fn can_start(scoped: bool, ordinary_desktop: impl FnOnce() -> bool) -> bool {
        !scoped || ordinary_desktop()
    }

    pub(crate) fn begin(scoped: bool, now: Instant) -> Self {
        if scoped {
            Self::Scoped { expires: now + SCOPED_LIMIT }
        } else {
            Self::Manual
        }
    }

    pub(crate) fn is_scoped(&self) -> bool {
        matches!(self, Self::Scoped { .. })
    }

    pub(crate) fn should_release(&self, now: Instant, ordinary_desktop: impl FnOnce() -> bool) -> bool {
        matches!(self, Self::Scoped { expires } if now >= *expires || !ordinary_desktop())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scoped_lock_cannot_start_on_a_protected_desktop() {
        assert!(!InputBlockMode::can_start(true, || false));
        assert!(InputBlockMode::can_start(true, || true));
    }

    #[test]
    fn scoped_lock_expires_even_if_the_operator_stops() {
        let now = Instant::now();
        let lock = InputBlockMode::begin(true, now);
        assert!(lock.is_scoped());
        assert!(!lock.should_release(now + SCOPED_LIMIT - Duration::from_millis(1), || true));
        assert!(lock.should_release(now + SCOPED_LIMIT, || true));
    }

    #[test]
    fn scoped_lock_is_released_off_the_ordinary_desktop() {
        let now = Instant::now();
        let lock = InputBlockMode::begin(true, now);
        assert!(lock.should_release(now, || false));
        assert!(!lock.should_release(now, || true));
    }

    #[test]
    fn manual_control_does_not_use_the_mcp_lock_policy() {
        let now = Instant::now();
        let lock = InputBlockMode::begin(false, now);
        assert!(InputBlockMode::can_start(false, || panic!("manual lock has no MCP check")));
        assert!(!lock.is_scoped());
        assert!(!lock.should_release(now + SCOPED_LIMIT, || panic!("manual lock has no MCP check")));
    }
}
