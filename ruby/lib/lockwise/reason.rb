# frozen_string_literal: true

module Lockwise
  # Why a run starts over or gives up.
  module Reason
    ANOTHER_RUN = 'another_run'
    LONG_BLOCKERS = 'long_blockers'
    WRAPAROUND_VACUUM = 'wraparound_vacuum'
    PRELOCK_TIMEOUT = 'prelock_timeout'
    WAITERS_BEHIND_WEAK_LOCK = 'waiters_behind_weak_lock'
    ATTEMPT_FAILED = 'attempt_failed'
    DEADLOCK = 'deadlock'
    ATTEMPTS_EXHAUSTED = 'attempts_exhausted'
  end
end
