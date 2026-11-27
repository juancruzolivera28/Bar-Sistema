import { formatearPrecio } from './formatoMoneda.js'

// Impresora termica de 80mm con el driver "Generic / Text Only" de Windows:
// ese driver imprime SOLO texto plano e ignora CSS, flex y alineaciones, asi
// que la unica forma de alinear columnas es con espacios literales dentro
// del string (padEnd/padStart), no con estilos. COLUMNAS es el ancho real
// de linea en la impresora: se ajusta con el boton "Prueba de ancho" de
// Puesto de impresion (ver generarReglaAncho mas abajo), contando cuantos
// caracteres entran de verdad por linea en la impresora real.
export const COLUMNAS = 42

// El driver rompe acentos, ñ y signos de apertura: normalize('NFD') separa
// cada letra de su tilde (incluida la ñ, que se descompone en "n" + tilde
// combinante) y el regex de abajo descarta esas marcas combinantes.
const DIACRITICOS_COMBINANTES = /[̀-ͯ]/g

function quitarDiacriticos(texto) {
  return String(texto)
    .normalize('NFD')
    .replace(DIACRITICOS_COMBINANTES, '')
    .replace(/ñ/g, 'n')
    .replace(/Ñ/g, 'N')
    .replace(/[¡¿]/g, '')
}

function precioSinSimbolo(valor) {
  return formatearPrecio(valor).replace('$', '')
}

function centrar(texto, columnas = COLUMNAS) {
  const limpio = quitarDiacriticos(texto)
  if (limpio.length >= columnas) return limpio.slice(0, columnas)
  const espacios = columnas - limpio.length
  return ' '.repeat(Math.floor(espacios / 2)) + limpio
}

function separador(columnas = COLUMNAS) {
  return '-'.repeat(columnas)
}

// Linea generica "izquierda ... derecha" de ancho exacto COLUMNAS, para
// textos cortos que siempre entran junto al valor (TOTAL, un metodo de
// pago). Si por algun motivo no entraran, se recorta la izquierda: nunca
// se pisa el valor de la derecha.
function filaAlineada(izquierda, derecha, columnas = COLUMNAS) {
  const der = quitarDiacriticos(derecha)
  let izq = quitarDiacriticos(izquierda)
  const anchoMaximoIzquierda = Math.max(0, columnas - der.length - 1)
  if (izq.length > anchoMaximoIzquierda) izq = izq.slice(0, anchoMaximoIzquierda)
  const relleno = Math.max(1, columnas - izq.length - der.length)
  return izq + ' '.repeat(relleno) + der
}

// Fila de un item: "cant x nombre" a la izquierda, subtotal a la derecha.
// Si el nombre no entra junto al precio en una sola linea, se corta en dos:
// la primera se lleva el texto que entra, la segunda el resto + el precio,
// asi el precio nunca queda pisado.
function filaProducto(cantidad, nombre, subtotal, columnas = COLUMNAS) {
  const izquierdaCompleta = quitarDiacriticos(`${cantidad} x ${nombre}`)
  const derecha = quitarDiacriticos(precioSinSimbolo(subtotal))
  const anchoDisponible = columnas - derecha.length - 1

  if (izquierdaCompleta.length <= anchoDisponible) {
    const relleno = columnas - izquierdaCompleta.length - derecha.length
    return izquierdaCompleta + ' '.repeat(relleno) + derecha
  }

  const primeraLinea = izquierdaCompleta.slice(0, columnas)
  const restante = izquierdaCompleta.slice(columnas, columnas + Math.max(0, anchoDisponible))
  const relleno = Math.max(1, columnas - restante.length - derecha.length)
  const segundaLinea = restante + ' '.repeat(relleno) + derecha

  return `${primeraLinea}\n${segundaLinea}`
}

// Arma el ticket completo como UN SOLO string de lineas de ancho fijo,
// listo para imprimirse tal cual en un <pre> (ver TicketCuenta.jsx): nada
// de esto depende de CSS, asi que un driver que solo entiende texto plano
// lo imprime igual que se ve aca.
export function generarTicketTexto({ nombreRestaurante, mesaLabel, fecha, detalle, total, metodoPago }) {
  const fechaHora = fecha
    ? new Date(fecha).toLocaleString('es-AR', {
        day: '2-digit',
        month: '2-digit',
        year: 'numeric',
        hour: '2-digit',
        minute: '2-digit'
      })
    : ''

  const lineas = []
  lineas.push(centrar(nombreRestaurante || ''))
  lineas.push(centrar(mesaLabel || ''))
  lineas.push(centrar(fechaHora))
  lineas.push(separador())

  for (const item of detalle || []) {
    const subtotal = (item.precio || 0) * item.cantidad
    lineas.push(filaProducto(item.cantidad, item.nombre, subtotal))
  }

  lineas.push(separador())
  lineas.push(filaAlineada('TOTAL', precioSinSimbolo(total)))

  for (const pago of metodoPago || []) {
    lineas.push(filaAlineada(pago.metodo, precioSinSimbolo(pago.monto)))
  }

  lineas.push(centrar('Ticket no fiscal'))
  lineas.push(centrar('Gracias por su visita'))
  lineas.push('', '', '', '')

  return lineas.join('\n')
}

// Regla de ancho: 3 lineas de "1234567890" repetido hasta 60 columnas (ver
// boton "Prueba de ancho" en PuestoImpresion.jsx). Sirve para contar en la
// impresora real cuantos caracteres entran de verdad por linea y ajustar
// la constante COLUMNAS de arriba si hace falta.
export function generarReglaAncho() {
  const unaLinea = '1234567890'.repeat(6)
  return [unaLinea, unaLinea, unaLinea].join('\n')
}
