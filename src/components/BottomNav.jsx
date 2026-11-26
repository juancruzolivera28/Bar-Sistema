import { memo } from 'react'
import { NAV_ITEMS, COLOR_ACTIVO, COLOR_INACTIVO, ALTO_BOTTOM_NAV } from './bottomNavConfig.js'

// Memoizado: App.jsx re-renderiza en cada bump de refrescarGlobal/refrescarStock
// (cada evento de Realtime o cada 15s), pero rol/pantalla/onCambiarPantalla
// (este ultimo ya es estable: es el setPantalla de useState) casi nunca
// cambian. Mismo JSX/estilos que antes, sin cambios visuales.
function BottomNav({ rol, pantalla, onCambiarPantalla }) {
  const items = NAV_ITEMS.filter(item => item.roles.includes(rol))

  return (
    <nav
      style={{
        position: 'fixed',
        left: 0,
        right: 0,
        bottom: 0,
        // Alto real = fila de iconos (64px) + zona segura del SO (home bar /
        // barra de gestos). Con box-sizing:border-box el paddingBottom no le
        // come alto a los iconos: quedan siempre en sus 64px.
        height: `calc(${ALTO_BOTTOM_NAV}px + env(safe-area-inset-bottom))`,
        display: 'flex',
        alignItems: 'stretch',
        justifyContent: 'space-around',
        backgroundColor: '#ffffff',
        borderTop: '1px solid #e0e0e0',
        zIndex: 900,
        paddingBottom: 'env(safe-area-inset-bottom)',
      }}
    >
      {items.map(({ ruta, label, icono: Icono }) => {
        const activo = pantalla === ruta
        return (
          <button
            key={ruta}
            type="button"
            onClick={() => onCambiarPantalla(ruta)}
            aria-label={label}
            title={label}
            aria-current={activo ? 'page' : undefined}
            style={{
              flex: 1,
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'center',
              background: 'none',
              border: 'none',
              padding: 0,
              cursor: 'pointer',
              color: activo ? COLOR_ACTIVO : COLOR_INACTIVO,
            }}
          >
            <Icono size={26} strokeWidth={activo ? 2.4 : 2} color="currentColor" />
          </button>
        )
      })}
    </nav>
  )
}

export default memo(BottomNav)
