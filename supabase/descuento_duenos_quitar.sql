-- ============================================================================
-- VOLVER ATRAS el descuento de dueños (restaura las cuatro funciones)
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
-- Va todo en UNA transaccion.
--
-- Restaura cerrar_cuenta, cuentas_para_imprimir, resumen_turno y ventas_por_dia
-- a las versiones de supabase/mesas_cortesia.sql (commit c48230f), o sea a la
-- etapa de "cortesia sin cobro": total cobrado 0, excluidas de ingresos y de
-- mesas cerradas, y solo las cierra el dueño autenticado. Las cuatro mantienen
-- su firma, asi que van con create or replace y sin drop.
--
-- !!! EL ROLLBACK DEL SQL VA JUNTO CON EL DEL CLIENTE !!!
--
-- Correr SOLO esto, dejando el cliente nuevo desplegado, deja la peor
-- combinacion posible: el cliente nuevo manda un metodo de pago normal en una
-- mesa de dueños, y este cerrar_cuenta viejo fuerza total 0 y exige dueño
-- autenticado. Resultado: el mozo recibe un error, y el dueño registraria $0
-- habiendo mostrado el 60% en pantalla.
--
-- Entonces, al volver atras:
--   1) git revert del commit del cliente (el del descuento de dueños) y
--      desplegar, o
--   2) correr esto Y desplegar el cliente anterior, en cualquier orden pero
--      lo mas junto posible.
--
-- NO BORRA DATOS NI ESTRUCTURA:
--   * La columna mesas_cortesia.descuento_pct queda. Las funciones viejas no la
--     miran, asi que no molesta, y si se vuelve a avanzar no hay que migrar de
--     nuevo.
--   * Las funciones nuevas (descuento_duenos_pct, consumo_duenos_por_mesa)
--     quedan. Las funciones viejas no las llaman y el cliente viejo tampoco.
--     Al final hay un bloque comentado para borrarlas si se quiere limpiar.
--   * Las mesas 101/102, sus filas de mesas_cortesia y todo el historial
--     quedan intactos.
--
-- QUE PASA CON LAS VENTAS QUE YA SE COBRARON CON EL 40%
--   Quedan como estan: total = 60% de lista, descuento cargado, cortesia =
--   false. Con las funciones viejas restauradas siguen contando como ingreso y
--   como mesa cerrada, que es lo correcto (esa plata entro de verdad). Lo unico
--   que cambia para adelante es que las cuentas NUEVAS de esas mesas vuelven a
--   registrarse sin cobro.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- (1) cerrar_cuenta  -  version de supabase/mesas_cortesia.sql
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
  v_es_cortesia   boolean;
