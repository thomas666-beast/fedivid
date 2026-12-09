import { ref } from 'vue'
import { listInbox, markThreadRead } from '../api'

export const unreadMessages = ref(0)

// The peer whose thread is open (null otherwise), in "name" or "name@host" form.
const activeThread = ref(null)

// "@host/users/name" or "host/users/name" -> "name@host"; other forms unchanged.
export function normalizePeer(s) {
  if (!s) return ''
  const m = String(s).match(/^@?([^/@]+)\/users\/([^/]+)$/)
  const out = m ? `${m[2]}@${m[1]}` : String(s)
  return out.replace(/^@/, '').toLowerCase()
}

// Re-read the unread count from the server.
export async function refreshMessages() {
  try {
    unreadMessages.value = (await listInbox()).unseen || 0
  } catch { /* keep the current value */ }
}

export function resetMessages() {
  unreadMessages.value = 0
  activeThread.value = null
}

// Call with the peer when a thread opens, and with null when it closes.
// Opening a thread marks it read and refreshes the badge.
export function setActiveThread(peer) {
  activeThread.value = peer ? normalizePeer(peer) : null
  if (peer) {
    markThreadRead(peer).then(refreshMessages).catch(() => {})
  }
}

// Called for every live incoming message.
export function handleIncoming(msg) {
  if (!msg || !msg.sender) {
    refreshMessages()
    return
  }

  const peer = normalizePeer(msg.sender)
  const viewing =
    activeThread.value &&
    peer === activeThread.value &&
    document.visibilityState === 'visible'

  if (viewing) {
    // Reading this conversation right now: mark read, don't count it.
    markThreadRead(peer).catch(() => {})
    return
  }

  unreadMessages.value += 1
}
