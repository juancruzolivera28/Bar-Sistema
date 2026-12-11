-- ============================================================================
-- Promo horaria: 25% en efectivo sobre productos elegibles, 19:00 a 20:30
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
-- Va todo en UNA transaccion (begin/commit al final): si algo falla, no queda
-- nada a medias.
--
-- CORRERLO NO ENCIENDE LA PROMO. Sin fila en promo_horaria y sin productos
-- marcados, promo_aplica_en devuelve false siempre y todo se comporta como hoy.
-- La promo se prende con supabase/promo_horaria_seed.sql, que va DESPUES de
-- desplegar el cliente.
--
-- REQUISITO: supabase/descuento_duenos.sql ya corrido.
--
-- ORDEN DE DESPLIEGUE
--   1) supabase/promo_horaria_duplicados.sql   (solo lectura, tiene que dar 0 filas)
--   2) este archivo
--   3) supabase/promo_horaria_verificacion.sql (termina en rollback)
--   4) desplegar el cliente
--   5) RECARGAR la app en los celulares del local   <-- importante, ver abajo
--   6) supabase/promo_horaria_candado.sql         (blinda en_promo contra el cliente viejo)
--   7) supabase/promo_horaria_seed.sql            (PRENDE la promo)
--
-- Para volver atras: supabase/promo_horaria_quitar.sql
--
-- ----------------------------------------------------------------------------
-- LA REGLA
-- ----------------------------------------------------------------------------
--   * Cada fila de pedidos se SELLA al insertarse con en_promo, que la calcula
--     la base con su propio reloj: el celular nunca decide la hora.
--   * Una fila se sella en promo si, en el instante del pedido, el restaurante
--     tiene la promo activa, la hora de pared esta en la ventana y el producto
--     es elegible.
--   * Dos filas del mismo producto con en_promo distinto NO se fusionan: un
--     pancho a las 18:50 y otro a las 19:10 son dos renglones.
--   * Al cerrar, con UN UNICO pago en efectivo y al menos una fila en promo, se
--     descuenta el 25% SOLO sobre el subtotal de esas filas. El resto queda a
--     precio de lista y NO lleva el 10% de efectivo.
--   * Sin ninguna fila en promo, rige el 10% de efectivo como hasta hoy.
--   * Mixto, transferencia y tarjeta: sin promo (y sin 10%, que ya exigia un
--     unico efectivo).
--   * Mesas de dueños: gana el 40% y no se acumula con nada.
--   Prioridad: dueños > promo > efectivo. Una sola, nunca dos.
--
-- VENTANA
-- Desde hora_desde hasta hora_hasta INCLUSIVE, comparando el instante truncado
-- al minuto en la zona del restaurante. Con 19:00 y 20:30 eso significa que un
-- pedido de las 20:30:59 entra y uno de las 20:31:00 no.
--
-- ----------------------------------------------------------------------------
-- QUIEN ESCRIBE pedidos AHORA
-- ----------------------------------------------------------------------------
-- Las dos RPC nuevas, pedido_agregar y pedido_quitar. No alcanzaba con un
-- trigger: el trigger sella bien en un INSERT, pero el que decide si inserta o
-- si le suma +1 a una fila existente era el cliente, y a las 19:10 el cliente
-- veia la fila de las 18:50 y hacia UPDATE -con lo cual esa unidad se quedaba
-- sin promo-. Ahora la decision completa (que fila, y si es promo) es del
-- servidor, en un solo statement atomico.
--
-- Efecto lateral bueno: el indice unico sobre (mesa_id, producto_id, en_promo)
-- mas el "on conflict do update" hacen que el bug de las filas duplicadas (el
-- "2 se vuelve 4" del commit 7dc23e4) sea IMPOSIBLE por esquema, no por
-- disciplina del cliente.
--
-- ----------------------------------------------------------------------------
-- QUE PASA CON EL CLIENTE VIEJO (celulares con el bundle en cache)
-- ----------------------------------------------------------------------------
-- El cliente viejo escribe pedidos directo, sin pasar por las RPC. Entre el
-- paso (2) y el paso (6) eso no causa ningun problema: todas las filas se
-- insertan con en_promo = false (el default), hay como maximo una fila por
-- (mesa, producto) y el indice unico no molesta -- el cliente viejo relee antes
-- de escribir y solo inserta cuando no encontro fila, asi que no choca. Si dos
-- CELULARES distintos cargaran el mismo producto en la misma mesa en el mismo
-- instante, el insert del segundo falla con violacion de unicidad y la app
-- muestra "No se pudo agregar": antes ese caso creaba la fila duplicada en
-- silencio, asi que el indice cambia un bug de datos por un error visible.
--
-- DESPUES del paso (6) el cliente viejo SI es un problema: con filas de promo y
-- sin promo conviviendo, su logica toma la primera que encuentra y le puede
-- sumar una unidad a la fila de promo despues de las 20:30. Por eso el seed va
-- ultimo y despues de recargar los celulares, y por eso existe
-- supabase/promo_horaria_candado.sql: un trigger que bloquea esa escritura del
-- lado del servidor, para no depender de que todos hayan recargado.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- (1) Pre-requisitos y chequeos previos
-- ----------------------------------------------------------------------------
do $pre$
declare
  v_grupos      int;
  v_inesperadas text[];
