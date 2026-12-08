import { useState } from 'react'
import { formatearPrecio } from '../formatoMoneda.js'
import { calcularDescuentoEfectivo, calcularDescuentoDuenos } from '../descuentoEfectivo.js'

// Desglose del descuento por pago 100% en efectivo. Es SOLO informativo: el
// descuento real lo calcula y lo aplica la RPC cerrar_cuenta del servidor (ver
// supabase/descuento_efectivo.sql). Por eso muestra los tres numeros juntos
// -total de lista, descuento y total a cobrar-: lo que el mozo tiene que
// cobrar es el ultimo.
function DesgloseDescuento({ titulo, totalLista, descuento, totalCobrado, pct }) {
  const fila = { display: 'flex', justifyContent: 'space-between', fontSize: '14px' }
  return (
    <div style={{
      backgroundColor: '#e6f4ea',
      border: '1px solid #bfe3cb',
      borderRadius: '10px',
      padding: '12px',
      display: 'flex',
      flexDirection: 'column',
      gap: '6px'
    }}>
      <div style={{ fontSize: '12px', fontWeight: 'bold', color: '#2a9d5c' }}>
        {titulo}
      </div>
      <div style={fila}>
        <span style={{ color: '#666' }}>Total de lista</span>
        <span>{formatearPrecio(totalLista)}</span>
      </div>
      <div style={fila}>
        <span style={{ color: '#666' }}>Descuento {pct}%</span>
        <span style={{ color: '#2a9d5c' }}>-{formatearPrecio(descuento)}</span>
      </div>
      <div style={{ ...fila, fontSize: '16px', fontWeight: 'bold' }}>
        <span>A cobrar</span>
        <span>{formatearPrecio(totalCobrado)}</span>
      </div>
    </div>
  )
}

