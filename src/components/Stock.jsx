import { useState, useEffect, useRef, useCallback, memo } from 'react'
import { Pencil, Trash2 } from 'lucide-react'
import { getAll, agregar, actualizar, eliminar } from '../db/database.js'
import { formatearPrecio } from '../formatoMoneda.js'

function colorStock(producto) {
  if (producto.stock === 0) return '#c0392b'
  if (producto.stockMinimo && producto.stock <= producto.stockMinimo) return '#e07b00'
  return '#2a9d5c'
}

// A nivel de modulo y memoizado: cada tecla tipeada en el formulario de alta
// o edicion (mas abajo) re-renderiza Stock entero, pero mientras `producto`
// siga siendo el mismo objeto (cargarProductos solo cambia cuando de verdad
// hay un alta/edicion/baja, no en cada tecla) y el handler sea estable, esta
// fila se saltea ese re-render. Mismo JSX/estilos que antes.
// Fila en una sola linea, sin wrap: el bloque de info (izquierda) absorbe
// todo el ancho sobrante y puede partir el nombre en varios renglones si es
// largo (minWidth:0 es lo que permite que un flex item se achique por debajo
// de su ancho de contenido); el bloque de acciones (derecha) no se achica
// nunca (flexShrink:0) y siempre queda en una sola linea.
const FilaProducto = memo(function FilaProducto({ producto, onEditar, onEliminar }) {
  return (
    <div style={{
      borderBottom: '1px solid #e0e0e0',
      padding: '14px 4px',
      display: 'flex',
      alignItems: 'center',
      gap: '10px'
    }}>
      <div style={{ flex: 1, minWidth: 0 }}>
        <div style={{ fontWeight: 'bold', fontSize: '16px' }}>{producto.nombre}</div>
        <div style={{ fontSize: '13px', color: '#666', marginTop: '2px' }}>
          {formatearPrecio(producto.precio)}
        </div>
        <div style={{ fontSize: '12px', color: '#666' }}>
          Stock mínimo: {producto.stockMinimo || 0}
        </div>
      </div>
      <div style={{ display: 'flex', alignItems: 'center', gap: '8px', flexShrink: 0 }}>
        <span style={{
          backgroundColor: colorStock(producto),
          color: 'white',
          borderRadius: '999px',
          padding: '4px 8px',
          fontSize: '12px',
          fontWeight: 'bold',
          whiteSpace: 'nowrap'
        }}>
          {producto.stock} <span className="stock-unidad">unid.</span>
        </span>
        <button
          onClick={() => onEditar(producto)}
          aria-label="Editar"
          style={{
            width: '40px',
            height: '40px',
            flexShrink: 0,
            background: 'transparent',
            border: '1px solid #ccc',
            borderRadius: '8px',
            color: '#666',
            padding: 0,
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
            cursor: 'pointer'
          }}
        >
          <Pencil size={18} />
        </button>
        <button
          onClick={() => onEliminar(producto)}
          aria-label="Eliminar"
          style={{
            width: '40px',
            height: '40px',
            flexShrink: 0,
            background: 'transparent',
            border: '1px solid #e0a9a2',
            borderRadius: '8px',
            color: '#c0392b',
            padding: 0,
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
            cursor: 'pointer'
          }}
        >
          <Trash2 size={18} />
        </button>
      </div>
    </div>
  )
})

