import { useState, useEffect, useMemo, useRef, useCallback, memo } from 'react'
// agregar y eliminar ya no se importan: las dos escrituras de 'pedidos' pasan
// por las RPC pedido_agregar / pedido_quitar (ver supabase/promo_horaria.sql).
// actualizar queda solo para marcar la mesa ocupada / libre.
import { getAll, getByIndex, actualizar, getRestauranteId } from '../db/database.js'
import { formatearPrecio } from '../formatoMoneda.js'
import { supabase } from '../db/supabaseClient.js'
import ModalPago from './ModalPago.jsx'
import { iniciarSyncMesa } from '../sync.js'

// Una fila de pedido "optimista" todavia no existe en la base: su id es un
// string temporal (ver agregarProducto) hasta que cargarPedidos() la reemplaza
// por la fila real. No se puede mandar ese id a Supabase.
const esOptimista = (id) => typeof id === 'string' && id.startsWith('optimista-')

// --- Helpers del update optimista del alta -----------------------------------
// Desde la promo horaria, el cliente NO sabe a que renglon va a caer la unidad
// que suma: eso lo decide el servidor, porque depende del sello en_promo (ver
// supabase/promo_horaria.sql). Asi que el alta marca la pantalla de una de dos
// formas -le suma la unidad al unico renglon real del producto, o agrega un
// renglon provisional- y cuando vuelve la fila real se acomoda.
//
// El total del footer no se ve afectado por cual de los dos renglones sea:
// es precio de lista por cantidad, y el descuento lo aplica el servidor al
// cerrar.

// Deshace la marca optimista: saca el renglon provisional, o le baja la unidad
// al renglon que se habia sumado.
function deshacerMarcaOptimista(filas, idSumado, idProvisional) {
  const sin = idProvisional
    ? filas.filter(p => p.id !== idProvisional)
    : filas.map(p => p.id === idSumado ? { ...p, cantidad: p.cantidad - 1 } : p)
  return sin.filter(p => p.cantidad > 0)
}

// Deshace la marca optimista y deja la fila que devolvio el servidor con su
// cantidad y su sello reales, creando el renglon si todavia no estaba. Si el
// servidor eligio un renglon distinto del que se habia sumado (porque cambio el
// sello de promo desde el pedido anterior), esto lo corrige.
function acomodarFilaReal(filas, fila, producto, idSumado, idProvisional) {
  const sin = deshacerMarcaOptimista(filas, idSumado, idProvisional)
  if (sin.some(p => p.id === fila.id)) {
    return sin.map(p => p.id === fila.id
      ? { ...p, cantidad: Number(fila.cantidad) || 0, en_promo: fila.en_promo === true }
      : p)
  }
  return [...sin, {
    ...fila,
    en_promo: fila.en_promo === true,
    nombre: producto.nombre,
    precio: producto.precio
  }]
}

// Como se nombra cada descuento en el toast de cierre. El tipo lo devuelve
// cerrar_cuenta (descuento_tipo); si viniera algo desconocido se cae a
// "descuento" en vez de inventar una etiqueta.
const ETIQUETA_DESCUENTO = {
  duenos: 'dueños',
  promo: 'promo',
  efectivo: 'efectivo'
}

// Unica puerta entre "lo que el modal muestra" y "lo que el servidor cobra":
// declara que este cliente pudo leer el porcentaje que le corresponde a ESTA
// mesa y por lo tanto puede mostrarlo. El servidor solo descuenta si esto es
// true (ver supabase/promo_horaria.sql), asi que nunca se anuncia un descuento
// que no se va a aplicar. En orden, igual que la cadena del servidor:
//   * no se pudo leer si la mesa es de dueños -> no se muestra nada;
//   * mesa de dueños -> gana el 40% y ya lo tenemos;
//   * mesa normal CON filas en promo -> hace falta el pct de la promo; si vino
//     en 0 (promo apagada) el servidor cae al 10%, asi que hace falta ese;
//   * mesa normal sin filas en promo -> solo importa el 10%.
function puedeMostrarDescuento({ duenosPct, promoPct, efectivoPct, hayPromo }) {
  if (duenosPct === null) return false
  if (duenosPct > 0) return true
  if (hayPromo) {
    if (promoPct === null) return false
    if (promoPct > 0) return true
  }
  return efectivoPct !== null
}

// Extraidos a nivel de modulo (no dentro de DetalleMesa) y envueltos en memo
// para que no se vuelvan a crear ni a re-renderizar en cada render de
// DetalleMesa: mientras `producto`/`pedido` sigan siendo el mismo objeto (ver
// mas abajo por que lo son casi siempre) y el handler sea estable, React se
// salta por completo el re-render de esta tarjeta/fila. Mismo JSX y mismos
// estilos que antes, sin cambios visuales.
const TarjetaProducto = memo(function TarjetaProducto({ producto, onAgregar }) {
  return (
    <button
      onClick={() => onAgregar(producto)}
      style={{
        backgroundColor: producto.stock > 0 ? '#1a73e8' : '#e0e0e0',
        color: producto.stock > 0 ? 'white' : '#999',
        border: 'none',
        borderRadius: '10px',
        padding: '14px 10px',
        fontSize: '14px',
        cursor: producto.stock > 0 ? 'pointer' : 'not-allowed',
        textAlign: 'left'
      }}
    >
      <div style={{ fontWeight: 'bold', marginBottom: '4px' }}>{producto.nombre}</div>
      <div style={{ fontSize: '12px', opacity: 0.8 }}>{formatearPrecio(producto.precio)}</div>
      <div style={{ fontSize: '11px', opacity: 0.6 }}>Stock: {producto.stock}</div>
    </button>
  )
})

