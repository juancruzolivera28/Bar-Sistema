import { formatearPrecio } from './formatoMoneda.js'

// Impresora termica de 80mm con el driver "Generic / Text Only" de Windows:
// ese driver imprime SOLO texto plano e ignora CSS, flex y alineaciones, asi
// que la unica forma de alinear columnas es con espacios literales dentro
// del string (padEnd/padStart), no con estilos.
//
// COLUMNAS_PAPEL: cuantos caracteres entran de verdad por linea en la
// impresora. Se ajusta con el boton "Prueba de ancho" de Puesto de
// impresion (ver generarReglaAncho mas abajo), contando los caracteres que
// salen antes de cortarse.
// COLUMNAS_TICKET: ancho del contenido del ticket (items, precios,
// separadores). Menor que COLUMNAS_PAPEL para dejar un margen y que el
// bloque quede centrado en el papel en vez de pegado al borde.
// LINEAS_FINALES: renglones en blanco al final, para que el corte de la
// impresora no pise el texto del ticket.
//
// Estos tres son los VALORES INICIALES (respaldo): el panel "Ajustes de
// impresion" de Puesto de impresion (ver PuestoImpresion.jsx) permite
// pisarlos por PC via localStorage, para calibrar sin tocar codigo. Ver
// leerAjustesTicket/guardarAjustesTicket mas abajo.
export const COLUMNAS_PAPEL = 64
export const COLUMNAS_TICKET = 60
export const LINEAS_FINALES = 14

// Limites de los ajustes editables desde la UI (ver PasoAjuste en
// PuestoImpresion.jsx) y usados tambien para validar lo guardado en
// localStorage antes de confiar en ello.
export const LIMITES_AJUSTES_TICKET = {
  columnasPapel: { min: 30, max: 90 },
  columnasTicket: { min: 24, max: 88 },
  lineasFinales: { min: 0, max: 30 }
}

const LS_AJUSTES_TICKET = 'puesto_impresion_ajustes_ticket'

function esEnteroEnRango(valor, min, max) {
  return Number.isInteger(valor) && valor >= min && valor <= max
}

// Lee la preferencia de esta PC (localStorage, nunca se sincroniza con el
// servidor). Cada campo se valida por separado contra LIMITES_AJUSTES_TICKET
// y, si no existe o es invalido, se cae al valor inicial de arriba -
// columnasTicket ademas nunca puede superar la columnasPapel ya resuelta.
export function leerAjustesTicket() {
  let guardado
  try {
    const crudo = localStorage.getItem(LS_AJUSTES_TICKET)
    guardado = crudo ? JSON.parse(crudo) : null
  } catch {
    guardado = null
  }

  const { columnasPapel: limPapel, columnasTicket: limTicket, lineasFinales: limLineas } = LIMITES_AJUSTES_TICKET

  const columnasPapel = (guardado && esEnteroEnRango(guardado.columnasPapel, limPapel.min, limPapel.max))
    ? guardado.columnasPapel
    : COLUMNAS_PAPEL

  const columnasTicket = (
    guardado &&
    esEnteroEnRango(guardado.columnasTicket, limTicket.min, limTicket.max) &&
    guardado.columnasTicket <= columnasPapel
  ) ? guardado.columnasTicket : COLUMNAS_TICKET

  const lineasFinales = (guardado && esEnteroEnRango(guardado.lineasFinales, limLineas.min, limLineas.max))
    ? guardado.lineasFinales
    : LINEAS_FINALES

  return { columnasPapel, columnasTicket, lineasFinales }
}

export function guardarAjustesTicket(ajustes) {
  try {
    localStorage.setItem(LS_AJUSTES_TICKET, JSON.stringify(ajustes))
  } catch {
    // localStorage no disponible (modo privado, cuota llena): el panel
    // sigue andando, solo no recuerda la preferencia entre recargas.
  }
}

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

function centrar(texto, columnas) {
  const limpio = quitarDiacriticos(texto)
  if (limpio.length >= columnas) return limpio.slice(0, columnas)
  const espacios = columnas - limpio.length
  return ' '.repeat(Math.floor(espacios / 2)) + limpio
}

function separador(columnas) {
  return '-'.repeat(columnas)
}

