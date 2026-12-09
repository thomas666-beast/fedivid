// src/lib/realtime.js
import { ref } from 'vue'

const API_BASE = import.meta.env.VITE_API_BASE_URL || ''

// 'closed' | 'connecting' | 'open' — other files can read this
export const connection = ref('closed')

const listeners = new Map() // event type -> Set of callbacks

let ws = null
let wanted = false      // true while the app wants a live connection
let attempt = 0         // consecutive failed attempts, drives backoff
let everOpen = false    // lets us tell a first connect from a reconnect
let retryTimer = null
let pingTimer = null
let pongTimer = null

function socketUrl() {
  const base = API_BASE ? new URL(API_BASE) : window.location
  const proto = base.protocol === 'https:' ? 'wss:' : 'ws:'
  return `${proto}//${base.host}/api/ws`
}

function emit(type, data) {
  const set = listeners.get(type)
  if (!set) return
  for (const fn of [...set]) {
    try { fn(data) } catch (e) { console.error('[realtime]', type, e) }
  }
}

// Subscribe to an event type. Returns an unsubscribe function.
// Types: 'open', 'unauthorized', 'hello', 'message', 'notification', 'video.status'
export function on(type, fn) {
  if (!listeners.has(type)) listeners.set(type, new Set())
  listeners.get(type).add(fn)
  return () => listeners.get(type)?.delete(fn)
}

function clearTimers() {
  clearInterval(pingTimer)
  clearTimeout(pongTimer)
  pingTimer = null
  pongTimer = null
}

function open() {
  if (ws || !wanted) return

  connection.value = 'connecting'
  const sock = new WebSocket(socketUrl())
  ws = sock

  sock.onopen = () => {
    connection.value = 'open'
    const reconnected = everOpen
    everOpen = true
    attempt = 0

    // Heartbeat: ping, and if no reply arrives in 10s the link is dead.
    clearTimers()
    pingTimer = setInterval(() => {
      if (sock.readyState !== WebSocket.OPEN) return
      sock.send('{"type":"ping"}')
      clearTimeout(pongTimer)
      pongTimer = setTimeout(() => sock.close(), 10000)
    }, 25000)

    // Views refetch here to catch up on anything missed while disconnected.
    emit('open', { reconnected })
  }

  sock.onmessage = (event) => {
    // Any traffic proves the connection is alive.
    clearTimeout(pongTimer)

    let data
    try { data = JSON.parse(event.data) } catch { return }
    if (!data || !data.type || data.type === 'pong') return
    emit(data.type, data)
  }

  sock.onclose = (event) => {
    clearTimers()
    if (ws === sock) ws = null
    connection.value = 'closed'

    // 4401 = server says we are not logged in. Retrying will not help.
    if (event.code === 4401) {
      wanted = false
      emit('unauthorized', {})
      return
    }

    if (!wanted) return

    const base = Math.min(30000, 1000 * 2 ** attempt)
    const delay = base * (0.5 + Math.random() / 2)
    attempt += 1
    clearTimeout(retryTimer)
    retryTimer = setTimeout(open, delay)
  }

  // onerror is always followed by onclose, which handles the retry.
  sock.onerror = () => { try { sock.close() } catch { /* ignore */ } }
}

// Call once after the user is logged in.
export function connect() {
  wanted = true
  open()
}

// Call on logout or account deletion.
export function disconnect() {
  wanted = false
  everOpen = false
  attempt = 0
  clearTimeout(retryTimer)
  clearTimers()
  if (ws) {
    const sock = ws
    ws = null
    try { sock.close() } catch { /* ignore */ }
  }
  connection.value = 'closed'
}

// Reconnect right away instead of waiting out the backoff timer.
function kick() {
  if (!wanted || ws) return
  clearTimeout(retryTimer)
  attempt = 0
  open()
}

window.addEventListener('online', kick)
document.addEventListener('visibilitychange', () => {
  if (!document.hidden) kick()
})
