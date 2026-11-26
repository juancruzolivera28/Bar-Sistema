import { defineConfig, loadEnv } from 'vite'
import react from '@vitejs/plugin-react'
import { VitePWA } from 'vite-plugin-pwa'

export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), '')
  // Host de Supabase (sin la clave) para la regla de runtime caching de abajo.
  const supabaseHost = env.VITE_SUPABASE_URL ? new URL(env.VITE_SUPABASE_URL).host : null

  return {
    plugins: [
      react(),
      VitePWA({
        registerType: 'autoUpdate',
        injectRegister: false,
        workbox: {
          // Resguardo explicito: el service worker (generateSW) solo precachea
          // los archivos estaticos del build (ver precacheAndRoute generado) y
          // no trae ninguna regla de runtime caching propia, asi que hoy ya NO
          // cachea nada de Supabase. Esta entrada lo deja dicho en el codigo
          // (NetworkOnly = nunca cache) para que una futura regla de runtime
          // caching mas permisiva no termine agarrando de rebote las
          // respuestas de datos/auth/RPC.
          runtimeCaching: supabaseHost ? [{
            urlPattern: new RegExp(`^https://${supabaseHost.replace(/\./g, '\\.')}/`),
            handler: 'NetworkOnly'
          }] : []
        },
        manifest: {
          name: 'Bar Sistema',
          short_name: 'Bar',
          description: 'Sistema interno de gestión para el bar',
          theme_color: '#1a1a2e',
          background_color: '#1a1a2e',
          display: 'standalone',
          orientation: 'portrait',
          icons: [
            {
              src: 'icon-192.png',
              sizes: '192x192',
              type: 'image/png'
            },
            {
              src: 'icon-512.png',
              sizes: '512x512',
              type: 'image/png'
            }
          ]
        }
      })
    ],
    optimizeDeps: {
      exclude: ['sql.js']
    },
    server: {
      host: true
    }
  }
})