// Linea generica "izquierda ... derecha" de ancho exacto `columnas`, para
// textos cortos que siempre entran junto al valor (TOTAL, un metodo de
// pago). Si por algun motivo no entraran, se recorta la izquierda: nunca
// se pisa el valor de la derecha.
function filaAlineada(izquierda, derecha, columnas) {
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
function filaProducto(cantidad, nombre, subtotal, columnas) {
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

// Unas lineas pueden traer un '\n' adentro (el wrap de filaProducto a dos
// lineas): aca se aplanan a lineas fisicas individuales y se le antepone el
// margen a CADA una, para que el bloque entero quede centrado en el papel.
function armarLineasFinales(lineas, margenIzq) {
  return lineas
    .join('\n')
    .split('\n')
    .map(linea => ' '.repeat(margenIzq) + linea)
    .join('\n')
}

// Arma el ticket completo como UN SOLO string de lineas de ancho fijo,
// listo para imprimirse tal cual en un <pre> (ver TicketCuenta.jsx): nada
// de esto depende de CSS, asi que un driver que solo entiende texto plano
// lo imprime igual que se ve aca. Los anchos/renglones finales se leen de
// la preferencia de esta PC (leerAjustesTicket), con los valores iniciales
// de arriba como respaldo.
//
// totalLista / descuento / descuentoPct / descuentoTipo son opcionales y
// vienen de la fila de historial (via cuentas_para_imprimir): si descuento es 0
// o no viene -el caso de cualquier venta sin descuento, y de todas las ventas
// anteriores a esta funcionalidad- el ticket sale EXACTAMENTE igual que antes,
// sin ninguna linea nueva. `total` es siempre el total COBRADO.
export function generarTicketTexto({
  nombreRestaurante, mesaLabel, fecha, detalle, total, metodoPago,
  totalLista, descuento, descuentoPct, descuentoTipo
}) {
  const { columnasPapel, columnasTicket, lineasFinales } = leerAjustesTicket()
  // Margen a cada lado del contenido para que quede centrado dentro de
  // columnasPapel, recalculado segun los anchos vigentes.
  const margenIzq = Math.floor((columnasPapel - columnasTicket) / 2)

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
  lineas.push(centrar(nombreRestaurante || '', columnasTicket))
  lineas.push(centrar(mesaLabel || '', columnasTicket))
  lineas.push(centrar(fechaHora, columnasTicket))
  lineas.push(separador(columnasTicket))

  for (const item of detalle || []) {
    const subtotal = (item.precio || 0) * item.cantidad
    // Las lineas que entraron en la promo se marcan. Sin acentos ni ñ: el
    // driver "Generic / Text Only" no tiene garantizado el juego de caracteres
    // y el resto del texto fijo del ticket tampoco los usa.
    const nombre = item.en_promo ? `${item.nombre} (promo)` : item.nombre
    lineas.push(filaProducto(item.cantidad, nombre, subtotal, columnasTicket))
  }

  lineas.push(separador(columnasTicket))

  // Subtotal + descuento, SOLO cuando hubo descuento. El porcentaje y el TIPO
  // de descuento vienen del servidor (descuentoPct / descuentoTipo, ver
  // cuentas_para_imprimir); si por lo que sea no llegaron, la linea se imprime
  // sin el porcentaje -y como descuento de efectivo, que es el caso de todas
  // las ventas anteriores a las mesas de dueños- antes que con un numero o una
  // etiqueta inventados.
  const lista = Number(totalLista)
  const desc = Number(descuento)
  const hayDescuento =
    Number.isFinite(desc) && desc > 0 &&
    Number.isFinite(lista) && lista > 0

  if (hayDescuento) {
    const pct = Number(descuentoPct)
    const base = descuentoTipo === 'duenos' ? 'Descuento dueños'
      : descuentoTipo === 'promo' ? 'Promo'
        : 'Descuento efectivo'
    const etiqueta = (Number.isFinite(pct) && pct > 0)
      ? `${base} ${pct}%`
      : base
    lineas.push(filaAlineada('Subtotal', precioSinSimbolo(lista), columnasTicket))
    // En negativo: precioSinSimbolo le saca el "$" a formatearPrecio, que ya
    // pone el signo adelante ("-$1.000" -> "-1.000").
    lineas.push(filaAlineada(etiqueta, precioSinSimbolo(-desc), columnasTicket))
  }

  lineas.push(filaAlineada('TOTAL', precioSinSimbolo(total), columnasTicket))

  for (const pago of metodoPago || []) {
    lineas.push(filaAlineada(pago.metodo, precioSinSimbolo(pago.monto), columnasTicket))
  }

  lineas.push(centrar('Ticket no fiscal', columnasTicket))
  lineas.push(centrar('Gracias por su visita', columnasTicket))

  // Renglones en blanco al final para que el corte no pise el texto. Un
  // renglon realmente vacio lo ignoran algunos drivers (no avanzan papel),
  // asi que cada uno lleva un espacio normal, y el ultimo un "." para
  // garantizar que ese avance final no se recorte.
  for (let i = 0; i < lineasFinales; i++) {
    lineas.push(i === lineasFinales - 1 ? '.' : ' ')
  }

  return armarLineasFinales(lineas, margenIzq)
}

// Regla de ancho: 3 lineas de "1234567890" repetido hasta 60 columnas (ver
// boton "Prueba de ancho" en PuestoImpresion.jsx). Mide el ancho fisico real
// del papel, no el del contenido del ticket: no lleva margen ni centrado.
// Sirve para contar en la impresora real cuantos caracteres entran de
// verdad por linea y ajustar COLUMNAS_PAPEL de arriba si hace falta.
export function generarReglaAncho() {
  const unaLinea = '1234567890'.repeat(6)
  return [unaLinea, unaLinea, unaLinea].join('\n')
}
