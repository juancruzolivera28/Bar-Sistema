import { useState, useEffect, useRef, lazy, Suspense } from 'react'
import { initDB, setOnError, getRestauranteId, setRestauranteId as fijarRestauranteActivo } from './db/database.js'
import { vaciarCache } from './cacheMemoria.js'
import { supabase } from './db/supabaseClient.js'
import Mesas from './components/mesas.jsx'
import MesasGenerico from './components/MesasGenerico.jsx'
import MesasRabbit from './components/MesasRabbit.jsx'
import DetalleMesa from './components/DetalleMesa.jsx'
import Login from './components/Login.jsx'
import NuevaContrasena from './components/NuevaContrasena.jsx'
import BottomNav from './components/BottomNav.jsx'
import { ALTO_BOTTOM_NAV } from './components/bottomNavConfig.js'
import { iniciarSync, detenerSync } from './sync.js'
import './App.css'

// Pantallas que no hacen falta en el primer render (ni Mesas, que es la
// pantalla inicial, ni Login/DetalleMesa) se cargan en su propio chunk: asi
// el bundle inicial no las incluye. El efecto de "precarga" mas abajo (sobre
// `rol`) dispara el import() apenas se conoce el rol, para que no haya
// parpadeo del fallback de Suspense la primera vez que el usuario navega ahi.
const Stock = lazy(() => import('./components/Stock.jsx'))
const Resumen = lazy(() => import('./components/Resumen.jsx'))
const Dashboard = lazy(() => import('./components/Dashboard.jsx'))
const CodigoAcceso = lazy(() => import('./components/CodigoAcceso.jsx'))
const PuestoImpresion = lazy(() => import('./components/PuestoImpresion.jsx'))

const LS_RESTAURANTE = 'bar_sistema_restaurante_id'
const LS_RESTAURANTE_NOMBRE = 'bar_sistema_restaurante_nombre'

// Caso hardcodeado TEMPORAL: Vuelos Bar tiene un plano fisico a medida
// (src/components/mesas.jsx). Cualquier otro restaurante usa el grid generico
// (src/components/MesasGenerico.jsx). Cuando exista un editor de layout
// configurable por restaurante, esto se reemplaza por ese sistema.
// IMPORTANTE: verificar que este uuid sea el restaurantes.id real de Vuelos
// Bar en la base:  select id from restaurantes where nombre = 'Vuelos Bar';
const RESTAURANTE_ID_VUELOS_BAR = '6b6a9ff9-4a10-4e95-9474-c6feb6a5307f'
// Mismo caso que Vuelos Bar: Rabbit tiene su propio plano fijo a medida
// (src/components/MesasRabbit.jsx).
const RESTAURANTE_ID_RABBIT = '362e62d2-d224-4004-a6ff-6df131f339c3'

// Aislado en una funcion para poder reemplazarlo despues por un dato de la
// base (por ejemplo restaurantes.layout) sin tocar donde se usa mas abajo.
function layoutPorRestaurante(id) {
  if (id === RESTAURANTE_ID_VUELOS_BAR) return Mesas
  if (id === RESTAURANTE_ID_RABBIT) return MesasRabbit
  return MesasGenerico
}

