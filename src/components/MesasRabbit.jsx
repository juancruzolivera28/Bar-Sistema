import { useState, useEffect, useMemo, memo, forwardRef, useImperativeHandle } from 'react'
import { getAll, agregar, eliminar } from '../db/database.js'
import { useLongPress } from './useLongPress.js'
import ModalConfirmarEliminarMesa from './ModalConfirmarEliminarMesa.jsx'

// Columnas que carga cargarMesas: MesasRabbit solo usa id/numero/estado (la
// separacion plano/extra es por POSICIONES_RABBIT, no por "fija"; nombre
// nunca se muestra aca). Antes traia "*" como el resto de la app.
const COLUMNAS_MESA = 'id,numero,estado'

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
// Numeracion PROVISORIA (por filas, de arriba hacia abajo y de izquierda a
// derecha): para renumerar una mesa alcanza con reasignar su clave aca.
//
// Mesas 6 y 10 (verticales) se agrandaron de h:11 a h:11.2, y 15/19
// (giradas) de w:11 a w:11.2: a 360px de ancho el lado largo quedaba en
// 39.6px, por debajo del piso de 40px (ver verificacion en el comentario de
// ALTO_BASE). Las mesas 15 y 19 ademas se corrieron un poco de la posicion
// pedida (15: de x:21.8,y:76.2 a x:20.3,y:75.3; 19: de x:14,y:83.2 a
// x:13.1,y:81.7) porque con la posicion original alguna esquina quedaba a
// menos de 1.5 del borde diagonal del amarillo (una llegaba a 1.47, por
// debajo del margen pedido); con el corrido, ambas quedan parejas y a mas
// de 3 unidades de cualquier borde, sin generar superposiciones nuevas.
const POSICIONES_RABBIT = {
  1: { x: 31, y: 31 }, 2: { x: 46, y: 27 }, 3: { x: 61, y: 27 },
  4: { x: 46, y: 37.5 }, 5: { x: 61, y: 37.5 },
  6: { x: 7, y: 51, w: 10, h: 11.2 }, 7: { x: 31, y: 45.5 }, 8: { x: 46, y: 48 }, 9: { x: 61, y: 48 },
  10: { x: 7, y: 65, w: 10, h: 11.2 }, 11: { x: 31, y: 60 }, 12: { x: 46, y: 66 }, 13: { x: 61, y: 66 },
  14: { x: 83.5, y: 66 },
  15: { x: 20.3, y: 75.3, w: 11.2, h: 8.6, rot: 45 }, 16: { x: 46, y: 76.5 }, 17: { x: 61, y: 76.5 }, 18: { x: 83.5, y: 76.5 },
  19: { x: 13.1, y: 81.7, w: 11.2, h: 8.6, rot: 45 }, 20: { x: 46, y: 87 }, 21: { x: 61, y: 87 }
}

// Tamaño estandar cuando una mesa de POSICIONES_RABBIT no trae w/h propios;
// tambien el tamaño de las mesas extra (ver mas abajo).
const TAMANO_DEFECTO = { w: 12, h: 8.6 }

// El dibujo original (zonas + mesas 1..21) esta pensado para un viewBox de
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
//
// ALTO_EXTRA es el alto (en esas mismas unidades) reservado para las mesas
// extra MAS el boton "+ Mesa" (ver BOTON_ZONA): crece si hace falta mas de
// 2-3 filas de extras, para que ni las mesas extra ni el boton queden fuera
// del plano o se superpongan entre si. Verificado sin superposiciones ni
// mesas/boton fuera de rango con 0, 2, 7 y 20 mesas extra, a 360/390/430px
// de ancho.
const ALTO_BASE = 100
const EXTRAS_COLUMNAS = [12.5, 27.5, 42.5, 57.5, 72.5, 87.5]
const EXTRAS_FILA_INICIAL = 99
const EXTRAS_SEPARACION_FILA = 10.5

// Franja reservada abajo de todo para el boton "+ Mesa" (en unidades del
// viewBox, igual que el resto del plano). A 360px de ancho (el breakpoint
// mas angosto) equivale a ~56px reales: suficiente para el boton de 44px
// minimo mas el margen de 12px que lo separa del borde inferior.
const BOTON_ZONA = 14

function calcularAltoExtra(cantidadExtras) {
  const filas = Math.ceil(cantidadExtras / 6)
  // Borde inferior de la ultima fila de mesas extra (o el final del dibujo
  // base si no hay ninguna): la franja del boton tiene que empezar como
  // minimo 2 unidades despues de ese borde.
  const bordeInferiorUltimaFila = filas > 0
    ? EXTRAS_FILA_INICIAL + (filas - 1) * EXTRAS_SEPARACION_FILA + TAMANO_DEFECTO.h / 2
    : ALTO_BASE
  const necesario = bordeInferiorUltimaFila + 2 + BOTON_ZONA - ALTO_BASE
  return Math.max(30, necesario)
}

