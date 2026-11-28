use std::{collections::HashMap, sync::Mutex};

use crate::error::Error;
use crate::sink::EventSink;
use crate::subscription::{AwarenessEvent, NifSubscription, SubscriptionKey};
use crate::term_box::TermBox;
use crate::utils::{client_id, origin_to_term, term_to_origin_binary};
use crate::{
    atoms,
    wrap::{NifWrap, SliceIntoBinary},
    NifAny, NifDoc, ENV,
};
use rustler::{
    Atom, Binary, Encoder, Env, LocalPid, NifMap, NifResult, NifStruct, ResourceArc, Term,
};
use yrs::{block::ClientID, sync::Awareness, updates::encoder::Encode};

pub type AwarenessResource = NifWrap<Mutex<Awareness>>;
#[rustler::resource_impl]
impl rustler::Resource for AwarenessResource {}

#[derive(NifStruct)]
#[module = "Yex.Awareness"]
pub struct NifAwareness {
    pub reference: ResourceArc<AwarenessResource>,
    doc: NifDoc,
}

impl NifAwareness {
    pub(crate) fn lock(&self) -> std::sync::MutexGuard<'_, Awareness> {
        self.reference
            .0
            .lock()
            .unwrap_or_else(|err| err.into_inner())
    }
}

#[derive(NifMap)]
pub(crate) struct NifAwarenessUpdateSummary {
    /// New clients added as part of the update.
    pub added: Vec<u64>,
    /// Existing clients that have been changed by the update.
    pub updated: Vec<u64>,
    /// Existing clients that have been removed by the update.
    pub removed: Vec<u64>,
}

fn client_ids_to_u64(ids: &[ClientID]) -> Vec<u64> {
    ids.iter().map(ClientID::get).collect()
}

#[rustler::nif]
fn awareness_new(doc: NifDoc) -> NifAwareness {
    let awareness = Awareness::new(doc.reference.doc.clone());
    let resource = AwarenessResource::from(Mutex::new(awareness));
    NifAwareness {
        reference: ResourceArc::new(resource),
        doc,
    }
}

#[rustler::nif]
fn awareness_client_id(awareness: NifAwareness) -> u64 {
    awareness.lock().client_id().get()
}
#[rustler::nif]
fn awareness_get_client_ids(awareness: NifAwareness) -> Vec<u64> {
    awareness
        .lock()
        .iter()
        .filter_map(|(id, state)| {
            if state.data.is_some() {
                Some(id.get())
            } else {
                None
            }
        })
        .collect()
}
#[rustler::nif]
fn awareness_get_states(awareness: NifAwareness) -> HashMap<u64, NifAny> {
    awareness
        .lock()
        .iter()
        .filter_map(|(id, state)| {
            if let Some(data) = state.data {
                match serde_json::from_str::<yrs::Any>(&data) {
                    Ok(any) => Some((id.get(), any.into())),
                    Err(_) => None,
                }
            } else {
                None
            }
        })
        .collect()
}

#[rustler::nif]
fn awareness_get_local_state(awareness: NifAwareness) -> Option<NifAny> {
    awareness.lock().local_state().map(|a: yrs::Any| a.into())
}
#[rustler::nif]
fn awareness_set_local_state(
    env: Env<'_>,
    awareness: NifAwareness,
    json: NifAny,
) -> NifResult<Atom> {
    ENV.set(&mut env.clone(), || {
        awareness
            .lock()
            .set_local_state(json.0)
            .map(|_| atoms::ok())
            .map_err(|e| Error::from(e).into())
    })
}

#[rustler::nif]
fn awareness_clean_local_state(env: Env<'_>, awareness: NifAwareness) -> NifResult<Atom> {
    ENV.set(&mut env.clone(), || {
        awareness.lock().clean_local_state();
        Ok(atoms::ok())
    })
}