begin
  if to_regprocedure('public.cerrar_cuenta(bigint, uuid, jsonb, boolean)') is null then
    raise exception 'Falta cerrar_cuenta: corre primero supabase/descuento_duenos.sql';
  end if;
  if to_regclass('public.mesas_cortesia') is null then
    raise exception 'Falta mesas_cortesia: corre primero supabase/mesas_cortesia.sql';
  end if;

  -- (1.a) Ninguna columna inesperada en pedidos -----------------------------
  -- El indice unico y el "on conflict" de pedido_agregar estan escritos para
  -- (mesa_id, producto_id, en_promo). Si la tabla tuviera otra columna que
  -- DIFERENCIE filas (una nota, una variante, un agregado), dos pedidos
  -- legitimamente distintos chocarian entre si y habria que incluir esa columna
  -- en el indice y en el on conflict. Como productos.categoria demostro que la
  -- base puede tener columnas que ningun archivo del repo declara, esto se
  -- verifica aca en vez de darlo por sentado.
  select array_agg(column_name order by column_name)
    into v_inesperadas
  from information_schema.columns
  where table_schema = 'public'
    and table_name   = 'pedidos'
    and column_name not in
        ('id', 'mesa_id', 'producto_id', 'cantidad', 'timestamp', 'restaurante_id', 'en_promo');

  if v_inesperadas is not null then
    raise exception
      'pedidos tiene columnas que esta migracion no contempla: %. Si alguna diferencia dos filas distintas del mismo producto (nota, variante, etc.), hay que agregarla al indice unico y al on conflict de pedido_agregar antes de seguir.',
      v_inesperadas;
  end if;

  -- (1.b) Sin filas duplicadas ----------------------------------------------
  -- El indice unico no se puede crear si ya hay dos filas del mismo producto en
  -- la misma mesa. NO se consolidan aca: son cuentas abiertas y juntarlas cambia
  -- lo que el mozo ve en pantalla. Se miran y se deciden a mano.
  select count(*) into v_grupos
  from (
    select mesa_id, producto_id
    from pedidos
    group by mesa_id, producto_id
    having count(*) > 1
  ) d;

  if v_grupos > 0 then
    raise exception
      'Hay % grupo(s) de filas duplicadas en pedidos (dos filas del mismo producto en la misma mesa). El indice unico no se puede crear asi. Corre supabase/promo_horaria_duplicados.sql para verlas y resolvelas antes de reintentar. No se modifico nada.',
      v_grupos;
  end if;
end;
$pre$;


-- ----------------------------------------------------------------------------
-- (2) Columnas nuevas
-- ----------------------------------------------------------------------------
-- Las tres tandas son nullable o con default constante: ADD COLUMN asi no
-- reescribe la tabla y no toca ninguna fila existente.

-- (2.a) Que productos entran en la promo. Default false: ningun producto queda
-- elegible por accidente, ni en Rabbit ni en ningun otro restaurante.
alter table productos add column if not exists promo_elegible boolean not null default false;

comment on column productos.promo_elegible is
  'true = este producto entra en la promo horaria. Lo carga supabase/promo_horaria_seed.sql. Default false.';

-- (2.b) El sello de cada fila de pedido. Default false: TODAS las filas que ya
-- existen (cuentas abiertas al momento de correr esto) quedan sin promo. No hay
-- backfill: no se puede saber a que hora se pidio cada una.
alter table pedidos add column if not exists en_promo boolean not null default false;

comment on column pedidos.en_promo is
  'true = esta fila se pidio dentro de la ventana de la promo y el producto era elegible. La sella pedido_agregar con el reloj del servidor; el cliente no la escribe.';

-- (2.c) Auditoria del descuento en la venta cerrada. Nullable: las ventas
-- anteriores quedan en NULL y las lecturas las resuelven como antes (ver
-- cuentas_para_imprimir mas abajo).
alter table historial add column if not exists descuento_tipo text;
alter table historial add column if not exists descuento_pct  int;
alter table historial add column if not exists promo_base      numeric;

comment on column historial.descuento_tipo is
  'Que descuento se aplico: duenos / promo / efectivo. NULL = venta anterior a esta columna (se infiere al leer).';
comment on column historial.descuento_pct is
  'Porcentaje que se aplico de verdad. NULL = venta anterior a esta columna.';
comment on column historial.promo_base is
  'Subtotal a precio de lista de las filas en promo de esa cuenta. Se guarda SIEMPRE que haya filas en promo, incluso si el descuento no se aplico (por ejemplo si pago con tarjeta): lo que dice si se aplico es descuento_tipo = promo.';


-- ----------------------------------------------------------------------------
-- (3) Indice unico: una sola fila por (mesa, producto, en_promo)
-- ----------------------------------------------------------------------------
-- Esto es lo que hace estructuralmente imposible el bug de las filas
-- duplicadas, y es ademas lo que necesita el "on conflict" de pedido_agregar.
-- El paso (1.b) ya garantizo que se puede crear.
create unique index if not exists idx_pedidos_mesa_producto_promo
  on pedidos (mesa_id, producto_id, en_promo);


-- ----------------------------------------------------------------------------
-- (4) Configuracion por restaurante
-- ----------------------------------------------------------------------------
-- La PRIMARY KEY en restaurante_id es la garantia de aislamiento: una sola fila
-- por restaurante, y SIN FILA NO HAY PROMO. Vuelos Bar y cualquier otro
-- restaurante no pueden recibirla ni por error, porque no hay nada que los
-- nombre. Mismo criterio que mesas_cortesia.
--
-- Ningun numero vive en el codigo: el porcentaje, las horas y la zona salen de
-- esta tabla.
create table if not exists promo_horaria (
  restaurante_id uuid primary key references restaurantes(id) on delete cascade,
  descuento_pct  int  not null default 25 check (descuento_pct between 0 and 100),
  hora_desde     time not null default '19:00',
  hora_hasta     time not null default '20:30',
  zona           text not null default 'America/Argentina/Buenos_Aires',
  activa         boolean not null default true,
  -- Ventana dentro del mismo dia. Una que cruce la medianoche necesitaria otra
  -- comparacion (hora >= desde OR hora <= hasta) y no es el caso de hoy.
  constraint promo_horaria_ventana_check check (hora_desde <= hora_hasta)
);

