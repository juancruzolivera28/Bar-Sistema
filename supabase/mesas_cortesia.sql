-- ============================================================================
-- Mesas de cortesia (consumo de los dueños)
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
-- Va todo en UNA transaccion (begin/commit al final): si algo falla, no queda
-- nada a medias.
--
-- ESTE ARCHIVO NO CREA NINGUNA MESA. Solo agrega la tabla, la columna de marca
-- y las versiones nuevas de las cuatro funciones. Correrlo NO cambia nada de lo
-- que se ve hoy en la app: sin filas en mesas_cortesia, cerrar_cuenta se
-- comporta exactamente igual que antes para todas las mesas.
--
-- ORDEN DE DESPLIEGUE
--   1) este archivo
--   2) supabase/mesas_cortesia_verificacion.sql  (contra el restaurante de PRUEBA)
--   3) desplegar el cliente
--   4) supabase/mesas_cortesia_seed.sql          (crea las mesas 101 y 102)
-- El seed va AL FINAL a proposito: si las mesas 101/102 existieran antes de que
-- el bundle nuevo este desplegado, el plano de Rabbit no las reconoceria como
-- mesas de cortesia y las dibujaria como "mesas extra" abajo del plano, para
-- TODOS (mozo incluido) y encima borrables con long-press.
--
-- Para volver atras: supabase/mesas_cortesia_quitar.sql
--
-- QUE HACE
--   * Tabla mesas_cortesia: la lista de que mesas son de cortesia. Es la UNICA
--     fuente de verdad del lado del servidor; el cliente no la lee nunca.
--   * historial suma la columna nullable  cortesia  (true = consumo de dueños).
--     Las filas viejas quedan INTACTAS (cortesia en NULL = venta normal); las
--     lecturas las resuelven con coalesce(h.cortesia, false).
--   * cerrar_cuenta: si la mesa es de cortesia, exige dueño autenticado y
--     fuerza total cobrado 0, descuento = total de lista y metodo "cortesia".
--     Igual descuenta stock y borra los pedidos: el consumo es real.
--   * cuentas_para_imprimir, resumen_turno y ventas_por_dia excluyen las
--     cortesias de ingresos, metodos de pago, ticket promedio y mesas cerradas,
--     y las devuelven aparte como "consumo de dueños".
--
-- QUE NO TOCA
--   * Vuelos Bar ni ningun otro restaurante: sin filas en mesas_cortesia, todo
--     se comporta igual que hoy. La funcionalidad se enciende mesa por mesa.
--   * El descuento por pago en efectivo: la rama de cortesia es un camino
--     aparte, el calculo de descuento_efectivo_pct queda igual.
--   * Los productos vendidos: una cortesia SI cuenta en "Productos vendidos" y
--     en "Mas vendido" del Resumen, porque esas unidades salieron del deposito
--     (es lo mismo que ya hace el descuento de stock).
--   * RLS y permisos de las tablas existentes: nada. Lo unico nuevo son los
--     permisos de mesas_cortesia (que no abre ninguna tabla existente) y los
--     grants de las cuatro funciones, que son los MISMOS que ya tenian.
--
-- VERSION BASE DE CADA FUNCION (la vigente es la ULTIMA que la define, no la
-- del archivo que lleva su nombre):
--   cerrar_cuenta          -> supabase/descuento_efectivo.sql
--   cuentas_para_imprimir  -> supabase/descuento_efectivo.sql
--   resumen_turno          -> supabase/cerrar_historial_publico.sql
--   ventas_por_dia         -> supabase/ventas_por_dia.sql
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- (1) Tabla mesas_cortesia
-- ----------------------------------------------------------------------------
-- mesa_id es la PRIMARY KEY: una mesa no puede estar dos veces en la lista, asi
-- que el "es de cortesia" nunca es ambiguo. El on delete cascade la saca sola
-- si se elimina la mesa (o el restaurante).
--
-- restaurante_id esta repetido aca (se podria deducir de mesas) porque todas
-- las consultas del sistema van scopeadas por restaurante_id y asi el filtro
-- es directo, igual que en el resto de las tablas. El alta del seed lo copia de
-- la propia fila de mesas, asi que las dos columnas no pueden quedar en
-- desacuerdo.
create table if not exists mesas_cortesia (
  mesa_id        bigint primary key references mesas(id) on delete cascade,
  restaurante_id uuid not null references restaurantes(id) on delete cascade
);

