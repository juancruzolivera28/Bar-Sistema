import { useState, useEffect, useRef } from 'react'
import { getAll, getEntreFechas } from '../db/database.js'
import { suscribirHistorialInsert, suscribirEstadoConexion, getEstadoConexion } from '../sync.js'
import { formatearPrecio } from '../formatoMoneda.js'
import TicketCuenta from './TicketCuenta.jsx'

// Mismo criterio de turno que Resumen.jsx (7am a 7am). Se duplica aca a
// proposito en vez de importarla: es una funcion pura sin dependencias, y asi
// no hace falta tocar Resumen.jsx para compartirla.
function calcularTurno() {
  const ahora = new Date()
  const hora = ahora.getHours()
  const inicioTurno = new Date(ahora)
  if (hora < 7) {
    inicioTurno.setDate(inicioTurno.getDate() - 1)
  }
  inicioTurno.setHours(7, 0, 0, 0)
  const finTurno = new Date(inicioTurno)
  finTurno.setDate(finTurno.getDate() + 1)
  finTurno.setHours(6, 0, 0, 0)
  return { inicio: inicioTurno.getTime(), fin: finTurno.getTime() }
}

// Preferencias de interfaz puramente locales a este dispositivo (nunca se
// sincronizan con el servidor): que cuentas ya se imprimieron (con la hora) y
// si el auto-imprimir esta prendido. Por eso un dispositivo nuevo siempre
// arranca con auto-imprimir apagado, aunque el dueño lo haya prendido en la
// PC de la caja.
const LS_IMPRESOS = 'puesto_impresion_impresos'
const LS_AUTO_IMPRIMIR = 'puesto_impresion_auto_imprimir'

function leerImpresos() {
  try {
    const crudo = localStorage.getItem(LS_IMPRESOS)
    return crudo ? JSON.parse(crudo) : {}
  } catch {
    return {}
  }
}

