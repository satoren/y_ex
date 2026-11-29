use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use rustler::env::{OwnedEnv, SavedTerm};
use rustler::{Atom, Encoder, Env, LocalPid, NifResult, OwnedBinary, ResourceArc, Term};

use crate::{
    atoms, awareness::NifAwarenessUpdateSummary, error::ArgumentError, term_box::TermBox,
    wrap::SliceIntoBinary,
};

/// `Yex.EventBuffer`: events kept for whoever takes them, instead of sent to a mailbox.
/// Elixir holds the resource itself, not a struct around it: decoding a struct costs map
/// lookups, and a worker takes its buffer after every callback.
///
/// A process that changes a document and handles the events of its change before its next
/// message would otherwise have to pick them out of its mailbox, where they land behind
/// every message already queued.
///
/// Updates and awareness summaries are kept as native data. Origins are turned into terms
/// when the event happens: an undo manager origin can only be resolved during the undo or
/// redo, and decoding an origin later could give stale resource terms, since the encoded
/// origin does not keep its resources alive. An atom (`nil` included) or a pid, the usual
/// origins, is kept as such; any other term is saved in the buffer's own environment.
pub struct EventBuffer {
    /// The process that created the buffer, the only one that may subscribe with it and take
    /// its events: the subscriptions live in its process dictionary, so the buffer stops
    /// filling when it dies, and the order of its events holds for it. An event that happens
    /// in another process (a change through a subdocument reference held by another
    /// document's worker) sends it `{:yex_event_buffer, buffer}`, since nothing else would
    /// make it take the event.
    owner: LocalPid,
    inner: Mutex<Buffer>,
    /// Whether `inner` holds events, so taking none costs no lock.
    pending: AtomicBool,
    /// Whether the owner was sent the message since it last took the events: one is
    /// enough, whoever pushed the events before it. Kept apart from `pending`, which the
    /// owner's own events set without sending anything.
    notified: AtomicBool,
}

#[rustler::resource_impl]
impl rustler::Resource for EventBuffer {}

struct Buffer {
    /// Holds the saved origins.
    env: OwnedEnv,
    /// Whether `env` holds any, so that taking events clears it only then.
    saved: bool,
    /// A queue, so that taking a batch does not move the events after it.
    events: VecDeque<Event>,
}

struct Event {
    tag: Atom,
    data: Data,
    origin: Origin,
    metadata: Metadata,
}

enum Data {
    Update(OwnedBinary),
    Summary(NifAwarenessUpdateSummary),
}

enum Origin {
    Atom(Atom),
    Pid(LocalPid),
    Saved(SavedTerm),
}

/// What an event carries, as the observer gets it.
pub(crate) enum Payload<'a> {
    Update(&'a [u8]),
    Summary(NifAwarenessUpdateSummary),
}

/// A subscription's metadata, the fourth element of its events.
#[derive(Clone)]
enum Metadata {
    Atom(Atom),
    Term(Arc<TermBox>),
}

impl Metadata {
    fn new(term: Term<'_>) -> Self {
        match term.decode::<Atom>() {
            Ok(atom) => Metadata::Atom(atom),
            Err(_) => Metadata::Term(Arc::new(TermBox::new(term))),
        }
    }

    fn get<'a>(&self, env: Env<'a>) -> Term<'a> {
        match self {
            Metadata::Atom(atom) => atom.encode(env),
            Metadata::Term(term) => term.get(env),
        }
    }
}

/// Where an observer delivers its events: to `pid` as messages, or to a buffer.
pub(crate) struct Delivery {
    pid: LocalPid,
    metadata: Metadata,
    buffer: Option<ResourceArc<EventBuffer>>,
}

impl Delivery {
    /// `pid` is the subscribing process, which keeps the subscription. Raises
    /// `ArgumentError` for a buffer it did not create.
    pub(crate) fn new(
        pid: LocalPid,
        metadata: Term<'_>,
        buffer: Option<ResourceArc<EventBuffer>>,
    ) -> NifResult<Self> {
        if let Some(buffer) = &buffer {
            if buffer.owner != pid {
                return Err(ArgumentError::raise(
                    "a Yex.EventBuffer can only be subscribed with by the process that created it",
                ));
            }
        }
        Ok(Delivery {
            pid,
            metadata: Metadata::new(metadata),
            buffer,
        })
    }

    /// Delivers `{tag, payload, origin, metadata}`.
    pub(crate) fn deliver(&self, env: Env<'_>, tag: Atom, payload: Payload<'_>, origin: Term<'_>) {
        match &self.buffer {
            Some(buffer) => EventBuffer::push(buffer, env, tag, payload, origin, &self.metadata),
            None => {
                let data = match payload {
                    Payload::Update(update) => SliceIntoBinary::new(update).encode(env),
                    Payload::Summary(summary) => summary.encode(env),
                };
                let _ = env.send(&self.pid, (tag, data, origin, self.metadata.get(env)));
            }
        }
    }
}

