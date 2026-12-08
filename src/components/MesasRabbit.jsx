import { useState, useEffect, useMemo, memo, forwardRef, useImperativeHandle } from 'react'
import { getAll, agregar, eliminar } from '../db/database.js'
import { useLongPress } from './useLongPress.js'
import ModalConfirmarEliminarMesa from './ModalConfirmarEliminarMesa.jsx'

// Columnas que carga cargarMesas: MesasRabbit usa id/numero/estado (la
// separacion plano/extra es por POSICIONES_RABBIT, no por "fija") y nombre,
// que es lo que se dibuja en las mesas de cortesia en lugar del numero.
// Antes traia "*" como el resto de la app.
const COLUMNAS_MESA = 'id,numero,estado,nombre'

// Plano fijo de Rabbit (analogo a mesas.jsx para Vuelos Bar, pero con su
// propia forma), medido sobre el diagrama del dueño. Cada mesa: x/y del
// CENTRO en % del plano (x: % del ancho; y: en las mismas unidades que las
// zonas de abajo, 0..100 para el dibujo original -- ver ALTO_BASE/ALTO_TOTAL
// mas abajo para como se convierte a % real de alto); w/h OPCIONALES,
// tambien en % del ANCHO del plano (no del alto: asi la forma rectangular
// de cada mesa no se deforma aunque el plano se estire mas o menos
// verticalmente) -- si faltan se usan TAMANO_DEFECTO.w/h; rot opcional en
// grados para las mesas giradas.
//
// Numeracion por filas, de arriba hacia abajo y de izquierda a derecha: el
// numero de cada mesa acompaña el orden en que se leen en el plano. Para
// renumerar una mesa alcanza con reasignar su clave aca (y renumerarla en la
// base: el numero que se ve sale de mesas.numero, esto solo dice DONDE se
// dibuja cada numero).
//
// El local saco las 4 mesas que estaban ADENTRO y las paso a la zona de
// afuera: son las que hoy llevan los numeros 17, 18, 19 y 20, en las mismas
// tres columnas que 10/11/12 (x = 46, 61 y 83.5) en los lugares libres hacia
// abajo. La zona de adentro (el poligono "amarillo" del svg) quedo vacia,
// sin tocar su dibujo.
//
// Ninguna mesa esta rotada ni tiene tamaño propio, pero w/h/rot siguen
// soportados mas abajo por si alguna vuelve a necesitarlos.
//
// Verificado por geometria: ningun par de mesas se superpone, ninguna cae en
// zona gris, en una pared ni fuera del plano, y a 360px de ancho (con el
// padding lateral de 8px) cada mesa mide 48.2 x 35.4 px reales, por encima
// del minimo de 40x30.
const POSICIONES_RABBIT = {
  1: { x: 31, y: 26.7 }, 2: { x: 46, y: 22.7 }, 3: { x: 61, y: 22.7 },
  4: { x: 46, y: 33.2 }, 5: { x: 61, y: 33.2 },
  6: { x: 31, y: 41.2 }, 7: { x: 46, y: 43.7 }, 8: { x: 61, y: 43.7 },
  9: { x: 31, y: 55.7 }, 10: { x: 46, y: 61.7 }, 11: { x: 61, y: 61.7 },
  12: { x: 83.5, y: 61.7 },
  13: { x: 46, y: 72.2 }, 14: { x: 61, y: 72.2 }, 15: { x: 83.5, y: 72.2 },
  16: { x: 46, y: 82.7 },
  // Las 4 que salieron de adentro, alineadas con las columnas y las filas
  // que ya existian (filas cada 10.5: 61.7, 72.2, 82.7, 93.2).
  17: { x: 61,   y: 82.7 },   // columna de la 11, al lado de la 16
  18: { x: 83.5, y: 82.7 },   // columna de la 12, debajo de la 15
  19: { x: 46,   y: 93.2 },   // columna de la 10, debajo de la 16
  20: { x: 61,   y: 93.2 }    // columna de la 11, debajo de la 17
}

// Tamaño estandar cuando una mesa de POSICIONES_RABBIT no trae w/h propios;
// tambien el tamaño de las mesas extra (ver mas abajo).
const TAMANO_DEFECTO = { w: 14, h: 10.3 }

