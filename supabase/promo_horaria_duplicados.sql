-- ============================================================================
-- Filas duplicadas en pedidos  -  SOLO LECTURA
-- ============================================================================
-- No modifica nada. No tiene begin/commit: son consultas sueltas, se pueden
-- correr de a una.
--
-- POR QUE
-- supabase/promo_horaria.sql crea un indice UNICO sobre
-- pedidos (mesa_id, producto_id, en_promo). Si hoy hay dos filas del mismo
-- producto en la misma mesa -el bug que arreglo el commit 7dc23e4, que pudo
-- haber dejado filas de antes- la creacion del indice FALLA y la migracion se
-- revierte entera con un mensaje que apunta a este archivo.
--
-- La migracion NO las consolida a proposito: son pedidos de cuentas ABIERTAS y
-- juntarlas cambia lo que el mozo ve en pantalla en ese momento. Se miran con
-- esto y se decide a mano.
--
-- Nota: el indice se crea sobre (mesa_id, producto_id, en_promo), pero como
-- en_promo arranca en false para TODAS las filas existentes, lo que importa hoy
-- es que no haya dos filas con el mismo (mesa_id, producto_id). Eso es lo que
-- busca la consulta (1).
-- ============================================================================


-- ----------------------------------------------------------------------------
-- (1) Hay duplicados? Si devuelve 0 filas, la migracion va a poder correr.
-- ----------------------------------------------------------------------------
select
  p.mesa_id,
  m.numero                       as mesa_numero,
  coalesce(m.nombre, '')         as mesa_nombre,
  m.estado                       as mesa_estado,
  p.producto_id,
  pr.nombre                      as producto,
  r.nombre                       as restaurante,
  count(*)                       as filas,
  sum(p.cantidad)                as cantidad_total,
  array_agg(p.id order by p.id)  as ids,
  array_agg(p.cantidad order by p.id) as cantidades
from pedidos p
join mesas m       on m.id = p.mesa_id
join productos pr  on pr.id = p.producto_id
join restaurantes r on r.id = p.restaurante_id
group by p.mesa_id, m.numero, m.nombre, m.estado, p.producto_id, pr.nombre, r.nombre
having count(*) > 1
order by r.nombre, m.numero, pr.nombre;


-- ----------------------------------------------------------------------------
-- (2) Resumen: cuantos grupos duplicados hay en total
-- ----------------------------------------------------------------------------
-- select count(*) as grupos_duplicados
-- from (
--   select mesa_id, producto_id
--   from pedidos
--   group by mesa_id, producto_id
--   having count(*) > 1
-- ) d;


-- ----------------------------------------------------------------------------
-- (3) Contexto: todas las mesas que hoy tienen pedidos abiertos
-- ----------------------------------------------------------------------------
-- Para saber si las mesas con duplicados estan ocupadas ahora mismo (conviene
-- resolverlo con el bar cerrado, o cobrar esas mesas y que los pedidos se
-- borren solos en el cierre).
--
-- select m.numero, coalesce(m.nombre, '') as nombre, m.estado,
--        count(p.id) as filas, sum(p.cantidad) as unidades
-- from mesas m
-- join pedidos p on p.mesa_id = m.id
-- where m.restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
-- group by m.numero, m.nombre, m.estado
-- order by m.numero;


-- ----------------------------------------------------------------------------
-- (4) SI HAY QUE CONSOLIDAR: como se haria (NO se corre desde aca)
-- ----------------------------------------------------------------------------
-- Dos caminos, los dos para decidir a mano:
--
--   a) Cobrar o vaciar esas mesas. El cierre de cuenta borra los pedidos y el
--      problema desaparece sin tocar nada. Es el camino limpio.
--
--   b) Consolidar: dejar una fila por (mesa, producto) con la suma de las
--      cantidades. Es una ESCRITURA sobre cuentas abiertas; revisar primero la
--      consulta (1) y correrlo con el bar cerrado.
--
-- /*
-- begin;
--
-- with grupos as (
--   select mesa_id, producto_id,
--          min(id)       as id_queda,
--          sum(cantidad) as cantidad_total
--   from pedidos
--   group by mesa_id, producto_id
--   having count(*) > 1
-- )
-- update pedidos p
-- set cantidad = g.cantidad_total
-- from grupos g
-- where p.id = g.id_queda;
--
-- delete from pedidos p
-- using (
--   select mesa_id, producto_id, min(id) as id_queda
--   from pedidos
--   group by mesa_id, producto_id
--   having count(*) > 1
-- ) g
-- where p.mesa_id = g.mesa_id
--   and p.producto_id = g.producto_id
--   and p.id <> g.id_queda;
--
-- -- Volver a correr la consulta (1) ANTES del commit: tiene que dar 0 filas.
-- commit;
-- */
