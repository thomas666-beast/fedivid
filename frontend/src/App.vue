<script setup>
import { ref, computed, onMounted, onBeforeUnmount, watch } from 'vue'
import { RouterView, RouterLink, useRouter } from 'vue-router'
import { getSession, logout, getInstance } from './api'
import { connect, disconnect, on } from './lib/realtime'
import { onMessage } from './lib/messageBus'
import {
  unseen,
  startNotifications,
  stopNotifications,
  refresh as refreshNotifications,
} from './stores/notifications'
import {
  unreadMessages,
  handleIncoming,
  refreshMessages,
  resetMessages,
} from './stores/messages'
import { isDark, toggleTheme } from './lib/theme'
import { fmtBadge } from './utils/format'
import Icon from './components/Icon.vue'
import Avatar from './components/Avatar.vue'

const router = useRouter()
const me = ref(null)
const userMenu = ref(false)
const userMenuWrap = ref(null)
const instance = ref({ name: 'FediVid', description: '' })

let offs = []          // realtime unsubscribe functions
let removeAfterEach    // router hook cleanup

const mainNav = [
  { to: '/',          label: 'Home',      icon: 'home',   exact: true },
  { to: '/local',     label: 'Local',     icon: 'users' },
  { to: '/federated', label: 'Federated', short: 'Fed', icon: 'repeat' },
  { to: '/explore',   label: 'Explore',   icon: 'search' },
]

const mobileNav = computed(() => [
  ...mainNav.map(i => ({ ...i, label: i.short ?? i.label })),
  ...(me.value ? [
    { to: '/messages',      label: 'Chats',  icon: 'message', badge: unreadMessages.value },
    { to: '/notifications', label: 'Alerts', icon: 'bell',    badge: unseen.value },
  ] : []),
])

const menuItems = computed(() => me.value ? [
  { to: `/users/${me.value.username}`, label: 'My profile', icon: 'user' },
  { to: '/following', label: 'Following', icon: 'users' },
  { to: '/settings',  label: 'Settings',  icon: 'settings' },
  { to: '/admin',     label: 'Admin',     icon: 'shield' },
  { to: '/about',     label: 'About',     icon: 'users' },
] : [])

// Re-check the session. Keeps the current state if the request fails.
async function refresh() {
  try {
    me.value = await getSession()
  } catch { /* keep current state */ }
  if (!me.value) resetMessages()
}

async function doLogout() {
  disconnect()
  stopNotifications()
  try { await logout() } catch { /* ignore */ }
  me.value = null
  userMenu.value = false
  resetMessages()
  router.push('/login')
}

function onDocumentClick(e) {
  const el = userMenuWrap.value
  if (el && !el.contains(e.target)) userMenu.value = false
}

function onKeydown(e) {
  if (e.key === 'Escape') userMenu.value = false
}

// Only listen for outside clicks / Escape while the menu is open.
watch(userMenu, (open) => {
  if (open) {
    document.addEventListener('click', onDocumentClick)
    document.addEventListener('keydown', onKeydown)
  } else {
    document.removeEventListener('click', onDocumentClick)
    document.removeEventListener('keydown', onKeydown)
  }
})

// Messages may have arrived while the tab was hidden or the socket was down.
function onVisible() {
  if (document.visibilityState === 'visible' && me.value) refreshMessages()
}

const AUTH_PATHS = ['/login', '/signup', '/register']

onMounted(async () => {
  try {
    const inst = await getInstance()
    instance.value = inst
    document.title = inst.name
  } catch { /* keep defaults */ }

  await refresh()

  offs = [
    onMessage(handleIncoming),
    on('unauthorized', () => { refresh() }),
  ]

  document.addEventListener('visibilitychange', onVisible)

  removeAfterEach = router.afterEach((to, from) => {
    userMenu.value = false

    // Only re-check the session when it can have changed.
    if (!me.value || AUTH_PATHS.includes(from.path)) refresh()

    if (to.path === '/notifications') refreshNotifications().catch(() => {})

    // Resync the message badge when leaving the Messages page.
    if (from.path.startsWith('/messages') && !to.path.startsWith('/messages')) {
      refreshMessages()
    }
  })
})

// Connect when a user is signed in, disconnect when not.
watch(
  () => me.value?.username,
  (username) => {
    if (username) {
      connect()
      startNotifications(username)
      refreshMessages()
    } else {
      disconnect()
      stopNotifications()
      resetMessages()
    }
  }
)

onBeforeUnmount(() => {
  offs.forEach(off => off())
  offs = []
  removeAfterEach?.()
  disconnect()
  stopNotifications()
  document.removeEventListener('click', onDocumentClick)
  document.removeEventListener('keydown', onKeydown)
  document.removeEventListener('visibilitychange', onVisible)
})
</script>