// Mesas de cortesia: el consumo de los dueños. Mismo formato que
// POSICIONES_RABBIT (x/y del centro, w/h en % del ANCHO del plano), pero en un
// mapa aparte porque se dibujan solo para el dueño, muestran el NOMBRE en vez
// del numero y no se pueden eliminar.
//
// Van en la zona interior (el poligono "amarillo" del svg:
// 0,39.7 22.4,39.7 22.4,62.6 32.3,72.4 14.1,88.6 0,77), que quedo vacia cuando
// el local saco de adentro las 4 mesas que hoy son 17..20.
//
// Verificado por geometria: con w=20 cada boton ocupa x de 1.2 a 21.2 (dentro
// del 0..22.4 del rectangulo de esa zona) y 9.27 unidades de alto -- el mismo
// alto real que todas las demas mesas --, o sea y de 41.9 a 51.1 y de 51.9 a
// 61.1 (dentro del 39.7..62.6). No se superponen entre si, ni con las mesas
// 1/6/9 (que estan en x=31), ni con una pared, ni se salen del plano. A 360px
// de ancho miden 68.8 x 35.4 px reales.
//
// w mas ancho que TAMANO_DEFECTO para que entre el nombre: "Boschetti" a 11px
// necesita ~55px y en 48px (el ancho estandar) no entraria.
const POSICIONES_CORTESIA = {
  101: { x: 11.2, y: 46.5, w: 20, h: 10.3 },
  102: { x: 11.2, y: 56.5, w: 20, h: 10.3 }
}

const esMesaDeCortesia = (mesa) => Boolean(POSICIONES_CORTESIA[mesa.numero])

// El dibujo original (zonas + mesas 1..20) esta pensado para un viewBox de
// 100x100 con aspect-ratio 9/10 (asi fue medido sobre el diagrama). Para
// sumarle a Rabbit un espacio liso abajo donde dibujar las mesas extra
// DENTRO del plano, se agranda el viewBox a 100 x ALTO_TOTAL sin tocar la
// escala vertical del dibujo de arriba: el aspect-ratio se recalcula para
// que cada unidad de y siga ocupando los mismos px reales
// (aspect-ratio = 9 / (10*ALTO_TOTAL/100); con ALTO_TOTAL=100 da 9/10, la
// de siempre). Las coordenadas de zonas y de POSICIONES_RABBIT (arriba)
// siguen escritas en 0..100, igual que antes: para posicionarlas en HTML
// hay que convertirlas a % del alto REAL del plano con y/altoTotal*100
// (ver el "top" de cada boton mas abajo).
const ALTO_BASE = 95.7

// Las columnas de las mesas extra coinciden con las lineas verticales de
// las mesas 12/13 y 14/18 del salon (x=46, 61 y 83.5), para que el plano se
// vea ordenado en vez de con una grilla aparte. Se llenan de izquierda a
// derecha y de arriba hacia abajo; la primera fila (y=93.2) queda justo
// debajo de la fila de las mesas 20 y 6.
const EXTRAS_COLUMNAS = [46, 61, 83.5]
const EXTRAS_FILA_INICIAL = 93.2
const EXTRAS_SEPARACION_FILA = 10.5

// En esa primera fila las dos primeras columnas ya las ocupan las mesas 15 y
// 19 del plano (ver POSICIONES_RABBIT), asi que la primera mesa extra arranca
// en la tercera: {x: 83.5, y: 93.2}. Sin este corrimiento, la primera extra
// se dibujaria encima de la mesa 15.
const EXTRAS_SLOTS_OCUPADOS = 2

// Franja reservada abajo de todo para el boton "+ Mesa" (en unidades del
// viewBox, igual que el resto del plano). A 360px de ancho (el breakpoint
// mas angosto) equivale a ~56px reales: suficiente para el boton de 44px
// minimo mas el margen de 12px que lo separa del borde inferior.
const BOTON_ZONA = 14

