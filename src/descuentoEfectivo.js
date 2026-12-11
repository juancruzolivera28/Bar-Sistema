// Descuentos: por pago 100% en efectivo, de las mesas de dueños y de la promo
// horaria.
//
// ESTE ARCHIVO NO DECIDE NADA SOBRE PLATA. Es un espejo del calculo que hace
// la RPC cerrar_cuenta (ver supabase/descuento_efectivo.sql y
// supabase/descuento_duenos.sql) y existe SOLO para que el modal de pago pueda
// mostrar el descuento antes de confirmar.
// El numero que se cobra, se guarda y se imprime lo calcula siempre el
// servidor: si este archivo y el SQL alguna vez no coincidieran, gana el SQL y
// el unico efecto seria un preview equivocado.
//
// EL PORCENTAJE NO ESTA ACA. Entra como parametro `pct`, y el unico lugar
// donde vive es la funcion SQL descuento_efectivo_pct, que el cliente lee por
// RPC (ver DetalleMesa.jsx). Si `pct` es null/undefined (no se pudo leer, por
// ejemplo sin conexion) no se aplica descuento y el modal no muestra nada:
// asi nunca se muestra un descuento inventado.
//
// Reglas (decididas por el dueño, replicadas del SQL):
//   * Solo si metodo_pago tiene UN unico metodo y es efectivo.
//   * Mixto (mas de un metodo) u otro metodo: sin descuento, ni siquiera
//     sobre la parte en efectivo.
//   * descuento = round(total_lista * pct / 100), al peso entero.
//     Math.round redondea .5 para arriba y round() de Postgres redondea .5
//     alejandose de cero: para totales positivos (los unicos posibles) dan
//     exactamente el mismo numero.
//   * total_cobrado = total_lista - descuento.

// Un unico metodo y es efectivo. Normaliza igual que el SQL
// (lower(btrim(...))), asi " Efectivo " cuenta como efectivo en los dos lados.
export function esSoloEfectivo(metodoPago) {
  if (!Array.isArray(metodoPago) || metodoPago.length !== 1) return false
  const metodo = String(metodoPago[0]?.metodo ?? '').trim().toLowerCase()
  return metodo === 'efectivo'
}

export function calcularDescuentoEfectivo({ totalLista, metodoPago, pct }) {
  const lista = Number(totalLista)
  const porcentaje = Number(pct)

  const datosValidos =
    Number.isFinite(lista) && lista > 0 &&
    Number.isFinite(porcentaje) && porcentaje > 0

  const aplica = datosValidos && esSoloEfectivo(metodoPago)
  const descuento = aplica ? Math.round(lista * porcentaje / 100) : 0

  return {
    aplica,
    descuento,
    totalCobrado: (Number.isFinite(lista) ? lista : 0) - descuento,
    // El pct que de verdad se aplico (0 si no hubo descuento): lo usa el
    // ticket de prueba para la etiqueta, sin repetir el numero en ningun lado.
    pct: aplica ? porcentaje : 0
  }
}

// Descuento de las mesas de dueños (Boschetti / Pablo).
//
// Mismo contrato que calcularDescuentoEfectivo para que ModalPago los use
// igual, y las mismas dos reglas de oro: el porcentaje entra por parametro (lo
// lee del servidor con la RPC descuento_duenos_pct, ver DetalleMesa.jsx) y si
// no se pudo leer no se muestra ningun descuento.
//
// La diferencia con el de efectivo es que NO depende del metodo de pago:
// aplica con efectivo, transferencia, tarjeta y mixto. Y no se acumula con el
// de efectivo: cuando esta este, el otro no se evalua, igual que en
// cerrar_cuenta (ver supabase/descuento_duenos.sql).
export function calcularDescuentoDuenos({ totalLista, pct }) {
  const lista = Number(totalLista)
  const porcentaje = Number(pct)

  const aplica =
    Number.isFinite(lista) && lista > 0 &&
    Number.isFinite(porcentaje) && porcentaje > 0

  const descuento = aplica ? Math.round(lista * porcentaje / 100) : 0

  return {
    aplica,
    descuento,
    totalCobrado: (Number.isFinite(lista) ? lista : 0) - descuento,
    pct: aplica ? porcentaje : 0
  }
}

// Promo horaria: el porcentaje va SOLO sobre el subtotal de las filas del pedido
// que la base sello con en_promo (ver supabase/promo_horaria.sql). El resto de
// la cuenta queda a precio de lista.
//
// Espejo exacto de la rama de promo de cerrar_cuenta:
//     base      = suma de precio * cantidad de las filas con en_promo
//     descuento = round(base * pct / 100)
// Quien decide que fila esta en promo es el servidor: aca solo se lee el sello
// que vino en cada fila del pedido.
//
// A diferencia de los otros dos, NO devuelve totalCobrado: el descuento es
// sobre una parte de la cuenta, asi que el total a cobrar lo calcula el que
// llama como  total de lista - descuento.
export function calcularDescuentoPromo({ pedidos, pct }) {
  const porcentaje = Number(pct)
  const filas = Array.isArray(pedidos) ? pedidos : []

  const base = filas.reduce((acc, p) => {
    if (!p?.en_promo) return acc
    return acc + (Number(p.precio) || 0) * (Number(p.cantidad) || 0)
  }, 0)

  const aplica = base > 0 && Number.isFinite(porcentaje) && porcentaje > 0
  const descuento = aplica ? Math.round(base * porcentaje / 100) : 0

  return {
    aplica,
    base,
    descuento,
    pct: aplica ? porcentaje : 0
  }
}