// descuentoPct viene del servidor (RPC descuento_efectivo_pct, ver
// DetalleMesa.jsx) y es null mientras no se pudo leer: en ese caso no se
// muestra ningun descuento y el cierre se hace sin descuento, asi nunca se
// anuncia algo distinto de lo que se va a cobrar.
//
// descuentoDuenosPct es el porcentaje de la mesa si es una mesa de dueños
// (Boschetti / Pablo), tambien leido del servidor (RPC descuento_duenos_pct), y
// 0 o null en cualquier otra mesa. Cuando aplica:
//   * el descuento se muestra SIEMPRE, no solo si el pago es en efectivo,
//     porque no depende del metodo;
//   * NO se muestra el preview del descuento por efectivo: los dos descuentos
//     no se acumulan y manda el de dueños (igual que en cerrar_cuenta);
//   * lo que falta pagar se mide contra el total A COBRAR (el de lista menos el
//     descuento), que es lo que el servidor va a exigir que sumen los pagos de
//     un mixto.
// Los metodos de pago son los normales: estas mesas se cobran.
function ModalPago({ total, onConfirmar, onCancelar, procesando = false, descuentoPct = null, descuentoDuenosPct = null }) {
  const [modo, setModo] = useState(null) // null | 'mixto'
  const [pagos, setPagos] = useState([])
  const [metodoActual, setMetodoActual] = useState('efectivo')
  const [montoActual, setMontoActual] = useState('')

  // Descuento de mesa de dueños: no depende del metodo, asi que se sabe de
  // entrada. Si el porcentaje no se pudo leer, `aplica` es false y el modal se
  // comporta como en cualquier mesa.
  const duenos = calcularDescuentoDuenos({ totalLista: total, pct: descuentoDuenosPct })

  // Lo que hay que cobrar de verdad. En una mesa normal es el total de lista
  // (el descuento por efectivo lo aplica el servidor recien al confirmar); en
  // una mesa de dueños ya viene con el descuento aplicado.
  const totalACobrar = duenos.aplica ? duenos.totalCobrado : total

  const totalPagado = pagos.reduce((acc, p) => acc + p.monto, 0)
  // `falta` se mide contra el total A COBRAR, que es contra lo que reconcilia
  // el mixto del lado del servidor (ver supabase/descuento_duenos.sql).
  const falta = totalACobrar - totalPagado

  // Preview para los botones directos: que pasaria si cobra todo en efectivo.
  // Solo tiene sentido en una mesa normal: en una de dueños el descuento ya
  // esta aplicado y no se suma otro.
  const siPagaEfectivo = calcularDescuentoEfectivo({
    totalLista: total,
    metodoPago: [{ metodo: 'efectivo', monto: total }],
    pct: descuentoPct
  })
  // Preview para el modo mixto: aplica solo si lo que armo termina siendo un
  // unico pago en efectivo (misma regla que el servidor). Abajo se muestra
  // recien cuando falta === 0, para no anunciar un total a cobrar mientras el
  // mozo todavia esta cargando pagos (con la cuenta incompleta, lo que hay
  // armado no es lo que se va a confirmar).
  const siConfirmaMixto = calcularDescuentoEfectivo({
    totalLista: total,
    metodoPago: pagos,
    pct: descuentoPct
  })

  function pagoDirecto(metodo) {
    // El monto informado lo ignora el servidor cuando hay un solo metodo (lo
    // fija el mismo), pero se manda el que de verdad se cobra.
    onConfirmar([{ metodo, monto: totalACobrar }])
  }

  function agregarPago() {
    const monto = parseFloat(montoActual)
    if (!monto || monto <= 0) {
      alert('Ingresá un monto válido.')
      return
    }
    if (monto > falta) {
      alert(`El monto no puede superar lo que falta: ${formatearPrecio(falta)}`)
      return
    }
    setPagos([...pagos, { metodo: metodoActual, monto }])
    setMontoActual('')
  }

  function quitarPago(index) {
    setPagos(pagos.filter((_, i) => i !== index))
  }

  function etiquetaMetodo(metodo) {
    if (metodo === 'efectivo') return 'Efectivo'
    if (metodo === 'transferencia') return 'Transferencia'
    if (metodo === 'tarjeta') return 'Tarjeta'
    return metodo
  }

  return (
    <div style={{
      position: 'fixed',
      top: 0, left: 0, right: 0, bottom: 0,
      backgroundColor: 'rgba(0,0,0,0.5)',
      display: 'flex',
      alignItems: 'center',
      justifyContent: 'center',
      zIndex: 100,
      padding: '16px'
    }}>
      <div style={{
        backgroundColor: '#ffffff',
        borderRadius: '16px',
        padding: '24px',
        width: '100%',
        maxWidth: '420px',
        color: '#1a1a1a',
        boxShadow: '0 8px 40px rgba(0,0,0,0.2)'
      }}>

        <h3 style={{ margin: '0 0 8px 0', fontSize: '18px' }}>Cerrar cuenta</h3>
        <div style={{ fontSize: '28px', fontWeight: 'bold', marginBottom: '24px' }}>
          Total: {formatearPrecio(total)}
        </div>

        {modo === null && (
          <div style={{ display: 'flex', flexDirection: 'column', gap: '10px' }}>
            {/* Mesa de dueños: el descuento ya esta decidido, va con cualquier
                metodo. Por eso se muestra sin condicion y NO se muestra el
                preview del descuento por efectivo: no se acumulan. */}
            {duenos.aplica && (
              <DesgloseDescuento
                titulo="MESA DE DUEÑOS"
                totalLista={total}
                descuento={duenos.descuento}
                totalCobrado={duenos.totalCobrado}
                pct={duenos.pct}
              />
            )}
            {!duenos.aplica && siPagaEfectivo.aplica && (
              <DesgloseDescuento
                titulo="SI PAGA TODO EN EFECTIVO"
                totalLista={total}
                descuento={siPagaEfectivo.descuento}
                totalCobrado={siPagaEfectivo.totalCobrado}
                pct={siPagaEfectivo.pct}
              />
            )}
            {procesando && (
              <div style={{ textAlign: 'center', color: '#666', fontSize: '14px', padding: '4px' }}>
                Procesando...
              </div>
            )}
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3, 1fr)', gap: '10px' }}>
              {['efectivo', 'transferencia', 'tarjeta'].map((metodo) => (
                <button
                  key={metodo}
                  onClick={() => pagoDirecto(metodo)}
                  disabled={procesando}
                  style={{
                    backgroundColor: '#f4f4f5',
                    color: '#1a1a1a',
                    border: '1px solid #ddd',
                    borderRadius: '10px',
                    padding: '16px 8px',
                    fontSize: '15px',
                    cursor: procesando ? 'not-allowed' : 'pointer',
                    opacity: procesando ? 0.6 : 1
                  }}
                >
                  {etiquetaMetodo(metodo)}
                </button>
              ))}
            </div>
            <button
              onClick={() => setModo('mixto')}
              disabled={procesando}
              style={{
                backgroundColor: '#1a73e8',
                color: 'white',
                border: 'none',
                borderRadius: '10px',
                padding: '16px',
                fontSize: '15px',
                marginTop: '2px',
                cursor: procesando ? 'not-allowed' : 'pointer',
                opacity: procesando ? 0.6 : 1
              }}
            >
              Mixto
            </button>
            <button
              onClick={onCancelar}
              disabled={procesando}
              style={{
                backgroundColor: 'transparent',
                color: '#666',
                border: 'none',
                minHeight: '44px',
                display: 'flex',
                alignItems: 'center',
                justifyContent: 'center',
                padding: '0 10px',
                fontSize: '14px',
                cursor: procesando ? 'not-allowed' : 'pointer'
              }}
            >
              Cancelar
            </button>
          </div>
        )}

        {modo === 'mixto' && (
          <div style={{ display: 'flex', flexDirection: 'column', gap: '12px' }}>

            <div style={{
              padding: '0 2px',
              display: 'flex',
              justifyContent: 'space-between'
            }}>
              <span style={{ color: '#666', fontSize: '14px' }}>Pagado</span>
              <span style={{ fontWeight: 'bold', color: '#666', fontSize: '14px' }}>{formatearPrecio(totalPagado)}</span>
            </div>

            <div style={{
              backgroundColor: falta > 0 ? '#fff4e0' : '#e6f4ea',
              borderRadius: '10px',
              padding: '12px',
              display: 'flex',
              justifyContent: 'space-between'
            }}>
              <span style={{ color: '#666' }}>Falta</span>
              <span style={{ fontWeight: 'bold', color: falta > 0 ? '#e07b00' : '#2a9d5c' }}>
                {formatearPrecio(falta)}
              </span>
            </div>

            {pagos.length > 0 && (
              <div style={{ display: 'flex', flexDirection: 'column', gap: '6px' }}>
                {pagos.map((pago, i) => (
                  <div key={i} style={{
                    display: 'flex',
                    justifyContent: 'space-between',
                    alignItems: 'center',
                    backgroundColor: '#f4f4f5',
                    borderRadius: '8px',
                    padding: '8px 12px'
                  }}>
                    <span>{etiquetaMetodo(pago.metodo)}</span>
                    <div style={{ display: 'flex', alignItems: 'center', gap: '10px' }}>
                      <span>{formatearPrecio(pago.monto)}</span>
                      <button
                        onClick={() => quitarPago(i)}
                        aria-label="Quitar pago"
                        style={{
                          background: '#c0392b',
                          border: 'none',
                          color: 'white',
                          borderRadius: '8px',
                          width: '44px',
                          height: '44px',
                          display: 'flex',
                          alignItems: 'center',
                          justifyContent: 'center',
                          cursor: 'pointer',
                          fontSize: '18px'
                        }}
                      >
                        ×
                      </button>
                    </div>
                  </div>
                ))}
              </div>
            )}

            {falta > 0 && (
              <div style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
                <div style={{ display: 'flex', gap: '8px' }}>
                  {['efectivo', 'transferencia', 'tarjeta'].map((m) => (
                    <button
                      key={m}
                      onClick={() => setMetodoActual(m)}
                      style={{
                        flex: 1,
                        backgroundColor: metodoActual === m ? '#1a73e8' : '#f4f4f5',
                        color: metodoActual === m ? 'white' : '#1a1a1a',
                        border: metodoActual === m ? 'none' : '1px solid #ddd',
                        borderRadius: '8px',
                        minHeight: '44px',
                        display: 'flex',
                        alignItems: 'center',
                        justifyContent: 'center',
                        padding: '0 6px',
                        fontSize: '12px',
                        cursor: 'pointer'
                      }}
                    >
                      {etiquetaMetodo(m)}
                    </button>
                  ))}
                </div>
                <div style={{ display: 'flex', gap: '8px' }}>
                  <input
                    type="number"
                    placeholder={`Monto (máx ${formatearPrecio(falta)})`}
                    value={montoActual}
                    onChange={(e) => setMontoActual(e.target.value)}
                    style={{
                      flex: 1,
                      backgroundColor: '#ffffff',
                      border: '1px solid #ccc',
                      borderRadius: '8px',
                      padding: '10px',
                      fontSize: '15px',
                      color: '#1a1a1a'
                    }}
                  />
                  <button
                    onClick={agregarPago}
                    aria-label="Agregar pago"
                    style={{
                      backgroundColor: '#2a9d5c',
                      color: 'white',
                      border: 'none',
                      borderRadius: '8px',
                      minHeight: '44px',
                      minWidth: '44px',
                      display: 'flex',
                      alignItems: 'center',
                      justifyContent: 'center',
                      padding: '0 16px',
                      fontSize: '15px',
                      cursor: 'pointer'
                    }}
                  >
                    +
                  </button>
                </div>
              </div>
            )}

            {/* En una mesa de dueños el descuento ya esta aplicado en el
                "Falta" de arriba (que arranca en el total a cobrar), asi que se
                muestra el desglose para que quede claro de donde sale ese
                numero. Y no se evalua el de efectivo: no se acumulan. */}
            {duenos.aplica && (
              <DesgloseDescuento
                titulo="MESA DE DUEÑOS"
                totalLista={total}
                descuento={duenos.descuento}
                totalCobrado={duenos.totalCobrado}
                pct={duenos.pct}
              />
            )}
            {!duenos.aplica && falta === 0 && siConfirmaMixto.aplica && (
              <DesgloseDescuento
                titulo="UN SOLO PAGO EN EFECTIVO: LLEVA DESCUENTO"
                totalLista={total}
                descuento={siConfirmaMixto.descuento}
                totalCobrado={siConfirmaMixto.totalCobrado}
                pct={siConfirmaMixto.pct}
              />
            )}

            <div style={{ display: 'flex', gap: '10px', marginTop: '4px' }}>
              <button
                onClick={() => { setModo(null); setPagos([]) }}
                disabled={procesando}
                style={{
                  flex: 1,
                  backgroundColor: '#e0e0e0',
                  color: '#1a1a1a',
                  border: 'none',
                  borderRadius: '8px',
                  minHeight: '44px',
                  display: 'flex',
                  alignItems: 'center',
                  justifyContent: 'center',
                  padding: '0 12px',
                  fontSize: '15px',
                  cursor: procesando ? 'not-allowed' : 'pointer',
                  opacity: procesando ? 0.6 : 1
                }}
              >
                Atrás
              </button>
              <button
                onClick={() => onConfirmar(pagos)}
                disabled={falta > 0 || procesando}
                style={{
                  flex: 1,
                  backgroundColor: falta === 0 ? '#2a9d5c' : '#e0e0e0',
                  color: falta === 0 ? 'white' : '#999',
                  border: 'none',
                  borderRadius: '8px',
                  minHeight: '44px',
                  display: 'flex',
                  alignItems: 'center',
                  justifyContent: 'center',
                  padding: '0 12px',
                  fontSize: '15px',
                  cursor: (falta === 0 && !procesando) ? 'pointer' : 'not-allowed'
                }}
              >
                {procesando ? 'Procesando...' : 'Confirmar'}
              </button>
            </div>
          </div>
        )}
      </div>
    </div>
  )
}

export default ModalPago