comment on table promo_horaria is
  'Configuracion de la promo horaria por restaurante. Sin fila = sin promo. UNICO lugar donde viven el porcentaje y las horas.';

alter table promo_horaria enable row level security;

-- Solo el dueño autenticado, y solo su restaurante. Igual que mesas_cortesia.
drop policy if exists "dueño: promo_horaria" on promo_horaria;
create policy "dueño: promo_horaria" on promo_horaria for all to authenticated
  using (es_mi_restaurante(restaurante_id))
  with check (es_mi_restaurante(restaurante_id));

-- NADA para anon. El mozo no lee esta tabla: lo unico que necesita saber es el
-- porcentaje (promo_pct, abajo) y si cada fila quedo en promo, que ya viene
-- sellado en pedidos.en_promo.
revoke all on table promo_horaria from anon;
grant select, insert, update, delete on table promo_horaria to authenticated;


-- ----------------------------------------------------------------------------
-- (5) La ventana
-- ----------------------------------------------------------------------------
-- promo_aplica_en recibe el INSTANTE como parametro para poder probarla sin
-- depender del reloj (ver supabase/promo_horaria_verificacion.sql);
-- promo_aplica_ahora es la que usa el alta y le pasa now().
--
-- El cruce de restaurante esta adentro: el producto tiene que pertenecer al
-- MISMO restaurante que la configuracion. Un producto de otro bar no puede
-- entrar en la promo de este ni pasando su id.
--
-- Comparacion: el instante se lleva a la hora de pared de la zona del
-- restaurante, se trunca al minuto y se compara con BETWEEN (inclusivo en los
-- dos extremos). Con 19:00 y 20:30 eso da:
--     18:59:59 -> 18:59 -> fuera
--     19:00:00 -> 19:00 -> dentro
--     20:30:59 -> 20:30 -> dentro
--     20:31:00 -> 20:31 -> fuera
create or replace function promo_aplica_en(
  p_restaurante_id uuid,
  p_producto_id    bigint,
  p_instante       timestamptz
)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from promo_horaria ph
    join productos pr
      on pr.id = p_producto_id
      and pr.restaurante_id = p_restaurante_id
    where ph.restaurante_id = p_restaurante_id
      and ph.activa
      and pr.promo_elegible
      and (date_trunc('minute', p_instante at time zone ph.zona))::time
          between ph.hora_desde and ph.hora_hasta
  );
$$;

create or replace function promo_aplica_ahora(
  p_restaurante_id uuid,
  p_producto_id    bigint
)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select promo_aplica_en(p_restaurante_id, p_producto_id, now());
$$;

-- Solo el dueño: el mozo no las necesita (el sello viaja en la fila) y asi la
-- configuracion horaria no se expone a la anon key.
revoke all on function promo_aplica_en(uuid, bigint, timestamptz) from public;
revoke all on function promo_aplica_en(uuid, bigint, timestamptz) from anon;
grant execute on function promo_aplica_en(uuid, bigint, timestamptz) to authenticated;

revoke all on function promo_aplica_ahora(uuid, bigint) from public;
revoke all on function promo_aplica_ahora(uuid, bigint) from anon;
grant execute on function promo_aplica_ahora(uuid, bigint) to authenticated;


