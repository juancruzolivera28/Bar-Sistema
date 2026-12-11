-- ============================================================================
-- VOLVER ATRAS la promo horaria (apaga la promo y restaura las funciones)
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
-- Va todo en UNA transaccion.
--
-- Hace tres cosas:
--   1) APAGA la promo: promo_horaria.activa = false en todas las filas. Con eso
--      promo_pct devuelve 0 y promo_aplica_en devuelve false, asi que deja de
--      sellar filas nuevas y deja de descontar al cerrar.
--   2) Saca el candado de pedidos.en_promo (el trigger de
--      supabase/promo_horaria_candado.sql), que sin promo no tiene sentido y
--      podria estorbar al cliente viejo.
--   3) Restaura cerrar_cuenta, cuentas_para_imprimir, resumen_turno y
--      ventas_por_dia a las versiones de supabase/descuento_duenos.sql, que no
--      saben nada de promo. Las cuatro mantienen su firma, asi que van con
--      create or replace y sin drop.
--
-- POR QUE APAGA EN VEZ DE BORRAR LA CONFIGURACION
-- Apagarla es lo que hace que el rollback sea seguro aunque el cliente nuevo
-- siga desplegado: con activa = false, promo_pct devuelve 0, el modal de pago
-- no muestra ningun descuento de promo y el servidor tampoco lo aplica. Si en
-- cambio solo se restauraran las funciones, el cliente nuevo seguiria leyendo
-- promo_pct = 25 y mostraria un 25% que el cerrar_cuenta viejo no cobra: el
-- mozo cobraria de menos. Nada se pierde: volver a prenderla es un update, o
-- correr el seed de nuevo.
--
-- NO BORRA DATOS NI ESTRUCTURA:
--   * pedidos.en_promo queda, con sus valores. Las funciones viejas la ignoran.
--   * El indice unico (mesa_id, producto_id, en_promo) queda: sigue protegiendo
--     contra las filas duplicadas y el cliente viejo no choca con el (relee
--     antes de escribir y solo inserta cuando no encontro fila).
--   * productos.promo_elegible, promo_horaria (con sus filas), y las columnas
--     historial.descuento_tipo / descuento_pct / promo_base quedan.
--   * pedido_agregar, pedido_quitar, promo_pct, promo_aplica_en y
--     promo_aplica_ahora quedan. Al final hay un bloque comentado para
--     borrarlas si se quiere limpiar.
--   * Ninguna venta ni ningun pedido se toca.
--
-- !!! EL ROLLBACK DEL SQL VA JUNTO CON EL DEL CLIENTE !!!
-- El cliente nuevo llama a pedido_agregar y pedido_quitar, que esto NO borra, y
-- por eso sigue funcionando despues del rollback. Pero el pedido deja de
-- separarse en renglones con y sin promo de forma visible y el desglose del
-- modal desaparece. Lo ordenado es: git revert del commit del cliente y
-- desplegar, junto con esto.
--
-- QUE PASA CON LAS VENTAS QUE YA SE COBRARON CON PROMO
-- Quedan como estan: total cobrado con el 25% aplicado, y descuento_tipo =
-- 'promo' sellado en la fila. Siguen contando como ingreso por el monto
-- cobrado, que es lo correcto (esa plata entro asi). Lo unico que cambia es que
-- las cuentas NUEVAS ya no llevan promo, y que el ticket de una venta con promo
-- reimpresa va a decir "Descuento efectivo" en vez de "Promo": la
-- cuentas_para_imprimir vieja no conoce el tipo 'promo' y cae en su inferencia.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- (1) Apagar la promo y sacar el candado
-- ----------------------------------------------------------------------------
-- Idempotente y sin borrar la configuracion: el porcentaje y las horas quedan
-- guardados para poder volver a prenderla con un update.
update promo_horaria set activa = false where activa;

-- El candado solo tiene sentido con la promo prendida. La FUNCION se deja (no
-- molesta y el candado se puede volver a poner corriendo
-- supabase/promo_horaria_candado.sql).
drop trigger if exists trg_pedidos_promo_solo_rpc on pedidos;


