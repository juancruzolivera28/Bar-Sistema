import { formatearPrecio } from '../formatoMoneda.js'

// Componente de PRESENTACION puro: no trae datos ni mantiene estado, solo
// recibe los campos de una cuenta cerrada (historial) ya resueltos y los
// dibuja para una impresora termica de 80mm. Quien lo usa (PuestoImpresion)
// es responsable de montarlo con la cuenta elegida y llamar a window.print().
//
// Fuera de impresion no se ve (display:none por defecto). Al imprimir,
// @media print oculta el resto de la app (visibility:hidden en body *) y
// muestra solo este contenedor (visibility:visible + position:fixed), para
// que el ticket salga solo, sin el resto de la UI.
function TicketCuenta({ nombreRestaurante, mesaLabel, fecha, detalle, total, metodoPago }) {
  const fechaHora = fecha
    ? new Date(fecha).toLocaleString('es-AR', {
        day: '2-digit',
        month: '2-digit',
        year: 'numeric',
        hour: '2-digit',
        minute: '2-digit'
      })
    : ''

  return (
    <div className="ticket-imprimible">
      <style>{`
        .ticket-imprimible { display: none; }
        @media print {
          @page { size: 80mm auto; margin: 0; }
          body * { visibility: hidden; }
          .ticket-imprimible, .ticket-imprimible * { visibility: visible; }
          .ticket-imprimible {
            display: block;
            position: fixed;
            top: 0;
            left: 0;
            width: 72mm;
            padding: 2mm;
            box-sizing: border-box;
            font-family: 'Courier New', Courier, monospace;
            font-size: 12px;
            color: #000;
            background: #fff;
          }
        }
      `}</style>

      <div style={{ textAlign: 'center', fontWeight: 'bold' }}>{nombreRestaurante}</div>
      <div style={{ textAlign: 'center' }}>{mesaLabel}</div>
      <div style={{ textAlign: 'center' }}>{fechaHora}</div>

      <div style={{ borderTop: '1px dashed #000', margin: '6px 0' }} />

      {(detalle || []).map((item, i) => (
        <div key={i} style={{ display: 'flex', justifyContent: 'space-between', gap: '8px' }}>
          <span>{item.cantidad} x {item.nombre}</span>
          <span>{formatearPrecio((item.precio || 0) * item.cantidad)}</span>
        </div>
      ))}

      <div style={{ borderTop: '1px dashed #000', margin: '6px 0' }} />

      <div style={{ display: 'flex', justifyContent: 'space-between', fontWeight: 'bold', fontSize: '15px' }}>
        <span>TOTAL</span>
        <span>{formatearPrecio(total)}</span>
      </div>

      <div style={{ borderTop: '1px dashed #000', margin: '6px 0' }} />

      {(metodoPago || []).map((pago, i) => (
        <div key={i} style={{ display: 'flex', justifyContent: 'space-between', gap: '8px' }}>
          <span>{pago.metodo}</span>
          <span>{formatearPrecio(pago.monto)}</span>
        </div>
      ))}

      <div style={{ textAlign: 'center', marginTop: '10px' }}>Ticket no fiscal</div>
      <div style={{ textAlign: 'center' }}>¡Gracias por su visita!</div>
    </div>
  )
}

export default TicketCuenta