-- ----------------------------------------------------------------------------
-- (6) promo_pct: el porcentaje, para el preview del cliente
-- ----------------------------------------------------------------------------
-- Mismo criterio que descuento_efectivo_pct y descuento_duenos_pct: el numero
-- vive en la base y el frontend no lo tiene escrito. Devuelve 0 si no hay fila
-- o si la promo esta desactivada.
--
-- El cliente NO necesita las horas: ya recibe en_promo sellado en cada fila del
-- pedido, asi que con el porcentaje le alcanza para mostrar el desglose.
create or replace function promo_pct(p_restaurante_id uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((
    select ph.descuento_pct
    from promo_horaria ph
    where ph.restaurante_id = p_restaurante_id
      and ph.activa
  ), 0);
$$;

revoke all on function promo_pct(uuid) from public;
grant execute on function promo_pct(uuid) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (7) pedido_agregar: el alta de una unidad
-- ----------------------------------------------------------------------------
-- Reemplaza la pareja "releer + decidir INSERT o UPDATE" que hacia el cliente.
-- Decide el sello de promo y la fila en UN solo statement atomico, asi que dos
-- toques simultaneos dan cantidad + 2 sin cola ni relectura.
--
-- SEGURIDAD: valida que la mesa Y el producto pertenezcan a p_restaurante_id.
-- Es SECURITY DEFINER (necesita leer promo_horaria, que anon no puede leer), asi
-- que esos chequeos son la unica barrera y van antes de escribir.
--
-- No valida stock: hoy tampoco lo hacia el alta directa (lo corta el cliente
-- antes de llamar). Mantener el comportamiento identico.
create or replace function pedido_agregar(
  p_mesa_id        bigint,
  p_producto_id    bigint,
  p_restaurante_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ahora_ms  bigint := (extract(epoch from now()) * 1000)::bigint;
  v_en_promo  boolean;
  v_id        bigint;
  v_cantidad  int;
begin
  if p_mesa_id is null or p_producto_id is null or p_restaurante_id is null then
    raise exception 'Faltan parametros (mesa_id / producto_id / restaurante_id)';
  end if;

  if not exists (
    select 1 from mesas
    where id = p_mesa_id and restaurante_id = p_restaurante_id
  ) then
    raise exception 'Mesa % no encontrada para este restaurante', p_mesa_id;
  end if;

  if not exists (
    select 1 from productos
    where id = p_producto_id and restaurante_id = p_restaurante_id
  ) then
    raise exception 'Producto % no encontrado para este restaurante', p_producto_id;
  end if;

  -- El sello. Lo decide la base con su reloj, nunca el celular.
  v_en_promo := promo_aplica_ahora(p_restaurante_id, p_producto_id);

  -- Atomico: si ya hay fila con ese mismo sello le suma 1, si no la crea. El
  -- indice unico de (3) es lo que hace que el on conflict funcione y que no
  -- puedan existir dos filas con la misma clave.
  insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id, en_promo)
  values (p_mesa_id, p_producto_id, 1, v_ahora_ms, p_restaurante_id, v_en_promo)
  on conflict (mesa_id, producto_id, en_promo)
  do update set cantidad    = pedidos.cantidad + 1,
                "timestamp" = excluded."timestamp"
  returning id, cantidad into v_id, v_cantidad;

  return jsonb_build_object(
    'id',          v_id,
    'mesa_id',     p_mesa_id,
    'producto_id', p_producto_id,
    'cantidad',    v_cantidad,
    'en_promo',    v_en_promo,
    'timestamp',   v_ahora_ms
  );
end;
$$;

-- Mismo criterio que cerrar_cuenta: el mozo (anon) es el que carga productos.
revoke all on function pedido_agregar(bigint, bigint, uuid) from public;
grant execute on function pedido_agregar(bigint, bigint, uuid) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (8) pedido_quitar: baja de una unidad de UNA fila
-- ----------------------------------------------------------------------------
-- Recibe el id de la FILA, no el producto: cuando hay dos renglones del mismo
-- producto (uno en promo y uno no), el que sabe cual se devolvio es el mozo, y
-- el "-" de la pantalla ya esta en el renglon. Asi no hay ninguna regla
-- automatica que adivine.
--
-- SEGURIDAD: la fila tiene que ser de este restaurante Y estar en una mesa de
-- este restaurante (el join contra mesas cubre el caso de un pedidos.
-- restaurante_id que no coincida con el de su mesa).
--
-- CONCURRENCIA: la fila se BLOQUEA al leerla (for update of p). Sin eso habia
-- una carrera: con cantidad 2 y dos toques simultaneos, los dos leian 2, los dos
-- tomaban la rama "bajar uno" y la fila quedaba en 0 SIN borrarse -- un renglon
-- fantasma de cantidad 0 en la mesa. Con el lock, el segundo espera, vuelve a
-- leer 1 y toma la rama del borrado.
--
-- Si mientras esperaba el lock el primero BORRO la fila, el select no encuentra
-- nada y sale por "Pedido no encontrado": el cliente revierte lo optimista y
-- recarga, que es el comportamiento correcto.
create or replace function pedido_quitar(
  p_pedido_id      bigint,
  p_restaurante_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ahora_ms bigint := (extract(epoch from now()) * 1000)::bigint;
  v_cantidad int;
  v_borrada  boolean;
begin
  if p_pedido_id is null or p_restaurante_id is null then
    raise exception 'Faltan parametros (pedido_id / restaurante_id)';
  end if;

  -- for update OF p: bloquea solo la fila de pedidos, no la de mesas.
  select p.cantidad
    into v_cantidad
  from pedidos p
  join mesas m
    on m.id = p.mesa_id
    and m.restaurante_id = p_restaurante_id
  where p.id = p_pedido_id
    and p.restaurante_id = p_restaurante_id
  for update of p;

  if not found then
    raise exception 'Pedido % no encontrado para este restaurante', p_pedido_id;
  end if;

  if v_cantidad > 1 then
    update pedidos
    set cantidad = cantidad - 1,
        "timestamp" = v_ahora_ms
    where id = p_pedido_id;
    v_cantidad := v_cantidad - 1;
    v_borrada  := false;
  else
    delete from pedidos where id = p_pedido_id;
    v_cantidad := 0;
    v_borrada  := true;
  end if;

  return jsonb_build_object(
    'id',       p_pedido_id,
    'cantidad', v_cantidad,
    'borrada',  v_borrada
  );
end;
$$;

revoke all on function pedido_quitar(bigint, uuid) from public;
grant execute on function pedido_quitar(bigint, uuid) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (9) cerrar_cuenta: tres descuentos con prioridad
-- ----------------------------------------------------------------------------
-- MISMA FIRMA (bigint, uuid, jsonb, boolean): create or replace sin drop.
--
-- Cambios respecto de supabase/descuento_duenos.sql:
--   * El detalle y los totales se agrupan por (producto_id, en_promo), asi el
--     ticket y el historial conservan que renglones iban en promo. Se calcula
--     ademas v_base_promo: el subtotal de las filas en promo.
--   * Cadena de prioridad dueños > promo > efectivo, UNA sola, sin acumular.
--   * El stock se sigue descontando agrupando SOLO por producto_id, o sea
--     sumando las filas con y sin promo: una vez por unidad.
--   * historial guarda descuento_tipo, descuento_pct y promo_base.
create or replace function cerrar_cuenta(
  p_mesa_id                   bigint,
  p_restaurante_id            uuid,
  p_metodo_pago               jsonb,
  p_cliente_soporta_descuento boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_fecha          bigint := (extract(epoch from now()) * 1000)::bigint;
  v_total_lista    numeric;
  v_base_promo     numeric;
  v_detalle        jsonb;
  v_pct            int := 0;
  v_tipo           text;
  v_pct_duenos     int;
  v_promo_pct      int;
  v_solo_efectivo  boolean;
  v_descuento      numeric := 0;
  v_total_cobrado  numeric;
  v_metodo_pago    jsonb;
  v_suma_pagos     numeric;
  v_historial_id   bigint;
begin
  -- 0) Validaciones ----------------------------------------------------------
  if p_mesa_id is null or p_restaurante_id is null then
    raise exception 'Faltan parametros (mesa_id / restaurante_id)';
  end if;

  if jsonb_typeof(p_metodo_pago) is distinct from 'array' then
    raise exception 'metodo_pago invalido: se espera un array jsonb';
  end if;
  if jsonb_array_length(p_metodo_pago) = 0 then
    raise exception 'metodo_pago vacio';
  end if;

  if not exists (
    select 1 from mesas
    where id = p_mesa_id and restaurante_id = p_restaurante_id
  ) then
    raise exception 'Mesa % no encontrada para este restaurante', p_mesa_id;
  end if;

  -- El metodo "cortesia" ya no existe (ver supabase/descuento_duenos.sql).
  if exists (
    select 1 from jsonb_array_elements(p_metodo_pago) pg
    where lower(btrim(coalesce(pg->>'metodo', ''))) = 'cortesia'
  ) then
    raise exception 'El metodo "cortesia" ya no existe: las mesas de dueños se cobran con descuento. Recarga la app para actualizarla.';
  end if;

  -- Porcentajes que podrian aplicar, los dos leidos de su tabla.
  v_pct_duenos := coalesce((
    select mc.descuento_pct
    from mesas_cortesia mc
    where mc.mesa_id = p_mesa_id
      and mc.restaurante_id = p_restaurante_id
  ), 0);

  v_promo_pct := promo_pct(p_restaurante_id);

  v_solo_efectivo :=
    jsonb_array_length(p_metodo_pago) = 1
    and lower(btrim(coalesce(p_metodo_pago->0->>'metodo', ''))) = 'efectivo';

  -- a) Detalle + totales, agrupados por producto Y por sello de promo --------
  -- El group by de adentro tambien colapsa cualquier duplicado residual, por
  -- si el indice unico no estuviera.
  select
    coalesce(sum(x.cantidad * pr.precio), 0),
    coalesce(sum(x.cantidad * pr.precio) filter (where x.en_promo), 0),
    coalesce(
      jsonb_agg(
        jsonb_build_object(
          'nombre',   pr.nombre,
          'cantidad', x.cantidad,
          'precio',   pr.precio,
          'en_promo', x.en_promo
        )
        order by pr.nombre, x.en_promo
      ),
      '[]'::jsonb
    )
  into v_total_lista, v_base_promo, v_detalle
  from (
    select producto_id, en_promo, sum(cantidad)::int as cantidad
    from pedidos
    where mesa_id = p_mesa_id and restaurante_id = p_restaurante_id
    group by producto_id, en_promo
  ) x
  join productos pr on pr.id = x.producto_id;

  if v_detalle = '[]'::jsonb then
    raise exception 'La mesa % no tiene pedidos', p_mesa_id;
  end if;

  -- b) UN solo descuento, con prioridad -------------------------------------
  -- p_cliente_soporta_descuento gatea los TRES: declara que el cliente pudo
  -- leer el porcentaje que corresponde y ya lo mostro en pantalla. Si es false,
  -- se cobra el total de lista y nunca se cobra algo distinto de lo que vio el
  -- mozo.
  if p_cliente_soporta_descuento and v_pct_duenos > 0 then
    -- Mesa de dueños: gana siempre, con cualquier metodo de pago.
    v_tipo      := 'duenos';
    v_pct       := v_pct_duenos;
    v_descuento := round(v_total_lista * v_pct / 100);

  elsif p_cliente_soporta_descuento
    and v_base_promo > 0
    and v_promo_pct > 0
    and v_solo_efectivo
  then
    -- Promo horaria: el porcentaje va SOLO sobre el subtotal de las filas en
    -- promo. El resto de la cuenta queda a precio de lista y NO lleva el 10%.
    v_tipo      := 'promo';
    v_pct       := v_promo_pct;
    v_descuento := round(v_base_promo * v_pct / 100);

  elsif p_cliente_soporta_descuento and v_solo_efectivo then
    -- Sin ninguna fila en promo: el 10% por pago 100% en efectivo, como hasta
    -- hoy. Si el restaurante no esta en la lista, devuelve 0 y no hay descuento.
    v_pct := descuento_efectivo_pct(p_restaurante_id);
    if v_pct > 0 then
      v_tipo      := 'efectivo';
      v_descuento := round(v_total_lista * v_pct / 100);
    else
      v_pct := 0;
    end if;
  end if;

  v_total_cobrado := v_total_lista - v_descuento;

  -- c) metodo_pago que se GUARDA: tiene que sumar el total COBRADO -----------
  if jsonb_array_length(p_metodo_pago) = 1 then
    -- Un solo metodo: el servidor FIJA el monto, el informado se ignora.
    v_metodo_pago := jsonb_build_array(
      jsonb_build_object(
        'metodo', lower(btrim(coalesce(p_metodo_pago->0->>'metodo', ''))),
        'monto',  v_total_cobrado
      )
    );
  else
    -- Mixto: los montos informados DEBEN reconciliar con el total COBRADO.
    -- Un mixto nunca lleva promo ni 10%, asi que ahi cobrado == lista; la
    -- comparacion sigue siendo contra el cobrado porque en una mesa de dueños
    -- el mixto SI lleva descuento.
    select coalesce(sum(coalesce((pg->>'monto')::numeric, 0)), 0)
      into v_suma_pagos
      from jsonb_array_elements(p_metodo_pago) pg;

    if abs(v_suma_pagos - v_total_cobrado) > 0.01 then
      raise exception 'Los pagos (%) no suman el total a cobrar (%)',
        v_suma_pagos, v_total_cobrado;
    end if;

    v_metodo_pago := p_metodo_pago;
  end if;

  -- d) Registrar la venta ----------------------------------------------------
  -- cortesia = false siempre (ver supabase/descuento_duenos.sql).
  -- promo_base se guarda cuando hubo filas en promo, aunque el descuento no se
  -- haya aplicado: sirve para ver cuanto consumo elegible se pago sin promo.
  insert into historial (
    mesa_id, restaurante_id, total, total_lista, descuento,
    fecha, detalle, metodo_pago, cortesia,
    descuento_tipo, descuento_pct, promo_base
  )
  values (
    p_mesa_id, p_restaurante_id, v_total_cobrado, v_total_lista, v_descuento,
    v_fecha, v_detalle, v_metodo_pago, false,
    v_tipo, v_pct, nullif(v_base_promo, 0)
  )
  returning id into v_historial_id;

  -- e) Descontar stock -------------------------------------------------------
  -- Agrupado SOLO por producto_id: suma las filas con y sin promo y descuenta
  -- una vez por unidad. El sello de promo no tiene nada que ver con el stock.
  update productos p
  set stock = p.stock - x.cantidad
  from (
    select producto_id, sum(cantidad)::int as cantidad
    from pedidos
    where mesa_id = p_mesa_id and restaurante_id = p_restaurante_id
    group by producto_id
  ) x
  where p.id = x.producto_id
    and p.restaurante_id = p_restaurante_id;

  -- f) Borrar todos los pedidos de la mesa.
  delete from pedidos
  where mesa_id = p_mesa_id and restaurante_id = p_restaurante_id;

  -- g) Liberar la mesa.
  update mesas set estado = 'libre'
  where id = p_mesa_id and restaurante_id = p_restaurante_id;

  return jsonb_build_object(
    'historial_id',   v_historial_id,
    'total',          v_total_cobrado,
    'total_lista',    v_total_lista,
    'descuento',      v_descuento,
    'descuento_pct',  v_pct,
    'descuento_tipo', v_tipo,
    'promo_base',     v_base_promo,
    'fecha',          v_fecha
  );
