import { createPortal } from 'react-dom'
import { generarTicketTexto, generarReglaAncho } from '../ticketTexto.js'

function obtenerContenedorPortal() {
  let el = document.getElementById('ticket-portal')
  if (!el) {
    el = document.createElement('div')
    el.id = 'ticket-portal'
    document.body.appendChild(el)
  }
  return el
}

// Un solo <pre> monoespaciado con el texto ya armado (generarTicketTexto o
// generarReglaAncho, ver ../ticketTexto.js): nada de flex, tablas ni
// elementos extra adentro, porque el driver "Generic / Text Only" ignora
// cualquier CSS y solo imprime los caracteres tal cual estan en el string.
//
// Se renderiza via portal, COMO HERMANO de #root (no descendiente): asi, al
// imprimir, #root se puede ocultar entero con display:none (sin dejar
// paginas en blanco, a diferencia de visibility:hidden) sin que eso se
// lleve puesto al ticket. Fuera de impresion esta posicionado fuera de
// pantalla (position:fixed; left:-9999px), NO con display:none, a
// proposito: asi sigue teniendo layout real y su alto se puede medir con
// getBoundingClientRect() en cualquier momento, antes de imprimir.
function TicketTexto({ texto }) {
  return createPortal(
    <>
      <style>{`
        .ticket-imprimible {
          position: fixed;
          top: 0;
          left: -9999px;
          margin: 0;
          padding: 0;
          background: #fff;
          color: #000;
          font-family: 'Courier New', Courier, monospace;
          font-size: 12px;
          white-space: pre;
        }
        @media print {
          html, body { height: auto; margin: 0; padding: 0; }
          #root { display: none; }
          .ticket-imprimible { left: 0; }
        }
      `}</style>
      <pre className="ticket-imprimible" aria-hidden="true">{texto}</pre>
    </>,
    obtenerContenedorPortal()
  )
}

// totalLista / descuento / descuentoPct / descuentoTipo son opcionales: sin
// descuento (o en una cuenta vieja que no los tiene) generarTicketTexto los
// ignora y el ticket sale igual que siempre. descuentoTipo solo elige la
// etiqueta (dueños o efectivo), ver ../ticketTexto.js.
function TicketCuenta({
  nombreRestaurante, mesaLabel, fecha, detalle, total, metodoPago,
  totalLista, descuento, descuentoPct, descuentoTipo
}) {
  const texto = generarTicketTexto({
    nombreRestaurante, mesaLabel, fecha, detalle, total, metodoPago,
    totalLista, descuento, descuentoPct, descuentoTipo
  })
  return <TicketTexto texto={texto} />
}

export function PruebaAnchoTicket() {
  return <TicketTexto texto={generarReglaAncho()} />
}

export default TicketCuenta