function posicionExtra(indice) {
  const fila = Math.floor(indice / 6)
  const columna = indice % 6
  return { x: EXTRAS_COLUMNAS[columna], y: EXTRAS_FILA_INICIAL + fila * EXTRAS_SEPARACION_FILA }
}

// Zonas decorativas del plano (sin mesas salvo el amarillo). Un solo lugar
// para cambiar los colores. El borde de abajo de Golf y el de arriba de
// Juego comparten el mismo y=17.3 (antes 16.9/17.5: dejaban un hueco visible
// entre las dos zonas).
const COLORES_ZONAS = {
  contorno: '#222',
  salon: '#ffffff',
  oscuro: '#8c8c8c',
  claro: '#cfcfcf',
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

// Para no redibujar las 21+ mesas en cada refresco de Realtime/intervalo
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
      {/* Contra-rotada para que el numero se lea derecho aunque el boton
          este girado (mesas 15 y 19). */}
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

  // Las mesas del plano son las que tienen posicion en POSICIONES_RABBIT; el
  // resto (creadas con "+ Mesa", o cualquier numero fuera del plano) son
  // extra y se dibujan en el espacio de abajo, ordenadas por numero (mesas
  // ya viene ordenado por numero desde cargarMesas). No depende de la
  // columna "fija": una mesa de la base cuyo numero no este en el plano es
  // extra aunque fija valga 1.
  const mesasDelPlano = mesas.filter(m => POSICIONES_RABBIT[m.numero])
  const mesasExtras = mesas.filter(m => !POSICIONES_RABBIT[m.numero])

  const altoExtra = calcularAltoExtra(mesasExtras.length)
  const altoTotal = ALTO_BASE + altoExtra

  // El svg de zonas es estatico (solo depende del alto total del plano, no
  // de las mesas): sin useMemo se reconstruye entero en cada refresco de
  // Realtime/intervalo aunque nunca cambie.
  const svgZonas = useMemo(() => (
    <svg
      viewBox={`0 0 100 ${altoTotal}`}
      preserveAspectRatio="none"
      style={{ position: 'absolute', top: 0, left: 0, width: '100%', height: '100%', pointerEvents: 'none' }}
    >
      {/* Salon: contorno exterior, llega hasta el alto real del plano */}
      <rect x="0" y="0" width="100" height={altoTotal} fill={COLORES_ZONAS.salon} stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />

      {/* Zona oscura (baños + cocina, sin mesas) */}
      <polygon points="0,0 11.2,0 31.6,15.3 22.4,24.8 22.4,44 0,44" fill={COLORES_ZONAS.oscuro} stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />

      {/* Zona clara: golf (sin mesas) */}
      <polygon points="11.2,0 100,0 100,17.3 29.7,17.3 31.6,15.3" fill={COLORES_ZONAS.claro} stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />

      {/* Zona clara: juego (sin mesas) */}
      <polygon points="71.7,17.3 100,17.3 100,54.5 71.7,54.5" fill={COLORES_ZONAS.claro} stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />

      {/* Zona amarilla: interior CON mesas */}
      <polygon points="0,44 22.4,44 22.4,66.9 32.3,76.7 14.1,92.9 0,81.3" fill={COLORES_ZONAS.amarillo} stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />

      {/* Linea divisoria horizontal */}
      <line x1="38.8" y1="58.3" x2="100" y2="58.3" stroke={COLORES_ZONAS.contorno} strokeWidth="2" vectorEffect="non-scaling-stroke" />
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
    const maxExistente = mesas.length > 0 ? Math.max(...mesas.map(m => m.numero)) : 21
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
      {/* Plano: SIN el padding lateral de 16px que usa el resto de la app --
          ancho de borde a borde hasta 640px. Con 21 mesas chicas, esos 32px
          (16px x 2) eran la diferencia entre cumplir o no el piso de
          40x30px a 360px de ancho. El svg dibuja los contornos de las zonas
          (decorativo, pointer-events:none, sin texto); las mesas y el boton
          "+ Mesa" son HTML posicionado encima (las mesas en %, el boton con
          bottom/left fijos para quedar siempre centrado abajo). */}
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
        maxWidth: '640px',
        aspectRatio: `9 / ${10 * altoTotal / 100}`,
        margin: '0 auto'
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

        {/* Mesas extra: mismo tamaño/estilo que las del plano, en los slots
            fijos de abajo (6 columnas, se llenan de izquierda a derecha y de
            arriba hacia abajo). Se pueden eliminar (mantener apretado); las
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

      <ModalConfirmarEliminarMesa
        mesa={mesaAEliminar}
        onConfirmar={confirmarEliminarMesaExtra}
        onCancelar={() => setMesaAEliminar(null)}
      />
    </div>
  )
})

export default MesasRabbit
