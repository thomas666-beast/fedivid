import { ref } from 'vue'
import { on } from '../lib/realtime'
import { getNotifications } from '../api'

export const notifications = ref([])
export const unseen = ref(0)
let user = null, offs = [], t = null

export async function refresh() {
  if (!user) return
  const d = await getNotifications(user)
  notifications.value = d.items || []
  unseen.value = d.unseen || 0
}
const soon = () => { clearTimeout(t); t = setTimeout(() => refresh().catch(() => {}), 300) }

export function startNotifications(username) {
  stopNotifications()
  user = username
  refresh().catch(() => {})
  offs = [
    on('notification', soon),
    on('open', ({ reconnected }) => reconnected && soon()),
  ]
}
export function stopNotifications() {
  offs.forEach(f => f()); offs = []; user = null
  notifications.value = []; unseen.value = 0
}