<template>
  <div class="app-shell">
    <a href="#main" class="skip-link">Skip to content</a>

    <!-- Top bar -->
    <header class="topbar">
      <div class="topbar-inner">
        <RouterLink to="/" class="brand">
          <span class="brand-mark"><Icon name="play" :size="15" /></span>
          <span class="brand-name">{{ instance.name }}</span>
        </RouterLink>

        <nav class="nav-desktop" aria-label="Main">
          <RouterLink
            v-for="item in mainNav"
            :key="item.to"
            :to="item.to"
            class="nav-link"
            :active-class="item.exact ? '' : 'active'"
            exact-active-class="active"
          >
            <Icon :name="item.icon" :size="16" /> <span>{{ item.label }}</span>
          </RouterLink>
        </nav>

        <div class="nav-actions">
          <button
            type="button"
            class="icon-btn"
            :aria-label="isDark ? 'Switch to light mode' : 'Switch to dark mode'"
            :title="isDark ? 'Light mode' : 'Dark mode'"
            @click="toggleTheme"
          >
            <Icon :name="isDark ? 'sun' : 'moon'" :size="18" />
          </button>

          <template v-if="me">
            <RouterLink to="/messages" class="icon-btn" aria-label="Messages" title="Messages">
              <Icon name="message" :size="18" />
              <span v-if="unreadMessages" class="badge-dot">{{ fmtBadge(unreadMessages) }}</span>
            </RouterLink>

            <RouterLink to="/notifications" class="icon-btn" aria-label="Notifications" title="Notifications">
              <Icon name="bell" :size="18" />
              <span v-if="unseen" class="badge-dot">{{ fmtBadge(unseen) }}</span>
            </RouterLink>

            <RouterLink to="/upload" class="btn btn-primary btn-sm upload-btn">
              <Icon name="upload" :size="14" /> <span>Upload</span>
            </RouterLink>

            <div class="user-menu-wrap" ref="userMenuWrap">
              <button
                type="button"
                class="user-chip"
                aria-haspopup="menu"
                :aria-expanded="userMenu"
                @click.stop="userMenu = !userMenu"
              >
                <Avatar :username="me.username" size="sm" />
                <span class="user-name">{{ me.username }}</span>
                <Icon name="menu" :size="12" />
              </button>

              <div v-if="userMenu" class="user-menu" role="menu">
                <RouterLink
                  v-for="item in menuItems"
                  :key="item.to"
                  :to="item.to"
                  class="user-menu-item"
                  role="menuitem"
                >
                  <Icon :name="item.icon" :size="14" /> {{ item.label }}
                </RouterLink>
                <div class="user-menu-sep" role="separator"></div>
                <button type="button" class="user-menu-item danger" role="menuitem" @click="doLogout">
                  <Icon name="logout" :size="14" /> Log out
                </button>
              </div>
            </div>
          </template>

          <RouterLink v-else to="/login" class="btn btn-primary btn-sm">Log in</RouterLink>
        </div>
      </div>
    </header>

    <!-- Main -->
    <main id="main" class="main">
      <RouterView @marked-seen="() => refreshNotifications().catch(() => {})" />
    </main>

    <!-- Mobile bottom nav (core links also for signed-out visitors) -->
    <nav class="mobile-nav" aria-label="Main">
      <RouterLink
        v-for="item in mobileNav"
        :key="item.to"
        :to="item.to"
        class="mobile-link"
        :active-class="item.exact ? '' : 'active'"
        exact-active-class="active"
      >
        <span class="mobile-icon">
          <Icon :name="item.icon" :size="20" />
          <span v-if="item.badge" class="badge-dot">{{ fmtBadge(item.badge) }}</span>
        </span>
        <span>{{ item.label }}</span>
      </RouterLink>
    </nav>
  </div>
</template>

<style scoped>
.app-shell { min-height: 100vh; display: flex; flex-direction: column; }

.skip-link {
    position: absolute;
    left: 0.75rem;
    top: -3rem;
    z-index: 100;
    padding: 0.5rem 0.9rem;
    background: var(--fv-brand);
    color: #fff;
    border-radius: 8px;
    font-weight: 600;
    text-decoration: none;
    transition: top 0.15s;
}
.skip-link:focus { top: 0.6rem; }

/* ---- Top bar ---- */
.topbar {
    position: sticky;
    top: 0;
    z-index: 50;
    background: var(--fv-bar);
    backdrop-filter: blur(12px);
    -webkit-backdrop-filter: blur(12px);
    border-bottom: 1px solid var(--fv-line);
}
.topbar-inner {
    max-width: 1400px;
    margin: 0 auto;
    padding: 0.7rem 1.5rem;
    display: flex;
    align-items: center;
    gap: 1.5rem;
}