begin
  -- 0) Validaciones ----------------------------------------------------------
  -- Identicas a la version anterior.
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

  -- 0.b) Es de cortesia? -----------------------------------------------------
  -- Lo decide la tabla, no el cliente. Si la mesa no esta en la lista, todo lo
  -- que sigue es exactamente el camino de siempre.
  v_es_cortesia := exists (
    select 1 from mesas_cortesia
    where mesa_id = p_mesa_id and restaurante_id = p_restaurante_id
  );

  -- Una cortesia la cierra SOLO el dueño autenticado. es_mi_restaurante usa
  -- auth.uid(), que sale de los claims de la request: sigue funcionando dentro
  -- de esta funcion SECURITY DEFINER (definer cambia el rol con el que se
  -- accede a las tablas, no el JWT del que llamo). Para el mozo (anon, sin
  -- sesion) auth.uid() es null y esto corta.
  if v_es_cortesia and not es_mi_restaurante(p_restaurante_id) then
    raise exception 'Solo el dueño autenticado puede registrar el consumo de la mesa %', p_mesa_id;
  end if;

  -- Y al reves: el metodo "cortesia" solo existe para las mesas de cortesia.
  -- Sin esto, un cliente podria cerrar una mesa normal con ese metodo y la
  -- venta quedaria sin sumar a ningun medio de pago conocido.
  if not v_es_cortesia and exists (
    select 1 from jsonb_array_elements(p_metodo_pago) pg
    where lower(btrim(coalesce(pg->>'metodo', ''))) = 'cortesia'
  ) then
    raise exception 'La mesa % no es de cortesia: metodo de pago invalido', p_mesa_id;
  end if;

  -- a) Detalle + total de LISTA, calculados server-side (pedidos join
  --    productos), agrupados por producto. Identico a la version anterior: el
  --    cliente no participa de este numero, ni en una cortesia.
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

  -- b) Cuanto se cobra -------------------------------------------------------
  if v_es_cortesia then
    -- Cortesia: no se cobra nada. El total de lista queda registrado (es el
    -- valor de lo consumido, lo que se muestra como "Consumo de dueños") y todo
    -- el monto va como descuento, asi  total = total_lista - descuento  sigue
    -- valiendo para cualquier lectura.
    -- v_pct queda en 0: no es un descuento porcentual, es una cortesia entera.
    -- La que identifica la fila es la columna  cortesia, no el porcentaje.
    v_pct           := 0;
    v_descuento     := v_total_lista;
    v_total_cobrado := 0;
    v_metodo_pago   := jsonb_build_array(
      jsonb_build_object('metodo', 'cortesia', 'monto', 0)
    );
  else
    -- Descuento por pago 100% efectivo: UN unico metodo y es efectivo. Si es
    -- mixto o es otro metodo, no hay descuento. Identico a la version anterior.
    v_pct := descuento_efectivo_pct(p_restaurante_id);

    if p_cliente_soporta_descuento
       and v_pct > 0
       and jsonb_array_length(p_metodo_pago) = 1
       and lower(btrim(coalesce(p_metodo_pago->0->>'metodo', ''))) = 'efectivo'
    then
      v_descuento := round(v_total_lista * v_pct / 100);
    end if;

    v_total_cobrado := v_total_lista - v_descuento;

    -- metodo_pago que se GUARDA: tiene que sumar el total cobrado.
    if jsonb_array_length(p_metodo_pago) = 1 then
      -- Un solo metodo: el servidor FIJA el monto, el informado se ignora.
      v_metodo_pago := jsonb_build_array(
        jsonb_build_object(
          'metodo', lower(btrim(coalesce(p_metodo_pago->0->>'metodo', ''))),
          'monto',  v_total_cobrado
        )
      );
    else
      -- Mixto: nunca hay descuento, pero los montos informados DEBEN
      -- reconciliar con el total de lista. Tolerancia de 1 centavo por el
      -- redondeo de los float del cliente.
      select coalesce(sum(coalesce((pg->>'monto')::numeric, 0)), 0)
        into v_suma_pagos
        from jsonb_array_elements(p_metodo_pago) pg;

      if abs(v_suma_pagos - v_total_lista) > 0.01 then
        raise exception 'Los pagos (%) no suman el total de la cuenta (%)',
          v_suma_pagos, v_total_lista;
      end if;

      v_metodo_pago := p_metodo_pago;
    end if;
  end if;

  -- c) Registrar la venta ----------------------------------------------------
  -- total = el COBRADO (0 en una cortesia): es el numero que Dashboard y
  -- resumen_turno cuentan como ingreso. La marca  cortesia  es lo que ademas
  -- la saca del conteo de cuentas y del ticket promedio.
  insert into historial (
    mesa_id, restaurante_id, total, total_lista, descuento,
    fecha, detalle, metodo_pago, cortesia
  )
  values (
    p_mesa_id, p_restaurante_id, v_total_cobrado, v_total_lista, v_descuento,
    v_fecha, v_detalle, v_metodo_pago, v_es_cortesia
  )
  returning id into v_historial_id;

  -- d) Descontar stock: IDENTICO, tambien en una cortesia. Lo que tomaron los
  --    dueños salio del deposito igual que una venta.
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

  -- e) Borrar todos los pedidos de la mesa.
  delete from pedidos
  where mesa_id = p_mesa_id and restaurante_id = p_restaurante_id;

  -- f) Liberar la mesa.
  update mesas set estado = 'libre'
  where id = p_mesa_id and restaurante_id = p_restaurante_id;

  -- cortesia se devuelve para que el cliente pueda avisar "consumo registrado"
  -- en vez de "cuenta cerrada", con el monto de lista del servidor.
  return jsonb_build_object(
    'historial_id',  v_historial_id,
    'total',         v_total_cobrado,
    'total_lista',   v_total_lista,
    'descuento',     v_descuento,
    'descuento_pct', v_pct,
    'cortesia',      v_es_cortesia,
    'fecha',         v_fecha
  );
