import { useState, useEffect, useRef, useCallback, memo } from 'react'
import { Trash2 } from 'lucide-react'
import { getAll, getEntreFechas, agregar, eliminar, getRestauranteId } from '../db/database.js'
import { supabase } from '../db/supabaseClient.js'
import { leerCache, escribirCache } from '../cacheMemoria.js'
import { formatearPrecio } from '../formatoMoneda.js'
import { calcularMesCaja, HORA_CORTE_CAJA, ZONA_CAJA } from '../turnos.js'

const CATEGORIAS = ['Proveedores', 'Sueldos', 'Servicios', 'Alquiler', 'Otros']

function fechaISOHoy() {
  const d = new Date()
  const mm = String(d.getMonth() + 1).padStart(2, '0')
  const dd = String(d.getDate()).padStart(2, '0')
  return `${d.getFullYear()}-${mm}-${dd}`
}

function fechaCorta(ms) {
  return new Date(ms).toLocaleDateString('es-AR', { day: '2-digit', month: '2-digit' })
}

// Cuenta sin cobro del periodo en que las mesas de dueños eran cortesia (total
// 0, metodo "cortesia"). Desde supabase/descuento_duenos.sql ninguna venta
// nueva lleva esta marca, asi que historial.cortesia = true identifica
// exactamente a esas filas viejas. Se excluyen de los ingresos para que no
// cuenten como cuentas cerradas de $0; no se borran ni se recalculan.
const esCuentaSinCobro = (fila) => fila.cortesia === true

// "2026-11-30" -> "Lun 30/11". La fecha viene de ventas_por_dia como texto
// plano YYYY-MM-DD, que es un DIA DE CAJA, no un instante: se arma con
// new Date(a, m, d) (medianoche local) y NO con new Date("2026-11-30"), que
// el navegador interpreta como UTC y en Argentina mostraria el dia anterior.
function etiquetaDiaCaja(fechaIso) {
  const [anio, mes, dia] = fechaIso.split('-').map(Number)
  const d = new Date(anio, mes - 1, dia)
  const nombre = d.toLocaleDateString('es-AR', { weekday: 'short' }).replace('.', '')
  return `${nombre.charAt(0).toUpperCase()}${nombre.slice(1)} ${String(dia).padStart(2, '0')}/${String(mes).padStart(2, '0')}`
}

// Trae el desglose por dia de caja. Si falla (o si la funcion todavia no esta
// creada en la base) devuelve lista vacia y lo loguea: el resto del Dashboard
// tiene que seguir andando igual, como ya hace Resumen con resumen_turno.
async function cargarVentasPorDia(restauranteId, desde, hasta) {
  const { data, error } = await supabase.rpc('ventas_por_dia', {
    p_restaurante_id: restauranteId,
    p_desde: desde,
    p_hasta: hasta,
    p_hora_corte: HORA_CORTE_CAJA,
    p_zona: ZONA_CAJA
  })
  if (error || !data) {
    console.error('ventas_por_dia:', error)
    return []
  }
  return data
}

// Desglose del consumo de las mesas de dueños, una fila por mesa. Mismo
// criterio que la de arriba: si falla (o si la funcion todavia no esta creada
// en la base) devuelve lista vacia y lo loguea, y el resto del Dashboard sigue
// andando igual. Lo agrega el servidor para que no lo pueda truncar el tope de
// filas de PostgREST.
async function cargarConsumoDuenos(restauranteId, desde, hasta) {
  const { data, error } = await supabase.rpc('consumo_duenos_por_mesa', {
    p_restaurante_id: restauranteId,
    p_desde: desde,
    p_hasta: hasta
  })
  if (error || !data) {
    console.error('consumo_duenos_por_mesa:', error)
    return []
  }
  return data
}

