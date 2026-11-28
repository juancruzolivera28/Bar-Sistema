// Descuento por pago 100% en efectivo.
//
// ESTE ARCHIVO NO DECIDE NADA SOBRE PLATA. Es un espejo del calculo que hace
// la RPC cerrar_cuenta (ver supabase/descuento_efectivo.sql) y existe SOLO
// para que el modal de pago pueda mostrar el descuento antes de confirmar.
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
