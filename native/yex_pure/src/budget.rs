//! The time a NIF may hold a normal scheduler.
//!
//! The Elixir side sends inputs that look large to the dirty variants, but size alone does
//! not tell how much work an input is: a few bytes of a v2 update can describe 100,000
//! structs, and one struct can hold megabytes. So the normal variants stop when their time
//! is up and return `:dirty`, and Elixir calls the dirty variant, which starts over
//! without a limit.

use crate::{Fallback, R};
use std::cell::Cell;
use std::time::{Duration, Instant};

const LIMIT: Duration = Duration::from_millis(1);
/// Steps between two looks at the clock.
const STEPS: u32 = 64;
/// One copy of this many bytes is not worth starting.
const COPY_LIMIT: usize = 262_144;

#[derive(Clone, Copy)]
enum State {
    Unlimited,
    Until(Instant),
    Over,
}

thread_local! {
    static STATE: Cell<State> = const { Cell::new(State::Unlimited) };
    static COUNT: Cell<u32> = const { Cell::new(0) };
}

/// Runs `f` with the limit. None when it ran out of time.
pub fn limited<T>(start: Instant, f: impl FnOnce() -> R<T>) -> Option<R<T>> {
    /// Lifts the limit also when `f` panics.
    struct Lift;
    impl Drop for Lift {
        fn drop(&mut self) {
            STATE.set(State::Unlimited);
        }
    }

    STATE.set(State::Until(start + LIMIT));
    COUNT.set(0);
    let _lift = Lift;
    let r = f();
    match (STATE.get(), r) {
        (State::Over, Err(Fallback)) => None,
        (_, r) => Some(r),
    }
}

/// Counts `n` steps of work (a step is a struct, value or range, well below 1 µs to a few).
/// Fails when the time is up.
#[inline]
pub fn tick(n: u32) -> R<()> {
    let count = COUNT.get().saturating_add(n);
    if count < STEPS {
        COUNT.set(count);
        return Ok(());
    }
    COUNT.set(0);
    look()
}

#[cold]
fn look() -> R<()> {
    match STATE.get() {
        State::Unlimited => Ok(()),
        State::Until(end) if Instant::now() < end => Ok(()),
        _ => {
            STATE.set(State::Over);
            Err(Fallback)
        }
    }
}

/// To be called before `n` bytes are copied or scanned.
#[inline]
pub fn bytes(n: usize) -> R<()> {
    if n > COPY_LIMIT && !matches!(STATE.get(), State::Unlimited) {
        STATE.set(State::Over);
        return Err(Fallback);
    }
    tick((n / 4096) as u32)
}