// A nivel de modulo y memoizadas: cada tecla tipeada en el formulario de
// "+ Gasto" re-renderiza Dashboard entero: mientras `ingreso`/`gasto` sigan
// siendo el mismo objeto (cargarDatos solo trae datos nuevos en el bump de
// refrescar, no en cada tecla) estas filas se saltean ese re-render.
const FilaIngreso = memo(function FilaIngreso({ ingreso, numeroMesa }) {
  return (
    <div style={{
      display: 'flex',
      justifyContent: 'space-between',
      alignItems: 'center',
      borderBottom: '1px solid #e0e0e0',
      padding: '10px 4px'
    }}>
      <div>
        <div style={{ fontSize: '13px', color: '#666' }}>
          {fechaCorta(ingreso.fecha)}
        </div>
        <div style={{ fontSize: '12px', color: '#666', marginTop: '2px' }}>
          {numeroMesa != null ? `Mesa ${numeroMesa} · ` : ''}cuenta cerrada
        </div>
      </div>
      <span style={{ fontWeight: 'bold', color: '#2a9d5c' }}>
        {formatearPrecio(ingreso.total)}
      </span>
    </div>
  )
})

// Una fila del desglose de "Consumo de dueños": una por mesa (Boschetti,
// Pablo), con lo consumido a precio de lista, el descuento y lo que se cobro.
// Los numeros ya vienen sumados del servidor (consumo_duenos_por_mesa).
const FilaDuenos = memo(function FilaDuenos({ fila }) {
  const cuentas = Number(fila.cuentas) || 0
  const lista = Number(fila.total_lista) || 0
  const descuento = Number(fila.descuento) || 0
  const cobrado = Number(fila.cobrado) || 0

  const renglon = { display: 'flex', justifyContent: 'space-between', fontSize: '13px' }

  return (
    <div style={{
      backgroundColor: '#ffffff',
      border: '1px solid #e0e0e0',
      borderRadius: '10px',
      padding: '12px 14px',
      display: 'flex',
      flexDirection: 'column',
      gap: '4px'
    }}>
      <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'baseline', gap: '10px' }}>
        <span style={{ fontWeight: 'bold', fontSize: '15px' }}>{fila.mesa}</span>
        <span style={{ fontSize: '12px', color: '#666' }}>
          {cuentas} {cuentas === 1 ? 'cuenta' : 'cuentas'}
        </span>
      </div>
      <div style={renglon}>
        <span style={{ color: '#666' }}>Consumo a precio de lista</span>
        <span>{formatearPrecio(lista)}</span>
      </div>
      <div style={renglon}>
        <span style={{ color: '#666' }}>Descuento</span>
        <span style={{ color: '#2a9d5c' }}>-{formatearPrecio(descuento)}</span>
      </div>
      <div style={{ ...renglon, fontSize: '15px', fontWeight: 'bold' }}>
        <span>Cobrado</span>
        <span>{formatearPrecio(cobrado)}</span>
      </div>
    </div>
  )
})