end;
$$;

revoke all on function cerrar_cuenta(bigint, uuid, jsonb, boolean) from public;
grant execute on function cerrar_cuenta(bigint, uuid, jsonb, boolean) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (10) cuentas_para_imprimir: usa lo sellado, infiere lo viejo
-- ----------------------------------------------------------------------------
-- Cambios respecto de supabase/descuento_duenos.sql:
--   * Si la fila tiene descuento_tipo / descuento_pct (toda venta nueva), se
--     usan ESOS: ya no se deriva nada al imprimir, asi que cambiar la
--     configuracion de una mesa o de la promo no reetiqueta tickets viejos.
--   * Si estan en NULL (ventas anteriores a esta migracion) se infiere como
--     hasta ahora: dueños si la mesa esta en mesas_cortesia, efectivo si no.
create or replace function cuentas_para_imprimir(
  p_restaurante_id uuid
)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with cuentas as (
    select h.id, h.mesa_id, h.fecha, h.total, h.total_lista, h.descuento,
           h.detalle, h.metodo_pago, h.descuento_tipo, h.descuento_pct
    from historial h
    where h.restaurante_id = p_restaurante_id
      and exists (select 1 from restaurantes r where r.id = p_restaurante_id)
      -- Ventana fija de 24hs, NO parametrizable desde el cliente.
      and h.fecha >= ((extract(epoch from now()) * 1000)::bigint - 24 * 60 * 60 * 1000)
      -- Las cuentas sin cobro del periodo de cortesia no tienen ticket.
      and not coalesce(h.cortesia, false)
    order by h.fecha desc
    -- Limite fijo de filas, NO parametrizable desde el cliente.
    limit 20
  )
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id',          c.id,
        'mesa_id',     c.mesa_id,
        'mesa_numero', m.numero,
        -- Las mesas de dueños tienen nombre (Boschetti / Pablo); el resto no.
        'mesa_nombre', m.nombre,
        'fecha',       c.fecha,
        'total',       c.total,
        'total_lista', coalesce(c.total_lista, c.total),
        'descuento',   coalesce(c.descuento, 0),
        'descuento_pct', case
          when coalesce(c.descuento, 0) <= 0 then 0
          when c.descuento_pct is not null   then c.descuento_pct
          when mc.mesa_id is not null        then mc.descuento_pct
          else descuento_efectivo_pct(p_restaurante_id)
        end,
        'descuento_tipo', case
          when coalesce(c.descuento, 0) <= 0 then ''
          when c.descuento_tipo is not null  then c.descuento_tipo
          when mc.mesa_id is not null        then 'duenos'
          else 'efectivo'
        end,
        'detalle',     c.detalle,
        'metodo_pago', c.metodo_pago
      )
      order by c.fecha desc
    ),
    '[]'::jsonb
  )
  from cuentas c
  left join mesas m
    on m.id = c.mesa_id
    and m.restaurante_id = p_restaurante_id
  left join mesas_cortesia mc
    on mc.mesa_id = c.mesa_id
    and mc.restaurante_id = p_restaurante_id;