// ALTO_TOTAL crece solo si hacen falta mas filas de las que entran en el
// piso minimo (ALTO_BASE + 30): nunca deja que las mesas ni el boton
// "+ Mesa" queden fuera del plano o se superpongan entre si. La fila mas
// baja se cuenta sobre los slots REALMENTE usados (las mesas 15 y 19 del
// plano ocupan los dos primeros, ver EXTRAS_SLOTS_OCUPADOS) y se le suma
// media mesa, 2 de margen y la franja del boton.
// Verificado sin superposiciones ni mesas/boton fuera de rango con 20, 21,
// 23 y 30 mesas, a 360/390/430/1366px de ancho.
function calcularAltoTotal(cantidadExtras) {
  const slotsUsados = EXTRAS_SLOTS_OCUPADOS + cantidadExtras
  const filas = Math.max(1, Math.ceil(slotsUsados / EXTRAS_COLUMNAS.length))
  const yUltimaFila = EXTRAS_FILA_INICIAL + (filas - 1) * EXTRAS_SEPARACION_FILA
  const necesario = yUltimaFila + TAMANO_DEFECTO.h / 2 + 2 + BOTON_ZONA
  return Math.max(ALTO_BASE + 30, necesario)
}

function posicionExtra(indice) {
  const slot = indice + EXTRAS_SLOTS_OCUPADOS
  const fila = Math.floor(slot / EXTRAS_COLUMNAS.length)
  const columna = slot % EXTRAS_COLUMNAS.length
  return { x: EXTRAS_COLUMNAS[columna], y: EXTRAS_FILA_INICIAL + fila * EXTRAS_SEPARACION_FILA }
}

// Zonas decorativas del plano (sin mesas salvo el amarillo). Un solo lugar
// para cambiar los colores. El borde de abajo de Golf y el de arriba de
// Juego comparten el mismo y=13, sin hueco entre las dos zonas.
const COLORES_ZONAS = {
  contorno: '#2b2f36',
  salon: '#ffffff',
  oscuro: '#cdd3da',
  claro: '#e7eaee',
  amarillo: '#ffffff'
}

// Estilo de mesa copiado de TarjetaMesa en mesas.jsx (Vuelos Bar): mismo
// border-radius, tipografia y centrado; solo cambia que aca el tamaño y la
// posicion se arman por mesa (ver los map de abajo) en vez de ser fijos.
const estiloBotonMesa = {
  border: 'none',
  borderRadius: '10px',
  color: 'white',
  fontWeight: 'bold',
  fontSize: '14px',
  display: 'flex',
  alignItems: 'center',
  justifyContent: 'center',
  cursor: 'pointer',
  padding: 0,
  userSelect: 'none',
  WebkitUserSelect: 'none',
  WebkitTouchCallout: 'none',
  touchAction: 'pan-y'
}

function colorEstado(estado) {
  if (estado === 'libre') return '#2a9d5c'
  if (estado === 'ocupada') return '#e07b00'
  if (estado === 'esperando_cuenta') return '#c0392b'
  return '#555'
}

// Para no redibujar las 20+ mesas en cada refresco de Realtime/intervalo
// cuando en realidad no cambio nada: compara por id y estado (en el mismo
// orden, ya que ambas vienen ordenadas por numero). Si cambio la cantidad
// de mesas (se agrego/elimino una) o el estado de alguna, SI hay diferencia
// y se actualiza -- el estado de una mesa nunca queda desactualizado.
function mesasIguales(a, b) {
  if (a.length !== b.length) return false
  for (let i = 0; i < a.length; i++) {
    if (a[i].id !== b[i].id || a[i].estado !== b[i].estado) return false
  }
  return true
}

// Mesa del plano: memoizada con React.memo y props primitivas (no el
// objeto mesa completo) para que, cuando solo cambia el estado de OTRA
// mesa, esta no se vuelva a dibujar aunque cargarMesas traiga un array
// nuevo (Supabase devuelve filas nuevas incluso para las que no cambiaron).
const MesaPlano = memo(function MesaPlano({ id, numero, estado, x, y, w, h, rot, altoTotal, onSeleccionar }) {
  return (
    <button
      onClick={() => onSeleccionar({ id, numero, estado })}
      style={{
        ...estiloBotonMesa,
        position: 'absolute',
        left: `${x}%`,
        top: `${(y / altoTotal) * 100}%`,
        width: `${w}%`,
        aspectRatio: `${w} / ${h}`,
        transform: `translate(-50%, -50%) rotate(${rot}deg)`,
        backgroundColor: colorEstado(estado)
      }}
    >
      {/* Contra-rotada para que el numero se lea derecho si el boton
          estuviera girado. Hoy ninguna mesa usa rot (las 15 y 19, que eran
          las unicas rotadas, salieron de adentro), pero el soporte queda
          por si alguna vuelve a necesitarlo. */}
      <span style={{ display: 'block', transform: `rotate(${-rot}deg)` }}>
        {numero}
      </span>
    </button>
  )
})

