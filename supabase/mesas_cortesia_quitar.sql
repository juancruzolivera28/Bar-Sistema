-- ============================================================================
-- VOLVER ATRAS las mesas de cortesia (restaura las cuatro funciones)
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
-- Va todo en UNA transaccion.
--
-- Restaura cerrar_cuenta, cuentas_para_imprimir, resumen_turno y ventas_por_dia
-- a las versiones que estaban vigentes ANTES de supabase/mesas_cortesia.sql,
-- copiadas tal cual de:
--   cerrar_cuenta          -> supabase/descuento_efectivo.sql
--   cuentas_para_imprimir  -> supabase/descuento_efectivo.sql
--   resumen_turno          -> supabase/cerrar_historial_publico.sql
--   ventas_por_dia         -> supabase/ventas_por_dia.sql
-- Las cuatro mantienen su firma, asi que van con create or replace y sin drop.
--
-- NO BORRA DATOS:
--   * La tabla mesas_cortesia queda, con sus filas.
--   * La columna historial.cortesia queda, con sus valores.
--   * Las mesas 101 y 102 quedan.
--   * Las ventas de cortesia ya registradas quedan. Con las funciones viejas
--     vuelven a leerse como ventas comunes de total 0: NO inflan los ingresos
--     ni el total del mes (su total cobrado es 0), pero SI vuelven a contar
--     como "mesas cerradas", bajan el ticket promedio, suman su monto a la
--     columna de descuentos y vuelven a aparecer en el listado de cuentas y en
--     el puesto de impresion.
--
-- !!! IMPORTANTE - HACER ESTO ANTES O JUNTO CON EL ROLLBACK !!!
-- Con las funciones viejas, cerrar_cuenta YA NO SABE que una mesa es de
-- cortesia: cerrar Boschetti o Pablo registraria una VENTA REAL al precio de
-- lista, cobrada. Entonces, al volver atras hay que hacer una de las dos:
--   a) desplegar el cliente anterior (sin POSICIONES_CORTESIA), con lo cual las
--      mesas 101/102 vuelven a verse como mesas extra abajo del plano, o
--   b) borrar las dos mesas, con el bloque comentado del final de este archivo.
-- La opcion (b) es la segura si el rollback es porque algo salio mal.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- (1) cerrar_cuenta  -  version de supabase/descuento_efectivo.sql
-- ----------------------------------------------------------------------------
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
  v_fecha         bigint := (extract(epoch from now()) * 1000)::bigint;
  v_total_lista   numeric;
  v_detalle       jsonb;
  v_pct           int;
  v_descuento     numeric := 0;
  v_total_cobrado numeric;
  v_metodo_pago   jsonb;
  v_suma_pagos    numeric;
  v_historial_id  bigint;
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

  -- a) Detalle + total de LISTA, calculados server-side.
  select
    coalesce(sum(x.cantidad * pr.precio), 0),
    coalesce(
      jsonb_agg(
        jsonb_build_object(
          'nombre',   pr.nombre,
          'cantidad', x.cantidad,
          'precio',   pr.precio
        )
        order by pr.nombre
      ),
      '[]'::jsonb
    )
  into v_total_lista, v_detalle
  from (
    select producto_id, sum(cantidad)::int as cantidad
    from pedidos
    where mesa_id = p_mesa_id and restaurante_id = p_restaurante_id
    group by producto_id
  ) x
  join productos pr on pr.id = x.producto_id;

  if v_detalle = '[]'::jsonb then
    raise exception 'La mesa % no tiene pedidos', p_mesa_id;
  end if;

  -- b) Descuento -------------------------------------------------------------
  v_pct := descuento_efectivo_pct(p_restaurante_id);

  if p_cliente_soporta_descuento
     and v_pct > 0
     and jsonb_array_length(p_metodo_pago) = 1
     and lower(btrim(coalesce(p_metodo_pago->0->>'metodo', ''))) = 'efectivo'
  then
    v_descuento := round(v_total_lista * v_pct / 100);
  end if;

  v_total_cobrado := v_total_lista - v_descuento;

  -- c) metodo_pago que se GUARDA: tiene que sumar el total cobrado -----------
  if jsonb_array_length(p_metodo_pago) = 1 then
    v_metodo_pago := jsonb_build_array(
      jsonb_build_object(
        'metodo', lower(btrim(coalesce(p_metodo_pago->0->>'metodo', ''))),
        'monto',  v_total_cobrado
      )
    );
  else
    select coalesce(sum(coalesce((pg->>'monto')::numeric, 0)), 0)
      into v_suma_pagos
      from jsonb_array_elements(p_metodo_pago) pg;

    if abs(v_suma_pagos - v_total_lista) > 0.01 then
      raise exception 'Los pagos (%) no suman el total de la cuenta (%)',
        v_suma_pagos, v_total_lista;
    end if;

    v_metodo_pago := p_metodo_pago;
  end if;

  -- d) Registrar la venta ----------------------------------------------------
  insert into historial (
    mesa_id, restaurante_id, total, total_lista, descuento,
    fecha, detalle, metodo_pago
  )
  values (
    p_mesa_id, p_restaurante_id, v_total_cobrado, v_total_lista, v_descuento,
    v_fecha, v_detalle, v_metodo_pago
  )
  returning id into v_historial_id;

  -- e) Descontar stock de forma atomica.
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
    'historial_id',  v_historial_id,
    'total',         v_total_cobrado,
    'total_lista',   v_total_lista,
    'descuento',     v_descuento,
    'descuento_pct', v_pct,
    'fecha',         v_fecha
  );