function App() {
  const [toast, setToast] = useState(null)
  const [dbReady, setDbReady] = useState(false)
  const [error, setError] = useState(null)
  const [mesaSeleccionada, setMesaSeleccionada] = useState(null)
  const [pantalla, setPantalla] = useState('mesas')
  const [rol, setRol] = useState(null)

  // Sesion / tenant
  const [sesionCargando, setSesionCargando] = useState(true)
  // El dueño volvio desde el link de recuperacion de contraseña (evento
  // PASSWORD_RECOVERY): mientras esto sea true no se muestra la app ni el
  // login, solo NuevaContrasena.
  const [modoRecuperacion, setModoRecuperacion] = useState(false)
  const [restauranteId, setRestauranteId] = useState(null)
  const [nombreRestaurante, setNombreRestaurante] = useState('')
  // El dueño se registro (auth) pero todavia no creo su restaurante.
  const [necesitaCrearRestaurante, setNecesitaCrearRestaurante] = useState(false)
  // Se incrementa para pedirle a App que vuelva a evaluar la sesion
  // (post "crear restaurante" o post "ingresar codigo de mozo").
  const [revalidarSesion, setRevalidarSesion] = useState(0)

  const [refrescarStock, setRefrescarStock] = useState(0)
  const [refrescarGlobal, setRefrescarGlobal] = useState(0)
  const [enLinea, setEnLinea] = useState(navigator.onLine)
  const mesasRef = useRef(null)

  function refrescarTodo() {
    // Optional chaining: Mesas/MesasGenerico puede no estar montado (pantalla
    // !== 'mesas', por ejemplo con DetalleMesa abierto) cuando esto se dispara
    // desde el intervalo de 15s, Realtime o un evento online/visibilitychange.
    mesasRef.current?.recargar?.()
    setRefrescarStock(r => r + 1)
    setRefrescarGlobal(r => r + 1)
  }

  // Unico punto donde se fija el restaurante activo (igual que
  // fijarRestauranteActivo en si). Si cambia respecto al anterior -incluido
  // pasar a null por cierre de sesion- vacia la cache en memoria de
  // Dashboard/Resumen/CodigoAcceso para que nunca le muestre al nuevo
  // restaurante (o a nadie) el dato cacheado del anterior.
  function fijarRestauranteYLimpiarCache(nuevoId) {
    const anterior = getRestauranteId()
    if (anterior && anterior !== nuevoId) vaciarCache()
    fijarRestauranteActivo(nuevoId)
  }

  useEffect(() => {
    setOnError((mensaje) => mostrarToast(mensaje, 'error'))

    initDB()
      .then(() => setDbReady(true))
      .catch((err) => setError(err.message))
  }, [])

  // --- Bootstrap de sesion / tenant -----------------------------------------
  useEffect(() => {
    let vivo = true

    async function aplicarSesion(session) {
      // A) Dueño autenticado con Supabase Auth
      if (session?.user) {
        const { data, error: errRest } = await supabase
          .from('restaurantes')
          .select('id, nombre')
          .eq('user_id', session.user.id)
          .maybeSingle()
        if (!vivo) return
        if (errRest) {
          setError(errRest.message)
          setSesionCargando(false)
          return
        }
        if (data) {
          fijarRestauranteYLimpiarCache(data.id)
          setRestauranteId(data.id)
          setNombreRestaurante(data.nombre)
          setNecesitaCrearRestaurante(false)
          setRol('dueno')
          // OJO: esto corre de nuevo ante CUALQUIER evento de
          // onAuthStateChange (incluido el refresh automatico del token de
          // Supabase, que pasa solo en segundo plano cada cierto tiempo), no
          // solo al loguearse. Si el dueño tiene una mesa abierta
          // (mesaSeleccionada) en ese momento, esto fuerza pantalla a
          // 'dashboard' y desmonta Mesas/MesasGenerico sin que el dueño haga
          // nada: por eso mesasRef.current puede ser null en handleVolver.
          setPantalla('dashboard')
        } else {
          // Registrado pero sin restaurante: Login muestra el paso "crear restaurante".
          setNecesitaCrearRestaurante(true)
          setRol(null)
        }
        setSesionCargando(false)
        return
      }

      // B) Sin sesion de dueño: ver si el dispositivo ya tiene codigo de mozo
      const ridGuardado = localStorage.getItem(LS_RESTAURANTE)
      if (ridGuardado) {
        fijarRestauranteYLimpiarCache(ridGuardado)
        setRestauranteId(ridGuardado)
        // Celulares que ya tenian la sesion iniciada antes de que LoginMozo
        // empezara a guardar el nombre no van a tener esta clave: el "Bar"
        // de abajo (nombreRestaurante || 'Bar') sigue andando igual que hoy.
        setNombreRestaurante(localStorage.getItem(LS_RESTAURANTE_NOMBRE) || '')
        setRol('mozo')
        setPantalla('mesas')
      } else {
        // C) Nadie: pantalla de Login
        detenerSync()
        fijarRestauranteYLimpiarCache(null)
        setRestauranteId(null)
        setNombreRestaurante('')
        setNecesitaCrearRestaurante(false)
        setRol(null)
        setMesaSeleccionada(null)
      }
      setSesionCargando(false)
    }

    supabase.auth.getSession().then(({ data }) => aplicarSesion(data.session))
    const { data: sub } = supabase.auth.onAuthStateChange((evt, session) => {
      // El dueño volvio desde el link del mail de "olvidé mi contraseña".
      // aplicarSesion sigue corriendo igual (deja todo listo para cuando
      // termine de elegir la contraseña nueva), pero el render de abajo
      // tapa la app con NuevaContrasena hasta que eso pase.
      if (evt === 'PASSWORD_RECOVERY') setModoRecuperacion(true)
      aplicarSesion(session)
    })

    return () => {
      vivo = false
      sub.subscription.unsubscribe()
    }
  }, [revalidarSesion])

  // Precarga de los chunks de las pantallas con carga diferida (React.lazy)
  // apenas se conoce el rol: el import() de abajo usa el mismo especificador
  // que el lazy() de arriba, asi que el modulo queda en cache del navegador y
  // React.lazy no vuelve a pedirlo por red. Evita el parpadeo del fallback de
  // Suspense la primera vez que el usuario entra a esa pantalla.
  useEffect(() => {
    if (rol === 'dueno') {
      import('./components/Dashboard.jsx')
      import('./components/Stock.jsx')
      import('./components/Resumen.jsx')
      import('./components/CodigoAcceso.jsx')
      import('./components/PuestoImpresion.jsx')
    } else if (rol === 'mozo') {
      // Mozo solo ve "Resumen" entre las pantallas con carga diferida
      // (bottomNavConfig.js): las otras tres son exclusivas de dueño.
      import('./components/Resumen.jsx')
    }
  }, [rol])

  useEffect(() => {
    function handleOnline() {
      setEnLinea(true)
      // Mientras estuvo desconectado puede haber cambios de otros
      // dispositivos que no llegaron por Realtime: recargamos todo.
      refrescarTodo()
    }
    function handleOffline() { setEnLinea(false) }
    function handleVisibilidad() {
      // Al reabrir la app (celular que estaba en segundo plano, pestaña
      // que se retoma) volvemos a traer el estado real desde Supabase.
      if (document.visibilityState === 'visible') {
        refrescarTodo()
      }
    }
    window.addEventListener('online', handleOnline)
    window.addEventListener('offline', handleOffline)
    document.addEventListener('visibilitychange', handleVisibilidad)
    return () => {
      window.removeEventListener('online', handleOnline)
      window.removeEventListener('offline', handleOffline)
      document.removeEventListener('visibilitychange', handleVisibilidad)
    }
  }, [])

  useEffect(() => {
    if (dbReady && restauranteId) {
      iniciarSync(refrescarTodo, restauranteId)
    }
    // Si cambia el restaurante (o se cierra sesion) se corta el canal viejo
    // y el proximo efecto lo re-crea con el filtro del nuevo tenant.
    return () => detenerSync()
  }, [dbReady, restauranteId])

  useEffect(() => {
    if (!dbReady || !restauranteId) return
    // Red de seguridad: Realtime avisa los cambios al toque, pero si por lo
    // que sea (wifi rara, service worker viejo, etc.) un dispositivo no
    // recibe el evento, este intervalo lo termina poniendo al día solo.
    const intervalo = setInterval(refrescarTodo, 15000)
    return () => clearInterval(intervalo)
  }, [dbReady, restauranteId])

  function mostrarToast(mensaje, tipo = 'success') {
    setToast({ mensaje, tipo })
    setTimeout(() => setToast(null), 3000)
  }

  function handleVolver() {
    setMesaSeleccionada(null)
    // Optional chaining: si pantalla cambio mientras DetalleMesa estaba
    // abierto (ver el comentario sobre setPantalla('dashboard') en
    // aplicarSesion, mas arriba), Mesas/MesasGenerico ya esta desmontado y
    // mesasRef.current es null.
    mesasRef.current?.recargar?.()
  }

  async function salir() {
    if (rol === 'dueno') {
      await supabase.auth.signOut()
      // onAuthStateChange dispara aplicarSesion(null)
    } else {
      localStorage.removeItem(LS_RESTAURANTE)
      localStorage.removeItem(LS_RESTAURANTE_NOMBRE)
      detenerSync()
      fijarRestauranteYLimpiarCache(null)
      setRevalidarSesion(n => n + 1)
    }
  }

  // Vuelos Bar y Rabbit usan su plano fijo a medida; el resto, el grid
  // generico. Los tres son forwardRef con la misma interfaz (props +
  // ref.recargar()), asi que son intercambiables sin tocar nada mas de
  // App.jsx.
  const ComponenteMesas = layoutPorRestaurante(restauranteId)

  return (
    <>
      {!enLinea && (
        <div style={{
          position: 'fixed',
          top: 0, left: 0, right: 0,
          backgroundColor: '#c0392b',
          color: 'white',
          textAlign: 'center',
          padding: '8px',
          fontSize: '13px',
          fontWeight: 'bold',
          zIndex: 1000
        }}>
          Sin conexión a internet — los cambios no se van a guardar hasta reconectar
        </div>
      )}

      {modoRecuperacion ? (
        <NuevaContrasena onListo={() => setModoRecuperacion(false)} />
      ) : sesionCargando ? (
        <div style={{ padding: '20px', color: '#1a1a1a' }}>
          <p>Cargando...</p>
        </div>
      ) : !rol ? (
        <Login
          necesitaCrearRestaurante={necesitaCrearRestaurante}
          onListo={() => setRevalidarSesion(n => n + 1)}
        />
      ) : error ? (
        <div style={{ padding: '20px', color: 'red' }}>
          <p>Error al iniciar la base de datos:</p>
          <p>{error}</p>
        </div>
      ) : !dbReady ? (
        <div style={{ padding: '20px' }}>
          <p>Iniciando sistema...</p>
        </div>
      ) : (
        <div style={{
          width: '100%',
          minHeight: '100vh',
          padding: 0,
          // Reserva para el BottomNav fijo + zona segura del SO.
          paddingBottom: `calc(${ALTO_BOTTOM_NAV + 16}px + env(safe-area-inset-bottom))`,
          backgroundColor: '#ffffff'
        }}>

      <div style={{
        display: 'flex',
        alignItems: 'center',
        justifyContent: 'space-between',
        padding: '10px 16px',
        backgroundColor: '#ffffff',
        borderBottom: '1px solid #e0e0e0'
      }}>
        <span style={{ color: '#1a1a1a', fontWeight: 'bold', fontSize: '18px' }}>
          {nombreRestaurante || 'Bar'}
        </span>
        <button
          onClick={salir}
          style={{
            background: 'none',
            border: '1px solid #ccc',
            color: '#666',
            borderRadius: '8px',
            padding: '6px 12px',
            fontSize: '13px',
            cursor: 'pointer'
          }}
        >
          {rol === 'dueno' ? 'Salir' : 'Cambiar'}
        </button>
      </div>

      {pantalla === 'mesas' && (
        // ComponenteMesas siempre es una de las 3 referencias declaradas
        // arriba (Mesas, MesasRabbit o MesasGenerico), nunca un componente
        // creado en este render.
        // eslint-disable-next-line react-hooks/static-components
        <ComponenteMesas
          ref={mesasRef}
          key={mesaSeleccionada ? 'con-mesa' : 'sin-mesa'}
          onSeleccionarMesa={(mesa) => setMesaSeleccionada(mesa)}
          onToast={mostrarToast}
          // Lo usa MesasRabbit para dibujar las mesas de cortesia (el consumo
          // de los dueños) solo cuando el que mira es el dueño. Mesas y
          // MesasGenerico ignoran la prop.
          rol={rol}
        />
      )}

      {(pantalla === 'stock' || pantalla === 'resumen' || pantalla === 'dashboard' || pantalla === 'codigo' || pantalla === 'impresion') && (
        <Suspense fallback={<div style={{ padding: '20px', color: '#1a1a1a' }}><p>Cargando...</p></div>}>
          {pantalla === 'stock' && (
            <Stock refrescarStock={refrescarStock} />
          )}

          {pantalla === 'resumen' && (
            <Resumen />
          )}

          {pantalla === 'dashboard' && (
            <Dashboard refrescar={refrescarGlobal} />
          )}

          {pantalla === 'codigo' && (
            <CodigoAcceso
              restauranteId={restauranteId}
              onAbrirPuestoImpresion={() => setPantalla('impresion')}
            />
          )}

          {pantalla === 'impresion' && (
            <PuestoImpresion nombreRestaurante={nombreRestaurante} rol={rol} />
          )}
        </Suspense>
      )}

      {mesaSeleccionada && (
        <DetalleMesa
          mesa={mesaSeleccionada}
          onVolver={handleVolver}
          onActualizarMesa={() => {}}
          onToast={mostrarToast}
          refrescar={refrescarGlobal}
        />
      )}

      {/* DetalleMesa es un overlay a pantalla completa con su propio boton
          Volver, asi que ocultamos la barra mientras hay una mesa abierta. */}
      {!mesaSeleccionada && (
        <BottomNav
          rol={rol}
          pantalla={pantalla}
          onCambiarPantalla={setPantalla}
        />
      )}

        </div>
      )}

      {toast && (
        <div style={{
          position: 'fixed',
          bottom: '30px',
          left: '50%',
          transform: 'translateX(-50%)',
          backgroundColor: toast.tipo === 'error' ? '#c0392b' : '#2a9d5c',
          color: 'white',
          padding: '14px 28px',
          borderRadius: '12px',
          fontSize: '16px',
          fontWeight: 'bold',
          zIndex: 999,
          boxShadow: '0 4px 20px rgba(0,0,0,0.15)'
        }}>
          {toast.tipo === 'error' ? '⚠' : '✓'} {toast.mensaje}
        </div>
      )}
    </>
  )
}

export default App