const FilaPedido = memo(function FilaPedido({ pedido, onQuitar }) {
  // Mientras la fila sea optimista (id temporal) no se puede operar contra la
  // base: deshabilitamos "-" hasta que cargarPedidos() la reemplace por la
  // fila real. Se rehabilita solo.
  const filaOptimista = esOptimista(pedido.id)
  return (
    <div style={{
      display: 'flex',
      justifyContent: 'space-between',
      alignItems: 'center',
      backgroundColor: '#f4f4f5',
      border: '1px solid #e0e0e0',
      borderRadius: '10px',
      padding: '12px 16px'
    }}>
      <div>
        <div style={{ fontWeight: 'bold' }}>{pedido.nombre}</div>
        <div style={{ fontSize: '13px', color: '#666' }}>
          {formatearPrecio(pedido.precio)} × {pedido.cantidad}
          {/* Sello que puso la base al tomar el pedido (ver
              supabase/promo_horaria.sql). Un mismo producto puede tener dos
              renglones, uno con promo y uno sin, segun a que hora se pidio
              cada unidad. Sin animacion. */}
          {pedido.en_promo && (
            <span style={{
              marginLeft: '6px',
              backgroundColor: '#e6f4ea',
              border: '1px solid #bfe3cb',
              borderRadius: '6px',
              padding: '1px 6px',
              fontSize: '11px',
              fontWeight: 'bold',
              color: '#2a9d5c'
            }}>
              promo
            </span>
          )}
        </div>
      </div>
      <div style={{ display: 'flex', alignItems: 'center', gap: '10px' }}>
        <span style={{ fontWeight: 'bold' }}>
          {formatearPrecio((pedido.precio || 0) * pedido.cantidad)}
        </span>
        <button
          onClick={() => onQuitar(pedido)}
          disabled={filaOptimista}
          aria-label={`Quitar ${pedido.nombre}`}
          style={{
            background: '#c0392b',
            border: 'none',
            color: 'white',
            borderRadius: '8px',
            width: '44px',
            height: '44px',
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
            fontSize: '18px',
            cursor: filaOptimista ? 'not-allowed' : 'pointer',
            opacity: filaOptimista ? 0.5 : 1
          }}
        >
          −
        </button>
      </div>
    </div>
  )
})