#[rustler::nif]
fn awareness_monitor_update(
    awareness: NifAwareness,
    pid: LocalPid,
    metadata: Term<'_>,
) -> NifSubscription {
    let (sub_key, state) = SubscriptionKey::new((pid, TermBox::new(metadata)));
    awareness
        .lock()
        .on_update(sub_key.key.clone(), move |_awareness, event, origin| {
            let Some(state) = state.get() else {
                return;
            };
            let (pid, metadata) = &*state;
            let summary = NifAwarenessUpdateSummary {
                added: client_ids_to_u64(event.added()),
                updated: client_ids_to_u64(event.updated()),
                removed: client_ids_to_u64(event.removed()),
            };
            ENV.with(|env| {
                let metadata = metadata.get(*env);
                let _ = env.send(
                    pid,
                    (
                        atoms::awareness_update(),
                        summary,
                        origin_to_term(env, origin),
                        metadata,
                    ),
                );
            })
        });
    NifSubscription::new(
        sub_key.awareness(awareness.reference.clone(), AwarenessEvent::Update),
        awareness.doc.clone(),
    )
}

#[rustler::nif]
fn awareness_monitor_change(
    awareness: NifAwareness,
    pid: LocalPid,
    metadata: Term<'_>,
) -> NifSubscription {
    let (sub_key, state) = SubscriptionKey::new((pid, TermBox::new(metadata)));
    awareness
        .lock()
        .on_change(sub_key.key.clone(), move |_awareness, event, origin| {
            let Some(state) = state.get() else {
                return;
            };
            let (pid, metadata) = &*state;
            let summary = NifAwarenessUpdateSummary {
                added: client_ids_to_u64(event.added()),
                updated: client_ids_to_u64(event.updated()),
                removed: client_ids_to_u64(event.removed()),
            };
            ENV.with(|env| {
                let metadata = metadata.get(*env);
                let _ = env.send(
                    pid,
                    (
                        atoms::awareness_change(),
                        summary,
                        origin_to_term(env, origin),
                        metadata,
                    ),
                );
            })
        });
    NifSubscription::new(
        sub_key.awareness(awareness.reference.clone(), AwarenessEvent::Change),
        awareness.doc.clone(),
    )
}

/// `awareness_monitor_update` and `awareness_monitor_change` for the document's worker:
/// the events go to `sink`, as `{:awareness_update | :awareness_change, summary, origin}`,
/// instead of the mailbox.
#[rustler::nif]
fn awareness_monitor_sink(
    awareness: NifAwareness,
    sink: ResourceArc<EventSink>,
    update: bool,
    change: bool,
) -> Vec<NifSubscription> {
    let summary = |event: &yrs::sync::awareness::Event| NifAwarenessUpdateSummary {
        added: client_ids_to_u64(event.added()),
        updated: client_ids_to_u64(event.updated()),
        removed: client_ids_to_u64(event.removed()),
    };
    let mut subs = Vec::new();
    if update {
        let (sub_key, state) = SubscriptionKey::new(sink.clone());
        awareness
            .lock()
            .on_update(sub_key.key.clone(), move |_awareness, event, origin| {
                let Some(sink) = state.get() else {
                    return;
                };
                ENV.with(|env| {
                    let origin = origin_to_term(env, origin);
                    sink.push_awareness_update(*env, summary(event), origin)
                })
            });
        subs.push(NifSubscription::new(
            sub_key.awareness(awareness.reference.clone(), AwarenessEvent::Update),
            awareness.doc.clone(),
        ));
    }
    if change {
        let (sub_key, state) = SubscriptionKey::new(sink);
        awareness
            .lock()
            .on_change(sub_key.key.clone(), move |_awareness, event, origin| {
                let Some(sink) = state.get() else {
                    return;
                };
                ENV.with(|env| {
                    let origin = origin_to_term(env, origin);
                    sink.push_awareness_change(*env, summary(event), origin)
                })
            });
        subs.push(NifSubscription::new(
            sub_key.awareness(awareness.reference.clone(), AwarenessEvent::Change),
            awareness.doc.clone(),
        ));
    }
    subs
}

