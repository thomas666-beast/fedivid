// src/lib/messageBus.js
import { on } from './realtime'

const subscribers = new Set()
const seen = new Set()   // recent message ids, used to drop duplicates

function dispatch(msg) {
  if (msg && msg.id != null) {
    if (seen.has(msg.id)) return
    seen.add(msg.id)
    if (seen.size > 200) seen.delete(seen.values().next().value)
  }
  for (const fn of [...subscribers]) {
    try { fn(msg) } catch (e) { console.error('[messageBus]', e) }
  }
}

// New path: messages that arrive over the shared realtime socket.
on('message', dispatch)

// Old path: App.vue still calls this from its own openMessageSocket handler.
export function emitMessage(msg) {
  dispatch(msg)
}

// Subscribe to incoming direct messages. Returns an unsubscribe function.
export function onMessage(fn) {
  subscribers.add(fn)
  return () => subscribers.delete(fn)
}