-- ----------------------------------------------------------------------------
-- (2) cerrar_cuenta  -  version de supabase/descuento_duenos.sql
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
  v_pct           int := 0;
  v_pct_duenos    int;
  v_descuento     numeric := 0;
  v_total_cobrado numeric;
  v_metodo_pago   jsonb;
  v_suma_pagos    numeric;
  v_historial_id  bigint;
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

  -- 0.b) El metodo "cortesia" ya no existe -----------------------------------
  -- Lo manda un celular con el bundle viejo en cache (el modal de cortesia,
  -- que informaba "sin cobro" y monto 0). Si lo aceptaramos aplicandole el
  -- 40%, ese celular mostraria $0 en pantalla y la base registraria el 60%:
  -- el mozo no cobraria nada. Mejor un error claro que pida actualizar.
  if exists (
    select 1 from jsonb_array_elements(p_metodo_pago) pg
    where lower(btrim(coalesce(pg->>'metodo', ''))) = 'cortesia'
  ) then
    raise exception 'El metodo "cortesia" ya no existe: las mesas de dueños se cobran con descuento. Recarga la app para actualizarla.';
  end if;

  -- 0.c) Porcentaje de dueños de ESTA mesa -----------------------------------
  -- Lo decide la tabla, no el cliente. 0 = mesa normal, y entonces todo lo que
  -- sigue es exactamente el camino de siempre.
  v_pct_duenos := coalesce((
    select mc.descuento_pct
    from mesas_cortesia mc
    where mc.mesa_id = p_mesa_id
      and mc.restaurante_id = p_restaurante_id
  ), 0);

  -- a) Detalle + total de LISTA, calculados server-side (pedidos join
  --    productos), agrupados por producto. Identico: el cliente no participa
  --    de este numero.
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
  -- UN solo descuento, con prioridad: el de dueños NO se acumula con el de
  -- efectivo. En una mesa de dueños manda el de dueños y se termina ahi,
  -- incluso si el pago es 100% en efectivo.
  --
  -- p_cliente_soporta_descuento gatea los DOS: declara que el cliente sabe
  -- mostrar descuentos. Si el cliente no pudo leer el porcentaje (sin
  -- conexion), manda false, no mostro ningun descuento en pantalla, y aca se
  -- cobra el total de lista. Nunca se cobra algo distinto de lo que vio el
  -- mozo. Es el mismo criterio con el que se introdujo el flag (ver
  -- supabase/descuento_efectivo.sql).
  if p_cliente_soporta_descuento and v_pct_duenos > 0 then
    -- Mesa de dueños: con cualquier metodo de pago, mixto incluido.
    v_pct := v_pct_duenos;
  elsif p_cliente_soporta_descuento
     and jsonb_array_length(p_metodo_pago) = 1
     and lower(btrim(coalesce(p_metodo_pago->0->>'metodo', ''))) = 'efectivo'
  then
    -- Mesa normal pagada 100% en efectivo: el 10% de siempre. Si el
    -- restaurante no esta en la lista, descuento_efectivo_pct devuelve 0 y no
    -- hay descuento.
    v_pct := descuento_efectivo_pct(p_restaurante_id);
  end if;

  -- v_total_lista es numeric, asi que  * v_pct / 100  NO trunca. round() de
  -- Postgres redondea .5 alejandose de cero, igual que Math.round() de JS para
  -- valores positivos (un total siempre lo es): el preview del modal y este
  -- calculo dan el MISMO numero. Misma cuenta para los dos descuentos.
  if v_pct > 0 then
    v_descuento := round(v_total_lista * v_pct / 100);
  end if;

  v_total_cobrado := v_total_lista - v_descuento;

  -- c) metodo_pago que se GUARDA: tiene que sumar el total COBRADO -----------
  if jsonb_array_length(p_metodo_pago) = 1 then
    -- Un solo metodo: el servidor FIJA el monto. El que informo el cliente se
    -- ignora por completo, asi que es imposible que monto y total queden
    -- desincronizados. El metodo se normaliza con lower(btrim()).
    v_metodo_pago := jsonb_build_array(
      jsonb_build_object(
        'metodo', lower(btrim(coalesce(p_metodo_pago->0->>'metodo', ''))),
        'monto',  v_total_cobrado
      )
    );
  else
    -- Mixto: los montos informados DEBEN reconciliar con el total COBRADO.
    -- Antes se comparaba contra el total de LISTA, que alcanzaba porque el
    -- unico descuento posible exigia un unico metodo (y entonces cobrado ==
    -- lista). Con el descuento de dueños el mixto SI puede llevar descuento,
    -- asi que la referencia correcta es el cobrado. En una mesa normal los dos
    -- numeros son el mismo y esto se comporta igual que antes.
    -- Tolerancia de 1 centavo por el redondeo de los float del cliente
    -- (ModalPago ya exige falta === 0).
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
  -- cortesia = false SIEMPRE: ninguna venta nueva se marca. La marca queda
  -- congelada identificando a las cuentas sin cobro del periodo anterior (ver
  -- el encabezado del archivo).
  insert into historial (
    mesa_id, restaurante_id, total, total_lista, descuento,
    fecha, detalle, metodo_pago, cortesia
  )
  values (
    p_mesa_id, p_restaurante_id, v_total_cobrado, v_total_lista, v_descuento,
    v_fecha, v_detalle, v_metodo_pago, false
  )
  returning id into v_historial_id;

  -- e) Descontar stock de forma atomica: stock = stock - cantidad, sobre el
  --    valor real de la fila. El descuento de plata no afecta las unidades.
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

  -- El cliente usa estos valores para el toast ("total cobrado $X, descuento
  -- $Y"): asi el mozo ve el numero REAL del servidor, no el del preview.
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
-- (3) cuentas_para_imprimir  -  version de supabase/descuento_duenos.sql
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
      -- Las cuentas sin cobro del periodo anterior no tienen ticket.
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
        -- El porcentaje sale de la misma fuente que el calculo real, no de una
        -- constante repetida: de mesas_cortesia si la mesa es de dueños, de
        -- descuento_efectivo_pct si no. Solo se manda cuando hubo descuento.
        'descuento_pct', case
          when coalesce(c.descuento, 0) <= 0 then 0
          when mc.mesa_id is not null       then mc.descuento_pct
          else descuento_efectivo_pct(p_restaurante_id)
        end,
        'descuento_tipo', case
          when coalesce(c.descuento, 0) <= 0 then ''
          when mc.mesa_id is not null       then 'duenos'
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
-- (4) resumen_turno  -  version de supabase/descuento_duenos.sql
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
  select h.fecha, h.total, h.detalle, h.metodo_pago, h.mesa_id,
         coalesce(h.total_lista, h.total) as total_lista,
         coalesce(h.descuento, 0)         as descuento
  from historial h
  where h.restaurante_id = p_restaurante_id
    and h.fecha >= p_desde
    and h.fecha <  p_hasta
    -- Cuentas sin cobro del periodo anterior: no fueron ventas, no cuentan
    -- como mesas cerradas de $0 ni bajan el ticket promedio.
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

  -- Consumo de dueños del turno, por mesa. INFORMATIVO: ya esta contado en
  -- totalGeneral y en cantidadMesas.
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
  ), '[]'::jsonb)
);
$$;

