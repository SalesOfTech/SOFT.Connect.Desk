use std::time::{Duration, Instant};

const VIEW_LIMIT: Duration = Duration::from_secs(15 * 60);
const LOCK_CONFIRMATION_LIMIT: Duration = Duration::from_secs(20);
const CONTROL_LIMIT: Duration = Duration::from_secs(2 * 60);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    Viewing,
    Assisting { until: Instant },
    WaitingForLocalConfirmation { until: Instant },
    Controlling { until: Instant },
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum LeaseError {
    SessionNotShared,
    LockUnavailable,
    InvalidPhase,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Cleanup {
    None,
    // Older Support does not confirm the unblock. Closing the original connection
    // also lets Windows release input when the peer's input thread exits.
    UnblockAndClose,
}

pub(super) struct Lease<SessionId> {
    session: SessionId,
    view_until: Instant,
    phase: Phase,
}

impl<SessionId: Eq> Lease<SessionId> {
    pub(super) fn new(session: SessionId, now: Instant) -> Self {
        Self {
            session,
            view_until: now + VIEW_LIMIT,
            phase: Phase::Viewing,
        }
    }

    pub(super) fn can_view(&self, session: &SessionId, now: Instant) -> bool {
        &self.session == session && self.active_at(now)
    }

    pub(super) fn request_lock(
        &mut self,
        session: &SessionId,
        block_input_allowed: bool,
        now: Instant,
    ) -> Result<(), LeaseError> {
        if !self.can_view(session, now) {
            return Err(LeaseError::SessionNotShared);
        }
        if !block_input_allowed {
            return Err(LeaseError::LockUnavailable);
        }
        if self.phase != Phase::Viewing {
            return Err(LeaseError::InvalidPhase);
        }
        self.phase = Phase::WaitingForLocalConfirmation {
            until: now + LOCK_CONFIRMATION_LIMIT,
        };
        Ok(())
    }

    pub(super) fn allow_assisted_input(
        &mut self,
        session: &SessionId,
        keyboard_allowed: bool,
        now: Instant,
    ) -> Result<(), LeaseError> {
        if !self.can_view(session, now) {
            return Err(LeaseError::SessionNotShared);
        }
        if !keyboard_allowed {
            return Err(LeaseError::LockUnavailable);
        }
        if self.phase != Phase::Viewing {
            return Err(LeaseError::InvalidPhase);
        }
        self.phase = Phase::Assisting { until: now + CONTROL_LIMIT };
        Ok(())
    }

    // Only the Operator UI may call this, after the operator verifies the
    // physical input block on the test peer. It must not be a tool operation.
    pub(super) fn confirm_from_operator_ui(
        &mut self,
        session: &SessionId,
        now: Instant,
    ) -> Result<(), LeaseError> {
        if !self.can_view(session, now) {
            return Err(LeaseError::SessionNotShared);
        }
        if !matches!(self.phase, Phase::WaitingForLocalConfirmation { .. }) {
            return Err(LeaseError::InvalidPhase);
        }
        self.phase = Phase::Controlling {
            until: now + CONTROL_LIMIT,
        };
        Ok(())
    }

    pub(super) fn can_control(
        &self,
        session: &SessionId,
        keyboard_allowed: bool,
        now: Instant,
    ) -> bool {
        keyboard_allowed
            && self.can_view(session, now)
            && matches!(self.phase, Phase::Assisting { .. } | Phase::Controlling { .. })
    }

    pub(super) fn owns_input(&self, now: Instant) -> bool {
        self.active_at(now)
            && matches!(
                self.phase,
                Phase::WaitingForLocalConfirmation { .. } | Phase::Controlling { .. }
            )
    }

    pub(super) fn end_if_expired(&mut self, now: Instant) -> Cleanup {
        if self.active_at(now) {
            Cleanup::None
        } else {
            self.end()
        }
    }

    pub(super) fn end(&mut self) -> Cleanup {
        let previous = std::mem::replace(&mut self.phase, Phase::Closed);
        match previous {
            Phase::WaitingForLocalConfirmation { .. } | Phase::Controlling { .. } => {
                Cleanup::UnblockAndClose
            }
            Phase::Viewing | Phase::Assisting { .. } | Phase::Closed => Cleanup::None,
        }
    }

    fn active_at(&self, now: Instant) -> bool {
        now < self.view_until
            && match self.phase {
                Phase::Viewing => true,
                Phase::Assisting { until }
                | Phase::WaitingForLocalConfirmation { until }
                | Phase::Controlling { until } => {
                    now < until
                }
                Phase::Closed => false,
            }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_confirmed_session_can_receive_input() {
        let now = Instant::now();
        let mut lease = Lease::new(1, now);
        assert!(lease.can_view(&1, now));
        assert!(!lease.can_view(&2, now));
        assert!(!lease.can_control(&1, true, now));
        assert_eq!(
            lease.request_lock(&1, false, now),
            Err(LeaseError::LockUnavailable)
        );
        assert_eq!(lease.request_lock(&1, true, now), Ok(()));
        assert!(!lease.can_control(&1, true, now));
        assert_eq!(lease.confirm_from_operator_ui(&1, now), Ok(()));
        assert!(lease.can_control(&1, true, now));
        assert!(!lease.can_control(&2, true, now));
        assert!(!lease.can_control(&1, false, now));
    }

    #[test]
    fn abandoned_lock_request_requires_unblock_and_disconnect() {
        let now = Instant::now();
        let mut lease = Lease::new(1, now);
        assert_eq!(lease.request_lock(&1, true, now), Ok(()));
        let expired = now + LOCK_CONFIRMATION_LIMIT;
        assert_eq!(
            lease.confirm_from_operator_ui(&1, expired),
            Err(LeaseError::SessionNotShared)
        );
        assert_eq!(lease.end_if_expired(expired), Cleanup::UnblockAndClose);
        assert_eq!(lease.end(), Cleanup::None);
    }

    #[test]
    fn control_expires_and_cannot_be_renewed_by_an_input_request() {
        let now = Instant::now();
        let mut lease = Lease::new(1, now);
        assert_eq!(lease.request_lock(&1, true, now), Ok(()));
        assert_eq!(lease.confirm_from_operator_ui(&1, now), Ok(()));
        let expired = now + CONTROL_LIMIT;
        assert!(!lease.can_control(&1, true, expired));
        assert_eq!(lease.end_if_expired(expired), Cleanup::UnblockAndClose);
        assert!(!lease.can_view(&1, expired));
    }

    #[test]
    fn returning_control_does_not_change_the_other_session() {
        let now = Instant::now();
        let mut first = Lease::new(1, now);
        let second = Lease::new(2, now);
        assert_eq!(first.request_lock(&1, true, now), Ok(()));
        assert_eq!(first.confirm_from_operator_ui(&1, now), Ok(()));
        assert!(first.can_control(&1, true, now));
        assert!(!second.can_control(&2, true, now));
        assert_eq!(first.end(), Cleanup::UnblockAndClose);
        assert!(!first.can_view(&1, now));
        assert!(second.can_view(&2, now));
    }

    #[test]
    fn assistance_requires_local_permission_and_never_owns_physical_input() {
        let now = Instant::now();
        let mut lease = Lease::new(1, now);
        assert_eq!(lease.allow_assisted_input(&2, true, now), Err(LeaseError::SessionNotShared));
        assert_eq!(lease.allow_assisted_input(&1, false, now), Err(LeaseError::LockUnavailable));
        assert!(!lease.can_control(&1, true, now));
        assert_eq!(lease.allow_assisted_input(&1, true, now), Ok(()));
        assert!(lease.can_control(&1, true, now));
        assert!(!lease.owns_input(now));
        assert!(!lease.can_control(&2, true, now));
        assert_eq!(lease.request_lock(&1, true, now), Err(LeaseError::InvalidPhase));
        let expired = now + CONTROL_LIMIT;
        assert!(!lease.can_control(&1, true, expired));
        assert_eq!(lease.end_if_expired(expired), Cleanup::None);
    }
}
