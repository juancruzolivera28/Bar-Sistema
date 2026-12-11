import { useState, useEffect } from 'react'
import { supabase } from '../db/supabaseClient.js'
import { getRestauranteId } from '../db/database.js'
import { leerCache, escribirCache } from '../cacheMemoria.js'
import { formatearPrecio } from '../formatoMoneda.js'
import { calcularDiaCaja } from '../turnos.js'

function Resumen() {
  // El turno es el dia de caja, con la hora de corte que comparte con el
  // Dashboard (ver src/turnos.js). Antes se calculaba aca mismo y terminaba a
  // las 6:00 en vez de a las 7:00, asi que las ventas de 6:00 a 7:00 no
  // entraban en ningun turno: ahora la ventana es continua.
  const calcularTurno = calcularDiaCaja

  const restauranteId = getRestauranteId()
  const claveTurno = calcularTurno().inicio
  const [datos, setDatos] = useState(() => leerCache(restauranteId, 'resumen', claveTurno) ?? null)

  const RESUMEN_VACIO = {
    cuentas: [],
    totales: { efectivo: 0, transferencia: 0, tarjeta: 0 },
    totalGeneral: 0,
    productos: {},
    cantidadMesas: 0,
    ticketPromedio: 0,
    productoMasVendido: '-',
    // promo: la promo horaria del turno (ver supabase/promo_horaria.sql).
    // INFORMATIVO: el descuento ya esta restado del total del dia. Si el
    // servidor todavia no devuelve la clave, queda en este vacio y el bloque no
    // se muestra.
    promo: { cuentas: 0, base: 0, descuento: 0 },
    // duenos: una linea por mesa de dueños (Boschetti / Pablo) con lo
    // consumido a precio de lista, el descuento y lo cobrado (ver
    // supabase/descuento_duenos.sql). Es INFORMATIVO: esos montos ya estan
    // contados en totalGeneral, en los totales por metodo, en cantidadMesas y
    // en el ticket promedio. Si el servidor todavia no tiene la version nueva
    // de resumen_turno la clave no viene, queda en [] y la pantalla se ve
    // exactamente como antes.
    duenos: []
  }

  async function cargarResumen() {
    const { inicio, fin } = calcularTurno()

    // Antes esto hacia getAll('historial') y agregaba en el cliente. Ahora
    // historial no es legible con la anon key: el resumen del turno lo calcula
    // la RPC resumen_turno del lado del servidor, acotada a este restaurante y
    // a la ventana del turno. Se renderiza exactamente lo mismo que antes.
    const { data, error } = await supabase.rpc('resumen_turno', {
      p_restaurante_id: getRestauranteId(),
      p_desde: inicio,
      p_hasta: fin
    })

    if (error || !data) {
      console.error('resumen_turno:', error)
      // Si ya habia datos (de cache o de una carga previa), los dejamos: no
      // los pisamos con el vacio. Sin nada previo, mismo comportamiento de
      // siempre.
      setDatos(prev => prev ?? RESUMEN_VACIO)
      return
    }

    // La RPC devuelve cada cuenta con fecha (epoch ms); el formato de hora
    // (locale es-AR) se arma en el cliente, igual que antes.
    const cuentas = (data.cuentas || []).map(c => ({
      ...c,
      fechaHora: new Date(c.fecha).toLocaleTimeString('es-AR', { hour: '2-digit', minute: '2-digit' })
    }))

    const nuevosDatos = {
      cuentas,
      totales: data.totales || RESUMEN_VACIO.totales,
      totalGeneral: data.totalGeneral || 0,
      productos: data.productos || {},
      cantidadMesas: data.cantidadMesas || 0,
      ticketPromedio: data.ticketPromedio || 0,
      productoMasVendido: data.productoMasVendido || '-',
      promo: data.promo || RESUMEN_VACIO.promo,
      duenos: data.duenos || []
    }
    setDatos(nuevosDatos)
    escribirCache(restauranteId, 'resumen', claveTurno, nuevosDatos)
  }

  useEffect(() => {
    cargarResumen()
  }, [])

  if (!datos) return <div style={{ padding: '20px', color: '#1a1a1a' }}>Cargando...</div>

  // ?? por si `datos` viene de un cache escrito por una version anterior, que
  // no guardaba esta clave.
  const duenos = datos.duenos ?? []
  const promo = datos.promo ?? RESUMEN_VACIO.promo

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
      <div style={{ marginBottom: '20px' }}>
        <h2 style={{ margin: '0 0 12px 0', textAlign: 'center' }}>Resumen del día</h2>

        <div
          style={{
            display: 'grid',
            gridTemplateColumns: 'repeat(auto-fit, minmax(140px, 1fr))',
            gap: '10px'
          }}
        >
          <div style={estiloTarjeta}>
            <div style={{ color: '#666', fontSize: '12px' }}>
              Mesas cerradas
            </div>
            <div style={{ fontSize: '22px', fontWeight: 'bold' }}>
              {datos.cantidadMesas}
            </div>
          </div>

          <div style={estiloTarjeta}>
            <div style={{ color: '#666', fontSize: '12px' }}>
              Ticket promedio
            </div>
            <div style={{ fontSize: '22px', fontWeight: 'bold' }}>
              {formatearPrecio(datos.ticketPromedio)}
            </div>
          </div>

          <div style={estiloTarjeta}>
            <div style={{ color: '#666', fontSize: '12px' }}>
              Más vendido
            </div>
            <div
              style={{
                fontSize: '16px',
                fontWeight: 'bold'
              }}
            >
              {datos.productoMasVendido}
            </div>
          </div>
        </div>
      </div>

      <div style={{ marginBottom: '20px' }}>
        <div style={{ color: '#666', fontSize: '13px', marginBottom: '4px' }}>Total del día</div>
        <div style={{ fontSize: '40px', fontWeight: 'bold', marginBottom: '16px' }}>
          {formatearPrecio(datos.totalGeneral)}
        </div>

        <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3, 1fr)', gap: '10px' }}>
          {[
            { key: 'efectivo', label: 'Efectivo' },
            { key: 'transferencia', label: 'Transferencia' },
            { key: 'tarjeta', label: 'Tarjeta' },
          ].map(({ key, label }) => (
            <div key={key} style={estiloTarjeta}>
              <div style={{ fontSize: '12px', color: '#666', marginBottom: '4px' }}>{label}</div>
              <div style={{ fontSize: '18px', fontWeight: 'bold' }}>
                {formatearPrecio(datos.totales[key])}
              </div>
            </div>
          ))}
        </div>
      </div>

      {/* Promo horaria: una linea aparte de los descuentos. El descuento ya
          esta restado del total del dia; esto muestra sobre que base se
          aplico y cuanto fue. Solo aparece si hubo alguna cuenta con promo. */}
      {Number(promo.cuentas) > 0 && (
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
            }}>Promo</h3>
            <span style={{ fontSize: '20px', fontWeight: 'bold', color: '#2a9d5c' }}>
              -{formatearPrecio(Number(promo.descuento) || 0)}
            </span>
          </div>
          <div style={{ fontSize: '12px', color: '#666' }}>
            {promo.cuentas} {Number(promo.cuentas) === 1 ? 'cuenta' : 'cuentas'} ·
            sobre {formatearPrecio(Number(promo.base) || 0)} de productos en promo ·
            ya descontado del total del día
          </div>
        </div>
      )}

      {/* Consumo de dueños: una linea INFORMATIVA por mesa. Estas ventas SI
          entran en el total del dia, en los metodos de pago, en "Mesas
          cerradas" y en el ticket promedio: la seccion existe para ver cuanto
          consumieron y cuanto se les descontó. Solo aparece si hubo consumo en
          el turno. */}
      {duenos.length > 0 && (
        <div style={{
          backgroundColor: '#f4f4f5', border: '1px solid #e0e0e0',
          borderRadius: '12px',
          padding: '16px',
          marginBottom: '20px'
        }}>
          <h3 style={{
            color: '#666',
            margin: '0 0 4px 0',
            fontSize: '12px',
            fontWeight: '700',
            textTransform: 'uppercase',
            letterSpacing: '0.06em'
          }}>Consumo de dueños</h3>
          <div style={{ fontSize: '12px', color: '#666', marginBottom: '12px' }}>
            Ya está contado en el total del día
          </div>
          <div style={{ display: 'flex', flexDirection: 'column', gap: '6px' }}>
            {duenos.map((fila, i) => (
              <div key={i} style={{
                backgroundColor: '#ffffff', border: '1px solid #e0e0e0',
                borderRadius: '8px',
                padding: '10px 14px',
                display: 'flex',
                flexDirection: 'column',
                gap: '3px'
              }}>
                <div style={{
                  display: 'flex',
                  justifyContent: 'space-between',
                  alignItems: 'baseline',
                  gap: '10px'
                }}>
                  <span style={{ fontWeight: 'bold' }}>{fila.mesa}</span>
                  <span style={{ fontSize: '12px', color: '#666' }}>
                    {fila.cuentas} {Number(fila.cuentas) === 1 ? 'cuenta' : 'cuentas'}
                  </span>
                </div>
                <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: '13px' }}>
                  <span style={{ color: '#666' }}>Lista</span>
                  <span>{formatearPrecio(Number(fila.total_lista) || 0)}</span>
                </div>
                <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: '13px' }}>
                  <span style={{ color: '#666' }}>Descuento</span>
                  <span style={{ color: '#2a9d5c' }}>-{formatearPrecio(Number(fila.descuento) || 0)}</span>
                </div>
                <div style={{
                  display: 'flex',
                  justifyContent: 'space-between',
                  fontSize: '15px',
                  fontWeight: 'bold'
                }}>
                  <span>Cobrado</span>
                  <span>{formatearPrecio(Number(fila.cobrado) || 0)}</span>
                </div>
              </div>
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
        }}>Productos vendidos</h3>
        {Object.keys(datos.productos).length === 0 ? (
          <p style={{ color: '#888', margin: 0 }}>Sin ventas todavía.</p>
        ) : (
          <div style={{ display: 'flex', flexDirection: 'column', gap: '6px' }}>
            {Object.entries(datos.productos)
              .sort((a, b) => b[1] - a[1])
              .map(([nombre, cantidad]) => (
                <div key={nombre} style={{
                  display: 'flex',
                  justifyContent: 'space-between',
                  alignItems: 'center',
                  backgroundColor: '#ffffff', border: '1px solid #e0e0e0',
                  borderRadius: '8px',
                  padding: '10px 14px'
                }}>
                  <span>{nombre}</span>
                  <span style={{ fontWeight: 'bold', color: '#666' }}>× {cantidad}</span>
                </div>
              ))
            }
          </div>
        )}
      </div>

      <h3 style={{
        color: '#666',
        marginBottom: '12px',
        fontSize: '12px',
        fontWeight: '700',
        textTransform: 'uppercase',
        letterSpacing: '0.06em'
      }}>
        Cuentas cerradas ({datos.cuentas.length})
      </h3>

      {datos.cuentas.length === 0 ? (
        <p style={{ color: '#888' }}>No hay cuentas cerradas hoy.</p>
      ) : (
        <div style={{ display: 'flex', flexDirection: 'column' }}>
          {datos.cuentas.map((cuenta, i) => (
            <div key={i} style={{
              borderBottom: '1px solid #e0e0e0',
              padding: '14px 4px'
            }}>
              <div style={{
                display: 'flex',
                justifyContent: 'space-between',
                marginBottom: '8px'
              }}>
                <span style={{ color: '#666', fontSize: '13px' }}>{cuenta.fechaHora}</span>
                <span style={{ fontWeight: 'bold', fontSize: '16px' }}>
                  {formatearPrecio(cuenta.total)}
                </span>
              </div>

              <div style={{ display: 'flex', flexDirection: 'column', gap: '2px', marginBottom: '8px' }}>
                {cuenta.detalle.map((item, j) => (
                  <div key={j} style={{
                    display: 'flex',
                    justifyContent: 'space-between',
                    fontSize: '13px',
                    color: '#555'
                  }}>
                    <span>{item.nombre} × {item.cantidad}</span>
                    <span>{formatearPrecio(item.precio * item.cantidad)}</span>
                  </div>
                ))}
              </div>

              <div style={{ display: 'flex', gap: '6px', flexWrap: 'wrap' }}>
                {cuenta.metodo_pago.map((pago, j) => (
                  <span key={j} style={{
                    backgroundColor: '#ffffff', border: '1px solid #e0e0e0',
                    borderRadius: '6px',
                    padding: '3px 10px',
                    fontSize: '12px',
                    color: '#666'
                  }}>
                    {pago.metodo}: {formatearPrecio(pago.monto)}
                  </span>
                ))}
              </div>
            </div>
          ))}
        </div>
      )}
    </div>
  )
}

const estiloTarjeta = {
  border: '1px solid #e0e0e0',
  backgroundColor: '#ffffff',
  borderRadius: '12px',
  padding: '16px'
}

export default Resumen
