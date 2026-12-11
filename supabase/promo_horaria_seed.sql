-- ============================================================================
-- Seed de la promo horaria de Rabbit: PRENDE LA PROMO
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
--
-- !!! ESTE ARCHIVO ES EL QUE PRENDE LA PROMO. Hasta correrlo, todo se comporta
-- !!! como antes: promo_horaria esta vacia y ningun producto es elegible.
--
-- !!! CORRERLO RECIEN DESPUES DE DESPLEGAR EL CLIENTE, DE RECARGAR LA APP EN
-- !!! LOS CELULARES DEL LOCAL Y DE supabase/promo_horaria_candado.sql.
--
-- Orden completo: duplicados (solo lectura) > promo_horaria.sql >
-- promo_horaria_verificacion.sql > desplegar el cliente > recargar celulares >
-- promo_horaria_candado.sql > ESTE ARCHIVO.
--
-- Por que ese orden: un celular con el bundle viejo en cache escribe la tabla
-- pedidos directo, sin pasar por pedido_agregar. Mientras no haya filas en
-- promo eso es inofensivo (todas se insertan con en_promo = false y hay una
-- sola fila por producto). Pero una vez prendida la promo pueden convivir dos
-- filas del mismo producto, y la logica vieja le suma la unidad a la primera
-- que encuentra: podria sumarle una unidad a la fila en promo a las 20:40 y
-- regalar un 25%. Con el bundle nuevo eso no puede pasar, porque la fila la
-- elige el servidor.
--
-- ANTES DE CORRER hay que hacer DOS reemplazos:
--   1) la lista de productos elegibles (ver el PASO A, abajo);
--   2) nada mas: el porcentaje y las horas van por default (25%, 19:00 a 20:30).
-- Si no se reemplaza la lista, el archivo FALLA con un mensaje claro y no toca
-- nada.
--
-- IDEMPOTENTE: se puede correr de nuevo. No duplica filas y vuelve a dejar la
-- marca exactamente en los productos de la lista (ver el PASO C: desmarca los
-- que ya no esten).
-- ============================================================================


-- ============================================================================
-- PASO A - SOLO LECTURA: elegir los productos
-- ============================================================================
-- Correr ESTO PRIMERO, aparte, y copiar de ahi los nombres exactos de los
-- panchos, las pizzas y las papas que entran en la promo. No modifica nada.
/*
select p.id,
       p.nombre,
       coalesce(p.categoria, '(sin categoria)') as categoria,
       p.precio,
       p.promo_elegible
from productos p
where p.restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
order by coalesce(p.categoria, 'zzz'), p.nombre;
*/

-- Variante util para ir mas rapido: lo que matchearia por nombre. Sirve para
-- armar la lista, NO para marcar (un "like" puede agarrar algo que no va).
/*
select p.id, p.nombre, coalesce(p.categoria, '(sin categoria)') as categoria, p.precio
from productos p
where p.restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
  and (p.nombre ilike '%pancho%' or p.nombre ilike '%pizza%' or p.nombre ilike '%papa%')
order by p.nombre;
*/


-- ============================================================================
-- PASO B y C - el seed en si
-- ============================================================================

begin;

do $seed$
declare
  v_rest uuid := '362e62d2-d224-4004-a6ff-6df131f339c3';   -- Rabbit

  -- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
  -- REEMPLAZAR por los nombres EXACTOS que salieron del PASO A.
  -- Tienen que ser identicos a productos.nombre (se comparan tal cual).
  -- Mientras quede el placeholder, este bloque falla y no toca nada.
  -- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
  v_nombres text[] := array[
    '<<< PONER ACA LOS NOMBRES DEL PASO A >>>'
  ];

  v_nombre_rest text;
  v_faltantes text[];
  v_marcados  int;
  v_pct       int;
  v_desde     time;
  v_hasta     time;