function PuestoImpresion({ nombreRestaurante }) {
  const [conectado, setConectado] = useState(() => getEstadoConexion() === 'SUBSCRIBED')
  const [cuentas, setCuentas] = useState([])
  const [mesasPorId, setMesasPorId] = useState({})
  const [nuevosIds, setNuevosIds] = useState(() => new Set())
  const [impresos, setImpresos] = useState(() => leerImpresos())
  const [autoImprimir, setAutoImprimir] = useState(() => localStorage.getItem(LS_AUTO_IMPRIMIR) === 'true')
  const [cuentaAImprimir, setCuentaAImprimir] = useState(null)

  // Refs-espejo: las funciones de abajo las llaman closures viejos (el
  // listener de Realtime y el intervalo de 30s se registran una sola vez, en
  // el useEffect de montaje), asi que necesitan leer el valor MAS NUEVO sin
  // volver a suscribirse en cada render.
  const cuentasRef = useRef(cuentas)
  cuentasRef.current = cuentas
  const impresosRef = useRef(impresos)
  impresosRef.current = impresos
  const autoImprimirRef = useRef(autoImprimir)
  autoImprimirRef.current = autoImprimir
  const huboCargaInicialRef = useRef(false)
  const colaImpresionRef = useRef([])
  const imprimiendoRef = useRef(false)
  const cuentaImprimiendoRef = useRef(null)

  function mesaLabelDe(mesaId) {
    const mesa = mesasPorId[mesaId]
    if (!mesa) return 'Mesa'
    return mesa.nombre || `Mesa ${mesa.numero}`
  }

  async function cargarCuentas() {
    const { inicio, fin } = calcularTurno()
    const [historialTurno, todasMesas] = await Promise.all([
      getEntreFechas('historial', 'fecha', inicio, fin),
      getAll('mesas')
    ])

    const lookup = {}
    todasMesas.forEach(m => { lookup[m.id] = m })
    setMesasPorId(lookup)

    const ordenadas = [...historialTurno].sort((a, b) => b.fecha - a.fecha)

    // La primera carga nunca marca nada como "nueva" (es el estado de
    // arranque, no una cuenta que llego mientras la pantalla estaba abierta).
    // Las cargas de despues (el refresco de 30s) si pueden encontrar cuentas
    // que el listener de Realtime se haya perdido.
    if (huboCargaInicialRef.current) {
      const idsPrevios = new Set(cuentasRef.current.map(c => c.id))
      const idsNuevos = ordenadas.filter(c => !idsPrevios.has(c.id)).map(c => c.id)
      if (idsNuevos.length > 0) {
        setNuevosIds(actuales => new Set([...actuales, ...idsNuevos]))
      }
    }
    huboCargaInicialRef.current = true

    setCuentas(ordenadas)
  }

  function encolarImpresion(id) {
    if (!colaImpresionRef.current.includes(id)) {
      colaImpresionRef.current.push(id)
    }
    procesarCola()
  }

  function procesarCola() {
    if (imprimiendoRef.current) return
    const id = colaImpresionRef.current.shift()
    if (id == null) return
    const cuenta = cuentasRef.current.find(c => c.id === id)
    if (!cuenta) {
      procesarCola()
      return
    }
    imprimiendoRef.current = true
    cuentaImprimiendoRef.current = cuenta
    setCuentaAImprimir(cuenta)
  }

  function tocarCuenta(id) {
    setNuevosIds(prev => {
      if (!prev.has(id)) return prev
      const siguiente = new Set(prev)
      siguiente.delete(id)
      return siguiente
    })
  }

  // Imprime apenas el ticket elegido queda en pantalla (el effect corre
  // despues de que React ya aplico el nuevo cuentaAImprimir al DOM).
  useEffect(() => {
    if (cuentaAImprimir) window.print()
  }, [cuentaAImprimir])

  // Montaje: carga inicial, suscripciones al canal global (sin crear uno
  // propio) y el refresco de seguridad cada 30s. Todo se desarma al
  // desmontar (cambiar de pantalla o cerrar sesion).
  useEffect(() => {
    let activo = true

    cargarCuentas()

    const detenerHistorial = suscribirHistorialInsert((filaNueva) => {
      if (!activo) return
      setCuentas(prev => (prev.some(c => c.id === filaNueva.id) ? prev : [filaNueva, ...prev]))
      setNuevosIds(prev => new Set(prev).add(filaNueva.id))
      if (autoImprimirRef.current && !impresosRef.current[filaNueva.id]) {
        encolarImpresion(filaNueva.id)
      }
    })

    const detenerEstado = suscribirEstadoConexion((status) => {
      if (activo) setConectado(status === 'SUBSCRIBED')
    })

    const intervalo = setInterval(() => { if (activo) cargarCuentas() }, 30000)

    function alTerminarImprimir() {
      const cuenta = cuentaImprimiendoRef.current
      if (cuenta) {
        setImpresos(prev => ({ ...prev, [cuenta.id]: Date.now() }))
        setNuevosIds(prev => {
          if (!prev.has(cuenta.id)) return prev
          const siguiente = new Set(prev)
          siguiente.delete(cuenta.id)
          return siguiente
        })
      }
      cuentaImprimiendoRef.current = null
      setCuentaAImprimir(null)
      imprimiendoRef.current = false
      procesarCola()
    }
    window.addEventListener('afterprint', alTerminarImprimir)

    return () => {
      activo = false
      detenerHistorial()
      detenerEstado()
      clearInterval(intervalo)
      window.removeEventListener('afterprint', alTerminarImprimir)
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [])

  // Persistencia de preferencias locales. Separado del efecto de arriba para
  // que escribir a localStorage no dependa de cuando se monta la pantalla.
  useEffect(() => {
    try {
      localStorage.setItem(LS_IMPRESOS, JSON.stringify(impresos))
    } catch {
      // localStorage no disponible (modo privado, cuota llena): la pantalla
      // sigue andando, solo no recuerda "impreso" entre recargas.
    }
  }, [impresos])

  useEffect(() => {
    try {
      localStorage.setItem(LS_AUTO_IMPRIMIR, autoImprimir ? 'true' : 'false')
    } catch {
      // idem
    }
  }, [autoImprimir])

  return (
    <div style={{
      position: 'fixed',
      top: 0, left: 0, right: 0, bottom: 0,
      backgroundColor: '#ffffff',
      color: '#1a1a1a',
      overflowY: 'auto',
      padding: '16px',
      paddingBottom: 'calc(80px + env(safe-area-inset-bottom))'
    }}>
      <div style={{ display: 'flex', alignItems: 'center', marginBottom: '16px', gap: '12px', flexWrap: 'wrap' }}>
        <h2 style={{ margin: 0 }}>
          Puesto de impresión{nuevosIds.size > 0 ? ` (${nuevosIds.size} nueva${nuevosIds.size > 1 ? 's' : ''})` : ''}
        </h2>
        <span style={{
          marginLeft: 'auto',
          display: 'flex',
          alignItems: 'center',
          gap: '6px',
          fontSize: '13px',
          fontWeight: 'bold',
          color: conectado ? '#2a9d5c' : '#c0392b'
        }}>
          <span style={{
            width: '9px', height: '9px', borderRadius: '50%',
            backgroundColor: conectado ? '#2a9d5c' : '#c0392b', display: 'inline-block'
          }} />
          {conectado ? 'Conectado' : 'Desconectado'}
        </span>
      </div>

      <button
        onClick={() => setAutoImprimir(a => !a)}
        style={{
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'space-between',
          width: '100%',
          minHeight: '44px',
          padding: '10px 16px',
          marginBottom: '16px',
          backgroundColor: autoImprimir ? '#e6f4ea' : '#f4f4f5',
          border: `1px solid ${autoImprimir ? '#2a9d5c' : '#e0e0e0'}`,
          borderRadius: '10px',
          cursor: 'pointer',
          fontSize: '14px',
          fontWeight: 'bold',
          color: '#1a1a1a'
        }}
      >
        Imprimir automáticamente
        <span style={{
          display: 'inline-flex',
          alignItems: 'center',
          minHeight: '28px',
          padding: '2px 10px',
          borderRadius: '14px',
          backgroundColor: autoImprimir ? '#2a9d5c' : '#ccc',
          color: 'white',
          fontSize: '12px'
        }}>
          {autoImprimir ? 'Encendido' : 'Apagado'}
        </span>
      </button>

      {cuentas.length === 0 ? (
        <p style={{ color: '#888' }}>No hay cuentas cerradas en este turno todavía.</p>
      ) : (
        <div>
          {cuentas.map(cuenta => {
            const esNueva = nuevosIds.has(cuenta.id)
            const impresoEn = impresos[cuenta.id]
            return (
              <div
                key={cuenta.id}
                onClick={() => tocarCuenta(cuenta.id)}
                style={{
                  display: 'flex',
                  justifyContent: 'space-between',
                  alignItems: 'center',
                  gap: '10px',
                  padding: '12px 14px',
                  borderRadius: '10px',
                  marginBottom: '8px',
                  backgroundColor: esNueva ? '#fff4e0' : '#f4f4f5',
                  border: `1px solid ${esNueva ? '#e0a94a' : '#e0e0e0'}`,
                  cursor: 'pointer'
                }}
              >
                <div style={{ minWidth: 0 }}>
                  <div style={{ display: 'flex', alignItems: 'center', gap: '8px', flexWrap: 'wrap' }}>
                    <span style={{ fontWeight: 'bold' }}>{mesaLabelDe(cuenta.mesa_id)}</span>
                    {esNueva && (
                      <span style={{
                        backgroundColor: '#e07b00',
                        color: 'white',
                        borderRadius: '10px',
                        padding: '2px 8px',
                        fontSize: '11px',
                        fontWeight: 'bold'
                      }}>
                        Nueva
                      </span>
                    )}
                  </div>
                  <div style={{ fontSize: '13px', color: '#666' }}>
                    {new Date(cuenta.fecha).toLocaleTimeString('es-AR', { hour: '2-digit', minute: '2-digit' })}
                  </div>
                  {impresoEn && (
                    <div style={{ fontSize: '12px', color: '#2a9d5c' }}>
                      Impreso {new Date(impresoEn).toLocaleTimeString('es-AR', { hour: '2-digit', minute: '2-digit' })}
                    </div>
                  )}
                </div>
                <div style={{ display: 'flex', alignItems: 'center', gap: '12px' }}>
                  <span style={{ fontWeight: 'bold' }}>{formatearPrecio(cuenta.total)}</span>
                  <button
                    onClick={(e) => { e.stopPropagation(); encolarImpresion(cuenta.id) }}
                    style={{
                      minHeight: '44px',
                      padding: '0 16px',
                      backgroundColor: '#1a73e8',
                      color: 'white',
                      border: 'none',
                      borderRadius: '8px',
                      cursor: 'pointer',
                      fontSize: '14px',
                      fontWeight: 'bold'
                    }}
                  >
                    Imprimir
                  </button>
                </div>
              </div>
            )
          })}
        </div>
      )}

      {cuentaAImprimir && (
        <TicketCuenta
          nombreRestaurante={nombreRestaurante}
          mesaLabel={mesaLabelDe(cuentaAImprimir.mesa_id)}
          fecha={cuentaAImprimir.fecha}
          detalle={cuentaAImprimir.detalle}
          total={cuentaAImprimir.total}
          metodoPago={cuentaAImprimir.metodo_pago}
        />
      )}
    </div>
  )
}

export default PuestoImpresion
