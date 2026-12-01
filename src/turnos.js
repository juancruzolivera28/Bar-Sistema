// Dia de caja: unico lugar donde vive la regla de corte del dia.
//
// El dia de caja NO va de medianoche a medianoche: va de HORA_CORTE_CAJA de
// un dia a la misma hora del dia siguiente, porque el bar cierra de
// madrugada y lo que se vende a las 2 de la mañana es parte de la noche
// anterior. La ventana es CONTINUA: no hay ni un minuto que quede fuera de
// algun dia de caja.
//
// Lo usan Resumen (el turno en curso) y Dashboard (el mes y el desglose por
// dia), y la funcion SQL ventas_por_dia recibe la misma hora de corte por
// parametro, asi el cliente y el servidor cortan los dias en el mismo lugar.
export const HORA_CORTE_CAJA = 7

// La zona es fija, no la del dispositivo: un celular con la zona mal
// configurada (o el dueño mirando el Dashboard desde otro pais) tiene que
// ver los mismos dias de caja que la caja del local.
export const ZONA_CAJA = 'America/Argentina/Buenos_Aires'

// Partes de un instante expresadas en la zona de la caja. Intl ya viene en
// el navegador y en Node: no hace falta ninguna libreria de fechas.
function partesEnZona(fecha, zona = ZONA_CAJA) {
  const formato = new Intl.DateTimeFormat('en-US', {
    timeZone: zona,
    hour12: false,
    year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', second: '2-digit'
  })
  const p = {}
  for (const parte of formato.formatToParts(fecha)) {
    if (parte.type !== 'literal') p[parte.type] = Number(parte.value)
  }
  // hour12:false puede devolver 24 en vez de 0 para la medianoche.
  if (p.hour === 24) p.hour = 0
  return p
}

// Cuanto esta corrida la zona respecto de UTC en ESE instante (en ms).
function desfasajeZona(fecha, zona) {
  const p = partesEnZona(fecha, zona)
  const comoSiFueraUtc = Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second)
  return comoSiFueraUtc - fecha.getTime()
}

// Epoch en ms del instante "anio-mes-dia hora:00:00" leido como hora de
// pared de la zona. Dos pasadas porque el desfasaje depende del instante que
// se esta buscando (el clasico problema del huevo y la gallina con los
// cambios de horario): la primera pasada da un candidato, la segunda lo
// corrige si ese candidato cae de otro lado del cambio. Argentina no tiene
// horario de verano desde 2009, pero asi no depende de eso.
//
// dia y mes pueden desbordar (dia 0 = ultimo del mes anterior, mes 12 =
// enero del año siguiente): Date.UTC lo normaliza solo, que es justo lo que
// hace falta para "el dia anterior" y "el mes siguiente".
function epochEnZona(anio, mes, dia, hora, zona = ZONA_CAJA) {
  const tentativo = Date.UTC(anio, mes, dia, hora, 0, 0, 0)
  const candidato = tentativo - desfasajeZona(new Date(tentativo), zona)
  return tentativo - desfasajeZona(new Date(candidato), zona)
}

// Dia de caja que contiene a `ahora`: [inicio, fin) en epoch ms.
// Si todavia no dieron las HORA_CORTE_CAJA, el dia de caja arranco ayer.
export function calcularDiaCaja(ahora = new Date()) {
  const p = partesEnZona(ahora)
  const diaInicio = p.day - (p.hour < HORA_CORTE_CAJA ? 1 : 0)
  return {
    inicio: epochEnZona(p.year, p.month - 1, diaInicio, HORA_CORTE_CAJA),
    fin: epochEnZona(p.year, p.month - 1, diaInicio + 1, HORA_CORTE_CAJA)
  }
}

// Mes de caja: del dia 1 a las HORA_CORTE_CAJA al dia 1 del mes siguiente a
// la misma hora. Se mide con la MISMA regla que los dias para que la suma de
// los dias del mes de exactamente el total del mes, sin sobras ni faltantes.
//
// `mes` es 0..11, igual que Date#getMonth, que es lo que ya usa Dashboard.
export function calcularMesCaja(anio, mes) {
  return {
    inicio: epochEnZona(anio, mes, 1, HORA_CORTE_CAJA),
    fin: epochEnZona(anio, mes + 1, 1, HORA_CORTE_CAJA)
  }
}

// A que dia de caja pertenece un instante, como 'YYYY-MM-DD'. Es el espejo
// exacto de lo que hace ventas_por_dia en SQL:
//   (fecha at time zone zona - hora_corte horas)::date
// Lo usa el script de verificacion para comparar los dos lados.
export function diaCajaDe(epochMs, zona = ZONA_CAJA) {
  const p = partesEnZona(new Date(epochMs), zona)
  // Restar la hora de corte sobre la hora de pared y quedarse con la fecha.
  const corrido = new Date(Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second) - HORA_CORTE_CAJA * 60 * 60 * 1000)
  const aa = corrido.getUTCFullYear()
  const mm = String(corrido.getUTCMonth() + 1).padStart(2, '0')
  const dd = String(corrido.getUTCDate()).padStart(2, '0')
  return `${aa}-${mm}-${dd}`
}