function Stock({ refrescarStock }) {
  const [productos, setProductos] = useState([])
  const [editando, setEditando] = useState(null)
  const [nuevoProducto, setNuevoProducto] = useState(false)
  const [form, setForm] = useState({
    nombre: '',
    precio: '',
    stock: '',
    stockMinimo: '',
    categoria: ''
  })
  // Select de categoria: si el usuario elige "escribir una nueva", se oculta
  // el select y se usa este input en su lugar como valor final de categoria.
  const [escribiendoNuevaCategoria, setEscribiendoNuevaCategoria] = useState(false)
  const [categoriaNuevaTexto, setCategoriaNuevaTexto] = useState('')

  useEffect(() => {
    cargarProductos()
  }, [refrescarStock])

  async function cargarProductos() {
    const todos = await getAll('productos')
    todos.sort((a, b) => a.nombre.localeCompare(b.nombre))
    setProductos(todos)
  }

  function abrirEdicion(producto) {
    setEditando(producto.id)
    setNuevoProducto(false)
    setForm({
      nombre: producto.nombre,
      precio: producto.precio.toString(),
      stock: producto.stock.toString(),
      stockMinimo: (producto.stockMinimo || 0).toString(),
      categoria: producto.categoria || ''
    })
    setEscribiendoNuevaCategoria(false)
    setCategoriaNuevaTexto('')
  }

  function abrirNuevo() {
    setNuevoProducto(true)
    setEditando(null)
    setForm({ nombre: '', precio: '', stock: '', stockMinimo: '', categoria: '' })
    setEscribiendoNuevaCategoria(false)
    setCategoriaNuevaTexto('')
  }

  function cancelar() {
    setEditando(null)
    setNuevoProducto(false)
    setForm({ nombre: '', precio: '', stock: '', stockMinimo: '', categoria: '' })
    setEscribiendoNuevaCategoria(false)
    setCategoriaNuevaTexto('')
  }

  function categoriaFinal() {
    return (escribiendoNuevaCategoria ? categoriaNuevaTexto : form.categoria).trim() || null
  }

  async function guardarEdicion() {
    if (!form.nombre || !form.precio || !form.stock) {
      alert('Completá todos los campos.')
      return
    }
    const producto = productos.find(p => p.id === editando)
    const productoActualizado = {
      ...producto,
      nombre: form.nombre,
      precio: parseFloat(form.precio),
      stock: parseInt(form.stock),
      stockMinimo: parseInt(form.stockMinimo) || 0,
      categoria: categoriaFinal()
    }
    await actualizar('productos', productoActualizado)
    cancelar()
    cargarProductos()
  }

  async function guardarNuevo() {
    if (!form.nombre || !form.precio || !form.stock) {
      alert('Completá todos los campos.')
      return
    }
    const productoNuevo = {
      nombre: form.nombre,
      precio: parseFloat(form.precio),
      stock: parseInt(form.stock),
      stockMinimo: parseInt(form.stockMinimo) || 0,
      categoria: categoriaFinal()
    }
    await agregar('productos', productoNuevo)
    cancelar()
    cargarProductos()
  }

  async function eliminarProducto(producto) {
    const confirmar = window.confirm(`¿Eliminar ${producto.nombre}?`)
    if (!confirmar) return
    await eliminar('productos', producto.id)
    cargarProductos()
  }

  const productosBajoStock = productos.filter(p => p.stockMinimo && p.stock <= p.stockMinimo)

  // Categorias existentes para el select del formulario y para agrupar la
  // lista: se deducen de los productos (no hardcodeadas), en el orden en que
  // aparece cada una por primera vez en la lista ya ordenada por nombre.
  // Los productos sin categoria van en un grupo "Sin categoría" al final; si
  // ningun producto tiene categoria, no hay grupos (lista plana, como hoy).
  const categoriasExistentes = []
  const productosPorCategoria = new Map()
  const productosSinCategoria = []
  for (const p of productos) {
    const cat = (p.categoria || '').trim()
    if (!cat) {
      productosSinCategoria.push(p)
      continue
    }
    if (!productosPorCategoria.has(cat)) {
      categoriasExistentes.push(cat)
      productosPorCategoria.set(cat, [])
    }
    productosPorCategoria.get(cat).push(p)
  }
  const hayCategorias = categoriasExistentes.length > 0

  // Handlers estables (mismo patron que DetalleMesa): el ref siempre apunta a
  // la version mas nueva de abrirEdicion/eliminarProducto, y el callback que
  // se pasa como prop a FilaProducto tiene identidad fija. Asi React.memo
  // puede saltearse el re-render de las filas sin que abrirEdicion ni
  // eliminarProducto cambien en absoluto.
  const abrirEdicionRef = useRef(abrirEdicion)
  abrirEdicionRef.current = abrirEdicion
  const manejarClickEditar = useCallback((producto) => abrirEdicionRef.current(producto), [])

  const eliminarProductoRef = useRef(eliminarProducto)
  eliminarProductoRef.current = eliminarProducto
  const manejarClickEliminar = useCallback((producto) => eliminarProductoRef.current(producto), [])

  function renderFila(producto) {
    return (
      <div key={producto.id}>
        {editando === producto.id ? formulario : (
          <FilaProducto producto={producto} onEditar={manejarClickEditar} onEliminar={manejarClickEliminar} />
        )}
      </div>
    )
  }

  const formulario = (
    <div style={{
      backgroundColor: '#f4f4f5',
      border: '1px solid #e0e0e0',
      borderRadius: '12px',
      padding: '16px',
      marginBottom: '16px',
      display: 'flex',
      flexDirection: 'column',
      gap: '10px'
    }}>
      <input
        placeholder="Nombre del producto"
        value={form.nombre}
        onChange={(e) => setForm({ ...form, nombre: e.target.value })}
        style={estiloInput}
      />
      <input
        placeholder="Precio"
        type="number"
        value={form.precio}
        onChange={(e) => setForm({ ...form, precio: e.target.value })}
        style={estiloInput}
      />
      <input
        placeholder="Stock"
        type="number"
        value={form.stock}
        onChange={(e) => setForm({ ...form, stock: e.target.value })}
        style={estiloInput}
      />
      <input
        placeholder="Stock mínimo"
        type="number"
        value={form.stockMinimo}
        onChange={(e) => setForm({ ...form, stockMinimo: e.target.value })}
        style={estiloInput}
      />
      <select
        value={escribiendoNuevaCategoria ? '__nueva__' : form.categoria}
        onChange={(e) => {
          const valor = e.target.value
          if (valor === '__nueva__') {
            setEscribiendoNuevaCategoria(true)
            setCategoriaNuevaTexto('')
          } else {
            setEscribiendoNuevaCategoria(false)
            setForm({ ...form, categoria: valor })
          }
        }}
        style={estiloInput}
      >
        <option value="">Sin categoría</option>
        {categoriasExistentes.map(cat => (
          <option key={cat} value={cat}>{cat}</option>
        ))}
        <option value="__nueva__">+ Nueva categoría...</option>
      </select>
      {escribiendoNuevaCategoria && (
        <input
          placeholder="Nombre de la nueva categoría"
          value={categoriaNuevaTexto}
          onChange={(e) => setCategoriaNuevaTexto(e.target.value)}
          style={estiloInput}
        />
      )}
      <div style={{ display: 'flex', gap: '10px' }}>
        <button
          onClick={nuevoProducto ? guardarNuevo : guardarEdicion}
          style={{
            flex: 1,
            backgroundColor: '#1a73e8',
            color: 'white',
            border: 'none',
            borderRadius: '8px',
            padding: '12px',
            fontSize: '15px',
            cursor: 'pointer'
          }}
        >
          Guardar
        </button>
        <button
          onClick={cancelar}
          style={{
            flex: 1,
            backgroundColor: '#e0e0e0',
            color: '#1a1a1a',
            border: 'none',
            borderRadius: '8px',
            padding: '12px',
            fontSize: '15px',
            cursor: 'pointer'
          }}
        >
          Cancelar
        </button>
      </div>
    </div>
  )

  return (
    <div style={{
      position: 'fixed',
      top: 0, left: 0, right: 0, bottom: 0,
      backgroundColor: '#ffffff',
      color: '#1a1a1a',
      overflowY: 'auto',
      padding: '16px',
      paddingBottom: 'calc(80px + env(safe-area-inset-bottom))'
    }}>
      {/* El "unid." del badge de stock se oculta en anchos chicos (360-390px)
          para que el badge no empuje los botones de Editar/Eliminar a una
          segunda linea; el numero de stock siempre queda visible. */}
      <style>{`@media (max-width: 400px) { .stock-unidad { display: none; } }`}</style>
      <div style={{ display: 'flex', alignItems: 'center', marginBottom: '20px', gap: '12px' }}>
        <h2 style={{ margin: 0 }}>Stock</h2>
        <button
          onClick={abrirNuevo}
          style={{
            marginLeft: 'auto',
            backgroundColor: '#1a73e8',
            color: 'white',
            border: 'none',
            borderRadius: '8px',
            padding: '10px 16px',
            fontSize: '15px',
            cursor: 'pointer'
          }}
        >
          + Producto
        </button>
      </div>

      {productosBajoStock.length > 0 && (
        <div style={{
          backgroundColor: '#fff4e0',
          color: '#1a1a1a',
          padding: '12px 14px',
          borderRadius: '8px',
          marginBottom: '16px',
          fontWeight: 'bold',
          fontSize: '14px'
        }}>
          {productosBajoStock.length} productos con stock bajo
        </div>
      )}

      {nuevoProducto && formulario}

      <div style={{ display: 'flex', flexDirection: 'column' }}>
        {hayCategorias ? (
          <>
            {categoriasExistentes.map(cat => (
              <div key={cat}>
                <h3 style={estiloTituloCategoria}>{cat}</h3>
                {productosPorCategoria.get(cat).map(renderFila)}
              </div>
            ))}
            {productosSinCategoria.length > 0 && (
              <div>
                <h3 style={estiloTituloCategoria}>Sin categoría</h3>
                {productosSinCategoria.map(renderFila)}
              </div>
            )}
          </>
        ) : (
          productos.map(renderFila)
        )}
      </div>
    </div>
  )
}

const estiloInput = {
  backgroundColor: '#ffffff',
  border: '1px solid #ccc',
  borderRadius: '8px',
  padding: '12px',
  fontSize: '15px',
  color: '#1a1a1a',
  width: '100%',
  boxSizing: 'border-box'
}

const estiloTituloCategoria = {
  color: '#666',
  fontSize: '12px',
  fontWeight: '700',
  textTransform: 'uppercase',
  letterSpacing: '0.06em',
  margin: '18px 0 8px'
}

export default Stock