create index if not exists idx_mesas_cortesia_restaurante
  on mesas_cortesia(restaurante_id);

comment on table mesas_cortesia is
  'Mesas cuyo consumo es cortesia para los dueños: cierran con total cobrado 0 y no cuentan como ingreso. Fuente de verdad de cerrar_cuenta.';

alter table mesas_cortesia enable row level security;

-- Solo el dueño autenticado, y solo su restaurante. Mismo patron que las
-- policies "dueño: ..." de schema.sql.
drop policy if exists "dueño: mesas_cortesia" on mesas_cortesia;
create policy "dueño: mesas_cortesia" on mesas_cortesia for all to authenticated
  using (es_mi_restaurante(restaurante_id))
  with check (es_mi_restaurante(restaurante_id));

-- NADA para anon, ni policy ni grants: el mozo no tiene por que saber cuales
-- son las mesas de los dueños. Esto NO le rompe la pantalla de mesas porque el
-- cliente nunca consulta esta tabla: el plano reconoce las cortesias por el
-- numero de mesa (ver POSICIONES_CORTESIA en src/components/MesasRabbit.jsx).
-- Las funciones que si la leen son SECURITY DEFINER, que no pasa por RLS.
revoke all on table mesas_cortesia from anon;
grant select, insert, update, delete on table mesas_cortesia to authenticated;


-- ----------------------------------------------------------------------------
-- (2) Columna de marca en historial
-- ----------------------------------------------------------------------------
-- Nullable y sin default, igual criterio que total_lista / descuento en
-- supabase/descuento_efectivo.sql: ADD COLUMN de una columna nullable no
-- reescribe la tabla y no toca ninguna fila existente. Una fila con cortesia
-- NULL es una venta normal (de antes o de ahora) y se lee con
-- coalesce(cortesia, false). No se hace backfill.
--
-- Por que una columna y no deducirlo de metodo_pago: la marca queda en la fila
-- de la venta para siempre, aunque despues la mesa deje de ser de cortesia o se
-- elimine, y excluirla es un filtro boolean en vez de una consulta jsonb
-- repetida en cuatro funciones y en el cliente.
alter table historial add column if not exists cortesia boolean;

comment on column historial.cortesia is
  'true = consumo de cortesia de los dueños (total cobrado 0, no es ingreso). NULL o false = venta normal.';


-- ----------------------------------------------------------------------------
-- (3) cerrar_cuenta con rama de cortesia
-- ----------------------------------------------------------------------------
-- MISMA FIRMA que la version vigente (bigint, uuid, jsonb, boolean), asi que va
-- con create or replace y SIN drop: no hay que restaurar grants ni hay ventana
-- en la que la funcion no exista.
--
-- Cambios respecto de supabase/descuento_efectivo.sql:
--   * v_es_cortesia: se resuelve leyendo mesas_cortesia, no de un parametro.
--     El cliente no puede declarar que una mesa es de cortesia.
--   * Guard de dueño: cerrar una mesa de cortesia exige auth.uid() del dueño
--     del restaurante. El mozo (anon, sin JWT) no puede: una anon key filtrada
--     no sirve para regalar consumo.
--   * Guard inverso: una mesa que NO es de cortesia no puede cerrarse con el
--     metodo "cortesia" (si no, se podria registrar una venta normal con un
--     metodo que las lecturas no suman a ningun medio de pago).
--   * Rama de cortesia en el paso (b): reemplaza el calculo del descuento Y la
--     reconciliacion del mixto (que fallaria, porque los montos suman 0).
--   * El insert en historial guarda la marca.
-- Todo lo demas (total y detalle server-side, descuento de stock, borrado de
-- pedidos, liberar la mesa, guard de "mesa sin pedidos") es identico.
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

