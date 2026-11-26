// Formato unico de precios para toda la app: "$" + numero con punto como
// separador de miles, sin decimales, con idioma fijo (es-AR) para que no
// dependa de la configuracion regional del celular (coma vs. punto, texto
// de moneda como "US$"/"ARS", etc).
export function formatearPrecio(valor) {
  const numero = Number(valor)
  const seguro = Number.isFinite(numero) ? numero : 0
  const signo = seguro < 0 ? '-' : ''
  const absoluto = Math.round(Math.abs(seguro))
  return `${signo}$${absoluto.toLocaleString('es-AR')}`
}
