import { createPortal } from 'react-dom'
import { formatearPrecio } from '../formatoMoneda.js'

// Componente de PRESENTACION puro: no trae datos ni mantiene estado, solo
// recibe los campos de una cuenta cerrada (historial) ya resueltos y los
// dibuja para una impresora termica de 80mm. Quien lo usa (PuestoImpresion)
// es responsable de montarlo con la cuenta elegida, medir su alto real y
// llamar a window.print() (ver ese archivo para el @page dinamico).
//
// Se renderiza via portal directo a <body>, COMO HERMANO de #root, no como
// descendiente: asi, al imprimir, #root se puede ocultar entero con
// display:none (sin dejar paginas en blanco, a diferencia de visibility:
// hidden) sin que eso se lleve puesto al ticket. Fuera de impresion esta
// posicionado fuera de pantalla (position:fixed; left:-9999px), NO con
// display:none, a proposito: asi sigue teniendo layout real y su alto se
// puede medir con getBoundingClientRect() en cualquier momento, antes de
// imprimir.
function obtenerContenedorPortal() {
  let el = document.getElementById('ticket-portal')
  if (!el) {
    el = document.createElement('div')
    el.id = 'ticket-portal'
    document.body.appendChild(el)
  }
  return el
}

const estiloFila = { display: 'flex', justifyContent: 'space-between', gap: '8px', breakInside: 'avoid', pageBreakInside: 'avoid' }
const estiloSeparador = { borderTop: '1px dashed #000', margin: '6px 0', breakInside: 'avoid', pageBreakInside: 'avoid' }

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

  return createPortal(
    <div className="ticket-imprimible" aria-hidden="true">
      <style>{`
        .ticket-imprimible {
          position: fixed;
          top: 0;
          left: -9999px;
          width: 72mm;
          padding: 2mm;
          box-sizing: border-box;
          font-family: 'Courier New', Courier, monospace;
          font-size: 12px;
          color: #000;
          background: #fff;
        }
        @media print {
          html, body { height: auto; margin: 0; padding: 0; }
          /* Todo lo que no sea el ticket se oculta con display:none (nunca
             visibility/opacity: esas dejan la altura reservada y generan
             paginas en blanco). El ticket es hermano de #root via portal,
             asi que ocultar #root entero no lo afecta. */
          #root { display: none; }
          .ticket-imprimible { left: 0; }
        }
      `}</style>

      <div style={{ textAlign: 'center', fontWeight: 'bold', breakInside: 'avoid', pageBreakInside: 'avoid' }}>{nombreRestaurante}</div>
      <div style={{ textAlign: 'center', breakInside: 'avoid', pageBreakInside: 'avoid' }}>{mesaLabel}</div>
      <div style={{ textAlign: 'center', breakInside: 'avoid', pageBreakInside: 'avoid' }}>{fechaHora}</div>

      <div style={estiloSeparador} />

      {(detalle || []).map((item, i) => (
        <div key={i} style={estiloFila}>
          <span>{item.cantidad} x {item.nombre}</span>
          <span>{formatearPrecio((item.precio || 0) * item.cantidad)}</span>
        </div>
      ))}

      <div style={estiloSeparador} />

      <div style={{ ...estiloFila, fontWeight: 'bold', fontSize: '15px' }}>
        <span>TOTAL</span>
        <span>{formatearPrecio(total)}</span>
      </div>

      <div style={estiloSeparador} />

      {(metodoPago || []).map((pago, i) => (
        <div key={i} style={estiloFila}>
          <span>{pago.metodo}</span>
          <span>{formatearPrecio(pago.monto)}</span>
        </div>
      ))}

      <div style={{ textAlign: 'center', marginTop: '10px', breakInside: 'avoid', pageBreakInside: 'avoid' }}>Ticket no fiscal</div>
      <div style={{ textAlign: 'center', breakInside: 'avoid', pageBreakInside: 'avoid' }}>¡Gracias por su visita!</div>
    </div>,
    obtenerContenedorPortal()
  )
}

export default TicketCuenta