end;
$$;

revoke all on function cerrar_cuenta(bigint, uuid, jsonb, boolean) from public;
grant execute on function cerrar_cuenta(bigint, uuid, jsonb, boolean) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (2) cuentas_para_imprimir  -  version de supabase/mesas_cortesia.sql
-- ----------------------------------------------------------------------------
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
      -- Las cortesias no se imprimen: no hay nada que cobrar.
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
-- (3) resumen_turno  -  version de supabase/mesas_cortesia.sql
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
with todas as (
  select h.fecha, h.total, h.detalle, h.metodo_pago, h.mesa_id,
         coalesce(h.total_lista, h.total)  as total_lista,
         coalesce(h.cortesia, false)       as cortesia
  from historial h
  where h.restaurante_id = p_restaurante_id
    and h.fecha >= p_desde
    and h.fecha <  p_hasta
),
cuentas_turno as (
  select * from todas where not cortesia
),
cortesias as (
  select * from todas where cortesia
),
pagos as (
  select lower(pg->>'metodo')                 as metodo,
         coalesce((pg->>'monto')::numeric, 0)  as monto
  from cuentas_turno c
  cross join lateral jsonb_array_elements(c.metodo_pago) as pg
),
items as (
  -- Sobre todas: las cortesias tambien consumieron producto.
  select it->>'nombre'                           as nombre,
         coalesce((it->>'cantidad')::numeric, 0) as cantidad
  from todas c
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
tot_cortesia as (
  select coalesce(sum(total_lista), 0) as total,
         count(*)                      as cantidad
  from cortesias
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

  -- Consumo de dueños: linea aparte, nunca mezclado con lo de arriba.
  'cortesias', jsonb_build_object(
    'total',    (select total    from tot_cortesia),
    'cantidad', (select cantidad from tot_cortesia),
    'cuentas',  coalesce((
      select jsonb_agg(
               jsonb_build_object(
                 'fecha',       k.fecha,
                 'total_lista', k.total_lista,
                 -- Nombre de la mesa para el listado de auditoria. Si la mesa
                 -- fue eliminada, el left join no trae fila y queda la etiqueta
                 -- generica (mismo criterio que mesa_numero null en
                 -- cuentas_para_imprimir).
                 'mesa',        coalesce(m.nombre, 'Mesa ' || m.numero::text, 'Mesa eliminada'),
                 'detalle',     k.detalle
               )
               order by k.fecha desc
             )
      from cortesias k
      left join mesas m
        on m.id = k.mesa_id
        and m.restaurante_id = p_restaurante_id
    ), '[]'::jsonb)
  )
);
$$;

revoke all on function resumen_turno(uuid, bigint, bigint) from public;
grant execute on function resumen_turno(uuid, bigint, bigint) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (4) ventas_por_dia  -  version de supabase/mesas_cortesia.sql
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
      coalesce(h.descuento, 0)         as descuento,   -- las cuentas viejas no tienen la columna
      coalesce(h.total_lista, h.total) as total_lista,
      coalesce(h.cortesia, false)      as cortesia,
      h.metodo_pago,
      ((to_timestamp(h.fecha / 1000.0) at time zone p_zona)
        - make_interval(hours => p_hora_corte))::date as dia
    from historial h
    where h.restaurante_id = p_restaurante_id
      and h.fecha >= p_desde
      and h.fecha <  p_hasta
  ),
  -- Lo cobrado: todo lo que cuenta como ingreso del dia.
  cobradas as (
    select * from cuentas where not cortesia
  ),
  -- El consumo de los dueños, que no es ingreso.
  cortesias as (
    select * from cuentas where cortesia
  ),
  -- Los montos de metodo_pago ya son NETOS: cerrar_cuenta los reescribe para
  -- que sumen el total cobrado (ver supabase/descuento_efectivo.sql).
  pagos as (
    select
      c.dia,
      lower(btrim(coalesce(pg->>'metodo', ''))) as metodo,
      coalesce((pg->>'monto')::numeric, 0)      as monto
    from cobradas c
    cross join lateral jsonb_array_elements(c.metodo_pago) as pg
  ),
  pagos_por_dia as (
    select
      dia,
      coalesce(sum(monto) filter (where metodo = 'efectivo'), 0)      as efectivo,
      coalesce(sum(monto) filter (where metodo = 'transferencia'), 0) as transferencia,
      coalesce(sum(monto) filter (where metodo = 'tarjeta'), 0)       as tarjeta,
      -- Cualquier metodo que no sea uno de los tres conocidos. Hoy no deberia
      -- haber ninguno ("cortesia" no llega aca: sale con cobradas).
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
    from cobradas
    group by dia
  ),
  cortesias_por_dia as (
    select
      dia,
      count(*)         as cuentas,
      sum(total_lista) as total
    from cortesias
    group by dia
  ),
  -- Un dia aparece si tuvo ventas cobradas O consumo de dueños.
  dias as (
    select dia from por_dia
    union
    select dia from cortesias_por_dia
  )
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'fecha',            to_char(d.dia, 'YYYY-MM-DD'),
        -- Todos con coalesce: en un dia de solo cortesias no hay fila en
        -- por_dia / pagos_por_dia y estas claves tienen que ser 0, no null.
        'cuentas',          coalesce(v.cuentas, 0),
        'total',            coalesce(v.total, 0),
        'descuentos',       coalesce(v.descuentos, 0),
        'efectivo',         coalesce(p.efectivo, 0),
        'transferencia',    coalesce(p.transferencia, 0),
        'tarjeta',          coalesce(p.tarjeta, 0),
        'otros',            coalesce(p.otros, 0),
        'cortesia_total',   coalesce(k.total, 0),
        'cortesia_cuentas', coalesce(k.cuentas, 0)
      )
      order by d.dia desc   -- el dia mas reciente primero
    ),
    '[]'::jsonb
  )
  into v_resultado
  from dias d
  left join por_dia           v on v.dia = d.dia
  left join cortesias_por_dia k on k.dia = d.dia
  left join pagos_por_dia     p on p.dia = d.dia;

  return v_resultado;