$$;

revoke all on function cuentas_para_imprimir(uuid) from public;
grant execute on function cuentas_para_imprimir(uuid) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (11) resumen_turno: bloque de promo
-- ----------------------------------------------------------------------------
-- Identica a la de supabase/descuento_duenos.sql mas la clave "promo", con la
-- base, el descuento y la cantidad de cuentas del turno que llevaron promo.
-- Informativa: esos montos ya estan contados en totalGeneral y en cantidadMesas.
create or replace function resumen_turno(
  p_restaurante_id uuid,
  p_desde bigint,
  p_hasta bigint
)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
with cuentas_turno as (
  select h.fecha, h.total, h.detalle, h.metodo_pago, h.mesa_id,
         coalesce(h.total_lista, h.total) as total_lista,
         coalesce(h.descuento, 0)         as descuento,
         h.descuento_tipo,
         coalesce(h.promo_base, 0)        as promo_base
  from historial h
  where h.restaurante_id = p_restaurante_id
    and h.fecha >= p_desde
    and h.fecha <  p_hasta
    -- Cuentas sin cobro del periodo de cortesia: no fueron ventas.
    and not coalesce(h.cortesia, false)
),
pagos as (
  select lower(pg->>'metodo')                 as metodo,
         coalesce((pg->>'monto')::numeric, 0)  as monto
  from cuentas_turno c
  cross join lateral jsonb_array_elements(c.metodo_pago) as pg
),
items as (
  select it->>'nombre'                           as nombre,
         coalesce((it->>'cantidad')::numeric, 0) as cantidad
  from cuentas_turno c
  cross join lateral jsonb_array_elements(c.detalle) as it
),
productos_agg as (
  select nombre, sum(cantidad) as cantidad
  from items
  where nombre is not null
  group by nombre
),
tot as (
  select coalesce(sum(total), 0) as total_general,
         count(*)                as cantidad_mesas
  from cuentas_turno
),
duenos as (
  select m.numero, m.nombre,
         count(*)           as cuentas,
         sum(c.total_lista) as total_lista,
         sum(c.descuento)   as descuento,
         sum(c.total)       as cobrado
  from cuentas_turno c
  join mesas_cortesia mc
    on mc.mesa_id = c.mesa_id
    and mc.restaurante_id = p_restaurante_id
  join mesas m
    on m.id = mc.mesa_id
    and m.restaurante_id = p_restaurante_id
  group by m.numero, m.nombre
),
promo as (
  select count(*)                  as cuentas,
         coalesce(sum(promo_base), 0) as base,
         coalesce(sum(descuento), 0)  as descuento
  from cuentas_turno
  where descuento_tipo = 'promo'
)
select jsonb_build_object(
  'cuentas', coalesce((
    select jsonb_agg(
             jsonb_build_object(
               'fecha',       c.fecha,
               'total',       c.total,
               'detalle',     c.detalle,
               'metodo_pago', c.metodo_pago
             )
             order by c.fecha desc
           )
    from cuentas_turno c
  ), '[]'::jsonb),

  'totales', jsonb_build_object(
    'efectivo',      coalesce((select sum(monto) from pagos where metodo = 'efectivo'), 0),
    'transferencia', coalesce((select sum(monto) from pagos where metodo = 'transferencia'), 0),
    'tarjeta',       coalesce((select sum(monto) from pagos where metodo = 'tarjeta'), 0)
  ),

  'totalGeneral', (select total_general from tot),

  'productos', coalesce(
    (select jsonb_object_agg(nombre, cantidad) from productos_agg),
    '{}'::jsonb
  ),

  'cantidadMesas', (select cantidad_mesas from tot),

  'ticketPromedio', case
    when (select cantidad_mesas from tot) > 0
      then round((select total_general from tot) / (select cantidad_mesas from tot))
      else 0
  end,

  'productoMasVendido', coalesce(
    (select nombre from productos_agg order by cantidad desc, nombre asc limit 1),
    '-'
  ),

  -- Consumo de dueños del turno, por mesa. INFORMATIVO.
  'duenos', coalesce((
    select jsonb_agg(
             jsonb_build_object(
               'mesa',        coalesce(d.nombre, 'Mesa ' || d.numero::text),
               'cuentas',     d.cuentas,
               'total_lista', d.total_lista,
               'descuento',   d.descuento,
               'cobrado',     d.cobrado
             )
             order by d.numero
           )
    from duenos d
  ), '[]'::jsonb),

  -- Promo horaria del turno. INFORMATIVO: ya esta contado arriba.
  'promo', jsonb_build_object(
    'cuentas',   (select cuentas   from promo),
    'base',      (select base      from promo),
    'descuento', (select descuento from promo)
  )
);
$$;