// Mesa extra: igual idea, pero el beneficio de React.memo es parcial aca --
// useLongPress (sin tocar, lo comparten mesas.jsx/MesasGenerico.jsx) arma
// los handlers de puntero de nuevo en cada render de MesasRabbit, asi que
// esa prop cambia de referencia siempre. Igual evita redibujar cuando
// cambia SOLO "presionando" de otra mesa extra o el estado de una mesa del
// plano (nada de esto toca a las extras).
const MesaExtra = memo(function MesaExtra({ id, numero, estado, x, y, altoTotal, presionando, handlers }) {
  return (
    <button
      {...handlers}
      style={{
        ...estiloBotonMesa,
        position: 'absolute',
        left: `${x}%`,
        top: `${(y / altoTotal) * 100}%`,
        width: `${TAMANO_DEFECTO.w}%`,
        aspectRatio: `${TAMANO_DEFECTO.w} / ${TAMANO_DEFECTO.h}`,
        transform: 'translate(-50%, -50%)',
        backgroundColor: colorEstado(estado),
        // Sin animaciones: el unico indicio visual de long-press en curso
        // es un borde, sin transition ni animation.
        outline: presionando === id ? '3px solid #ffd166' : 'none',
        outlineOffset: '-3px'
      }}
    >
      {numero}
    </button>
  )
})

// Mesa de cortesia: mismo molde que MesaPlano (memo, props primitivas, mismo
// estiloBotonMesa y mismo colorEstado, asi el estado se lee igual que en
// cualquier otra mesa), con tres diferencias:
//   * muestra el nombre del dueño en vez del numero, con fuente mas chica para
//     que entre en el ancho del boton;
//   * no tiene long-press: no se eliminan desde la app;
//   * manda el nombre al seleccionarla, para que la pantalla de la mesa y el
//     ticket la identifiquen por nombre y no por numero.
// Si la mesa tiene descuento, y de cuanto, lo decide el servidor: la pantalla
// de la mesa lo pregunta con la RPC descuento_duenos_pct (ver DetalleMesa.jsx).
// El nombre sale de mesas.nombre (lo carga el seed); si faltara, cae al numero
// para no dibujar un boton vacio.
const MesaCortesia = memo(function MesaCortesia({ id, numero, estado, nombre, x, y, w, h, altoTotal, onSeleccionar }) {
  return (
    <button
      onClick={() => onSeleccionar({ id, numero, estado, nombre })}
      style={{
        ...estiloBotonMesa,
        position: 'absolute',
        left: `${x}%`,
        top: `${(y / altoTotal) * 100}%`,
        width: `${w}%`,
        aspectRatio: `${w} / ${h}`,
        transform: 'translate(-50%, -50%)',
        backgroundColor: colorEstado(estado),
        fontSize: '11px',
        padding: '0 3px'
      }}
    >
      {nombre || numero}
    </button>
  )
})

