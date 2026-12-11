-- ============================================================================
-- productos.categoria: declarar en el repo una columna que ya existe en la base
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
--
-- NO TIENE NADA QUE VER CON LA PROMO. Es independiente y se puede correr antes,
-- despues o nunca.
--
-- POR QUE EXISTE
-- La columna productos.categoria se usa en produccion desde hace tiempo:
--   * src/components/Stock.jsx la escribe (form de alta/edicion de productos);
--   * src/components/DetalleMesa.jsx la lee para los chips de categoria de la
--     grilla de productos.
-- Pero NINGUN archivo de supabase/ la declara: se agrego a mano en el panel de
-- Supabase. O sea que los archivos del repo no alcanzan para reconstruir la
-- base desde cero, y alguien que corriera schema.sql en un proyecto nuevo
-- tendria una app que falla al guardar un producto.
--
-- Este archivo cierra ese hueco. Es IDEMPOTENTE y NO TOCA NINGUN DATO: si la
-- columna ya existe (que es el caso en produccion hoy), no hace nada.
--
-- text nullable y sin default, igual que la que esta viva: un producto sin
-- categoria la tiene en NULL y DetalleMesa lo agrupa en "Otros" (ver
-- categoriasDetectadas / hayProductosSinCategoria en ese archivo).
-- ============================================================================

alter table productos add column if not exists categoria text;

comment on column productos.categoria is
  'Categoria de la carta, texto libre por restaurante. La escribe Stock.jsx y la usa DetalleMesa.jsx para los chips. NULL = sin categoria ("Otros").';


-- ============================================================================
-- COMPROBACION (correr aparte)
-- ============================================================================

-- 1) La columna existe, es text y es nullable.
--
-- select column_name, data_type, is_nullable, column_default
-- from information_schema.columns
-- where table_name = 'productos'
-- order by ordinal_position;

-- 2) Que categorias hay cargadas hoy, por restaurante.
--
-- select r.nombre as restaurante,
--        coalesce(p.categoria, '(sin categoria)') as categoria,
--        count(*) as productos
-- from productos p
-- join restaurantes r on r.id = p.restaurante_id
-- group by 1, 2
-- order by 1, 2;
