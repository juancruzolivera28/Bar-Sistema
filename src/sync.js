import { supabase } from './db/supabaseClient.js'

let canalGlobal = null

// Listeners opcionales sobre el canal global, separados del contrato de
// iniciarSync(onCambio, restauranteId) para no tocarlo: cualquier pantalla
// puede sumarse/sacarse sin recrear el canal (solo se crea una vez, ver
// guard de canalGlobal mas abajo). Hoy los usa Puesto de impresion para
// enterarse de cuentas nuevas (INSERT en historial) y del estado de la
// suscripcion, sin abrir un canal de Realtime propio.
const listenersHistorialInsert = new Set()
const listenersEstadoConexion = new Set()
let ultimoEstadoConexion = null

export function suscribirHistorialInsert(onInsert) {
  listenersHistorialInsert.add(onInsert)
  return () => listenersHistorialInsert.delete(onInsert)
}

export function getEstadoConexion() {
  return ultimoEstadoConexion
}

export function suscribirEstadoConexion(onEstado) {
  listenersEstadoConexion.add(onEstado)
  return () => listenersEstadoConexion.delete(onEstado)
}

function notificarEstadoConexion(status) {
  ultimoEstadoConexion = status
  listenersEstadoConexion.forEach(fn => fn(status))
}

// iniciarSync(onCambio, restauranteId)
// Canal global de Realtime. Escucha cambios en las tablas operativas y
// dispara onCambio() para que la app recargue. Filtra por restaurante_id
// para no reaccionar a cambios de OTROS restaurantes (multi-tenant).
// Requiere REPLICA IDENTITY FULL en esas tablas (ver migracion_multitenant.sql).
export function iniciarSync(onCambio, restauranteId) {
  if (!supabase || canalGlobal) return canalGlobal

  let conectadoAntes = false
  const filtro = restauranteId ? `restaurante_id=eq.${restauranteId}` : undefined
  const tablas = ['mesas', 'productos', 'pedidos', 'historial', 'gastos']

  let canal = supabase.channel('bar-sistema-cambios')
  for (const table of tablas) {
    const cfg = { event: '*', schema: 'public', table }
    if (filtro) cfg.filter = filtro
    canal = canal.on('postgres_changes', cfg, (payload) => {
      onCambio()
      // Notificacion extra, aparte de onCambio, solo para altas de historial
      // (cierre de cuenta): Puesto de impresion la usa para mostrar la cuenta
      // nueva sin tener que levantar su propio canal de Realtime.
      if (table === 'historial' && payload.eventType === 'INSERT') {
        listenersHistorialInsert.forEach(fn => fn(payload.new))
      }
    })
  }

  canalGlobal = canal.subscribe((status) => {
    notificarEstadoConexion(status)
    // Si el canal se reconecta después de haber estado caído (wifi cortado,
    // app en segundo plano, etc.), Realtime NO reenvía lo que pasó mientras
    // estuvo desconectado. Por eso forzamos una recarga completa apenas
    // vuelve a quedar "SUBSCRIBED", para no quedarnos con datos viejos.
    if (status === 'SUBSCRIBED') {
      if (conectadoAntes) onCambio()
      conectadoAntes = true
    }
  })

  return canalGlobal
}

export function detenerSync() {
  if (canalGlobal) {
    supabase.removeChannel(canalGlobal)
    canalGlobal = null
    notificarEstadoConexion(null)
  }
}

// Canal por mesa. Filtra por mesa_id / id, que son globalmente unicos
// (bigint), asi que ya es seguro entre restaurantes sin filtrar por tenant.
export function iniciarSyncMesa(mesaId, onCambio) {
  if (!supabase) return () => {}

  let conectadoAntes = false

  const canal = supabase
    .channel(`mesa-${mesaId}`)
    .on('postgres_changes', { event: '*', schema: 'public', table: 'pedidos', filter: `mesa_id=eq.${mesaId}` }, () => onCambio())
    .on('postgres_changes', { event: '*', schema: 'public', table: 'mesas', filter: `id=eq.${mesaId}` }, () => onCambio())
    .subscribe((status) => {
      if (status === 'SUBSCRIBED') {
        if (conectadoAntes) onCambio()
        conectadoAntes = true
      }
    })

  return () => supabase.removeChannel(canal)
}
