-- ============================================================================
-- Seed de las mesas de cortesia de Rabbit: 101 Boschetti y 102 Pablo
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
--
-- !!! CORRER ESTO RECIEN DESPUES DE DESPLEGAR EL CLIENTE !!!
--
-- Por que el orden importa: el plano de Rabbit reconoce las mesas de cortesia
-- por su numero (POSICIONES_CORTESIA en src/components/MesasRabbit.jsx). Un
-- bundle VIEJO no conoce esos numeros, asi que las mesas 101 y 102 le caerian
-- en el grupo de "mesas extra": se dibujarian abajo del plano, visibles para
-- TODOS (el mozo incluido) y borrables con long-press. Con el bundle nuevo se
-- dibujan en la zona interior, solo para el dueño, y no se pueden eliminar.
--
-- Requisito previo: supabase/mesas_cortesia.sql (crea la tabla mesas_cortesia).
--
-- Celulares con el bundle VIEJO en cache despues del seed: le van a ver las dos
-- mesas como "mesas extra" abajo del plano. Nada grave y nada se cobra mal (si
-- el mozo intenta cerrarlas, cerrar_cuenta las rechaza porque exige sesion de
-- dueño), pero el mozo veria un error raro y podria eliminarlas con long-press
-- (eso borra la mesa y su marca; se recupera corriendo este archivo de nuevo).
-- Conviene recargar la app en los celulares del local despues del despliegue.
--
-- IDEMPOTENTE: se puede correr de nuevo sin efecto. No crea mesas que ya
-- existan ni duplica filas en mesas_cortesia, y no toca ninguna mesa, pedido
-- ni venta existente.
--
-- No se actualiza restaurantes.cantidad_mesas: esa columna solo la usa
-- crear_restaurante al dar de alta el restaurante y nadie la lee despues (ni el
-- alta de mesas extra de la app la toca). Mismo criterio que rabbit_mesas.sql.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- (1) Las dos mesas
-- ----------------------------------------------------------------------------
-- Mismos valores de columnas que usa crear_restaurante para sus mesas iniciales
-- (estado 'libre', fija 1: ver supabase/schema.sql), con nombre cargado porque
-- es lo que se dibuja en el plano en lugar del numero.
--
-- fija = 1 como las mesas del plano: no son mesas extra, no se eliminan desde
-- la app.
--
-- Numeros 101 y 102: bien arriba del rango del plano (1..21) y del de las mesas
-- extra, asi nunca chocan con una mesa real. El cliente ademas los excluye del
-- Math.max que calcula el numero de la proxima mesa extra, para que agregar una
-- siga dando 22 y no 103.
--
-- "where not exists" evita duplicar si el archivo ya se corrio.
insert into mesas (numero, estado, nombre, fija, restaurante_id)
select v.numero, 'libre', v.nombre, 1, '362e62d2-d224-4004-a6ff-6df131f339c3'
from (values
  (101, 'Boschetti'),
  (102, 'Pablo')
) as v(numero, nombre)
where not exists (
  select 1 from mesas
  where mesas.numero = v.numero
    and mesas.restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
);

-- ----------------------------------------------------------------------------
-- (2) Marcarlas como de cortesia
-- ----------------------------------------------------------------------------
-- restaurante_id se copia de la propia fila de mesas (no se escribe a mano):
-- asi es imposible que mesas_cortesia.restaurante_id discrepe del de la mesa.
--
-- El filtro por numero Y por restaurante_id esta por duplicado a proposito: los
-- id de mesas son bigint globales, y sin el scope de restaurante esto podria
-- marcar la mesa 101 de otro bar.
insert into mesas_cortesia (mesa_id, restaurante_id)
select m.id, m.restaurante_id
from mesas m
where m.restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
  and m.numero in (101, 102)
on conflict (mesa_id) do nothing;

commit;


-- ============================================================================
-- COMPROBACIONES (correr aparte, despues del commit)
-- ============================================================================

-- 1) Las dos mesas existen, con nombre, libres y fija = 1.
--
-- select id, numero, nombre, estado, fija
-- from mesas
-- where restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
--   and numero in (101, 102)
-- order by numero;

-- 2) Las dos estan en mesas_cortesia (tienen que salir exactamente 2 filas) y
--    el restaurante coincide con el de la mesa.
--
-- select mc.mesa_id, m.numero, m.nombre, mc.restaurante_id = m.restaurante_id as coincide
-- from mesas_cortesia mc
-- join mesas m on m.id = mc.mesa_id
-- order by m.numero;

-- 3) Ninguna otra mesa quedo marcada por error.
--
-- select count(*) as total_cortesias from mesas_cortesia;

-- 4) Para DESHACER el seed (deja la tabla y la columna, borra solo estas dos
--    mesas y su marca). Ojo: si alguna ya tiene consumo cargado sin cerrar, el
--    delete de mesas se lleva sus pedidos por el on delete cascade. Las ventas
--    ya registradas en historial NO se borran (historial.mesa_id no tiene FK).
--
-- delete from mesas_cortesia
-- where mesa_id in (
--   select id from mesas
--   where restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
--     and numero in (101, 102)
-- );
--
-- delete from mesas
-- where restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
--   and numero in (101, 102);
