import { onBeforeUnmount, watch } from 'vue'
import { on, connection } from '../lib/realtime'

const enc = encodeURIComponent
const active = (s) => !!s && !['ready', 'failed'].includes(String(s).trim().toLowerCase())
const FIELDS = ['transcode_status', 'hls_url', 'url', 'thumbnail_url', 'poster_url', 'duration', 'width', 'height']

export function useStatusPolling(getVideos, { interval = 4000, max = 12 } = {}) {
  let timer = null, busy = false, lastRun = 0

  const list = () => getVideos() || []
  const pending = () => list().filter(v => v && v.source !== 'remote' && v.username && v.id && active(v.transcode_status)).slice(0, max)

  async function refreshOne(v) {
    try {
      const res = await fetch(`/api/users/${enc(v.username)}/videos/${enc(v.id)}?_=${Date.now()}`, { cache: 'no-store', credentials: 'include' })
      if (!res.ok) return
      const fresh = await res.json()
      for (const k of FIELDS) if (k in fresh) v[k] = fresh[k]
    } catch { /* ignore */ }
  }

  async function tick() {
    if (busy || document.hidden) return
    if (connection.value === 'open' && Date.now() - lastRun < 30000) return  // socket is live: rare safety poll
    busy = true; lastRun = Date.now()
    try { await Promise.all(pending().map(refreshOne)) } finally { busy = false }
  }

  const stop = () => { clearInterval(timer); timer = null }
  const sync = () => { if (pending().length) { if (!timer) timer = setInterval(tick, interval) } else stop() }

  const offs = [
    on('video.status', (e) => {
      const v = list().find(x => x && String(x.id) === String(e.video_id) && x.username === e.username)
      if (v) refreshOne(v)
    }),
    on('open', ({ reconnected }) => reconnected && pending().forEach(refreshOne)),
  ]

  watch(() => list().map(v => v?.transcode_status).join(','), sync, { immediate: true })
  onBeforeUnmount(() => { stop(); offs.forEach(f => f()) })
}
