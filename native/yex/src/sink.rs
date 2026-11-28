use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard};

use rustler::env::{OwnedEnv, SavedTerm};
use rustler::{Atom, Encoder, Env, LocalPid, OwnedBinary, ResourceArc, Term};

use crate::{atoms, awareness::NifAwarenessUpdateSummary};

/// Events kept for the process that owns a document, instead of sent to its mailbox.
///
/// A `Yex.DocServer` worker handles the events a change causes before its next message.
/// Sent to its mailbox, they would land behind every message already queued, and handling
/// them first would take a selective receive scanning the whole queue. Its observers put
/// them here instead, and the worker takes them after each callback.
///
/// The update and the awareness summary are kept as native data. The origin is turned into
/// a term when the event happens: an undo manager origin can only be resolved during the
/// undo or redo, and decoding an origin later could give stale resource terms, since the
/// encoded origin does not keep its resources alive. An atom (`nil` included) or a pid, the
/// usual origins, is kept as such; any other term is saved in the sink's own environment.
pub struct EventSink {
    /// The process that takes the events. An event that happens in another process (a
    /// change through a subdocument reference held by another document's worker) wakes it
    /// with `:__yex_event_sink_wake`, since nothing else would make it take the event.
    owner: LocalPid,
    inner: Mutex<Buffer>,
    /// Whether `inner` holds events, so taking none costs no lock.
    pending: AtomicBool,
    /// Whether the owner was woken since it last took the events: one wake-up is enough,
    /// whoever pushed the events before it. Kept apart from `pending`, which the owner's own
    /// events set without waking it.
    notified: AtomicBool,
}

struct Buffer {
    /// Holds the saved origins.
    env: OwnedEnv,
    /// Whether `env` holds any, so that taking events clears it only then.
    saved: bool,
    events: Vec<Event>,
}

enum Origin {
    Atom(Atom),
    Pid(LocalPid),
    Saved(SavedTerm),
}

enum Event {
    UpdateV1 {
        update: OwnedBinary,
        origin: Origin,
    },
    AwarenessUpdate {
        summary: NifAwarenessUpdateSummary,
        origin: Origin,
    },
    AwarenessChange {
        summary: NifAwarenessUpdateSummary,
        origin: Origin,
    },
}

#[rustler::resource_impl]
impl rustler::Resource for EventSink {}

/// The most events one take returns.
const TAKE_BATCH: usize = 1024;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl EventSink {
    fn new(owner: LocalPid) -> Self {
        EventSink {
            owner,
            inner: Mutex::new(Buffer {
                env: OwnedEnv::new(),
                saved: false,
                events: Vec::new(),
            }),
            pending: AtomicBool::new(false),
            notified: AtomicBool::new(false),
        }
    }

    fn push(&self, env: Env<'_>, origin: Term<'_>, event: impl FnOnce(Origin) -> Event) {
        let mut buffer = lock(&self.inner);
        let origin = if let Ok(atom) = origin.decode::<Atom>() {
            Origin::Atom(atom)
        } else if let Ok(pid) = origin.decode::<LocalPid>() {
            Origin::Pid(pid)
        } else {
            buffer.saved = true;
            Origin::Saved(buffer.env.save(origin))
        };
        buffer.events.push(event(origin));
        self.pending.store(true, Ordering::Release);
        let wake = env.pid() != self.owner && !self.notified.swap(true, Ordering::AcqRel);
        drop(buffer);
        // One wake-up until the owner takes the events: it takes all of them.
        if wake {
            let _ = env.send(&self.owner, atoms::event_sink_wake());
        }
    }

    pub(crate) fn push_update_v1(&self, env: Env<'_>, update: &[u8], origin: Term<'_>) {
        self.push(env, origin, |origin| Event::UpdateV1 {
            update: OwnedBinary::from_slice(update),
            origin,
        });
    }

    pub(crate) fn push_awareness_update(
        &self,
        env: Env<'_>,
        summary: NifAwarenessUpdateSummary,
        origin: Term<'_>,
    ) {
        self.push(env, origin, |origin| Event::AwarenessUpdate {
            summary,
            origin,
        });
    }

    pub(crate) fn push_awareness_change(
        &self,
        env: Env<'_>,
        summary: NifAwarenessUpdateSummary,
        origin: Term<'_>,
    ) {
        self.push(env, origin, |origin| Event::AwarenessChange {
            summary,
            origin,
        });
    }

    /// Takes the events, in the order they happened, as `{tag, data, origin}` tuples.
    fn take<'a>(&self, env: Env<'a>) -> Vec<Term<'a>> {
        if !self.pending.load(Ordering::Acquire) {
            return Vec::new();
        }
        let mut buffer = lock(&self.inner);
        // At most a batch at a time, so that one call holds the lock and its scheduler for a
        // bounded time; the worker takes again until the sink is empty.
        let batch = buffer.events.len().min(TAKE_BATCH);
        let events: Vec<Event> = buffer.events.drain(..batch).collect();
        let emptied = buffer.events.is_empty();
        if emptied {
            self.pending.store(false, Ordering::Release);
            self.notified.store(false, Ordering::Release);
        }
        let load = |origin: Origin| match origin {
            Origin::Atom(atom) => atom.encode(env),
            Origin::Pid(pid) => pid.encode(env),
            Origin::Saved(origin) => buffer.env.run(|saved| origin.load(saved).in_env(env)),
        };
        let terms = events
            .into_iter()
            .map(|event| match event {
                Event::UpdateV1 { update, origin } => {
                    (atoms::update_v1(), update.release(env), load(origin)).encode(env)
                }
                Event::AwarenessUpdate { summary, origin } => {
                    (atoms::awareness_update(), summary, load(origin)).encode(env)
                }
                Event::AwarenessChange { summary, origin } => {
                    (atoms::awareness_change(), summary, load(origin)).encode(env)
                }
            })
            .collect();
        // Once every saved origin was copied out, free them.
        if emptied && buffer.saved {
            buffer.saved = false;
            buffer.env.clear();
        }
        terms
    }
}

#[rustler::nif]
fn event_sink_new(env: Env<'_>) -> ResourceArc<EventSink> {
    ResourceArc::new(EventSink::new(env.pid()))
}

#[rustler::nif]
fn event_sink_take<'a>(env: Env<'a>, sink: ResourceArc<EventSink>) -> Vec<Term<'a>> {
    sink.take(env)
}
