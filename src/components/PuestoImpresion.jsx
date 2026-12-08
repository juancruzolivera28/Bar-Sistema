import { useState, useEffect, useRef } from 'react'
import { supabase } from '../db/supabaseClient.js'
import { getRestauranteId } from '../db/database.js'
import { suscribirHistorialInsert, suscribirEstadoConexion, getEstadoConexion } from '../sync.js'
import { formatearPrecio } from '../formatoMoneda.js'
import {
  COLUMNAS_PAPEL,
  COLUMNAS_TICKET,
  LINEAS_FINALES,
  LIMITES_AJUSTES_TICKET,
  leerAjustesTicket,
  guardarAjustesTicket
} from '../ticketTexto.js'
import { calcularDescuentoEfectivo } from '../descuentoEfectivo.js'
import TicketCuenta from './TicketCuenta.jsx'

const AJUSTES_INICIALES_TICKET = {
  columnasPapel: COLUMNAS_PAPEL,
  columnasTicket: COLUMNAS_TICKET,
  lineasFinales: LINEAS_FINALES
}

// Cuenta de ejemplo para "Imprimir ticket de prueba": deja calibrar el
// ancho/margen/renglones finales sin tener que cerrar una cuenta real. Se
// imprime como pago en efectivo, asi el ticket de prueba tambien ejercita las
// lineas de descuento (que son las mas largas del ticket) cuando el
// restaurante tiene descuento.
const DETALLE_TICKET_PRUEBA = [
  { nombre: 'Cerveza IPA', cantidad: 2, precio: 1500 },
  { nombre: 'Papas fritas', cantidad: 1, precio: 2200 },
  { nombre: 'Hamburguesa completa', cantidad: 1, precio: 4800 }
]
const TOTAL_LISTA_TICKET_PRUEBA = DETALLE_TICKET_PRUEBA.reduce((acc, i) => acc + i.precio * i.cantidad, 0)

function clamp(valor, min, max) {
  return Math.min(max, Math.max(min, valor))
}

// Paso numerico generico: campo donde se escribe el valor con el teclado,
// mas botones "-"/"+" de al menos 44px (requisito tactil), todo acotado a
// [min, max].
//
// El campo lleva su propio estado de texto (en vez de value={valor} directo)
// para poder borrarlo y escribir un numero nuevo: si se clampeara en cada
// tecla, un input controlado como este reescribiria el valor viejo apenas
// el usuario borrara el campo (parseInt('') es NaN) y nunca se podria
// escribir nada. El clamp/guardado real pasa en confirmar (blur o Enter).
//
// Cuando `valor` cambia desde afuera (botones +/-, Restablecer, u otro
// PasoAjuste recortando columnasTicket), el texto se re-sincroniza durante
// el render (patron de React para "ajustar estado cuando cambia una prop"),
// no en un efecto, para no disparar un render en cascada de mas.
function PasoAjuste({ etiqueta, valor, min, max, onCambiar }) {
  const [texto, setTexto] = useState(String(valor))
  const [valorPrevio, setValorPrevio] = useState(valor)

  if (valor !== valorPrevio) {
    setValorPrevio(valor)
    setTexto(String(valor))
  }

  function ajustar(delta) {
    const siguiente = clamp(valor + delta, min, max)
    if (siguiente !== valor) onCambiar(siguiente)
  }

  function confirmar() {
    const n = parseInt(texto, 10)
    if (Number.isNaN(n)) { setTexto(String(valor)); return }
    const acotado = clamp(n, min, max)
    setTexto(String(acotado))
    if (acotado !== valor) onCambiar(acotado)
  }

  const estiloBoton = {
    minWidth: '44px',
    minHeight: '44px',
    border: '1px solid #e0e0e0',
    borderRadius: '8px',
    background: '#fff',
    fontSize: '20px',
    fontWeight: 'bold',
    color: '#1a1a1a',
    cursor: 'pointer'
  }
  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '6px' }}>
      <span style={{ fontSize: '13px', color: '#666' }}>{etiqueta} ({min}-{max})</span>
      <div style={{ display: 'flex', alignItems: 'center', gap: '8px' }}>
        <button type="button" onClick={() => ajustar(-1)} style={estiloBoton} aria-label={`Restar a ${etiqueta}`}>
          −
        </button>
        <input
          type="number"
          inputMode="numeric"
          value={texto}
          min={min}
          max={max}
          onChange={(e) => setTexto(e.target.value)}
          onBlur={confirmar}
          onKeyDown={(e) => { if (e.key === 'Enter') e.currentTarget.blur() }}
          style={{
            width: '72px',
            minHeight: '44px',
            textAlign: 'center',
            fontSize: '16px',
            fontWeight: 'bold',
            border: '1px solid #e0e0e0',
            borderRadius: '8px',
            color: '#1a1a1a'
          }}
        />
        <button type="button" onClick={() => ajustar(1)} style={estiloBoton} aria-label={`Sumar a ${etiqueta}`}>
          +
        </button>
      </div>
    </div>
  )
}

