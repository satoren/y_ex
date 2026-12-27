// Runs one scenario of Yex.YrsScenario on Yjs, as the body of Yex.Yjs.eval!/3 (see
// Yex.YjsScenario). `args` holds `config` and `ops`; tuples arrive as arrays and atoms as
// strings. Returns one observation per operation.
const { config, ops } = args
const ROOTS = [['t', 'getText'], ['a', 'getArray'], ['m', 'getMap'], ['x', 'getXmlFragment']]
const root = (doc, name) => doc[ROOTS.find(([n]) => n === name)[1]](name)

const value = (v) => {
  if (Array.isArray(v) && v[0] === '$type') {
    const [, kind, a, b] = v
    switch (kind) {
      case 'y_text': return new Y.Text(a)
      case 'y_array': return Y.Array.from(a.map(value))
      case 'y_map': return new Y.Map(Object.entries(a).map(([k, x]) => [k, value(x)]))
      case 'y_xml_text': return new Y.XmlText(a)
      case 'y_xml_el': {
        const el = new Y.XmlElement(a)
        if (b.length > 0) el.insert(0, b.map(value))
        return el
      }
    }
  }
  return v
}

const plain = (v) => {
  if (v instanceof Y.XmlText) return ['y_xml_text', plain(v.toDelta()), v.getAttributes()]
  if (v instanceof Y.Text) return ['y_text', plain(v.toDelta())]
  if (v instanceof Y.Array) return ['y_array', v.toArray().map(plain)]
  if (v instanceof Y.Map) return ['y_map', Object.fromEntries([...v.entries()].map(([k, x]) => [k, plain(x)]))]
  if (v instanceof Y.XmlElement) {
    return ['y_xml_el', v.nodeName, v.getAttributes(), v.toArray().map(plain)]
  }
  if (v instanceof Y.XmlFragment) return ['y_xml_frag', v.toArray().map(plain)]
  if (Array.isArray(v)) return v.map(plain)
  if (v !== null && typeof v === 'object') {
    return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, plain(x)]))
  }
  return v
}

const kinds = [
  [Y.XmlText, 'XmlText'], [Y.Text, 'Text'], [Y.Array, 'Array'], [Y.Map, 'Map'],
  [Y.XmlElement, 'XmlElement'], [Y.XmlFragment, 'XmlFragment']
]
// shared types inside events may be gone already: name the kind only
const evValue = (v) => {
  const kind = kinds.find(([type]) => v instanceof type)
  if (kind) return ['type', kind[1]]
  if (Array.isArray(v)) return v.map(evValue)
  if (v !== null && typeof v === 'object' && !(v instanceof Uint8Array)) {
    return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, evValue(x)]))
  }
  return v
}

const evKeys = (event) => Object.fromEntries([...event.changes.keys].map(([k, c]) => {
  const change = { action: c.action }
  if (c.action !== 'add') change.old_value = evValue(c.oldValue)
  if (c.action !== 'delete') {
    const t = event.target
    change.new_value = evValue(t instanceof Y.Map ? t.get(k) : t.getAttribute(k))
  }
  return [k, change]
}))

// Reading the delta of a text event deletes redundant formats from the document. Not
// here: the document must not depend on who looks.
const deltaOf = (event) => {
  const original = Y.Item.prototype.delete
  Y.Item.prototype.delete = () => {}
  try {
    return evValue(event.delta)
  } finally {
    Y.Item.prototype.delete = original
  }
}

const eventOf = (event) => {
  const t = event.target
  if (t instanceof Y.XmlText) return ['xml_text', event.path, deltaOf(event)]
  if (t instanceof Y.Text) return ['text', event.path, deltaOf(event)]
  if (t instanceof Y.Array) return ['array', event.path, evValue(event.changes.delta)]
  if (t instanceof Y.Map) return ['map', event.path, evKeys(event)]
  return ['xml', event.path, evValue(event.changes.delta), evKeys(event)]
}

let effects
const originName = (o) => o instanceof Y.UndoManager ? 'undo_manager' : (o ?? null)

const docs = config.client_ids.map((id, i) => {
  const doc = new Y.Doc({ gc: !config.skip_gc })
  doc.clientID = id
  for (const [name] of ROOTS) {
    root(doc, name).observeDeep((events, tr) => {
      effects.events.push([i, name, originName(tr.origin), events.map(eventOf)])
    })
  }
  const d = { doc, updates: [], um: null }
  doc.on('update', (u, origin) => {
    effects.updates.push([i, u, originName(origin)])
    d.updates.push(u)
  })
  const mode = config.undo[i]
  if (mode) {
    d.um = new Y.UndoManager(['t', 'a', 'm'].map((n) => root(doc, n)), {
      captureTimeout: 0,
      trackedOrigins: new Set([mode === 'tracked' ? 'me' : null])
    })
  }
  return d
})