end;
$$;

revoke all on function cerrar_cuenta(bigint, uuid, jsonb, boolean) from public;
grant execute on function cerrar_cuenta(bigint, uuid, jsonb, boolean) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (2) cuentas_para_imprimir  -  version de supabase/descuento_efectivo.sql
-- ----------------------------------------------------------------------------
-- OJO: la version de supabase/cuentas_para_imprimir.sql es ANTERIOR a esta y no
-- devuelve total_lista / descuento / descuento_pct: no usar esa, porque los
-- tickets perderian el desglose del descuento por pago en efectivo.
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
           h.detalle, h.metodo_pago
    from historial h
    where h.restaurante_id = p_restaurante_id
      and exists (select 1 from restaurantes r where r.id = p_restaurante_id)
      -- Ventana fija de 24hs, NO parametrizable desde el cliente.
      and h.fecha >= ((extract(epoch from now()) * 1000)::bigint - 24 * 60 * 60 * 1000)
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
        'fecha',       c.fecha,
        'total',       c.total,
        'total_lista', coalesce(c.total_lista, c.total),
        'descuento',   coalesce(c.descuento, 0),
        'descuento_pct', case
          when coalesce(c.descuento, 0) > 0
            then descuento_efectivo_pct(p_restaurante_id)
          else 0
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
    and m.restaurante_id = p_restaurante_id;
$$;

revoke all on function cuentas_para_imprimir(uuid) from public;
grant execute on function cuentas_para_imprimir(uuid) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (3) resumen_turno  -  version de supabase/cerrar_historial_publico.sql
-- ----------------------------------------------------------------------------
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
  select h.fecha, h.total, h.detalle, h.metodo_pago
  from historial h
  where h.restaurante_id = p_restaurante_id
    and h.fecha >= p_desde
    and h.fecha <  p_hasta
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
  )
);
$$;

revoke all on function resumen_turno(uuid, bigint, bigint) from public;
grant execute on function resumen_turno(uuid, bigint, bigint) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (4) ventas_por_dia  -  version de supabase/ventas_por_dia.sql
-- ----------------------------------------------------------------------------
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
      h.metodo_pago,
      ((to_timestamp(h.fecha / 1000.0) at time zone p_zona)
        - make_interval(hours => p_hora_corte))::date as dia
    from historial h
    where h.restaurante_id = p_restaurante_id
      and h.fecha >= p_desde
      and h.fecha <  p_hasta
  ),
  -- Los montos de metodo_pago ya son NETOS: cerrar_cuenta los reescribe para
  -- que sumen el total cobrado (ver supabase/descuento_efectivo.sql).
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
      sum(descuento)  as descuentos
    from cuentas
    group by dia
  )
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'fecha',         to_char(d.dia, 'YYYY-MM-DD'),
        'cuentas',       d.cuentas,
        'total',         d.total,
        'descuentos',    d.descuentos,
        'efectivo',      coalesce(p.efectivo, 0),
        'transferencia', coalesce(p.transferencia, 0),
        'tarjeta',       coalesce(p.tarjeta, 0),
        'otros',         coalesce(p.otros, 0)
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
-- OPCIONAL - sacar las mesas de cortesia (ver el aviso del encabezado)
-- ============================================================================
-- Correr ESTO si el rollback no viene acompañado de desplegar el cliente
-- anterior. Sin esto, con las funciones viejas restauradas, cerrar Boschetti o
-- Pablo registra una VENTA REAL al precio de lista.
--
-- Borra solo esas dos mesas y su marca. NO toca la tabla mesas_cortesia, ni la
-- columna historial.cortesia, ni las ventas ya registradas (historial.mesa_id
-- no tiene foreign key, asi que el historial de cortesias sobrevive).
-- Si alguna de las dos tiene consumo cargado sin cerrar, el delete de mesas se
-- lleva sus pedidos por el on delete cascade.
/*
begin;

delete from mesas_cortesia
where mesa_id in (
  select id from mesas
  where restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
    and numero in (101, 102)
);

delete from mesas
where restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
  and numero in (101, 102);

commit;
*/

-- ============================================================================
-- COMPROBACIONES del rollback (correr aparte)
-- ============================================================================

-- 1) Las cuatro funciones volvieron: cerrar_cuenta ya NO tiene la rama de
--    cortesia (no tiene que aparecer "mesas_cortesia" en su cuerpo).
--
-- select p.proname,
--        pg_get_functiondef(p.oid) like '%mesas_cortesia%' as menciona_cortesia
-- from pg_proc p join pg_namespace n on n.oid = p.pronamespace
-- where n.nspname = 'public'
--   and p.proname in ('cerrar_cuenta','cuentas_para_imprimir','resumen_turno','ventas_por_dia')
-- order by p.proname;

-- 2) Las ventas de cortesia siguen guardadas (no se borro nada).
--
-- select count(*) as ventas_de_cortesia
-- from historial where coalesce(cortesia, false);