revoke all on function resumen_turno(uuid, bigint, bigint) from public;
grant execute on function resumen_turno(uuid, bigint, bigint) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (12) ventas_por_dia: descuento de promo por dia
-- ----------------------------------------------------------------------------
-- Identica a la de supabase/descuento_duenos.sql mas la clave descuento_promo,
-- para poder separar los tres tipos en vez de un unico "descuentos" que los
-- mezcla. "descuentos" sigue siendo el total de los tres.
create or replace function ventas_por_dia(
  p_restaurante_id uuid,
  p_desde          bigint,
  p_hasta          bigint,
  p_hora_corte     int  default 7,
  p_zona           text default 'America/Argentina/Buenos_Aires'
)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  -- 400 dias: cubre con holgura "el año pasado completo" sin dejar que una
  -- llamada barra la tabla entera.
  v_max_rango constant bigint := 400::bigint * 24 * 60 * 60 * 1000;
  v_resultado jsonb;
begin
  -- Validaciones -------------------------------------------------------------
  if p_restaurante_id is null then
    raise exception 'Falta el restaurante';
  end if;
  if p_desde is null or p_hasta is null then
    raise exception 'Faltan las fechas del rango';
  end if;
  if p_hasta <= p_desde then
    raise exception 'El rango esta al reves (desde % , hasta %)', p_desde, p_hasta;
  end if;
  if p_hasta - p_desde > v_max_rango then
    raise exception 'Rango demasiado grande: % dias (el maximo es 400)',
      round((p_hasta - p_desde) / (24 * 60 * 60 * 1000.0));
  end if;
  if p_hora_corte is null or p_hora_corte < 0 or p_hora_corte > 23 then
    raise exception 'Hora de corte invalida: % (tiene que estar entre 0 y 23)', p_hora_corte;
  end if;

  with cuentas as (
    select
      h.total,
      coalesce(h.descuento, 0) as descuento,   -- las cuentas viejas no tienen la columna
      h.descuento_tipo,
      h.metodo_pago,
      ((to_timestamp(h.fecha / 1000.0) at time zone p_zona)
        - make_interval(hours => p_hora_corte))::date as dia
    from historial h
    where h.restaurante_id = p_restaurante_id
      and h.fecha >= p_desde
      and h.fecha <  p_hasta
      -- Cuentas sin cobro del periodo de cortesia: no fueron ventas.
      and not coalesce(h.cortesia, false)
  ),
  -- Los montos de metodo_pago ya son NETOS: cerrar_cuenta los reescribe para
  -- que sumen el total cobrado.
  pagos as (
    select
      c.dia,
      lower(btrim(coalesce(pg->>'metodo', ''))) as metodo,
      coalesce((pg->>'monto')::numeric, 0)      as monto
    from cuentas c
    cross join lateral jsonb_array_elements(c.metodo_pago) as pg
  ),
  pagos_por_dia as (
    select
      dia,
      coalesce(sum(monto) filter (where metodo = 'efectivo'), 0)      as efectivo,
      coalesce(sum(monto) filter (where metodo = 'transferencia'), 0) as transferencia,
      coalesce(sum(monto) filter (where metodo = 'tarjeta'), 0)       as tarjeta,
      -- Cualquier metodo que no sea uno de los tres conocidos. Hoy no deberia
      -- haber ninguno, pero si aparece uno no se pierde del total por metodo.
      coalesce(sum(monto) filter (
        where metodo not in ('efectivo', 'transferencia', 'tarjeta')
      ), 0) as otros
    from pagos
    group by dia
  ),
  por_dia as (
    select
      dia,
      count(*)        as cuentas,
      sum(total)      as total,
      sum(descuento)  as descuentos,
      coalesce(sum(descuento) filter (where descuento_tipo = 'promo'), 0) as descuento_promo
    from cuentas
    group by dia
  )
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'fecha',           to_char(d.dia, 'YYYY-MM-DD'),
        'cuentas',         d.cuentas,
        'total',           d.total,
        'descuentos',      d.descuentos,
        'descuento_promo', d.descuento_promo,
        'efectivo',        coalesce(p.efectivo, 0),
        'transferencia',   coalesce(p.transferencia, 0),
        'tarjeta',         coalesce(p.tarjeta, 0),
        'otros',           coalesce(p.otros, 0)
      )
      order by d.dia desc   -- el dia mas reciente primero
    ),
    '[]'::jsonb
  )
  into v_resultado
  from por_dia d
  left join pagos_por_dia p on p.dia = d.dia;

  return v_resultado;