-- Mismos grants que ya tenia (no hubo drop, se repiten por si acaso).
revoke all on function cerrar_cuenta(bigint, uuid, jsonb, boolean) from public;
grant execute on function cerrar_cuenta(bigint, uuid, jsonb, boolean) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (4) cuentas_para_imprimir: sin tickets de cortesia
-- ----------------------------------------------------------------------------
-- Identica a la de supabase/descuento_efectivo.sql salvo UNA linea: el filtro
-- de cortesia en el CTE. Con esto no hace falta tocar PuestoImpresion.jsx: el
-- puesto imprime (y auto-imprime) lo que devuelve esta RPC, asi que un consumo
-- de dueños no genera ningun ticket.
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
-- (5) resumen_turno: cortesias aparte
-- ----------------------------------------------------------------------------
-- Base: supabase/cerrar_historial_publico.sql.
--
-- Cambios:
--   * El CTE de arriba (todas) trae las filas del turno con la marca, y
--     cuentas_turno pasa a ser SOLO las no-cortesia. Con eso quedan sin
--     cortesias, de una sola vez: cuentas, totales (por metodo), totalGeneral,
--     cantidadMesas ("Mesas cerradas") y ticketPromedio.
--   * items -- de donde salen productos y productoMasVendido -- se sigue
--     calculando sobre TODAS las filas, cortesias incluidas: esas unidades
--     salieron del deposito y el stock ya se descontó, asi que la lista de
--     productos tiene que cuadrar con lo que bajo.
--   * Clave nueva  cortesias: { total, cantidad, cuentas: [...] }  con el monto
--     a precio de lista, cuantas fueron y el listado de auditoria (hora, monto,
--     nombre de la mesa y detalle de lo consumido).
-- La forma de todo lo demas no cambia: un cliente viejo lee las mismas claves
-- de siempre e ignora  cortesias.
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

-- La puede ejecutar el mozo (anon) y el dueño (authenticated), igual que antes.
revoke all on function resumen_turno(uuid, bigint, bigint) from public;
grant execute on function resumen_turno(uuid, bigint, bigint) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (6) ventas_por_dia: cortesias aparte, por dia de caja
-- ----------------------------------------------------------------------------
-- Base: supabase/ventas_por_dia.sql. Misma firma, misma seguridad (SECURITY
-- INVOKER: corre con los permisos del dueño y el RLS se aplica tal cual).
--
-- Cambios:
--   * cuentas trae la marca y se parte en cobradas / cortesias. total, cuentas,
--     descuentos y los montos por metodo salen SOLO de cobradas.
--   * Dos claves nuevas por dia: cortesia_total (a precio de lista) y
--     cortesia_cuentas.
--   * La lista de dias es el UNION de los dias de los dos lados, asi un dia con
--     SOLO consumo de dueños igual aparece. En ese dia el left join contra
--     por_dia no encuentra fila, por eso cada clave va con coalesce: tiene que
--     devolver 0, NUNCA null (si no, el Dashboard mostraria "$NaN" y
--     "null cuentas").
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

-- Permisos: solo el dueño autenticado. El mozo (anon) no la puede llamar.
revoke all on function ventas_por_dia(uuid, bigint, bigint, int, text) from public;
revoke all on function ventas_por_dia(uuid, bigint, bigint, int, text) from anon;
grant execute on function ventas_por_dia(uuid, bigint, bigint, int, text) to authenticated;

commit;


-- ============================================================================
-- COMPROBACIONES (correr aparte, despues del commit de arriba)
-- ============================================================================

-- 1) mesas_cortesia NO tiene ningun permiso para anon. El resultado tiene que
--    traer solo filas con grantee = authenticated (o estar vacio para anon).
--
-- select grantee, privilege_type
-- from information_schema.role_table_grants
-- where table_name = 'mesas_cortesia'
-- order by grantee, privilege_type;

-- 2) La policy del dueño existe y usa es_mi_restaurante.
--
-- select polname, polcmd, pg_get_expr(polqual, polrelid) as using_expr
-- from pg_policy where polrelid = 'mesas_cortesia'::regclass;

-- 3) RLS encendida en mesas_cortesia.
--
-- select relname, relrowsecurity from pg_class
-- where relname = 'mesas_cortesia';

-- 4) La columna nueva existe y es nullable.
--
-- select column_name, data_type, is_nullable, column_default
-- from information_schema.columns
-- where table_name = 'historial' and column_name = 'cortesia';

-- 5) Las cuatro funciones quedaron con UNA sola version cada una (ningun
--    create or replace de arriba cambio firmas, asi que no deberia haber
--    duplicados).
--
-- select p.proname, pg_get_function_identity_arguments(p.oid) as args
-- from pg_proc p join pg_namespace n on n.oid = p.pronamespace
-- where n.nspname = 'public'
--   and p.proname in ('cerrar_cuenta','cuentas_para_imprimir','resumen_turno','ventas_por_dia')
-- order by p.proname, args;

-- 6) Nada cambio todavia para nadie: la tabla tiene que estar VACIA.
--
-- select count(*) as mesas_de_cortesia from mesas_cortesia;