.brand { display: flex; align-items: center; gap: 0.6rem; color: var(--fv-ink); text-decoration: none; }
.brand:hover .brand-name { color: var(--fv-brand); }
.brand-mark {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 30px;
    height: 30px;
    background: linear-gradient(135deg, #8b5cf6, #d946ef);
    color: #fff;
    border-radius: 8px;
    box-shadow: 0 4px 12px rgba(139, 92, 246, 0.35);
}
.brand-name { font-weight: 800; font-size: 1.15rem; letter-spacing: -0.02em; transition: color 0.15s; }

.nav-desktop { display: flex; align-items: center; gap: 0.25rem; flex: 1; }
.nav-link {
    display: inline-flex;
    align-items: center;
    gap: 0.45rem;
    padding: 0.5rem 0.85rem;
    color: var(--fv-ink-muted);
    border-radius: 8px;
    font-size: 0.9rem;
    font-weight: 600;
    text-decoration: none;
    transition: background 0.15s, color 0.15s;
}
.nav-link:hover { background: var(--fv-hover); color: var(--fv-ink); }
.nav-link.active {
    color: var(--fv-ink);
    background: color-mix(in srgb, var(--fv-brand) 16%, transparent);
}
.nav-link.active :deep(svg) { color: var(--fv-brand); }

.nav-actions { display: flex; align-items: center; gap: 0.4rem; margin-left: auto; }
.upload-btn { margin-left: 0.25rem; }

.icon-btn {
    position: relative;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 36px;
    height: 36px;
    background: transparent;
    color: var(--fv-ink-muted);
    border: 0;
    border-radius: 8px;
    cursor: pointer;
    text-decoration: none;
    transition: background 0.15s, color 0.15s;
}
.icon-btn:hover { background: var(--fv-hover); color: var(--fv-ink); }

.badge-dot {
    position: absolute;
    top: 2px;
    right: 2px;
    min-width: 16px;
    height: 16px;
    padding: 0 4px;
    background: #ef4444;
    color: #fff;
    font-size: 0.6rem;
    font-weight: 700;
    border-radius: 9999px;
    box-shadow: 0 0 0 2px var(--fv-surface);
    display: inline-flex;
    align-items: center;
    justify-content: center;
    line-height: 1;
}

/* ---- User menu ---- */
.user-menu-wrap { position: relative; }
.user-chip {
    display: inline-flex;
    align-items: center;
    gap: 0.5rem;
    padding: 0.2rem 0.6rem 0.2rem 0.2rem;
    background: var(--fv-elevated);
    color: var(--fv-ink);
    border: 1px solid var(--fv-line);
    border-radius: 9999px;
    font-family: inherit;
    font-size: 0.85rem;
    font-weight: 600;
    cursor: pointer;
    transition: border-color 0.15s;
}
.user-chip:hover,
.user-chip[aria-expanded="true"] { border-color: var(--fv-brand); }
.user-name { max-width: 8rem; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }

.user-menu {
    position: absolute;
    top: calc(100% + 0.5rem);
    right: 0;
    min-width: 190px;
    background: var(--fv-surface);
    border: 1px solid var(--fv-line-strong);
    border-radius: 12px;
    padding: 0.4rem;
    box-shadow: var(--fv-pop-shadow);
    display: flex;
    flex-direction: column;
    z-index: 60;
}
.user-menu-item {
    display: flex;
    align-items: center;
    gap: 0.6rem;
    width: 100%;
    padding: 0.55rem 0.75rem;
    background: transparent;
    border: 0;
    color: var(--fv-ink);
    text-decoration: none;
    text-align: left;
    font-family: inherit;
    font-size: 0.88rem;
    font-weight: 500;
    border-radius: 8px;
    cursor: pointer;
}
.user-menu-item:hover { background: var(--fv-hover); }
.user-menu-item.danger { color: #ef4444; }
.user-menu-sep { height: 1px; margin: 0.35rem 0.25rem; background: var(--fv-line); }

/* ---- Main ---- */
.main {
    flex: 1;
    width: 100%;
    max-width: 1400px;
    margin: 0 auto;
    padding: 2rem 1.5rem 4rem;
    box-sizing: border-box;
}

.mobile-nav { display: none; }

@media (max-width: 768px) {
    .nav-desktop { display: none; }
    .user-name { display: none; }
    .upload-btn span { display: none; }
    .topbar-inner { padding: 0.6rem 1rem; gap: 0.75rem; }
    .main { padding: 1.25rem 1rem 2rem; }

    .mobile-nav {
        display: flex;
        position: fixed;
        bottom: 0;
        left: 0;
        right: 0;
        background: var(--fv-bar);
        backdrop-filter: blur(12px);
        -webkit-backdrop-filter: blur(12px);
        border-top: 1px solid var(--fv-line);
        padding: 0.4rem 0 calc(0.4rem + env(safe-area-inset-bottom));
        z-index: 40;
    }

    .mobile-link {
        flex: 1;
        display: flex;
        flex-direction: column;
        align-items: center;
        justify-content: center;
        gap: 0.1rem;
        padding: 0.45rem 0;
        color: var(--fv-ink-muted);
        text-decoration: none;
        font-size: 0.62rem;
        font-weight: 600;
    }
    .mobile-link.active { color: var(--fv-brand); }

    .mobile-icon {
        position: relative;
        display: inline-flex;
        align-items: center;
        justify-content: center;
    }
    .mobile-icon .badge-dot {
        top: -6px;
        right: -8px;
        min-width: 14px;
        height: 14px;
        padding: 0 3px;
        font-size: 0.55rem;
    }
}
</style>