revoke all on function resumen_turno(uuid, bigint, bigint) from public;
grant execute on function resumen_turno(uuid, bigint, bigint) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (5) ventas_por_dia  -  version de supabase/descuento_duenos.sql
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
      -- Cuentas sin cobro del periodo anterior: no fueron ventas.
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
-- OPCIONAL - borrar lo que quedo sin uso
-- ============================================================================
-- No hace falta: las funciones viejas no llaman a nada de esto y, con la promo
-- apagada, pedido_agregar sella siempre en_promo = false. Solo si se quiere
-- dejar la base limpia. No borra datos.
--
-- OJO con el indice unico: sacarlo devuelve la puerta abierta al bug de las
-- filas duplicadas ("2 se vuelve 4"). Si el cliente que queda desplegado es el
-- de antes de la promo, ese cliente ya se protegia con su cola y su relectura,
-- asi que se puede; pero no hay ninguna razon para hacerlo.
/*
begin;
drop function if exists pedido_agregar(bigint, bigint, uuid);
drop function if exists pedido_quitar(bigint, uuid);
drop function if exists promo_pct(uuid);
drop function if exists promo_aplica_ahora(uuid, bigint);
drop function if exists promo_aplica_en(uuid, bigint, timestamptz);
-- drop index if exists idx_pedidos_mesa_producto_promo;   <-- ver el aviso
commit;
*/

-- Las columnas y la tabla se dejan a proposito (no molestan a nadie y evitan
-- migrar de nuevo si se vuelve a avanzar). Si de verdad se quisieran sacar:
--
-- alter table pedidos   drop column if exists en_promo;        -- borra el sello
-- alter table productos drop column if exists promo_elegible;  -- borra la lista
-- drop table if exists promo_horaria;                          -- borra la config
-- alter table historial drop column if exists descuento_tipo;  -- BORRA AUDITORIA
-- alter table historial drop column if exists descuento_pct;   -- BORRA AUDITORIA
-- alter table historial drop column if exists promo_base;      -- BORRA AUDITORIA


-- ============================================================================
-- COMPROBACIONES del rollback (correr aparte)
-- ============================================================================

-- 1) La promo esta apagada: promo_pct tiene que dar 0.
--
-- select ph.restaurante_id, r.nombre, ph.activa, ph.descuento_pct,
--        promo_pct(ph.restaurante_id) as pct_efectivo
-- from promo_horaria ph join restaurantes r on r.id = ph.restaurante_id;

-- 2) cerrar_cuenta volvio a la version vieja: su cuerpo NO tiene que mencionar
--    promo.
--
-- select pg_get_functiondef(p.oid) like '%promo%' as menciona_promo
-- from pg_proc p join pg_namespace n on n.oid = p.pronamespace
-- where n.nspname = 'public' and p.proname = 'cerrar_cuenta';

-- 3) Las ventas que ya se cobraron con promo siguen ahi, con su cobro y su
--    marca.
--
-- select count(*) as ventas_con_promo,
--        coalesce(sum(total), 0)      as cobrado,
--        coalesce(sum(descuento), 0)  as descontado,
--        coalesce(sum(promo_base), 0) as base
-- from historial where descuento_tipo = 'promo';

-- 4) El indice unico sigue puesto (la proteccion contra filas duplicadas).
--
-- select indexname from pg_indexes
-- where tablename = 'pedidos' and indexname = 'idx_pedidos_mesa_producto_promo';

-- 5) El candado ya no esta (no tiene que devolver ninguna fila).
--
-- select t.tgname from pg_trigger t join pg_class c on c.oid = t.tgrelid
-- where not t.tgisinternal and c.relname = 'pedidos';