#[rustler::nif]
pub fn awareness_encode_update_v1(
    env: Env<'_>,
    awareness: NifAwareness,
    clients: Option<Vec<u64>>,
) -> NifResult<Term<'_>> {
    let awareness = awareness.lock();
    let update = if let Some(clients) = clients {
        let clients = clients
            .into_iter()
            .map(client_id)
            .collect::<NifResult<Vec<_>>>()?;
        awareness
            .update_with_clients(clients)
            .map_err(Error::from)?
    } else {
        awareness.update().map_err(Error::from)?
    };

    Ok((
        atoms::ok(),
        SliceIntoBinary::new(update.encode_v1().as_slice()),
    )
        .encode(env))
}
#[rustler::nif]
pub fn awareness_apply_update_v1(
    env: Env<'_>,
    awareness: NifAwareness,
    update: Binary,
    origin: Term<'_>,
) -> NifResult<Atom> {
    ENV.set(&mut env.clone(), || {
        let update = crate::wire::awareness_update_v1(update.as_slice())?;

        let mut awareness = awareness.lock();
        if let Some(origin) = term_to_origin_binary(origin) {
            awareness
                .apply_update_with(update, origin.as_slice())
                .map(|_| atoms::ok())
                .map_err(|e| Error::from(e).into())
        } else {
            awareness
                .apply_update(update)
                .map(|_| atoms::ok())
                .map_err(|e| Error::from(e).into())
        }
    })
}
#[rustler::nif]
pub fn awareness_remove_states(
    env: Env<'_>,
    awareness: NifAwareness,
    clients: Vec<u64>,
) -> NifResult<()> {
    // Validate every id before removing any, so a bad id leaves all states in place.
    let clients = clients
        .into_iter()
        .map(client_id)
        .collect::<NifResult<Vec<_>>>()?;
    ENV.set(&mut env.clone(), || {
        let mut awareness = awareness.lock();
        for id in clients {
            awareness.remove_state(id);
        }
    });
    Ok(())
}

#[cfg(test)]
#[allow(clippy::disallowed_methods)]
mod tests {
    use crate::utils::MAX_CLIENT_ID;
    use yrs::encoding::read::Error as ReadError;
    use yrs::encoding::write::Write;
    use yrs::sync::awareness::AwarenessUpdate;
    use yrs::updates::decoder::Decode;

    fn encode(entries: &[(u64, u32, &str)]) -> Vec<u8> {
        let mut buf = Vec::new();
        buf.write_var(entries.len());
        for (client, clock, json) in entries {
            buf.write_var(*client);
            buf.write_var(*clock);
            buf.write_string(json);
        }
        buf
    }

    #[test]
    fn decodes_like_yrs() {
        let bytes = encode(&[(1, 3, "{\"a\":1}"), (MAX_CLIENT_ID, 1, "null")]);
        let ours = crate::wire::awareness_update_v1(&bytes).unwrap();
        let theirs = AwarenessUpdate::decode_v1(&bytes).unwrap();
        assert_eq!(ours, theirs);
    }

    #[test]
    fn rejects_client_ids_of_2_pow_53_or_more() {
        for client in [MAX_CLIENT_ID + 1, (1 << 53) + 7, u64::MAX] {
            let bytes = encode(&[(1, 1, "{}"), (client, 2, "null")]);
            assert!(matches!(
                crate::wire::awareness_update_v1(&bytes),
                Err(crate::error::Error::Encoding(ReadError::Custom(_)))
            ));
        }
    }

    #[test]
    fn truncated_input_is_an_error() {
        let bytes = encode(&[(1, 1, "{}")]);
        assert!(crate::wire::awareness_update_v1(&bytes[..bytes.len() - 1]).is_err());
    }
}