end;
$$;

revoke all on function ventas_por_dia(uuid, bigint, bigint, int, text) from public;
revoke all on function ventas_por_dia(uuid, bigint, bigint, int, text) from anon;
grant execute on function ventas_por_dia(uuid, bigint, bigint, int, text) to authenticated;

commit;


-- ============================================================================
-- QUIEN PUEDE EJECUTAR QUE (resumen de los grants de arriba)
-- ============================================================================
--   pedido_agregar        -> anon + authenticated   (el mozo carga productos)
--   pedido_quitar         -> anon + authenticated   (el mozo los saca)
--   promo_pct             -> anon + authenticated   (preview del modal de pago)
--   promo_aplica_en       -> authenticated          (solo el dueño / pruebas)
--   promo_aplica_ahora    -> authenticated          (solo el dueño / pruebas)
--   cerrar_cuenta         -> anon + authenticated   (sin cambios)
--   cuentas_para_imprimir -> anon + authenticated   (sin cambios)
--   resumen_turno         -> anon + authenticated   (sin cambios)
--   ventas_por_dia        -> authenticated          (sin cambios)
--   tabla promo_horaria   -> RLS de dueño, SIN grants para anon
--   tabla pedidos         -> sin cambios de permisos (ver el trigger opcional)


-- ============================================================================
-- COMPROBACIONES (correr aparte, despues del commit)
-- ============================================================================

-- 1) Columnas nuevas, con sus defaults.
--
-- select table_name, column_name, data_type, is_nullable, column_default
-- from information_schema.columns
-- where (table_name = 'pedidos'   and column_name = 'en_promo')
--    or (table_name = 'productos' and column_name = 'promo_elegible')
--    or (table_name = 'historial' and column_name in ('descuento_tipo','descuento_pct','promo_base'))
-- order by table_name, column_name;

-- 2) El indice unico existe.
--
-- select indexname, indexdef from pg_indexes
-- where tablename = 'pedidos' order by indexname;

-- 3) La promo esta APAGADA (la tabla tiene que estar vacia hasta el seed).
--
-- select count(*) as restaurantes_con_promo from promo_horaria;

-- 4) Ninguna fila de pedido quedo en promo (no hubo backfill).
--
-- select count(*) as filas_en_promo from pedidos where en_promo;

-- 5) Ningun producto quedo elegible todavia.
--
-- select count(*) as productos_elegibles from productos where promo_elegible;

-- 6) Permisos de las funciones nuevas. promo_pct tiene que tener anon;
--    promo_aplica_en y promo_aplica_ahora NO.
--
-- select routine_name, grantee, privilege_type
-- from information_schema.role_routine_grants
-- where routine_name in ('pedido_agregar','pedido_quitar','promo_pct',
--                        'promo_aplica_en','promo_aplica_ahora')
-- order by routine_name, grantee;

-- 7) Cada funcion quedo con UNA sola version (ningun create or replace cambio
--    firmas).
--
-- select p.proname, pg_get_function_identity_arguments(p.oid) as args
-- from pg_proc p join pg_namespace n on n.oid = p.pronamespace
-- where n.nspname = 'public'
--   and p.proname in ('cerrar_cuenta','cuentas_para_imprimir','resumen_turno',
--                     'ventas_por_dia','pedido_agregar','pedido_quitar',
--                     'promo_pct','promo_aplica_en','promo_aplica_ahora')
-- order by p.proname, args;