const MesasRabbit = forwardRef(function MesasRabbit({ onSeleccionarMesa, onToast }, ref) {
  const [mesas, setMesas] = useState([])
  const [mesaAEliminar, setMesaAEliminar] = useState(null)

  useImperativeHandle(ref, () => ({
    recargar: cargarMesas
  }))

  useEffect(() => {
    cargarMesas()
  }, [])

  async function cargarMesas() {
    const todas = await getAll('mesas', COLUMNAS_MESA)
    todas.sort((a, b) => a.numero - b.numero)
    setMesas(prev => (mesasIguales(prev, todas) ? prev : todas))
  }

  // Las mesas del plano son las que tienen posicion en POSICIONES_RABBIT; las
  // de cortesia, las que la tienen en POSICIONES_CORTESIA; el resto (creadas
  // con "+ Mesa", o cualquier numero fuera de los dos mapas) son extra y se
  // dibujan en el espacio de abajo, ordenadas por numero (mesas ya viene
  // ordenado por numero desde cargarMesas). No depende de la columna "fija":
  // una mesa de la base cuyo numero no este en el plano es extra aunque fija
  // valga 1.
  const mesasDelPlano = mesas.filter(m => POSICIONES_RABBIT[m.numero])

  // Las ven todos los roles: las cuentas de estas mesas las cobra el mozo
  // igual que cualquier otra, con su descuento.
  const mesasCortesia = mesas.filter(esMesaDeCortesia)

  // Quedan FUERA de mesasExtras. Eso es lo que hace que no se dibujen abajo
  // del plano, que no corran el alto total y, sobre todo, que no se puedan
  // eliminar: el long-press vive solo en MesaExtra.
  const mesasExtras = mesas.filter(m => !POSICIONES_RABBIT[m.numero] && !esMesaDeCortesia(m))

  const altoTotal = calcularAltoTotal(mesasExtras.length)

  // El svg de zonas es estatico (solo depende del alto total del plano, no
  // de las mesas): sin useMemo se reconstruye entero en cada refresco de
  // Realtime/intervalo aunque nunca cambie.
  const svgZonas = useMemo(() => (
    <svg
      viewBox={`0 0 100 ${altoTotal}`}
      preserveAspectRatio="none"
      style={{ position: 'absolute', top: 0, left: 0, width: '100%', height: '100%', pointerEvents: 'none' }}
    >
      {/* Salon: sin contorno exterior (solo el fondo), llega hasta el alto real del plano */}
      <rect x="0" y="0" width="100" height={altoTotal} fill={COLORES_ZONAS.salon} />

      {/* Zona oscura (baños + cocina, sin mesas) */}
      <polygon points="0,0 11.2,0 31.6,11.5 22.4,20.5 22.4,39.7 0,39.7" fill={COLORES_ZONAS.oscuro} stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />

      {/* Zona clara: golf (sin mesas) */}
      <polygon points="11.2,0 100,0 100,13 30.1,13 31.6,11.5" fill={COLORES_ZONAS.claro} stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />

      {/* Zona clara: juego (sin mesas) */}
      <polygon points="78,13 100,13 100,45 78,45" fill={COLORES_ZONAS.claro} stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />

      {/* Zona amarilla: interior CON mesas (color blanco, ver COLORES_ZONAS) */}
      <polygon points="0,39.7 22.4,39.7 22.4,62.6 32.3,72.4 14.1,88.6 0,77" fill={COLORES_ZONAS.amarillo} stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />

      {/* Linea divisoria horizontal */}
      <line x1="38.8" y1="54" x2="100" y2="54" stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />
    </svg>
  ), [altoTotal])

  // Las posiciones de los slots de extras solo dependen de CUANTAS hay, no
  // de cuales son: memoizado por longitud a proposito (no por la referencia
  // de mesasExtras, que cambia en cada refresco aunque la cantidad sea la
  // misma) para no recalcular si la cantidad de extras no cambio.
  const posicionesExtras = useMemo(
    () => mesasExtras.map((_, indice) => posicionExtra(indice)),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [mesasExtras.length]
  )

  async function agregarMesaExtra() {
    // Las cortesias (101, 102) se excluyen del maximo a proposito: si contaran,
    // la proxima mesa extra saldria numerada 103 en vez de 22.
    const numerables = mesas.filter(m => !esMesaDeCortesia(m))
    const maxExistente = numerables.length > 0 ? Math.max(...numerables.map(m => m.numero)) : 21
    const siguiente = Math.max(maxExistente + 1, 22)
    await agregar('mesas', { numero: siguiente, estado: 'libre', nombre: null, fija: 0 })
    cargarMesas()
  }

  async function eliminarMesaExtra(mesa) {
    await eliminar('mesas', mesa.id)
    cargarMesas()
  }

  function manejarLongPressExtra(mesa) {
    if (typeof navigator !== 'undefined' && navigator.vibrate) {
      navigator.vibrate(30)
    }
    if (mesa.estado !== 'libre') {
      onToast?.('Solo se pueden eliminar mesas libres.', 'error')
      return
    }
    setMesaAEliminar(mesa)
  }

  const { presionando, obtenerHandlers } = useLongPress(manejarLongPressExtra)

  async function confirmarEliminarMesaExtra() {
    const mesa = mesaAEliminar
    setMesaAEliminar(null)
    if (mesa) await eliminarMesaExtra(mesa)
  }

  return (
    <div>
      {/* Envoltorio con los 8px de padding lateral (box-sizing:border-box)
          para que el borde derecho del plano no quede pegado/cortado por el
          borde de la pantalla en celular. No puede ir en el div de abajo:
          sus hijos (svg, mesas, boton) son todos position:absolute, y ese
          tipo de posicionamiento se ubica respecto del PADDING BOX del
          ancestro, que con box-sizing:border-box y sin borde es identico al
          border-box -- el padding ahi no mueve nada. Puesto en este
          envoltorio (contenido normal, no posicionado) si inserta el plano
          8px de cada lado. */}
      <div style={{
        padding: '0 8px',
        boxSizing: 'border-box',
        width: '100%',
        maxWidth: '640px',
        margin: '0 auto'
      }}>
      {/* Plano en si: el svg dibuja los contornos de las zonas (decorativo,
          pointer-events:none, sin texto); las mesas y el boton "+ Mesa" son
          HTML posicionado encima (las mesas en %, el boton con bottom/left
          fijos para quedar siempre centrado abajo). */}
      <div style={{
        position: 'relative',
        // isolation:isolate contiene el z-index del boton "+ Mesa" (y el de
        // las mesas) adentro de este contenedor: sin esto, zIndex:2 se
        // compara globalmente contra CUALQUIER otro elemento con position
        // fixed/absolute de la app (por ejemplo DetalleMesa.jsx, que es
        // position:fixed sin z-index propio) y el boton terminaba
        // pintandose por encima de esas pantallas.
        isolation: 'isolate',
        width: '100%',
        aspectRatio: `9 / ${10 * altoTotal / 100}`
      }}>
        {svgZonas}

        {mesasDelPlano.map(mesa => {
          const pos = POSICIONES_RABBIT[mesa.numero]
          return (
            <MesaPlano
              key={mesa.id}
              id={mesa.id}
              numero={mesa.numero}
              estado={mesa.estado}
              x={pos.x}
              y={pos.y}
              w={pos.w ?? TAMANO_DEFECTO.w}
              h={pos.h ?? TAMANO_DEFECTO.h}
              rot={pos.rot ?? 0}
              altoTotal={altoTotal}
              onSeleccionar={onSeleccionarMesa}
            />
          )
        })}

        {/* Mesas de dueños: en la zona interior, con el nombre en vez del
            numero. Las ven todos los roles (las cobra el mozo igual que
            cualquier mesa) y no se pueden eliminar. */}
        {mesasCortesia.map(mesa => {
          const pos = POSICIONES_CORTESIA[mesa.numero]
          return (
            <MesaCortesia
              key={mesa.id}
              id={mesa.id}
              numero={mesa.numero}
              estado={mesa.estado}
              nombre={mesa.nombre}
              x={pos.x}
              y={pos.y}
              w={pos.w ?? TAMANO_DEFECTO.w}
              h={pos.h ?? TAMANO_DEFECTO.h}
              altoTotal={altoTotal}
              onSeleccionar={onSeleccionarMesa}
            />
          )
        })}

        {/* Mesas extra: mismo tamaño/estilo que las del plano, en los slots
            fijos de abajo (3 columnas alineadas con las del salon, se
            llenan de izquierda a derecha y de arriba hacia abajo). Se
            pueden eliminar (mantener apretado); las
            del plano no. */}
        {mesasExtras.map((mesa, indice) => {
          const pos = posicionesExtras[indice]
          return (
            <MesaExtra
              key={mesa.id}
              id={mesa.id}
              numero={mesa.numero}
              estado={mesa.estado}
              x={pos.x}
              y={pos.y}
              altoTotal={altoTotal}
              presionando={presionando}
              handlers={obtenerHandlers(mesa, onSeleccionarMesa)}
            />
          )
        })}

        {/* "+ Mesa": dentro del plano, en la franja reservada por
            BOTON_ZONA, siempre centrado abajo y por encima del svg y de
            las mesas (z-index). */}
        <button
          onClick={agregarMesaExtra}
          style={{
            position: 'absolute',
            bottom: '12px',
            left: '50%',
            transform: 'translateX(-50%)',
            zIndex: 2,
            backgroundColor: '#1a73e8',
            color: 'white',
            border: 'none',
            borderRadius: '8px',
            minHeight: '44px',
            padding: '10px 18px',
            fontSize: '15px',
            fontWeight: 'bold',
            cursor: 'pointer'
          }}
        >
          + Mesa
        </button>
      </div>
      </div>

      <ModalConfirmarEliminarMesa
        mesa={mesaAEliminar}
        onConfirmar={confirmarEliminarMesaExtra}
        onCancelar={() => setMesaAEliminar(null)}
      />
    </div>
  )
})

export default MesasRabbit