begin
  select nombre into v_nombre_rest from restaurantes where id = v_rest;

  if v_nombre_rest is null then
    raise exception 'FALLO: el restaurante % no existe. Revisa el id de v_rest.', v_rest;
  end if;

  -- Guard de identidad: la promo es solo de Rabbit. Si el uuid apuntara a otro
  -- bar, esto corta antes de marcar un solo producto.
  if v_nombre_rest not ilike '%rabbit%' then
    raise exception 'FALLO: el restaurante % se llama "%" y no parece ser Rabbit. Este seed es solo para Rabbit. No se modifico nada.',
      v_rest, v_nombre_rest;
  end if;

  if to_regclass('public.promo_horaria') is null then
    raise exception 'FALLO: falta la tabla promo_horaria. Corre primero supabase/promo_horaria.sql.';
  end if;

  -- (1) El placeholder sigue puesto -> cortar.
  if exists (select 1 from unnest(v_nombres) n where n like '%<<<%') then
    raise exception 'FALLO: hay que reemplazar v_nombres por la lista real de productos (ver el PASO A arriba). No se modifico nada.';
  end if;

  if array_length(v_nombres, 1) is null then
    raise exception 'FALLO: la lista de productos esta vacia. No se modifico nada.';
  end if;

  -- (2) Algun nombre no matchea ningun producto de Rabbit -> cortar.
  -- Esto es lo que atrapa un typo o un producto renombrado: mejor fallar que
  -- dejar la promo a medias y que el mozo cobre distinto de lo que esperan.
  select array_agg(n order by n)
    into v_faltantes
  from unnest(v_nombres) n
  where not exists (
    select 1 from productos p
    where p.restaurante_id = v_rest
      and p.nombre = n
  );

  if v_faltantes is not null then
    raise exception 'FALLO: estos nombres no existen como producto de Rabbit: %. Revisalos contra el PASO A. No se modifico nada.', v_faltantes;
  end if;

  -- PASO B: marcar los elegibles -------------------------------------------
  update productos p
  set promo_elegible = true
  where p.restaurante_id = v_rest
    and p.nombre = any (v_nombres)
    and not p.promo_elegible;

  -- PASO C: desmarcar los que ya no estan en la lista -----------------------
  -- Hace que el archivo sea la fuente de verdad: correrlo de nuevo con una
  -- lista mas corta saca los que sobran. Acotado a Rabbit: no puede desmarcar
  -- nada de otro restaurante.
  update productos p
  set promo_elegible = false
  where p.restaurante_id = v_rest
    and p.promo_elegible
    and not (p.nombre = any (v_nombres));

  select count(*) into v_marcados
  from productos
  where restaurante_id = v_rest and promo_elegible;

  if v_marcados <> array_length(v_nombres, 1) then
    raise exception 'FALLO: quedaron % productos elegibles y la lista tiene %. Puede haber dos productos con el mismo nombre. No se guarda nada.',
      v_marcados, array_length(v_nombres, 1);
  end if;

  -- PASO D: la configuracion, que es lo que PRENDE la promo ------------------
  -- Porcentaje, horas y zona por default (25%, 19:00 a 20:30, Buenos Aires).
  -- Si la fila ya existia, se deja como esta y solo se asegura que este activa:
  -- asi correr el archivo de nuevo no pisa un porcentaje cambiado a mano.
  insert into promo_horaria (restaurante_id)
  values (v_rest)
  on conflict (restaurante_id) do update set activa = true;

  select descuento_pct, hora_desde, hora_hasta
    into v_pct, v_desde, v_hasta
  from promo_horaria where restaurante_id = v_rest;

  raise notice '===== PROMO PRENDIDA =====';
  raise notice '  productos elegibles: %', v_marcados;
  raise notice '  descuento: %%%  ventana: % a % (inclusive)', v_pct, v_desde, v_hasta;
end;
$seed$;

commit;


-- ============================================================================
-- COMPROBACIONES (correr aparte, despues del commit)
-- ============================================================================

-- 1) Que productos quedaron elegibles, y de que restaurante. Tienen que ser
--    todos de Rabbit.
--
-- select r.nombre as restaurante, p.id, p.nombre,
--        coalesce(p.categoria, '(sin categoria)') as categoria, p.precio
-- from productos p
-- join restaurantes r on r.id = p.restaurante_id
-- where p.promo_elegible
-- order by r.nombre, p.nombre;

-- 2) La configuracion. Una sola fila, la de Rabbit.
--
-- select ph.*, r.nombre as restaurante
-- from promo_horaria ph
-- join restaurantes r on r.id = ph.restaurante_id;

-- 3) La ventana, probada contra instantes concretos (solo lectura). Tiene que
--    dar false, true, true, false.
--
-- select
--   promo_aplica_en('362e62d2-d224-4004-a6ff-6df131f339c3', p.id,
--     timestamp '2026-12-12 18:59:59' at time zone 'America/Argentina/Buenos_Aires') as t_185959,
--   promo_aplica_en('362e62d2-d224-4004-a6ff-6df131f339c3', p.id,
--     timestamp '2026-12-12 19:00:00' at time zone 'America/Argentina/Buenos_Aires') as t_190000,
--   promo_aplica_en('362e62d2-d224-4004-a6ff-6df131f339c3', p.id,
--     timestamp '2026-12-12 20:30:59' at time zone 'America/Argentina/Buenos_Aires') as t_203059,
--   promo_aplica_en('362e62d2-d224-4004-a6ff-6df131f339c3', p.id,
--     timestamp '2026-12-12 20:31:00' at time zone 'America/Argentina/Buenos_Aires') as t_203100,
--   p.nombre
-- from productos p
-- where p.restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
--   and p.promo_elegible
-- limit 3;


-- ============================================================================
-- APAGAR LA PROMO (sin desinstalar nada)
-- ============================================================================
-- Es un interruptor de emergencia y corta de inmediato, en los DOS lados:
--   * deja de sellar filas nuevas (promo_aplica_en exige activa = true), y
--   * deja de descontar al cerrar, INCLUSO en las cuentas que ya tienen filas
--     selladas, porque cerrar_cuenta lee el porcentaje con promo_pct, que
--     tambien exige activa.
-- O sea que si se apaga a las 20:00 con mesas abiertas, esas mesas pierden el
-- 25% aunque hayan pedido a las 19:30. Si lo que se quiere es terminar la promo
-- sin afectar a las mesas que ya estan sentadas, conviene apagarla despues de
-- que cierren (o correr el update fuera del horario).
--
-- update promo_horaria set activa = false
-- where restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3';
--
-- Para cambiar el porcentaje o las horas sin tocar codigo:
--
-- update promo_horaria
-- set descuento_pct = 25, hora_desde = '19:00', hora_hasta = '20:30'
-- where restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3';