/// The most events one take returns.
const TAKE_BATCH: usize = 1024;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl EventBuffer {
    fn new(owner: LocalPid) -> Self {
        EventBuffer {
            owner,
            inner: Mutex::new(Buffer {
                env: OwnedEnv::new(),
                saved: false,
                events: VecDeque::new(),
            }),
            pending: AtomicBool::new(false),
            notified: AtomicBool::new(false),
        }
    }

    fn push(
        this: &ResourceArc<Self>,
        env: Env<'_>,
        tag: Atom,
        payload: Payload<'_>,
        origin: Term<'_>,
        metadata: &Metadata,
    ) {
        let data = match payload {
            Payload::Update(update) => Data::Update(OwnedBinary::from_slice(update)),
            Payload::Summary(summary) => Data::Summary(summary),
        };
        let mut buffer = lock(&this.inner);
        let origin = if let Ok(atom) = origin.decode::<Atom>() {
            Origin::Atom(atom)
        } else if let Ok(pid) = origin.decode::<LocalPid>() {
            Origin::Pid(pid)
        } else {
            buffer.saved = true;
            Origin::Saved(buffer.env.save(origin))
        };
        buffer.events.push_back(Event {
            tag,
            data,
            origin,
            metadata: metadata.clone(),
        });
        this.pending.store(true, Ordering::Release);
        let notify = env.pid() != this.owner && !this.notified.swap(true, Ordering::AcqRel);
        drop(buffer);
        // One message until the owner takes the events: it takes all of them.
        if notify {
            let _ = env.send(&this.owner, (atoms::yex_event_buffer(), this));
        }
    }

    /// The number of events in the buffer.
    fn size(&self) -> usize {
        if !self.pending.load(Ordering::Acquire) {
            return 0;
        }
        lock(&self.inner).events.len()
    }

    /// Drops the events without turning them into terms, and returns how many there were.
    fn clear(&self) -> usize {
        if !self.pending.load(Ordering::Acquire) {
            return 0;
        }
        let mut buffer = lock(&self.inner);
        let events = std::mem::take(&mut buffer.events);
        self.pending.store(false, Ordering::Release);
        self.notified.store(false, Ordering::Release);
        if buffer.saved {
            buffer.saved = false;
            buffer.env.clear();
        }
        drop(buffer);
        // The updates are freed outside the lock.
        events.len()
    }

    /// Takes the events, in the order they happened, as `{tag, data, origin, metadata}`.
    fn take<'a>(&self, env: Env<'a>) -> Vec<Term<'a>> {
        if !self.pending.load(Ordering::Acquire) {
            return Vec::new();
        }
        let mut buffer = lock(&self.inner);
        // At most a batch at a time, so that one call holds the lock and its scheduler for a
        // bounded time; take again until it returns no event.
        let batch = buffer.events.len().min(TAKE_BATCH);
        let events: Vec<Event> = buffer.events.drain(..batch).collect();
        let emptied = buffer.events.is_empty();
        if emptied {
            self.pending.store(false, Ordering::Release);
            self.notified.store(false, Ordering::Release);
        }
        let terms = events
            .into_iter()
            .map(|event| {
                let data = match event.data {
                    Data::Update(update) => update.release(env).encode(env),
                    Data::Summary(summary) => summary.encode(env),
                };
                let origin = match event.origin {
                    Origin::Atom(atom) => atom.encode(env),
                    Origin::Pid(pid) => pid.encode(env),
                    Origin::Saved(origin) => buffer.env.run(|saved| origin.load(saved).in_env(env)),
                };
                (event.tag, data, origin, event.metadata.get(env)).encode(env)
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
fn event_buffer_new(env: Env<'_>) -> ResourceArc<EventBuffer> {
    ResourceArc::new(EventBuffer::new(env.pid()))
}

/// Raises `ArgumentError` outside the process that created the buffer.
#[rustler::nif]
fn event_buffer_take<'a>(
    env: Env<'a>,
    buffer: ResourceArc<EventBuffer>,
) -> NifResult<Vec<Term<'a>>> {
    if env.pid() != buffer.owner {
        return Err(ArgumentError::raise(
            "a Yex.EventBuffer can only be taken from by the process that created it",
        ));
    }
    Ok(buffer.take(env))
}

/// Raises `ArgumentError` outside the process that created the buffer.
#[rustler::nif]
fn event_buffer_clear(env: Env<'_>, buffer: ResourceArc<EventBuffer>) -> NifResult<usize> {
    if env.pid() != buffer.owner {
        return Err(ArgumentError::raise(
            "a Yex.EventBuffer can only be cleared by the process that created it",
        ));
    }
    Ok(buffer.clear())
}

#[rustler::nif]
fn event_buffer_size(buffer: ResourceArc<EventBuffer>) -> usize {
    buffer.size()
}