function DetalleMesa({ mesa, onVolver, onActualizarMesa, onToast, refrescar }) {
  const [pedidos, setPedidos] = useState([])
  const [productos, setProductos] = useState([])
  // Categoria elegida en los chips de la grilla de "agregar productos". Vive
  // en estado simple (no se persiste) porque alcanza con que sobreviva mientras
  // la mesa esta abierta: DetalleMesa se monta de cero por mesa (ver arriba).
  const [categoriaSeleccionada, setCategoriaSeleccionada] = useState('Todos')
  // Catalogo tambien en un ref: cargarPedidos() lo lee para enriquecer las
  // filas con nombre/precio sin depender del closure de estado, que quedaria
  // viejo cuando lo invoca el callback de iniciarSyncMesa (suscripto una vez).
  const productosRef = useRef([])
  // Cola de escrituras por producto: producto_id -> promesa de la ultima
  // escritura encadenada de ESE producto. Dos toques rapidos del mismo producto
  // ya no corren en paralelo (ver enColaDeProducto): el segundo espera al
  // primero y recien entonces relee la base, asi nunca deciden los dos
  // "no existe, inserto" y la mesa termina con dos filas del mismo producto o
  // con el doble de cantidad. Toques de productos DISTINTOS siguen yendo en
  // paralelo, cada uno en su propia cola.
  const colaPorProducto = useRef(new Map())
  // Reflejo local del estado de la mesa. Sirve para el update optimista de
  // "agregar producto" (marcar 'ocupada' sin esperar al servidor) y para su
  // revert. La pantalla de detalle no dibuja el estado de la mesa (eso vive en
  // la grilla de atras), asi que hoy no tiene efecto visual aca, pero mantiene
  // el guard y el revert consistentes.
  // No se resincroniza con mesa.estado: DetalleMesa se monta de cero en cada
  // seleccion de mesa (al volver, App pone mesaSeleccionada=null y desmonta),
  // asi que el valor inicial siempre esta fresco.
  const [estadoMesa, setEstadoMesa] = useState(mesa.estado)
  const [mostrarModalPago, setMostrarModalPago] = useState(false)
  // Guard de doble submit del cierre de cuenta: mientras la RPC esta en vuelo,
  // confirmarPago corta al entrar y ModalPago deshabilita sus botones.
  const [cerrando, setCerrando] = useState(false)
  // Porcentaje de descuento por pago 100% en efectivo de ESTE restaurante.
  // Sale de la funcion SQL descuento_efectivo_pct, el unico lugar del sistema
  // donde vive ese numero (ver supabase/descuento_efectivo.sql). Queda en null
  // si no se pudo leer: en ese caso el modal no muestra descuento y el cierre
  // se hace sin descuento, asi nunca se le anuncia al mozo un total distinto
  // del que se va a cobrar.
  const [descuentoPct, setDescuentoPct] = useState(null)
  // Descuento de las mesas de dueños (Boschetti / Pablo): el porcentaje de
  // ESTA mesa, leido del servidor con la RPC descuento_duenos_pct. 0 en
  // cualquier mesa normal, null mientras no se pudo leer.
  //
  // No se deduce de nada del cliente a proposito: el plano sabe cuales dibuja
  // en la zona interior, pero quien decide si hay descuento -y de cuanto- es
  // mesas_cortesia del lado del servidor. Asi la plata nunca depende de un mapa
  // del frontend, y una mesa que este en la tabla pero no en el mapa igual
  // muestra su descuento.
  const [descuentoDuenosPct, setDescuentoDuenosPct] = useState(null)
  // Porcentaje de la promo horaria de este restaurante (25%), leido del
  // servidor con la RPC promo_pct. 0 si no hay promo o esta apagada, null
  // mientras no se pudo leer.
  //
  // El cliente NO necesita las horas: cada fila del pedido ya viene con el
  // sello en_promo que puso la base. Con el porcentaje le alcanza para mostrar
  // el desglose.
  const [promoPct, setPromoPct] = useState(null)

  // Total derivado de pedidos: asi siempre coincide con lo que se ve en la
  // lista. Antes era un useState que seteaba cargarDatos, pero en cada alta
  // se disparan varias cargarDatos en paralelo (realtime de pedidos, realtime
  // de mesas, refresco global cada 5s y la llamada explicita). Si una leia la
  // mesa antes de que el INSERT fuera visible, terminaba pisando el total con 0.
  const total = pedidos.reduce((acc, p) => acc + (Number(p.precio) || 0) * p.cantidad, 0)

  useEffect(() => {
    const detener = iniciarSyncMesa(mesa.id, cargarPedidos)
    return () => detener()
  }, [mesa.id])

  useEffect(() => {
    cargarPedidos()
  }, [mesa.id, refrescar])

  // Se lee una sola vez por mesa abierta, no en cada apertura del modal: el
  // porcentaje es fijo y asi el modal no depende de una llamada en el momento
  // mas sensible (el mozo esperando para cobrar). Si falla queda en null.
  useEffect(() => {
    let vivo = true
    supabase
      .rpc('descuento_efectivo_pct', { p_restaurante_id: getRestauranteId() })
      .then(({ data, error }) => {
        if (!vivo || error) return
        const pct = Number(data)
        if (Number.isFinite(pct)) setDescuentoPct(pct)
      })
    return () => { vivo = false }
  }, [mesa.id])

  // Porcentaje de descuento de ESTA mesa si es una mesa de dueños. Se pide para
  // cualquier mesa (la funcion devuelve 0 para las normales): una sola lectura
  // por mesa abierta, igual que la de arriba, y asi no hace falta preguntarle
  // al cliente de que tipo es la mesa. Si falla queda en null y no se muestra
  // ni se aplica ningun descuento (ver soportaDescuento mas abajo).
  useEffect(() => {
    let vivo = true
    supabase
      .rpc('descuento_duenos_pct', {
        p_mesa_id: mesa.id,
        p_restaurante_id: getRestauranteId()
      })
      .then(({ data, error }) => {
        if (!vivo || error) return
        const pct = Number(data)
        if (Number.isFinite(pct)) setDescuentoDuenosPct(pct)
      })
    return () => { vivo = false }
  }, [mesa.id])

  // Porcentaje de la promo horaria. Una sola lectura por mesa abierta, igual
  // que las dos de arriba. Si falla queda en null y no se muestra ni se aplica
  // ningun descuento (ver soportaDescuento mas abajo).
  useEffect(() => {
    let vivo = true
    supabase
      .rpc('promo_pct', { p_restaurante_id: getRestauranteId() })
      .then(({ data, error }) => {
        if (!vivo || error) return
        const pct = Number(data)
        if (Number.isFinite(pct)) setPromoPct(pct)
      })
    return () => { vivo = false }
  }, [mesa.id])

  // Catalogo de productos: no cambia durante el armado del pedido, asi que se
  // trae una sola vez (cargarPedidos lo dispara la primera vez, ver abajo) y no
  // se repite en cada alta ni en cada refresco.
  async function cargarCatalogo() {
    const todosProductos = await getAll('productos')
    productosRef.current = todosProductos
    setProductos(todosProductos)
  }

  // Pedidos de la mesa: se recarga en el montaje, en cada bump de refrescar, en
  // cada evento de Realtime y despues de cada operacion. La primera vez tambien
  // trae el catalogo para poder enriquecer las filas.
  async function cargarPedidos() {
    if (productosRef.current.length === 0) await cargarCatalogo()
    const pedidosMesa = await getByIndex('pedidos', 'mesa_id', mesa.id)
    const catalogo = productosRef.current
    const pedidosConNombre = pedidosMesa.map((p) => {
      const producto = catalogo.find(pr => pr.id === p.producto_id)
      return { ...p, nombre: producto?.nombre, precio: producto?.precio }
    })
    setPedidos(pedidosConNombre)
  }

  // Encadena `trabajo` despues de la ultima escritura pendiente de ese producto
  // y devuelve su resultado (su error, si falla, sube al llamador). En la cola
  // se guarda una version de la promesa con el error ya tragado, para que un
  // fallo no corte la cadena y el toque siguiente igual corra. Cuando el
  // producto se queda sin trabajo pendiente se borra su entrada del Map, asi no
  // crece mientras la mesa esta abierta.
  function enColaDeProducto(productoId, trabajo) {
    const previo = colaPorProducto.current.get(productoId) || Promise.resolve()
    const resultado = previo.then(trabajo)
    const cola = resultado.catch(() => {})
    colaPorProducto.current.set(productoId, cola)
    cola.then(() => {
      if (colaPorProducto.current.get(productoId) === cola) {
        colaPorProducto.current.delete(productoId)
      }
    })
    return resultado
  }

  // Recarga sin romper: cargarPedidos lanza si falla la lectura (getByIndex
  // lanza, ver manejarError en db/database.js). En los caminos de error no
  // queremos que eso quede como una promesa rechazada sin dueño.
  function recargarPedidos() {
    cargarPedidos().catch(() => {})
  }

  // Las DOS escrituras de pedidos pasan por RPC. El servidor decide el sello de
  // promo (con su reloj) y a que fila va la unidad, en un solo statement
  // atomico; antes eso lo decidia el cliente releyendo, y no habia forma de que
  // acertara la hora. Ver supabase/promo_horaria.sql.
  //
  // supabase.rpc no lanza: devuelve { data, error }. Se lanza a mano para que
  // el catch de agregarProducto / quitarProducto funcione igual que antes.
  async function rpcPedidoAgregar(productoId) {
    const { data, error } = await supabase.rpc('pedido_agregar', {
      p_mesa_id: mesa.id,
      p_producto_id: productoId,
      p_restaurante_id: getRestauranteId()
    })
    if (error) throw error
    return data
  }

  async function rpcPedidoQuitar(pedidoId) {
    const { data, error } = await supabase.rpc('pedido_quitar', {
      p_pedido_id: pedidoId,
      p_restaurante_id: getRestauranteId()
    })
    if (error) throw error
    return data
  }

  async function agregarProducto(producto) {
    if (producto.stock <= 0) {
      alert(`${producto.nombre} sin stock.`)
      return
    }

    // --- Update optimista: reflejamos el alta en pantalla YA, antes de tocar
    // Supabase. Las escrituras de abajo corren despues (serializadas por
    // producto) y el cargarPedidos() final reconcilia el estado optimista con
    // el real del servidor.
    const estadoMesaPrevio = estadoMesa

    // A que renglon se le suma la unidad MIENTRAS el servidor contesta. Se
    // decide con el estado de este render:
    //   * un unico renglon real del producto -> se le suma ahi (el caso comun);
    //   * dos renglones (uno en promo y uno sin) o ninguno -> renglon
    //     provisional, porque el cliente no puede saber en cual va a caer.
    const filasReales = pedidos.filter(p => p.producto_id === producto.id && !esOptimista(p.id))
    const idSumado = filasReales.length === 1 ? filasReales[0].id : null
    const idProvisional = idSumado ? null : `optimista-${producto.id}-${Date.now()}`

    setPedidos(prev => idSumado
      ? prev.map(p => p.id === idSumado ? { ...p, cantidad: p.cantidad + 1 } : p)
      : [
          ...prev,
          {
            // id temporal: la fila real de la RPC lo reemplaza.
            id: idProvisional,
            mesa_id: mesa.id,
            producto_id: producto.id,
            cantidad: 1,
            // Provisional: el sello real lo pone el servidor.
            en_promo: false,
            nombre: producto.nombre,
            precio: producto.precio
          }
        ]
    )
    if (estadoMesa !== 'ocupada') setEstadoMesa('ocupada')

    try {
      // El servidor decide el sello de promo y la fila, en un solo statement
      // atomico con "on conflict do update" sobre el indice unico
      // (mesa_id, producto_id, en_promo). La cola por producto se queda solo
      // como comodidad de la interfaz -- para que el revert optimista sea
      // predecible--: la correccion del doble conteo ya no depende de ella.
      const fila = await enColaDeProducto(producto.id, () => rpcPedidoAgregar(producto.id))

      // Manda la fila real: se deshace la marca optimista y la cantidad queda
      // en el renglon que eligio el servidor.
      setPedidos(prev => acomodarFilaReal(prev, fila, producto, idSumado, idProvisional))

      // Solo tocamos 'mesas' si de verdad venia sin ocupar (primer producto de
      // la sesion). estadoMesaPrevio es el valor de antes del setEstadoMesa.
      //
      // Payload explicito con la clave y SOLO la columna que cambia, en vez de
      // { ...mesa, estado }. Dos razones: `mesa` trae campos que no son
      // columnas de 'mesas' (hoy `cortesia`, que lo agrega MesasRabbit) y el
      // spread los mandaria al UPDATE haciendolo fallar; y ademas asi ocupar
      // una mesa no reescribe de paso numero/nombre/fija con lo que tenga el
      // objeto en memoria. Mismo criterio que los payloads de 'pedidos'.
      if (estadoMesaPrevio !== 'ocupada') {
        await actualizar('mesas', { id: mesa.id, estado: 'ocupada' })
      }
      onActualizarMesa()
      cargarPedidos()
    } catch {
      // Revert puntual: deshacemos solo ESTA marca, no una foto entera de
      // `pedidos`. Cuando una escritura falla ya puede haber otros toques
      // aplicados en pantalla, y pisar todo con la foto vieja borraria tambien
      // los que si se guardaron.
      setPedidos(prev => deshacerMarcaOptimista(prev, idSumado, idProvisional))
      setEstadoMesa(estadoMesaPrevio)
      onToast(`No se pudo agregar "${producto.nombre}". La acción no se guardó.`, 'error')
      // Y se relee: si el error fue porque otro dispositivo cambio las filas,
      // la pantalla queda igual a la base.
      recargarPedidos()
    }
  }

  // Contracara de la marca 'ocupada' de agregarProducto: si la mesa quedo sin
  // pedidos, vuelve a 'libre'. Usa el MISMO mecanismo que al ocuparla (escribir
  // en la tabla 'mesas' + onActualizarMesa), asi la grilla de mesas y los demas
  // dispositivos se enteran por Realtime sin recargar.
  //
  // NO decide con el estado local: relee los pedidos de la base, porque otro
  // mozo pudo agregar uno mientras este quitaba el ultimo, y porque el alta
  // optimista de un item recien agregado puede estar todavia en vuelo (su fila
  // ya existe en la base aunque local se vea vacio). Si quedan pedidos, no
  // toca nada.
  //
  // getByIndex y actualizar lanzan excepcion si fallan (ver manejarError en
  // db/database.js), asi que un error de red NUNCA se confunde con "no hay
  // pedidos": la excepcion sube y la mesa se queda como estaba.
  async function liberarSiQuedoVacia() {
    // 'esperando_cuenta' tambien se libera: cualquier estado que no sea
    // 'libre' y se quede sin pedidos pasa a 'libre'.
    if (estadoMesa === 'libre') return

    const pedidosReales = await getByIndex('pedidos', 'mesa_id', mesa.id)
    if (!Array.isArray(pedidosReales) || pedidosReales.length > 0) return

    // Payload explicito por lo mismo que en agregarProducto: `mesa` puede
    // traer campos que no son columnas de 'mesas'.
    await actualizar('mesas', { id: mesa.id, estado: 'libre' })
    // El reflejo local recien despues del write exitoso: si el write falla, la
    // mesa no queda "libre" en pantalla y "ocupada" en la base.
    setEstadoMesa('libre')
    onActualizarMesa()
  }

  async function quitarProducto(pedido) {
    // Fila todavia optimista: el boton "-" ya deberia estar deshabilitado en el
    // render, pero ademas cortamos aca para no mandar el id temporal a Supabase.
    if (esOptimista(pedido.id)) return

    // Era la ultima unidad del ultimo renglon: con esto la mesa queda vacia en
    // pantalla. Solo decide SI hace falta chequear contra la base; quien decide
    // de verdad si se libera es liberarSiQuedoVacia releyendo los pedidos.
    const eraElUltimo = pedidos.length === 1 && pedido.cantidad <= 1

    // Update optimista: bajamos la cantidad (o sacamos la fila si llega a 0)
    // antes de tocar Supabase. cargarPedidos() reconcilia despues.
    setPedidos(prev => prev
      .map(p => p.id === pedido.id ? { ...p, cantidad: p.cantidad - 1 } : p)
      .filter(p => p.cantidad > 0)
    )

    try {
      // Se manda el id de ESTA fila, la del renglon que toco el mozo. Cuando un
      // producto tiene dos renglones (uno en promo y uno sin), el que sabe cual
      // se devolvio es el mozo: no hay ninguna regla automatica adivinando.
      // El servidor bloquea la fila antes de decidir si baja o borra, asi que
      // dos "-" simultaneos no la pueden dejar en 0 sin borrar.
      const res = await enColaDeProducto(pedido.producto_id, () => rpcPedidoQuitar(pedido.id))

      // La respuesta manda: o la fila se borro, o quedo con esta cantidad.
      setPedidos(prev => res?.borrada
        ? prev.filter(p => p.id !== pedido.id)
        : prev
            .map(p => p.id === pedido.id ? { ...p, cantidad: Number(res?.cantidad) || 0 } : p)
            .filter(p => p.cantidad > 0)
      )
      cargarPedidos()
    } catch {
      // Revert puntual (devolvemos este -1), por lo mismo que en agregarProducto,
      // y recarga: el error tipico aca es "Pedido no encontrado" porque otro
      // celular ya lo quito, y en ese caso la base es la que tiene razon.
      setPedidos(prev => {
        if (prev.some(p => p.id === pedido.id)) {
          return prev.map(p => p.id === pedido.id ? { ...p, cantidad: p.cantidad + 1 } : p)
        }
        return [...prev, { ...pedido, cantidad: 1 }]
      })
      onToast(`No se pudo quitar "${pedido.nombre}". La acción no se guardó.`, 'error')
      recargarPedidos()
      // Importante: si el quitar fallo, no se intenta liberar la mesa.
      return
    }

    // Fuera del try de arriba a proposito: si liberar fallara, el producto YA
    // se quito bien y no hay que revertir los pedidos en pantalla.
    if (eraElUltimo) {
      try {
        await liberarSiQuedoVacia()
      } catch {
        onToast('Se quitó el producto, pero la mesa siguió marcada como ocupada.', 'error')
      }
    }
  }

  // Salir de la mesa. Si queda vacia y todavia figura ocupada (por ejemplo se
  // quitaron todos los productos mientras no habia conexion, o quedo asi de
  // antes de este arreglo), se libera al salir, con el mismo chequeo contra la
  // base. Solo espera cuando la mesa se ve vacia: con pedidos sale al instante.
  // Pase lo que pase se vuelve a la grilla (el onVolver del finally): un fallo
  // al liberar no puede dejar al mozo atrapado en la pantalla de la mesa.
  async function volver() {
    try {
      if (pedidos.length === 0) await liberarSiQuedoVacia()
    } catch {
      onToast('No se pudo liberar la mesa. Quedó marcada como ocupada.', 'error')
    } finally {
      onVolver()
    }
  }

  // Handlers estables para TarjetaProducto/FilaPedido: el ref siempre apunta
  // a la version mas nueva de agregarProducto/quitarProducto (se reasigna en
  // cada render, sin array de dependencias que mantener), y el callback que
  // de verdad se pasa como prop tiene identidad fija para siempre. Asi
  // React.memo puede saltearse el re-render de las tarjetas/filas sin que
  // agregarProducto/quitarProducto cambien en absoluto ni corran con un
  // closure viejo.
  const agregarProductoRef = useRef(agregarProducto)
  agregarProductoRef.current = agregarProducto
  const manejarClickAgregar = useCallback((producto) => agregarProductoRef.current(producto), [])

  const quitarProductoRef = useRef(quitarProducto)
  quitarProductoRef.current = quitarProducto
  const manejarClickQuitar = useCallback((pedido) => quitarProductoRef.current(pedido), [])

  // Hay al menos una fila del pedido sellada en promo por el servidor. Es lo
  // que decide si la promo puede aplicar: el cliente no mira la hora.
  const hayPromo = pedidos.some(p => p.en_promo === true)

  // La UNICA puerta entre lo que el modal muestra y lo que el servidor cobra
  // (ver puedeMostrarDescuento arriba). Los TRES porcentajes que recibe
  // ModalPago pasan por aca.
  const soportaDescuento = puedeMostrarDescuento({
    duenosPct: descuentoDuenosPct,
    promoPct,
    efectivoPct: descuentoPct,
    hayPromo
  })

  async function confirmarPago(pagos) {
    // Todo el cierre (historial + descuento de stock + borrado de pedidos +
    // liberar la mesa) lo hace la RPC cerrar_cuenta en UNA transaccion atomica
    // del lado del servidor. Ver supabase/cerrar_cuenta_rpc.sql.
    if (cerrando) return
    setCerrando(true)

    // Solo la llamada a la RPC va en este try/catch. Los pasos de DESPUES de
    // un cierre exitoso (toast, cerrar el modal, onActualizarMesa, onVolver)
    // quedan fuera a proposito: onVolver dispara handleVolver en App.jsx, que
    // puede fallar si Mesas/MesasGenerico no esta montado en ese momento (ver
    // App.jsx). Si ese fallo de interfaz cayera dentro de este catch, se
    // mostraria "no se pudo cerrar la cuenta" aunque la RPC ya haya tenido
    // exito -- exactamente el bug que esto arregla.
    let errorCierre
    let resultado
    try {
      const { data, error } = await supabase.rpc('cerrar_cuenta', {
        p_mesa_id: mesa.id,
        p_restaurante_id: getRestauranteId(),
        p_metodo_pago: pagos,
        // Declara que ESTA version del cliente sabe mostrar el descuento. El
        // servidor solo descuenta si esto es true, asi un celular con el
        // bundle viejo en cache (que llama sin este parametro y cae en el
        // default false) nunca cobra un total distinto del que mostro.
        // Ver soportaDescuento arriba: cubre los dos descuentos.
        p_cliente_soporta_descuento: soportaDescuento
      })
      errorCierre = error
      resultado = data
    } catch (err) {
      errorCierre = err
    }

    if (errorCierre) {
      // La transaccion se revirtio entera: no queda nada a medias. Reactivamos
      // los botones y dejamos el modal abierto para reintentar.
      onToast(`No se pudo cerrar la cuenta.${errorCierre?.message ? ` (${errorCierre.message})` : ''} Volvé a intentar.`, 'error')
      setCerrando(false)
      return
    }

    // El toast informa los numeros que DEVOLVIO EL SERVIDOR, no los del
    // preview: es la confirmacion de cuanto hay que cobrar de verdad.
    const descuentoAplicado = Number(resultado?.descuento) || 0
    // Las mesas de dueños tienen nombre: se usa antes que el numero, igual que
    // en el plano y en el ticket.
    const mesaLabel = mesa.nombre || `Mesa ${mesa.numero}`
    // El aviso dice QUE descuento se aplico, no solo cuanto: los tres (40% de
    // dueños, 25% de promo, 10% de efectivo) entran por aca con el tipo, el
    // porcentaje y el monto que devolvio el SERVIDOR.
    const pctAplicado = Number(resultado?.descuento_pct) || 0
    const etiquetaTipo = ETIQUETA_DESCUENTO[resultado?.descuento_tipo] || 'descuento'
    const detalleDescuento = pctAplicado > 0
      ? `${etiquetaTipo} ${pctAplicado}%: -${formatearPrecio(descuentoAplicado)}`
      : `${etiquetaTipo}: -${formatearPrecio(descuentoAplicado)}`
    onToast(descuentoAplicado > 0
      ? `${mesaLabel} cerrada. A cobrar ${formatearPrecio(resultado.total)} (${detalleDescuento})`
      : `${mesaLabel} cerrada correctamente`)
    setMostrarModalPago(false)
    onActualizarMesa()
    onVolver()
  }

  // Categorias deducidas de productos (no hardcodeadas): en el orden en que
  // cada una aparece por primera vez segun el id, para respetar el orden de
  // la carta. "Otros" se agrega al final solo si hay productos sin categoria.
  // Si ningun producto tiene categoria, no hay categorias detectadas y la
  // pantalla no muestra chips (se ve igual que en un restaurante sin carta
  // categorizada, ej. Vuelos Bar).
  const compararPorId = (a, b) => (a.id > b.id ? 1 : a.id < b.id ? -1 : 0)

  const { categoriasDetectadas, hayProductosSinCategoria } = useMemo(() => {
    const ordenadosPorId = [...productos].sort(compararPorId)
    const vistas = new Set()
    const categorias = []
    let sinCategoria = false
    for (const p of ordenadosPorId) {
      const cat = (p.categoria || '').trim()
      if (cat) {
        if (!vistas.has(cat)) {
          vistas.add(cat)
          categorias.push(cat)
        }
      } else {
        sinCategoria = true
      }
    }
    return { categoriasDetectadas: categorias, hayProductosSinCategoria: sinCategoria }
  }, [productos])

  const hayCategorias = categoriasDetectadas.length > 0
  const chipsCategoria = hayCategorias
    ? ['Todos', ...categoriasDetectadas, ...(hayProductosSinCategoria ? ['Otros'] : [])]
    : []

  // Productos a mostrar en la grilla: sin categorias detectadas, se mantiene
  // el orden alfabetico de siempre. Con categorias, se filtra por la elegida
  // y se ordena por id (no alfabeticamente) dentro de esa categoria.
  const productosFiltrados = useMemo(() => {
    if (!hayCategorias) {
      return [...productos].sort((a, b) => a.nombre.localeCompare(b.nombre))
    }
    const ordenadosPorId = [...productos].sort(compararPorId)
    if (categoriaSeleccionada === 'Todos') return ordenadosPorId
    if (categoriaSeleccionada === 'Otros') {
      return ordenadosPorId.filter(p => !(p.categoria || '').trim())
    }
    return ordenadosPorId.filter(p => (p.categoria || '').trim() === categoriaSeleccionada)
  }, [productos, hayCategorias, categoriaSeleccionada])

  return (
    <div style={{
      position: 'fixed',
      top: 0, left: 0, right: 0, bottom: 0,
      backgroundColor: '#ffffff',
      color: '#1a1a1a',
      overflowY: 'auto',
      padding: '16px'
    }}>
      <div style={{ display: 'flex', alignItems: 'center', marginBottom: '20px', gap: '12px' }}>
        <button
          onClick={volver}
          style={{
            background: 'none',
            border: '1px solid #ccc',
            color: '#1a1a1a',
            borderRadius: '8px',
            padding: '8px 14px',
            fontSize: '16px',
            cursor: 'pointer'
          }}
        >
          ← Volver
        </button>
        <h2 style={{ margin: 0 }}>{mesa.nombre || `Mesa ${mesa.numero}`}</h2>
      </div>

      <h3 style={{
        color: '#666',
        marginBottom: '10px',
        fontSize: '12px',
        fontWeight: '700',
        textTransform: 'uppercase',
        letterSpacing: '0.06em'
      }}>Agregar productos</h3>

      {hayCategorias && (
        <>
          {/* El scroll horizontal vive en esta hoja de estilos y no en el
              style inline de abajo porque los estilos inline le ganan a
              cualquier regla de la hoja: con overflow-x inline, la media
              query no podria desactivarlo sin un !important.

              En celular (< 768px) queda exactamente como antes: una sola
              fila que se arrastra con el dedo, con la barra de scroll
              oculta en los tres motores.

              De 768px para arriba los chips pasan a varias filas y se ven
              todos. Es una media query de CSS y no un hook con
              matchMedia a proposito: reacciona sola al cambio de tamaño de
              la ventana, no agrega estado ni listeners que limpiar al
              desmontar, y no vuelve a renderizar el componente. */}
          <style>{`
            .chips-categoria {
              overflow-x: auto;
              scrollbar-width: none;
              -ms-overflow-style: none;
              -webkit-overflow-scrolling: touch;
            }
            .chips-categoria::-webkit-scrollbar { display: none; }
            @media (min-width: 768px) {
              .chips-categoria {
                flex-wrap: wrap;
                overflow-x: visible;
              }
            }
          `}</style>
          <div
            className="chips-categoria"
            style={{
              display: 'flex',
              // gap cubre filas y columnas: al pasar a varias filas en
              // pantalla ancha, la separacion vertical es la misma que la
              // horizontal, sin agregar nada.
              gap: '8px',
              marginBottom: '12px',
              paddingBottom: '2px'
            }}
          >
            {chipsCategoria.map(categoria => {
              const activa = categoria === categoriaSeleccionada
              return (
                <button
                  key={categoria}
                  onClick={() => setCategoriaSeleccionada(categoria)}
                  style={{
                    flex: '0 0 auto',
                    minHeight: '44px',
                    padding: '0 16px',
                    borderRadius: '20px',
                    border: activa ? 'none' : '1px solid #ccc',
                    backgroundColor: activa ? '#1a73e8' : '#f4f4f5',
                    color: activa ? 'white' : '#1a1a1a',
                    fontSize: '14px',
                    fontWeight: activa ? '700' : '400',
                    cursor: 'pointer',
                    whiteSpace: 'nowrap'
                  }}
                >
                  {categoria}
                </button>
              )
            })}
          </div>
        </>
      )}

      <div style={{
        display: 'grid',
        gridTemplateColumns: 'repeat(auto-fill, minmax(140px, 1fr))',
        gap: '10px',
        marginBottom: '24px'
      }}>
        {productosFiltrados.map(producto => (
          <TarjetaProducto key={producto.id} producto={producto} onAgregar={manejarClickAgregar} />
        ))}
      </div>

      <h3 style={{ color: '#1a1a1a', marginBottom: '10px', fontSize: '15px', fontWeight: '700' }}>Pedido actual</h3>
      {pedidos.length === 0 ? (
        <p style={{ color: '#888' }}>Sin productos todavía.</p>
      ) : (
        <div style={{ display: 'flex', flexDirection: 'column', gap: '8px', marginBottom: '24px' }}>
          {pedidos.map(pedido => (
            <FilaPedido key={pedido.id} pedido={pedido} onQuitar={manejarClickQuitar} />
          ))}
        </div>
      )}

      <div style={{
        position: 'sticky',
        bottom: '16px',
        backgroundColor: '#f4f4f5',
        border: '1px solid #e0e0e0',
        borderRadius: '12px',
        padding: '16px',
        display: 'flex',
        justifyContent: 'space-between',
        alignItems: 'center'
      }}>
        <div>
          <div style={{ color: '#666', fontSize: '13px' }}>Total</div>
          <div style={{ fontSize: '30px', fontWeight: 'bold' }}>{formatearPrecio(total)}</div>
        </div>
        <button
          onClick={() => setMostrarModalPago(true)}
          disabled={pedidos.length === 0}
          style={{
            backgroundColor: pedidos.length > 0 ? '#2a9d5c' : '#e0e0e0',
            color: pedidos.length > 0 ? 'white' : '#999',
            border: 'none',
            borderRadius: '10px',
            padding: '14px 20px',
            fontSize: '16px',
            cursor: pedidos.length > 0 ? 'pointer' : 'not-allowed'
          }}
        >
          Cerrar cuenta
        </button>
      </div>

      {mostrarModalPago && (
        <ModalPago
          total={total}
          procesando={cerrando}
          // Los DOS porcentajes pasan por el mismo filtro: si soportaDescuento
          // es false, el servidor va a cobrar el total de lista, asi que el
          // modal no puede mostrar ningun descuento. Sin este filtro pasaba
          // esto: la RPC del descuento de dueños fallaba (descuentoDuenosPct en
          // null -> soportaDescuento false), pero el descuento por efectivo si
          // se habia podido leer y el modal igual anunciaba "a cobrar $9.000"
          // mientras el servidor registraba $10.000.
          //
          // En una mesa de dueños (descuentoDuenosPct > 0) esto no cambia nada,
          // porque ahi soportaDescuento es true; y de todas formas manda
          // calcularDescuentoDuenos, que no mira descuentoPct.
          descuentoPct={soportaDescuento ? descuentoPct : null}
          // En una mesa de dueños el modal muestra el desglose del descuento
          // con cualquier metodo y mide el mixto contra el total a cobrar.
          descuentoDuenosPct={soportaDescuento ? descuentoDuenosPct : null}
          // La promo necesita el porcentaje Y las filas: el descuento va solo
          // sobre el subtotal de las que el servidor sello en promo.
          promoPct={soportaDescuento ? promoPct : null}
          pedidos={pedidos}
          onConfirmar={confirmarPago}
          onCancelar={() => setMostrarModalPago(false)}
        />
      )}
    </div>
  )
}

export default DetalleMesa
