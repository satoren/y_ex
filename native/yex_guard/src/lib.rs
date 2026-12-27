//! Tells a process that a handle is gone.
//!
//! A handle of a document (or a subscription, undo manager, awareness) carries one of
//! these. When its last copy is garbage-collected, in whatever process or table it was,
//! the process behind it gets the message the guard was made with.

use rustler::env::{OwnedEnv, SavedTerm};
use rustler::{Env, LocalPid, Resource, ResourceArc, Term};
use std::sync::Mutex;

pub struct Guard {
    pid: LocalPid,
    msg: SavedTerm,
    env: Mutex<OwnedEnv>,
}

// SAFETY: `msg` only names a term of `env`, which may move between threads itself. It is
// read once, by the destructor, which owns the whole guard then.
unsafe impl Send for Guard {}
unsafe impl Sync for Guard {}

#[rustler::resource_impl]
impl Resource for Guard {
    const IMPLEMENTS_DESTRUCTOR: bool = true;

    fn destructor(self, env: Env<'_>) {
        let owned = self.env.into_inner().unwrap_or_else(|e| e.into_inner());
        owned.run(|from| {
            // fails when the process is gone already
            let _ = env.send(&self.pid, self.msg.load(from).in_env(env));
        });
    }
}

#[rustler::nif]
fn new(pid: LocalPid, msg: Term<'_>) -> ResourceArc<Guard> {
    let env = OwnedEnv::new();
    let msg = env.save(msg);
    ResourceArc::new(Guard {
        pid,
        msg,
        env: Mutex::new(env),
    })
}

rustler::init!("Elixir.Yex.Pure.Guard.Native");