end;
$$;

revoke all on function ventas_por_dia(uuid, bigint, bigint, int, text) from public;
revoke all on function ventas_por_dia(uuid, bigint, bigint, int, text) from anon;
grant execute on function ventas_por_dia(uuid, bigint, bigint, int, text) to authenticated;

commit;


-- ============================================================================
-- OPCIONAL - borrar las funciones que quedaron sin uso
-- ============================================================================
-- No hace falta: el cliente viejo no las llama y las funciones viejas tampoco.
-- Solo si se quiere dejar la base limpia. No borra datos.
/*
begin;
drop function if exists descuento_duenos_pct(bigint, uuid);
drop function if exists consumo_duenos_por_mesa(uuid, bigint, bigint);
commit;
*/

-- La columna mesas_cortesia.descuento_pct se deja a proposito (no molesta a
-- nadie y evita migrar de nuevo si se vuelve a avanzar). Si de verdad se
-- quisiera sacar:
--
-- alter table mesas_cortesia drop column if exists descuento_pct;


-- ============================================================================
-- COMPROBACIONES del rollback (correr aparte)
-- ============================================================================

-- 1) cerrar_cuenta volvio a la version vieja: su cuerpo tiene que mencionar
--    es_mi_restaurante (el guard de dueño) y NO mencionar descuento_duenos.
--
-- select pg_get_functiondef(p.oid) like '%es_mi_restaurante%' as tiene_guard_dueno,
--        pg_get_functiondef(p.oid) like '%v_pct_duenos%'      as tiene_descuento_duenos
-- from pg_proc p join pg_namespace n on n.oid = p.pronamespace
-- where n.nspname = 'public' and p.proname = 'cerrar_cuenta';

-- 2) Las ventas que ya se cobraron con el 40% siguen ahi, con su cobro.
--
-- select count(*) as ventas_con_descuento_duenos,
--        coalesce(sum(total), 0) as cobrado
-- from historial h
-- join mesas_cortesia mc on mc.mesa_id = h.mesa_id
-- where not coalesce(h.cortesia, false);