// Intervalo del refresco periodico. El mozo (anon) no recibe los INSERT de
// historial por Realtime (no tiene SELECT sobre esa tabla: ver
// cerrar_historial_publico.sql), asi que para el es la UNICA forma de
// enterarse de cuentas nuevas; por eso corre mas seguido que para el dueño,
// que ya se entera al toque via suscribirHistorialInsert (Realtime SI le
// llega, es authenticated) y solo usa este intervalo como red de seguridad.
const INTERVALO_MOZO_MS = 12000
const INTERVALO_DUENO_MS = 30000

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

function PuestoImpresion({ nombreRestaurante, rol }) {
  const [conectado, setConectado] = useState(() => getEstadoConexion() === 'SUBSCRIBED')
  const [cuentas, setCuentas] = useState([])
  const [nuevosIds, setNuevosIds] = useState(() => new Set())
  const [impresos, setImpresos] = useState(() => leerImpresos())
  const [autoImprimir, setAutoImprimir] = useState(() => localStorage.getItem(LS_AUTO_IMPRIMIR) === 'true')
  const [cuentaAImprimir, setCuentaAImprimir] = useState(null)
  // Imprimir ticket de prueba: igual que cuentaAImprimir, pero con un ticket
  // de ejemplo completo (generarTicketTexto) para calibrar ancho/margen/
  // renglones finales sin cerrar una cuenta real. Reusa el mismo efecto/
  // flujo de impresion, distinguido por este booleano.
  const [pruebaTicket, setPruebaTicket] = useState(false)
  // Ajustes de impresion de esta PC (ancho de papel, ancho de ticket,
  // renglones finales): ver ticketTexto.js (leerAjustesTicket/
  // guardarAjustesTicket). generarTicketTexto los lee solo de localStorage;
  // este estado es unicamente para que el panel los muestre y los edite.
  const [ajustes, setAjustes] = useState(() => leerAjustesTicket())
  // Solo para que el ticket de PRUEBA muestre las lineas de descuento (que son
  // las mas largas) y se pueda calibrar como imprimen. El porcentaje sale de
  // la funcion SQL descuento_efectivo_pct, igual que en el modal de pago: no
  // hay ningun numero de descuento escrito en el frontend. Los tickets de
  // cuentas REALES no usan esto: sus montos vienen de la fila de historial.
  const [descuentoPct, setDescuentoPct] = useState(null)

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
  const pruebaTicketRef = useRef(false)
  pruebaTicketRef.current = pruebaTicket

  // Mezcla los cambios con el ajuste vigente, acota cada campo a sus
  // limites (columnasTicket ademas nunca puede superar la columnasPapel ya
  // acotada) y persiste en localStorage via guardarAjustesTicket.
  function actualizarAjustes(cambios) {
    setAjustes(actual => {
      const combinado = { ...actual, ...cambios }
      const { columnasPapel: limPapel, columnasTicket: limTicket, lineasFinales: limLineas } = LIMITES_AJUSTES_TICKET

      const columnasPapel = clamp(combinado.columnasPapel, limPapel.min, limPapel.max)
      const columnasTicket = clamp(Math.min(combinado.columnasTicket, columnasPapel), limTicket.min, limTicket.max)
      const lineasFinales = clamp(combinado.lineasFinales, limLineas.min, limLineas.max)

      const nuevo = { columnasPapel, columnasTicket, lineasFinales }
      guardarAjustesTicket(nuevo)
      return nuevo
    })
  }

  function restablecerAjustes() {
    guardarAjustesTicket(AJUSTES_INICIALES_TICKET)
    setAjustes(AJUSTES_INICIALES_TICKET)
  }

  // Desglose del ticket de prueba. Si el restaurante no tiene descuento (o no
  // se pudo leer el porcentaje), descuento queda en 0 y el ticket de prueba
  // sale sin las lineas de descuento.
  const ticketPrueba = calcularDescuentoEfectivo({
    totalLista: TOTAL_LISTA_TICKET_PRUEBA,
    metodoPago: [{ metodo: 'efectivo', monto: TOTAL_LISTA_TICKET_PRUEBA }],
    pct: descuentoPct
  })

  // Las mesas de dueños tienen nombre (Boschetti / Pablo) y es lo que
  // identifica la cuenta: se usa antes que el numero, igual que en el plano, el
  // Dashboard y el Resumen. mesa_nombre y mesa_numero vienen null si la mesa
  // fue eliminada (cuentas_para_imprimir hace left join), y mesa_nombre tambien
  // falta si el servidor todavia no tiene la version nueva de esa RPC: en los
  // dos casos se cae al numero, y despues al id, para no romper la lista ni el
  // ticket.
  function mesaLabelDe(cuenta) {
    if (cuenta.mesa_nombre) return cuenta.mesa_nombre
    return cuenta.mesa_numero != null ? `Mesa ${cuenta.mesa_numero}` : `Mesa ${cuenta.mesa_id}`
  }

  // Usa la RPC cuentas_para_imprimir (ultimas 20 cuentas, ultimas 24hs,
  // ver supabase/cuentas_para_imprimir.sql) en vez de leer 'historial'
  // directo: el mozo (anon) no tiene SELECT sobre esa tabla.
  async function cargarCuentas() {
    const { data, error } = await supabase.rpc('cuentas_para_imprimir', {
      p_restaurante_id: getRestauranteId()
    })
    if (error || !data) {
      // Mismo criterio que Resumen.jsx con resumen_turno: no tapar la
      // pantalla con un error por un fallo de refresco en segundo plano,
      // solo loguear y reintentar en el proximo intervalo/evento.
      console.error('cuentas_para_imprimir:', error)
      return
    }

    // La RPC ya ordena por fecha desc.
    // La primera carga nunca marca nada como "nueva" (es el estado de
    // arranque, no una cuenta que llego mientras la pantalla estaba abierta).
    // Las cargas de despues (el intervalo periodico) si pueden encontrar
    // cuentas que Realtime se haya perdido (o que, para el mozo, Realtime
    // directamente nunca le entrega).
    if (huboCargaInicialRef.current) {
      const idsPrevios = new Set(cuentasRef.current.map(c => c.id))
      const nuevas = data.filter(c => !idsPrevios.has(c.id))
      if (nuevas.length > 0) {
        setNuevosIds(actuales => new Set([...actuales, ...nuevas.map(c => c.id)]))
      }
      // Se actualiza el ref ANTES de encolar impresiones: procesarCola busca
      // la cuenta en cuentasRef.current, y recien se actualiza solo via
      // render en el proximo ciclo si no se hace aca.
      cuentasRef.current = data
      if (autoImprimirRef.current) {
        for (const cuenta of nuevas) {
          if (!impresosRef.current[cuenta.id]) encolarImpresion(cuenta.id)
        }
      }
    } else {
      cuentasRef.current = data
    }
    huboCargaInicialRef.current = true

    setCuentas(data)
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
  // despues de que React ya aplico el nuevo cuentaAImprimir al DOM, asi que
  // TicketCuenta ya esta montado con el contenido final y se puede medir).
  //
  // El ticket es de alto variable (papel en rollo, no hoja fija): antes de
  // imprimir se mide su alto real en pantalla (el portal lo deja fuera de
  // pantalla pero con layout real, ver TicketCuenta.jsx) y se inyecta un
  // <style id="ticket-page-size"> con el @page exacto para esa cuenta. Se
  // quita en alTerminarImprimir (evento afterprint), asi la proxima cuenta
  // calcula el suyo propio sin arrastrar el alto de la anterior.
  useEffect(() => {
    if (!cuentaAImprimir && !pruebaTicket) return

    const elTicket = document.querySelector('.ticket-imprimible')
    if (elTicket) {
      const alturaPx = elTicket.getBoundingClientRect().height
      // px -> mm (96 px = 1 in = 25.4 mm) + ~8mm de margen para el corte.
      const alturaMm = Math.max(40, Math.ceil((alturaPx * 25.4 / 96) + 8))

      let estiloPagina = document.getElementById('ticket-page-size')
      if (!estiloPagina) {
        estiloPagina = document.createElement('style')
        estiloPagina.id = 'ticket-page-size'
        document.head.appendChild(estiloPagina)
      }
      estiloPagina.textContent = `@page { size: 80mm ${alturaMm}mm; margin: 0; }`
    }

    window.print()
  }, [cuentaAImprimir, pruebaTicket])

  // Montaje: carga inicial, suscripciones al canal global (sin crear uno
  // propio) y el refresco periodico. Todo se desarma al desmontar (cambiar
  // de pantalla o cerrar sesion).
  //
  // Dueño (authenticated): Realtime SI le entrega los INSERT de historial,
  // asi que ademas de suscribirse usa solo el intervalo largo (30s) como red
  // de seguridad, igual que el resto de la app.
  // Mozo (anon): Realtime NO le entrega esos INSERT (no tiene SELECT sobre
  // historial), asi que no tiene sentido suscribirse; el intervalo corto
  // (12s) es su UNICA forma de enterarse de cuentas nuevas.
  useEffect(() => {
    let activo = true

    cargarCuentas()

    const detenerHistorial = rol === 'dueno'
      ? suscribirHistorialInsert(() => { if (activo) cargarCuentas() })
      : () => {}

    const detenerEstado = suscribirEstadoConexion((status) => {
      if (activo) setConectado(status === 'SUBSCRIBED')
    })

    const intervaloMs = rol === 'mozo' ? INTERVALO_MOZO_MS : INTERVALO_DUENO_MS
    const intervalo = setInterval(() => { if (activo) cargarCuentas() }, intervaloMs)

    function alTerminarImprimir() {
      // Saca el tamaño de pagina de la cuenta recien impresa: la proxima
      // calcula el suyo (si no se quitara, un @page viejo mas alto podria
      // quedar pisando al de la siguiente cuenta mas corta por un instante).
      document.getElementById('ticket-page-size')?.remove()

      if (pruebaTicketRef.current) {
        pruebaTicketRef.current = false
        setPruebaTicket(false)
        return
      }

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
  }, [rol])

  // Porcentaje de descuento de este restaurante, solo para el ticket de
  // prueba (ver ticketPrueba mas arriba). Si falla queda en null y el ticket
  // de prueba se imprime sin descuento.
  useEffect(() => {
    let vivo = true
    supabase
      .rpc('descuento_efectivo_pct', { p_restaurante_id: getRestauranteId() })
      .then(({ data, error }) => {
        if (!vivo || error) return
        const pct = Number(data)
        if (Number.isFinite(pct)) setDescuentoPct(pct)
      })
    return () => { vivo = false }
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
      <div style={{ maxWidth: '720px', margin: '0 auto' }}>
        <div style={{ display: 'flex', alignItems: 'center', marginBottom: '18px', gap: '10px', flexWrap: 'wrap' }}>
          <h2 style={{ margin: 0, fontSize: '20px' }}>Puesto de impresión</h2>

          {nuevosIds.size > 0 && (
            <span style={{
              display: 'inline-flex',
              alignItems: 'center',
              padding: '2px 10px',
              borderRadius: '10px',
              backgroundColor: '#f4f4f5',
              border: '1px solid #e0e0e0',
              fontSize: '12px',
              fontWeight: 'bold',
              color: '#1a1a1a'
            }}>
              {nuevosIds.size} nueva{nuevosIds.size > 1 ? 's' : ''}
            </span>
          )}

          <span style={{
            marginLeft: 'auto',
            display: 'inline-flex',
            alignItems: 'center',
            gap: '6px',
            padding: '3px 10px',
            borderRadius: '10px',
            backgroundColor: conectado ? '#e6f4ea' : '#f4f4f5',
            border: `1px solid ${conectado ? '#bfe3cb' : '#e0e0e0'}`,
            fontSize: '12px',
            fontWeight: 'bold',
            color: conectado ? '#2a9d5c' : '#666'
          }}>
            <span style={{
              width: '8px', height: '8px', borderRadius: '50%',
              backgroundColor: conectado ? '#2a9d5c' : '#999', display: 'inline-block'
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
            marginBottom: '6px',
            backgroundColor: autoImprimir ? '#e6f4ea' : '#f4f4f5',
            border: `1px solid ${autoImprimir ? '#bfe3cb' : '#e0e0e0'}`,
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
            minHeight: '26px',
            padding: '2px 10px',
            borderRadius: '10px',
            backgroundColor: autoImprimir ? '#2a9d5c' : '#ccc',
            color: 'white',
            fontSize: '12px'
          }}>
            {autoImprimir ? 'Encendido' : 'Apagado'}
          </span>
        </button>
        <p style={{ margin: '0 0 20px 0', fontSize: '12px', color: '#666' }}>
          Imprime cada cuenta nueva apenas se cierra, sin tocar nada.
        </p>

        <h3 style={{
          color: '#666',
          margin: '0 0 10px 0',
          fontSize: '12px',
          fontWeight: '700',
          textTransform: 'uppercase',
          letterSpacing: '0.06em'
        }}>
          Cuentas cerradas
        </h3>

        {cuentas.length === 0 ? (
          <p style={{ color: '#666' }}>Todavía no hay cuentas cerradas en las últimas 24 horas.</p>
        ) : (
          <div style={{ marginBottom: '28px' }}>
            {cuentas.map(cuenta => {
              const esNueva = nuevosIds.has(cuenta.id)
              const impresoEn = impresos[cuenta.id]
              return (
                <div
                  key={cuenta.id}
                  onClick={() => tocarCuenta(cuenta.id)}
                  style={{
                    display: 'flex',
                    flexDirection: 'column',
                    gap: '8px',
                    padding: '14px',
                    borderRadius: '12px',
                    marginBottom: '8px',
                    backgroundColor: esNueva ? '#eef5fd' : '#f4f4f5',
                    border: `1px solid ${esNueva ? '#cfe1f7' : '#e0e0e0'}`,
                    cursor: 'pointer'
                  }}
                >
                  <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'baseline', gap: '10px' }}>
                    <span style={{ fontWeight: 'bold', fontSize: '15px' }}>{mesaLabelDe(cuenta)}</span>
                    <span style={{ fontWeight: 'bold', fontSize: '20px' }}>{formatearPrecio(cuenta.total)}</span>
                  </div>

                  <div style={{ display: 'flex', alignItems: 'center', gap: '8px', flexWrap: 'wrap' }}>
                    <span style={{ fontSize: '13px', color: '#666' }}>
                      {new Date(cuenta.fecha).toLocaleTimeString('es-AR', { hour: '2-digit', minute: '2-digit' })}
                    </span>
                    {esNueva && (
                      <span style={{
                        backgroundColor: '#eef3fc',
                        border: '1px solid #b9d2f7',
                        color: '#1a73e8',
                        borderRadius: '10px',
                        padding: '2px 8px',
                        fontSize: '11px',
                        fontWeight: 'bold'
                      }}>
                        Nueva
                      </span>
                    )}
                    {impresoEn && (
                      <span style={{
                        backgroundColor: '#e6f4ea',
                        border: '1px solid #bfe3cb',
                        color: '#2a9d5c',
                        borderRadius: '10px',
                        padding: '2px 8px',
                        fontSize: '11px',
                        fontWeight: 'bold'
                      }}>
                        Impreso {new Date(impresoEn).toLocaleTimeString('es-AR', { hour: '2-digit', minute: '2-digit' })}
                      </span>
                    )}
                  </div>

                  <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: '10px', flexWrap: 'wrap' }}>
                    <div style={{ display: 'flex', gap: '6px', flexWrap: 'wrap' }}>
                      {(cuenta.metodo_pago || []).map((pago, i) => (
                        <span key={i} style={{
                          backgroundColor: '#ffffff',
                          border: '1px solid #e0e0e0',
                          borderRadius: '6px',
                          padding: '3px 10px',
                          fontSize: '12px',
                          color: '#666'
                        }}>
                          {pago.metodo}
                        </span>
                      ))}
                    </div>
                    <button
                      onClick={(e) => { e.stopPropagation(); encolarImpresion(cuenta.id) }}
                      style={impresoEn ? {
                        minHeight: '44px',
                        padding: '0 16px',
                        backgroundColor: '#fff',
                        color: '#1a73e8',
                        border: '1px solid #cfe1f7',
                        borderRadius: '8px',
                        cursor: 'pointer',
                        fontSize: '14px',
                        fontWeight: 'bold'
                      } : {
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
                      {impresoEn ? 'Reimprimir' : 'Imprimir'}
                    </button>
                  </div>
                </div>
              )
            })}
          </div>
        )}

        <details style={{
          marginBottom: '8px',
          backgroundColor: '#f4f4f5',
          border: '1px solid #e0e0e0',
          borderRadius: '10px',
          padding: '14px'
        }}>
          <summary style={{
            cursor: 'pointer',
            fontSize: '15px',
            fontWeight: 'bold',
            color: '#1a1a1a'
          }}>
            Ajustes de impresión
          </summary>

          <div style={{
            display: 'flex',
            flexWrap: 'wrap',
            gap: '16px',
            marginTop: '14px',
            marginBottom: '14px'
          }}>
            <PasoAjuste
              etiqueta="Columnas del papel"
              valor={ajustes.columnasPapel}
              min={LIMITES_AJUSTES_TICKET.columnasPapel.min}
              max={LIMITES_AJUSTES_TICKET.columnasPapel.max}
              onCambiar={(v) => actualizarAjustes({ columnasPapel: v })}
            />
            <PasoAjuste
              etiqueta="Columnas del ticket"
              valor={ajustes.columnasTicket}
              min={LIMITES_AJUSTES_TICKET.columnasTicket.min}
              max={Math.min(LIMITES_AJUSTES_TICKET.columnasTicket.max, ajustes.columnasPapel)}
              onCambiar={(v) => actualizarAjustes({ columnasTicket: v })}
            />
            <PasoAjuste
              etiqueta="Renglones finales"
              valor={ajustes.lineasFinales}
              min={LIMITES_AJUSTES_TICKET.lineasFinales.min}
              max={LIMITES_AJUSTES_TICKET.lineasFinales.max}
              onCambiar={(v) => actualizarAjustes({ lineasFinales: v })}
            />
          </div>

          <div style={{ display: 'flex', gap: '10px', flexWrap: 'wrap' }}>
            <button
              type="button"
              onClick={restablecerAjustes}
              style={{
                minHeight: '44px',
                padding: '0 16px',
                backgroundColor: '#fff',
                border: '1px solid #e0e0e0',
                borderRadius: '8px',
                cursor: 'pointer',
                fontSize: '14px',
                fontWeight: 'bold',
                color: '#1a1a1a'
              }}
            >
              Restablecer valores
            </button>

            <button
              type="button"
              onClick={() => {
                if (cuentaAImprimir || pruebaTicket) return
                setPruebaTicket(true)
              }}
              disabled={!!cuentaAImprimir || pruebaTicket}
              style={{
                minHeight: '44px',
                padding: '0 16px',
                backgroundColor: '#1a73e8',
                border: 'none',
                borderRadius: '8px',
                cursor: (cuentaAImprimir || pruebaTicket) ? 'default' : 'pointer',
                fontSize: '14px',
                fontWeight: 'bold',
                color: 'white',
                opacity: (cuentaAImprimir || pruebaTicket) ? 0.6 : 1
              }}
            >
              Imprimir ticket de prueba
            </button>
          </div>
        </details>
      </div>

      {cuentaAImprimir && (
        <TicketCuenta
          nombreRestaurante={nombreRestaurante}
          mesaLabel={mesaLabelDe(cuentaAImprimir)}
          fecha={cuentaAImprimir.fecha}
          detalle={cuentaAImprimir.detalle}
          total={cuentaAImprimir.total}
          metodoPago={cuentaAImprimir.metodo_pago}
          // Vienen de cuentas_para_imprimir. En una cuenta sin descuento
          // descuento es 0 y el ticket sale igual que siempre.
          totalLista={cuentaAImprimir.total_lista}
          descuento={cuentaAImprimir.descuento}
          descuentoPct={cuentaAImprimir.descuento_pct}
          // 'duenos' o 'efectivo', solo para la etiqueta. Si el servidor
          // todavia no manda la clave queda undefined y el ticket la imprime
          // como descuento de efectivo, que es como salia hasta ahora.
          descuentoTipo={cuentaAImprimir.descuento_tipo}
        />
      )}

      {pruebaTicket && (
        <TicketCuenta
          nombreRestaurante={nombreRestaurante}
          mesaLabel="Mesa 1"
          fecha={new Date().toISOString()}
          detalle={DETALLE_TICKET_PRUEBA}
          total={ticketPrueba.totalCobrado}
          metodoPago={[{ metodo: 'efectivo', monto: ticketPrueba.totalCobrado }]}
          totalLista={TOTAL_LISTA_TICKET_PRUEBA}
          descuento={ticketPrueba.descuento}
          descuentoPct={ticketPrueba.pct}
          // El ticket de prueba sigue siendo el del descuento por efectivo: es
          // el que sirve para medir el ancho del papel.
          descuentoTipo="efectivo"
        />
      )}
    </div>
  )
}

export default PuestoImpresion
