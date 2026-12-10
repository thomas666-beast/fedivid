import { defineConfig, loadEnv } from 'vite'
import vue from '@vitejs/plugin-vue'
import tailwindcss from '@tailwindcss/vite'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { resolve, dirname } from 'node:path'

const here = dirname(fileURLToPath(import.meta.url))
const THEMES = ['standard', 'geek']

// Priority: FV_THEME (shell or .env file), then theme.config.json, then "standard".
function pickTheme(env) {
  let fromFile
  try {
    fromFile = JSON.parse(readFileSync(resolve(here, 'theme.config.json'), 'utf8')).theme
  } catch { /* file is optional */ }

  const theme = process.env.FV_THEME || env.FV_THEME || fromFile || 'standard'
  if (!THEMES.includes(theme)) {
    throw new Error(`Unknown theme "${theme}". Use one of: ${THEMES.join(', ')}`)
  }
  return theme
}

export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), '')
  const backend = env.VITE_BACKEND_URL || 'http://localhost:3000'
  const theme = pickTheme(env)

  console.log(`[fedivid] theme: ${theme}`)

  // Adds <html data-theme="..."> so CSS or JS can react to the theme.
  const themePlugin = {
    name: 'fv-theme-attr',
    transformIndexHtml: (html) => html.replace('<html', `<html data-theme="${theme}"`),
  }

  return {
    plugins: [vue(), tailwindcss(), themePlugin],
    resolve: {
      alias: {
        // import '@theme' in main.js loads the chosen file
        '@theme': resolve(here, `src/themes/${theme}.css`),
      },
    },
    server: {
      port: 5173,
      proxy: {
        '/api':         { target: backend, changeOrigin: true, ws: true },
        '/users':       { target: backend, changeOrigin: true },
        '/.well-known': { target: backend, changeOrigin: true },
      },
    },
    build: { outDir: 'dist', emptyOutDir: true },
  }
})