// Una fila del desglose por dia de caja. Los montos ya vienen sumados del
// servidor (ventas_por_dia): aca solo se formatean. Sin barra de color en el
// borde: mismo estilo claro y de bordes finos que el resto de la pantalla.
const FilaDia = memo(function FilaDia({ dia }) {
  const metodos = [
    ['Efectivo', dia.efectivo],
    ['Transferencia', dia.transferencia],
    ['Tarjeta', dia.tarjeta],
    ['Otros', dia.otros]
  ].filter(([, monto]) => Number(monto) > 0)

  const cuentas = Number(dia.cuentas) || 0
  const descuentos = Number(dia.descuentos) || 0
  // Parte de `descuentos` que fue de la promo horaria. Si el servidor todavia
  // no tiene la version de ventas_por_dia con esta clave, queda en 0 y no se
  // dibuja nada.
  const descuentoPromo = Number(dia.descuento_promo) || 0

  return (
    <div style={{
      backgroundColor: '#ffffff',
      border: '1px solid #e0e0e0',
      borderRadius: '10px',
      padding: '12px 14px'
    }}>
      <div style={{
        display: 'flex',
        justifyContent: 'space-between',
        alignItems: 'baseline',
        gap: '10px'
      }}>
        <span style={{ fontWeight: 'bold', fontSize: '15px' }}>
          {etiquetaDiaCaja(dia.fecha)}
        </span>
        <span style={{ fontWeight: 'bold', fontSize: '20px', color: '#2a9d5c' }}>
          {formatearPrecio(dia.total)}
        </span>
      </div>

      <div style={{ fontSize: '12px', color: '#666', marginTop: '4px' }}>
        {cuentas} {cuentas === 1 ? 'cuenta' : 'cuentas'}
        {descuentos > 0 && ` · ${formatearPrecio(descuentos)} en descuentos`}
        {descuentoPromo > 0 && ` · ${formatearPrecio(descuentoPromo)} de promo`}
      </div>

      {metodos.length > 0 && (
        <div style={{ display: 'flex', gap: '6px', flexWrap: 'wrap', marginTop: '8px' }}>
          {metodos.map(([nombre, monto]) => (
            <span key={nombre} style={{
              backgroundColor: '#f4f4f5',
              border: '1px solid #e0e0e0',
              borderRadius: '6px',
              padding: '3px 10px',
              fontSize: '12px',
              color: '#666'
            }}>
              {nombre}: {formatearPrecio(monto)}
            </span>
          ))}
        </div>
      )}
    </div>
  )
})

const FilaGasto = memo(function FilaGasto({ gasto, onEliminar }) {
  return (
    <div style={{
      display: 'flex',
      justifyContent: 'space-between',
      alignItems: 'center',
      borderBottom: '1px solid #e0e0e0',
      padding: '10px 4px',
      gap: '10px',
      flexWrap: 'wrap'
    }}>
      <div style={{ minWidth: 0 }}>
        <div style={{ fontWeight: 'bold', fontSize: '15px' }}>
          {gasto.descripcion}
        </div>
        <div style={{ fontSize: '12px', color: '#666', marginTop: '2px' }}>
          {fechaCorta(gasto.fecha)} · {gasto.categoria}
        </div>
      </div>
      <div style={{ display: 'flex', alignItems: 'center', gap: '12px' }}>
        <span style={{ fontWeight: 'bold', color: '#c0392b' }}>
          {formatearPrecio(gasto.monto)}
        </span>
        <button
          onClick={() => onEliminar(gasto)}
          aria-label="Eliminar"
          style={{
            width: '40px',
            height: '40px',
            flexShrink: 0,
            background: 'transparent',
            border: '1px solid #e0a9a2',
            borderRadius: '8px',
            color: '#c0392b',
            padding: 0,
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
            cursor: 'pointer'
          }}
        >
          <Trash2 size={18} />
        </button>
      </div>
    </div>
  )
})