const resolve = (doc, [name, ...steps]) =>
  steps.reduce((t, step) => t.get(step), root(doc, name))

const edit = (doc, [op, path, ...a]) => {
  const t = resolve(doc, path)
  switch (op) {
    case 'array_insert': case 'xml_insert': return t.insert(a[0], [value(a[1])])
    case 'array_insert_list': return t.insert(a[0], a[1].map(value))
    case 'array_delete': case 'xml_delete': return t.delete(a[0], a[1])
    case 'map_set': return t.set(a[0], value(a[1]))
    case 'map_delete': return t.delete(a[0])
    case 'xml_attr': return a[1] === null ? t.removeAttribute(a[0]) : t.setAttribute(a[0], a[1])
    case 'text_insert': return t.insert(a[0], a[1], a[2] ?? undefined)
    case 'text_embed': return t.insertEmbed(a[0], a[1])
    case 'text_delete': return t.delete(a[0], a[1])
    case 'text_format': return t.format(a[0], a[1], a[2])
    case 'text_delta': return t.applyDelta(a[0])
  }
  throw new Error(`unknown edit ${op}`)
}

const snapshot = (doc) => ({
  roots: Object.fromEntries(ROOTS.map(([n]) => [n, plain(root(doc, n))])),
  text: doc.getText('t').toString(),
  v1: Y.encodeStateAsUpdate(doc),
  v2: Y.encodeStateAsUpdateV2(doc),
  sv: Y.decodeStateVector(Y.encodeStateVector(doc)),
  pending: doc.store.pendingStructs ? Y.convertUpdateFormatV2ToV1(doc.store.pendingStructs.update) : null
})

const updateChecks = (updates, i) => {
  if (updates.length === 0) return null
  const merged = Y.mergeUpdates(updates)
  const v2 = Y.convertUpdateFormatV1ToV2(merged)
  const other = docs[i === 0 ? 1 : 0].doc
  return {
    merged,
    v2,
    back: Y.convertUpdateFormatV2ToV1(v2),
    sv: Y.decodeStateVector(Y.encodeStateVectorFromUpdate(merged)),
    meta: Y.parseUpdateMeta(merged),
    diff: Y.diffUpdate(merged, Y.encodeStateVector(other))
  }
}

const queue = []
const stickies = []

const exec = ([op, ...a]) => {
  effects = { events: [], updates: [] }
  switch (op) {
    case 'check':
      return docs.map(({ doc, updates }, i) => ({ ...snapshot(doc), updates: updateChecks(updates, i) }))
    case 'send': {
      const [from, to, ver] = a
      const sv = Y.encodeStateVector(docs[to].doc)
      const up = (ver === 'v1' ? Y.encodeStateAsUpdate : Y.encodeStateAsUpdateV2)(docs[from].doc, sv)
      queue.push([to, ver, up])
      return { held: Y.decodeStateVector(sv), up }
    }
    case 'deliver': {
      const [[to, ver, up]] = queue.splice(a[0], 1)
      ;(ver === 'v1' ? Y.applyUpdate : Y.applyUpdateV2)(docs[to].doc, up)
      return effects
    }
    case 'undo': {
      const { um } = docs[a[0]]
      if (a[1] === 'stop') um.stopCapturing()
      else um[a[1]]()
      return { ...effects, sizes: [um.undoStack.length, um.redoStack.length] }
    }
    case 'edit': {
      const { doc } = docs[a[0]]
      const [, origin, edits] = a
      doc.transact(() => edits.forEach((e) => edit(doc, e)), origin === 'none' ? null : origin)
      return effects
    }
    case 'sticky_new': {
      const [i, path, index, assoc] = a
      const { doc } = docs[i]
      const pos = Y.createRelativePositionFromTypeIndex(resolve(doc, path), index, assoc === 'before' ? -1 : 0)
      stickies.push([doc, pos])
      return { sticky: Y.encodeRelativePosition(pos) }
    }
    case 'sticky_get': {
      const [doc, pos] = stickies[a[0]]
      const abs = Y.createAbsolutePositionFromRelativePosition(pos, doc)
      return { index: abs && abs.index }
    }
  }
  throw new Error(`unknown operation ${op}`)
}

// evaluated at once: what comes back must not change with later operations
return ops.map((op) => {
  try {
    return exec(op)
  } catch (e) {
    return { raised: String(e.stack) }
  }
})