function Dashboard({ refrescar }) {
  const hoy = new Date()
  const [mes, setMes] = useState(hoy.getMonth())
  const [anio, setAnio] = useState(hoy.getFullYear())
  const [ingresos, setIngresos] = useState([])
  const [gastos, setGastos] = useState([])
  const [mesasPorId, setMesasPorId] = useState({})
  const [ventasPorDia, setVentasPorDia] = useState([])
  // Desglose del consumo de las mesas de dueños, una fila por mesa. Viene
  // sumado del servidor (consumo_duenos_por_mesa), con el nombre de la mesa ya
  // resuelto.
  const [duenosPorMesa, setDuenosPorMesa] = useState([])
  const [nuevoGasto, setNuevoGasto] = useState(false)
  const [form, setForm] = useState({
    descripcion: '',
    monto: '',
    categoria: CATEGORIAS[0],
    fecha: fechaISOHoy()
  })

  useEffect(() => {
    cargarDatos()
  }, [mes, anio, refrescar])

  async function cargarDatos() {
    const restauranteId = getRestauranteId()
    const claveMes = `${anio}-${mes}`

    // Si hay un ultimo dato conocido de este mes para este restaurante, lo
    // mostramos de entrada (sin esperar la red) mientras se refresca abajo.
    const cacheado = leerCache(restauranteId, 'dashboard', claveMes)
    if (cacheado) {
      setIngresos(cacheado.ingresos)
      setGastos(cacheado.gastos)
      setMesasPorId(cacheado.mesasPorId)
      setVentasPorDia(cacheado.ventasPorDia ?? [])
      // ?? [] por si el cache quedo escrito por una version anterior, que no
      // guardaba esta clave (mismo criterio que ventasPorDia).
      setDuenosPorMesa(cacheado.duenosPorMesa ?? [])
    }

    // Mes de caja: del dia 1 a las 7 al dia 1 del mes siguiente a las 7 (ver
    // src/turnos.js). Antes era de medianoche a medianoche en la zona del
    // dispositivo; con esto la suma de los dias de abajo da exactamente el
    // total del mes, sin que las ventas de la madrugada del dia 1 queden
    // contadas en dos meses o en ninguno.
    const { inicio, fin } = calcularMesCaja(anio, mes)

    const [historialMes, gastosMes, todasMesas, porDia, porMesaDuenos] = await Promise.all([
      getEntreFechas('historial', 'fecha', inicio, fin),
      getEntreFechas('gastos', 'fecha', inicio, fin),
      getAll('mesas'),
      // El desglose por dia lo agrega el servidor: una fila por dia en vez de
      // una por cuenta, asi no lo puede truncar el tope de filas de PostgREST
      // (1000 por defecto) como si puede pasarle al historial de arriba.
      cargarVentasPorDia(restauranteId, inicio, fin),
      // Idem el desglose de las mesas de dueños: una fila por mesa.
      cargarConsumoDuenos(restauranteId, inicio, fin)
    ])

    const lookup = {}
    todasMesas.forEach(m => { lookup[m.id] = m.numero })

    // Las ventas de las mesas de dueños son ingresos como cualquier otra y
    // entran aca por su monto cobrado. Lo unico que se saca son las cuentas sin
    // cobro del periodo anterior: con total 0 no mueven el Total Ganado, pero
    // si inflarian el contador de "Ingresos" como cuentas cerradas de $0.
    const ingresosOrdenados = historialMes
      .sort((a, b) => b.fecha - a.fecha)
      .filter(h => !esCuentaSinCobro(h))
    const gastosOrdenados = gastosMes.sort((a, b) => b.fecha - a.fecha)

    setMesasPorId(lookup)
    setIngresos(ingresosOrdenados)
    setDuenosPorMesa(porMesaDuenos)
    setGastos(gastosOrdenados)
    setVentasPorDia(porDia)
    escribirCache(restauranteId, 'dashboard', claveMes, {
      ingresos: ingresosOrdenados,
      duenosPorMesa: porMesaDuenos,
      gastos: gastosOrdenados,
      mesasPorId: lookup,
      ventasPorDia: porDia
    })
  }

  function mesAnterior() {
    if (mes === 0) {
      setMes(11)
      setAnio(anio - 1)
    } else {
      setMes(mes - 1)
    }
  }

  function mesSiguiente() {
    if (mes === 11) {
      setMes(0)
      setAnio(anio + 1)
    } else {
      setMes(mes + 1)
    }
  }

  function abrirNuevo() {
    setNuevoGasto(true)
    setForm({ descripcion: '', monto: '', categoria: CATEGORIAS[0], fecha: fechaISOHoy() })
  }

  function cancelar() {
    setNuevoGasto(false)
    setForm({ descripcion: '', monto: '', categoria: CATEGORIAS[0], fecha: fechaISOHoy() })
  }

  async function guardarGasto() {
    const monto = parseFloat(form.monto)
    if (!form.descripcion.trim() || !form.fecha || isNaN(monto) || monto <= 0) {
      alert('Completá descripción, un monto mayor a 0 y una fecha.')
      return
    }
    const gastoNuevo = {
      descripcion: form.descripcion.trim(),
      monto,
      categoria: form.categoria,
      fecha: new Date(`${form.fecha}T12:00:00`).getTime()
    }
    await agregar('gastos', gastoNuevo)
    cancelar()
    cargarDatos()
  }

  async function eliminarGasto(gasto) {
    const confirmar = window.confirm(`¿Eliminar "${gasto.descripcion}"?`)
    if (!confirmar) return
    await eliminar('gastos', gasto.id)
    cargarDatos()
  }

  const totalGanado = ingresos.reduce((s, i) => s + i.total, 0)
  const totalGastado = gastos.reduce((s, g) => s + g.monto, 0)
  const neta = totalGanado - totalGastado

  // Totales del consumo de dueños del mes: la suma de las filas por mesa que
  // devolvio el servidor. Solo para el encabezado de la seccion.
  const duenosLista = duenosPorMesa.reduce((s, f) => s + (Number(f.total_lista) || 0), 0)
  const duenosDescuento = duenosPorMesa.reduce((s, f) => s + (Number(f.descuento) || 0), 0)
  const duenosCobrado = duenosPorMesa.reduce((s, f) => s + (Number(f.cobrado) || 0), 0)

  const nombreMesRaw = new Date(anio, mes, 1)
    .toLocaleDateString('es-AR', { month: 'long', year: 'numeric' })
  const nombreMes = nombreMesRaw.charAt(0).toUpperCase() + nombreMesRaw.slice(1)

  // Handler estable (mismo patron que DetalleMesa/Stock): el ref siempre
  // apunta a la version mas nueva de eliminarGasto sin que esta cambie ni un
  // poco, para que FilaGasto pueda saltearse re-renders innecesarios.
  const eliminarGastoRef = useRef(eliminarGasto)
  eliminarGastoRef.current = eliminarGasto
  const manejarClickEliminarGasto = useCallback((gasto) => eliminarGastoRef.current(gasto), [])

  const formulario = (
    <div style={{
      backgroundColor: '#f4f4f5', border: '1px solid #e0e0e0',
      borderRadius: '12px',
      padding: '16px',
      marginBottom: '16px',
      display: 'flex',
      flexDirection: 'column',
      gap: '10px'
    }}>
      <input
        placeholder="Descripción (ej: Compra de cerveza a distribuidor)"
        value={form.descripcion}
        onChange={(e) => setForm({ ...form, descripcion: e.target.value })}
        style={estiloInput}
      />
      <input
        placeholder="Monto"
        type="number"
        value={form.monto}
        onChange={(e) => setForm({ ...form, monto: e.target.value })}
        style={{ ...estiloInput, fontSize: '20px', fontWeight: '600' }}
      />
      <select
        value={form.categoria}
        onChange={(e) => setForm({ ...form, categoria: e.target.value })}
        style={estiloInput}
      >
        {CATEGORIAS.map(c => (
          <option key={c} value={c}>{c}</option>
        ))}
      </select>
      <input
        type="date"
        value={form.fecha}
        onChange={(e) => setForm({ ...form, fecha: e.target.value })}
        style={{
          ...estiloInput,
          minWidth: 0,
          maxWidth: '100%',
          appearance: 'none',
          WebkitAppearance: 'none',
          textAlign: 'left'
        }}
      />
      <div style={{ display: 'flex', gap: '10px' }}>
        <button
          onClick={guardarGasto}
          style={{
            flex: 1,
            backgroundColor: '#1a73e8',
            color: 'white',
            border: 'none',
            borderRadius: '8px',
            padding: '12px',
            fontSize: '15px',
            cursor: 'pointer'
          }}
        >
          Guardar
        </button>
        <button
          onClick={cancelar}
          style={{
            flex: 1,
            backgroundColor: '#e0e0e0',
            color: '#1a1a1a',
            border: 'none',
            borderRadius: '8px',
            padding: '12px',
            fontSize: '15px',
            cursor: 'pointer'
          }}
        >
          Cancelar
        </button>
      </div>
    </div>
  )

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
      <div style={{ display: 'flex', alignItems: 'center', marginBottom: '20px', gap: '12px' }}>
        <h2 style={{ margin: 0 }}>Dashboard</h2>
        <button
          onClick={abrirNuevo}
          style={{
            marginLeft: 'auto',
            backgroundColor: '#1a73e8',
            color: 'white',
            border: 'none',
            borderRadius: '8px',
            padding: '10px 16px',
            fontSize: '15px',
            cursor: 'pointer'
          }}
        >
          + Gasto
        </button>
      </div>

      <div style={{
        display: 'flex',
        alignItems: 'center',
        justifyContent: 'center',
        gap: '6px',
        marginBottom: '20px'
      }}>
        <button
          onClick={mesAnterior}
          aria-label="Mes anterior"
          style={{
            background: 'none',
            border: 'none',
            color: '#1a1a1a',
            borderRadius: '10px',
            width: '44px',
            height: '44px',
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
            fontSize: '18px',
            cursor: 'pointer'
          }}
        >
          ‹
        </button>
        <span style={{
          fontSize: '17px',
          fontWeight: 'bold',
          minWidth: '140px',
          textAlign: 'center'
        }}>
          {nombreMes}
        </span>
        <button
          onClick={mesSiguiente}
          aria-label="Mes siguiente"
          style={{
            background: 'none',
            border: 'none',
            color: '#1a1a1a',
            borderRadius: '10px',
            width: '44px',
            height: '44px',
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
            fontSize: '18px',
            cursor: 'pointer'
          }}
        >
          ›
        </button>
      </div>

      <div style={{
        display: 'grid',
        gridTemplateColumns: 'repeat(auto-fit, minmax(140px, 1fr))',
        gap: '10px',
        marginBottom: '20px'
      }}>
        <div style={estiloTarjeta}>
          <div style={{ color: '#666', fontSize: '12px' }}>Total Ganado</div>
          <div style={{ fontSize: '20px', fontWeight: 'bold', color: '#2a9d5c' }}>
            {formatearPrecio(totalGanado)}
          </div>
        </div>
        <div style={estiloTarjeta}>
          <div style={{ color: '#666', fontSize: '12px' }}>Total Gastado</div>
          <div style={{ fontSize: '20px', fontWeight: 'bold', color: '#c0392b' }}>
            {formatearPrecio(totalGastado)}
          </div>
        </div>
        <div style={estiloTarjeta}>
          <div style={{ color: '#666', fontSize: '12px' }}>Ganancia Neta</div>
          <div style={{
            fontSize: '20px',
            fontWeight: 'bold',
            color: neta >= 0 ? '#2a9d5c' : '#c0392b'
          }}>
            {formatearPrecio(neta)}
          </div>
        </div>
      </div>

      {nuevoGasto && formulario}

      {/* Por dia: una fila por dia de caja (de las 7 a las 7, ver
          src/turnos.js), el mas reciente arriba. Los numeros los agrega el
          servidor con ventas_por_dia, asi que la suma de estos dias da
          exactamente el "Total Ganado" de arriba. */}
      <div style={{
        backgroundColor: '#f4f4f5', border: '1px solid #e0e0e0',
        borderRadius: '12px',
        padding: '16px',
        marginBottom: '20px'
      }}>
        <h3 style={{
          color: '#666',
          margin: '0 0 12px 0',
          fontSize: '12px',
          fontWeight: '700',
          textTransform: 'uppercase',
          letterSpacing: '0.06em'
        }}>
          Por día ({ventasPorDia.length})
        </h3>
        {ventasPorDia.length === 0 ? (
          <p style={{ color: '#666', margin: 0 }}>Sin ventas este mes.</p>
        ) : (
          <div style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
            {ventasPorDia.map((dia) => (
              <FilaDia key={dia.fecha} dia={dia} />
            ))}
          </div>
        )}
      </div>

      {/* Consumo de dueños: desglose POR MESA. A diferencia de la etapa de
          cortesia, esto SI es ingreso y ya esta sumado en el Total Ganado y en
          la lista de Ingresos: la seccion existe para ver cuanto consumieron y
          cuanto se les descontó. Solo aparece si hubo consumo este mes. */}
      {duenosPorMesa.length > 0 && (
        <div style={{
          backgroundColor: '#f4f4f5', border: '1px solid #e0e0e0',
          borderRadius: '12px',
          padding: '16px',
          marginBottom: '20px'
        }}>
          <div style={{
            display: 'flex',
            justifyContent: 'space-between',
            alignItems: 'baseline',
            gap: '10px',
            marginBottom: '4px'
          }}>
            <h3 style={{
              color: '#666',
              margin: 0,
              fontSize: '12px',
              fontWeight: '700',
              textTransform: 'uppercase',
              letterSpacing: '0.06em'
            }}>
              Consumo de dueños
            </h3>
            <span style={{ fontSize: '20px', fontWeight: 'bold', color: '#2a9d5c' }}>
              {formatearPrecio(duenosCobrado)}
            </span>
          </div>
          <div style={{ fontSize: '12px', color: '#666', marginBottom: '12px' }}>
            {formatearPrecio(duenosLista)} de consumo · {formatearPrecio(duenosDescuento)} de
            descuento · lo cobrado ya está sumado al total ganado
          </div>
          <div style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
            {duenosPorMesa.map((fila) => (
              <FilaDuenos key={fila.mesa_id} fila={fila} />
            ))}
          </div>
        </div>
      )}

      <div style={{
        backgroundColor: '#f4f4f5', border: '1px solid #e0e0e0',
        borderRadius: '12px',
        padding: '16px',
        marginBottom: '20px'
      }}>
        <h3 style={{
          color: '#666',
          margin: '0 0 12px 0',
          fontSize: '12px',
          fontWeight: '700',
          textTransform: 'uppercase',
          letterSpacing: '0.06em'
        }}>
          Ingresos ({ingresos.length})
        </h3>
        {ingresos.length === 0 ? (
          <p style={{ color: '#888', margin: 0 }}>Sin ingresos este mes.</p>
        ) : (
          <div style={{ display: 'flex', flexDirection: 'column' }}>
            {ingresos.map((ingreso) => (
              <FilaIngreso key={ingreso.id} ingreso={ingreso} numeroMesa={mesasPorId[ingreso.mesa_id]} />
            ))}
          </div>
        )}
      </div>

      <div style={{
        backgroundColor: '#f4f4f5', border: '1px solid #e0e0e0',
        borderRadius: '12px',
        padding: '16px',
        marginBottom: '20px'
      }}>
        <h3 style={{
          color: '#666',
          margin: '0 0 12px 0',
          fontSize: '12px',
          fontWeight: '700',
          textTransform: 'uppercase',
          letterSpacing: '0.06em'
        }}>
          Gastos ({gastos.length})
        </h3>
        {gastos.length === 0 ? (
          <p style={{ color: '#888', margin: 0 }}>Sin gastos este mes.</p>
        ) : (
          <div style={{ display: 'flex', flexDirection: 'column' }}>
            {gastos.map((gasto) => (
              <FilaGasto key={gasto.id} gasto={gasto} onEliminar={manejarClickEliminarGasto} />
            ))}
          </div>
        )}
      </div>
    </div>
  )
}

const estiloTarjeta = {
  border: '1px solid #e0e0e0',
  backgroundColor: '#ffffff',
  borderRadius: '12px',
  padding: '16px'
}

const estiloInput = {
  backgroundColor: '#ffffff',
  border: '1px solid #ccc',
  borderRadius: '8px',
  padding: '12px',
  fontSize: '15px',
  color: '#1a1a1a',
  width: '100%',
  boxSizing: 'border-box'
}

export default Dashboard
