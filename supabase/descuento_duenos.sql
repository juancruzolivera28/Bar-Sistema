-- ============================================================================
-- Mesas de dueños: de cortesia sin cobro a 40% de descuento
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
-- Va todo en UNA transaccion (begin/commit al final): si algo falla, no queda
-- nada a medias.
--
-- REQUISITO: supabase/mesas_cortesia.sql ya corrido (crea la tabla
-- mesas_cortesia y la columna historial.cortesia). El paso (1) lo verifica.
--
-- ORDEN DE DESPLIEGUE
--   1) este archivo
--   2) supabase/descuento_duenos_verificacion.sql
--   3) desplegar el cliente
--   4) recargar la app en los celulares del local
-- El SQL va PRIMERO a proposito, ver "ETAPAS INTERMEDIAS" mas abajo.
--
-- Para volver atras: supabase/descuento_duenos_quitar.sql (junto con el
-- rollback del cliente, ver el aviso de ese archivo).
--
-- QUE CAMBIA
--   Las mesas 101 Boschetti y 102 Pablo dejan de ser cortesia sin cobro y
--   pasan a ser VENTAS NORMALES con 40% de descuento (se cobra el 60% de
--   lista). En concreto:
--     * Las cierran los MOZOS, no solo el dueño: se elimina el guard de
--       es_mi_restaurante de cerrar_cuenta.
--     * Metodo de pago normal (efectivo, transferencia, tarjeta, mixto). El
--       metodo "cortesia" deja de existir y se rechaza.
--     * El descuento NO se acumula con el 10% por pago en efectivo: en estas
--       mesas manda el 40%.
--     * Cuentan como ingreso, como mesa cerrada y en el ticket promedio, por
--       el monto COBRADO.
--     * Imprimen ticket normal, con la etiqueta "Descuento dueños 40%".
--   El porcentaje vive en mesas_cortesia.descuento_pct (por mesa), y el
--   cliente lo lee por RPC: no hay ningun 40 escrito en el frontend.
--
-- QUE PASA CON LAS CUENTAS VIEJAS SIN COBRO
--   Las filas de historial con cortesia = true (total 0, metodo "cortesia")
--   son las cuentas del periodo anterior. NO SE BORRAN NI SE RECALCULAN:
--   recalcularlas al 60% seria inventar un cobro que nunca entro a la caja.
--   Desde esta migracion cerrar_cuenta escribe SIEMPRE cortesia = false, asi
--   que ninguna venta nueva se marca y  cortesia = true  pasa a identificar
--   exactamente -- y para siempre -- a esas cuentas sin cobro. El filtro
--   "and not coalesce(h.cortesia, false)" que ya existia en las tres funciones
--   de lectura se queda tal cual y cambia de sentido solo: ahora lo unico que
--   excluye son esas filas viejas, para que no cuenten como mesas cerradas de
--   $0 ni bajen el ticket promedio. Siguen guardadas con su total_lista y su
--   detalle. Al final del archivo hay una consulta para contar cuantas hay.
--
-- QUE NO TOCA
--   * Vuelos Bar ni ningun otro restaurante: todo cuelga de que la mesa este
--     en mesas_cortesia.
--   * El descuento del 10% por pago en efectivo en las mesas normales: igual
--     que hoy, misma funcion descuento_efectivo_pct, mismo calculo.
--   * El descuento de stock, el borrado de pedidos, el liberar la mesa y el
--     guard de "mesa sin pedidos" de cerrar_cuenta.
--   * RLS y permisos de las tablas. Lo unico nuevo son los grants de las dos
--     funciones nuevas.
--
-- ETAPAS INTERMEDIAS (por que el SQL va primero)
--   * SQL nuevo + cliente viejo: el mozo todavia no ve las mesas de dueños. El
--     dueño si las ve y su bundle viejo manda el metodo "cortesia", que esta
--     version RECHAZA con un mensaje que pide actualizar la app: recibe un
--     error en vez de registrar una venta por un monto distinto del que mostro
--     en pantalla. Las mesas normales se comportan EXACTAMENTE igual.
--   * Cliente nuevo + SQL viejo (lo que hay que evitar): el cliente manda un
--     metodo normal en una mesa de dueños y el cerrar_cuenta viejo fuerza
--     total 0 exigiendo dueño -> el mozo recibe un error y el dueño
--     registraria $0 habiendo mostrado el 60% en pantalla.
--
-- VERSION BASE DE CADA FUNCION (la vigente es la ULTIMA que la define):
--   cerrar_cuenta, cuentas_para_imprimir, resumen_turno y ventas_por_dia
--   salen de supabase/mesas_cortesia.sql (commit c48230f).
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- (1) Pre-requisito
-- ----------------------------------------------------------------------------
-- No se crea la tabla aca: si falta, es que no se corrio mesas_cortesia.sql y
-- crearla a medias dejaria el sistema en un estado raro. Mejor cortar.
do $pre$
begin
  if to_regclass('public.mesas_cortesia') is null then
    raise exception 'Falta la tabla mesas_cortesia: corre primero supabase/mesas_cortesia.sql';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_name = 'historial' and column_name = 'cortesia'
  ) then
    raise exception 'Falta la columna historial.cortesia: corre primero supabase/mesas_cortesia.sql';
  end if;
end;
$pre$;


-- ----------------------------------------------------------------------------
-- (2) El porcentaje: columna nueva en mesas_cortesia
-- ----------------------------------------------------------------------------
-- Es POR MESA, no por restaurante: mañana Boschetti podria tener un porcentaje
-- distinto de Pablo sin tocar una linea de codigo.
--
-- not null default 40: las dos filas que ya existen (101 y 102) quedan en 40
-- solas. En Postgres moderno agregar una columna con default constante no
-- reescribe la tabla.
alter table mesas_cortesia
  add column if not exists descuento_pct int not null default 40;

comment on column mesas_cortesia.descuento_pct is
  'Porcentaje de descuento de esta mesa de dueños (40 = se cobra el 60% de lista). UNICO lugar donde vive el numero.';

-- El check va en un bloque guardado porque "add constraint if not exists" no
-- existe para check: correr el archivo dos veces no tiene que fallar.
do $chk$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'mesas_cortesia_descuento_pct_check'
      and conrelid = 'mesas_cortesia'::regclass
  ) then
    alter table mesas_cortesia
      add constraint mesas_cortesia_descuento_pct_check
      check (descuento_pct between 0 and 100);
  end if;
end;
$chk$;


-- ----------------------------------------------------------------------------
-- (3) descuento_duenos_pct: el porcentaje, para el cliente
-- ----------------------------------------------------------------------------
-- FUNCION NUEVA. Existe por la misma razon que descuento_efectivo_pct: que el
-- porcentaje viva en UN solo lugar y el frontend no lo tenga escrito. Y hace
-- falta especificamente porque el mozo (anon) NO puede leer mesas_cortesia
-- (ver las policies de supabase/mesas_cortesia.sql), asi que no hay forma de
-- que el modal de pago muestre el descuento sin esta funcion.
--
-- Devuelve 0 para cualquier mesa que no sea de dueños, asi el cliente la puede
-- llamar para TODA mesa que abre sin preguntarse antes si corresponde.
--
-- Exponer el porcentaje no filtra nada: va impreso en el ticket del cliente.
create or replace function descuento_duenos_pct(
  p_mesa_id        bigint,
  p_restaurante_id uuid
)
returns int
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((
    select mc.descuento_pct
    from mesas_cortesia mc
    where mc.mesa_id = p_mesa_id
      and mc.restaurante_id = p_restaurante_id
  ), 0);
$$;

-- Mismo criterio que descuento_efectivo_pct: la necesita el mozo (anon) para
-- que el modal de pago pueda mostrar el descuento antes de confirmar.
revoke all on function descuento_duenos_pct(bigint, uuid) from public;
grant execute on function descuento_duenos_pct(bigint, uuid) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (4) consumo_duenos_por_mesa: el desglose del Dashboard
-- ----------------------------------------------------------------------------
-- FUNCION NUEVA. Una fila por mesa de dueños con lo consumido en la ventana:
-- cuentas, total a precio de lista, descuento y cobrado.
--
-- Agrega del lado del servidor por la misma razon que ventas_por_dia: el
-- Dashboard baja el historial del mes fila por fila y el tope de filas de
-- PostgREST (1000 por defecto) lo puede truncar EN SILENCIO. Estos totales no.
--
-- SECURITY INVOKER a proposito (igual que ventas_por_dia): corre con los
-- permisos del que llama, asi que el RLS del dueño se aplica tal cual y nunca
-- puede devolver el historial de otro restaurante. Execute solo para
-- authenticated: el mozo (anon) no la puede llamar -- su version de esta
-- informacion es la clave "duenos" de resumen_turno, acotada al turno.
create or replace function consumo_duenos_por_mesa(
  p_restaurante_id uuid,
  p_desde          bigint,
  p_hasta          bigint
)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  -- 400 dias, mismo tope que ventas_por_dia: cubre "el año pasado completo"
  -- sin dejar que una llamada barra la tabla entera.
  v_max_rango constant bigint := 400::bigint * 24 * 60 * 60 * 1000;
  v_resultado jsonb;
begin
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

  with cuentas as (
    select
      h.mesa_id,
      h.total,
      coalesce(h.total_lista, h.total) as total_lista,
      coalesce(h.descuento, 0)         as descuento
    from historial h
    where h.restaurante_id = p_restaurante_id
      and h.fecha >= p_desde
      and h.fecha <  p_hasta
      -- Las cuentas sin cobro del periodo anterior no entran (ver el
      -- encabezado): no fueron ventas.
      and not coalesce(h.cortesia, false)
  ),
  por_mesa as (
    select
      mc.mesa_id,
      m.numero,
      m.nombre,
      count(*)           as cuentas,
      sum(c.total_lista) as total_lista,
      sum(c.descuento)   as descuento,
      sum(c.total)       as cobrado
    from cuentas c
    join mesas_cortesia mc
      on mc.mesa_id = c.mesa_id
      and mc.restaurante_id = p_restaurante_id
    join mesas m
      on m.id = mc.mesa_id
      and m.restaurante_id = p_restaurante_id
    group by mc.mesa_id, m.numero, m.nombre
  )
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'mesa_id',     p.mesa_id,
        'mesa',        coalesce(p.nombre, 'Mesa ' || p.numero::text),
        'cuentas',     p.cuentas,
        'total_lista', p.total_lista,
        'descuento',   p.descuento,
        'cobrado',     p.cobrado
      )
      order by p.numero
    ),
    '[]'::jsonb
  )
  into v_resultado
  from por_mesa p;

  return v_resultado;
end;
$$;

revoke all on function consumo_duenos_por_mesa(uuid, bigint, bigint) from public;
revoke all on function consumo_duenos_por_mesa(uuid, bigint, bigint) from anon;
grant execute on function consumo_duenos_por_mesa(uuid, bigint, bigint) to authenticated;


-- ----------------------------------------------------------------------------
-- (5) cerrar_cuenta: descuento de dueños en vez de cortesia
-- ----------------------------------------------------------------------------
-- MISMA FIRMA que la version vigente (bigint, uuid, jsonb, boolean), asi que va
-- con create or replace y SIN drop: no hay que restaurar grants ni hay ventana
-- en la que la funcion no exista.
--
-- Cambios respecto de supabase/mesas_cortesia.sql:
--   * SE ELIMINA el guard de dueño autenticado: las cierran los mozos.
--   * El metodo "cortesia" se rechaza SIEMPRE, en cualquier posicion del array.
--   * Un solo calculo de descuento, con prioridad y sin acumular: si la mesa
--     tiene porcentaje de dueños manda ese, con CUALQUIER metodo de pago; si
--     no, se evalua el 10% por pago 100% en efectivo como siempre.
--   * El mixto reconcilia contra el total COBRADO, no contra el de lista.
--   * El insert en historial escribe cortesia = false siempre.
-- Lo demas (total y detalle server-side, stock, borrado de pedidos, liberar la
-- mesa, guard de "mesa sin pedidos") es identico.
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

-- Mismos grants que ya tenia (no hubo drop, se repiten por si acaso).
revoke all on function cerrar_cuenta(bigint, uuid, jsonb, boolean) from public;
grant execute on function cerrar_cuenta(bigint, uuid, jsonb, boolean) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (6) cuentas_para_imprimir: las de dueños vuelven a imprimir
-- ----------------------------------------------------------------------------
-- Cambios respecto de supabase/mesas_cortesia.sql:
--   * El filtro de cortesia SE QUEDA, pero ahora no filtra las mesas de dueños
--     (sus ventas tienen cortesia = false): lo unico que excluye son las
--     cuentas sin cobro del periodo anterior, que imprimirian un ticket de $0
--     con metodo "cortesia".
--   * descuento_pct sale de la fuente correcta segun el tipo de descuento.
--   * descuento_tipo: nuevo, para que el ticket sepa que etiqueta poner. El
--     TIPO lo sabe el servidor; el TEXTO ("Descuento dueños" / "Descuento
--     efectivo") vive en el cliente, con el resto de los carteles.
--   * mesa_nombre: nuevo, para que el ticket de Boschetti diga "Boschetti" y
--     no "Mesa 101".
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
-- (7) resumen_turno: las de dueños vuelven a contar
-- ----------------------------------------------------------------------------
-- Cambios respecto de supabase/mesas_cortesia.sql:
--   * cuentas_turno vuelve a ser TODAS las cuentas del turno menos las sin
--     cobro del periodo anterior. Con eso las ventas de dueños vuelven a
--     contar, por el monto cobrado, en cuentas, totales por metodo,
--     totalGeneral, cantidadMesas ("Mesas cerradas") y ticketPromedio.
--   * Se va el CTE "todas": items (de donde salen productos y
--     productoMasVendido) vuelve a colgar de cuentas_turno, como siempre.
--   * La clave "cortesias" se reemplaza por "duenos": una linea INFORMATIVA
--     por mesa con lista, descuento y cobrado. Esos montos ya estan contados
--     arriba; la linea existe para que se vea cuanto consumieron los dueños.
-- Sigue siendo SECURITY DEFINER y anon-ejecutable, asi que el mozo tambien ve
-- la linea sin necesidad de leer mesas_cortesia.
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
-- (8) ventas_por_dia: vuelve a su forma original
-- ----------------------------------------------------------------------------
-- Identica a la version de supabase/ventas_por_dia.sql salvo UNA linea: el
-- filtro de las cuentas sin cobro del periodo anterior. Se van el split
-- cobradas/cortesias, el union de dias y las claves cortesia_total /
-- cortesia_cuentas que agrego supabase/mesas_cortesia.sql: las ventas de
-- dueños ahora cuentan como cualquier otra, y su desglose vive en
-- consumo_duenos_por_mesa.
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
-- COMPROBACIONES (correr aparte, despues del commit de arriba)
-- ============================================================================

-- 1) La columna nueva, con su default y su check. Las dos mesas de dueños
--    tienen que estar en 40.
--
-- select mc.mesa_id, m.numero, m.nombre, mc.descuento_pct
-- from mesas_cortesia mc
-- join mesas m on m.id = mc.mesa_id
-- order by m.numero;
--
-- select conname, pg_get_constraintdef(oid)
-- from pg_constraint where conrelid = 'mesas_cortesia'::regclass;

-- 2) Permisos de las dos funciones nuevas: descuento_duenos_pct tiene que
--    tener anon Y authenticated; consumo_duenos_por_mesa SOLO authenticated.
--
-- select routine_name, grantee, privilege_type
-- from information_schema.role_routine_grants
-- where routine_name in ('descuento_duenos_pct', 'consumo_duenos_por_mesa')
-- order by routine_name, grantee;

-- 3) El porcentaje que ve el cliente (0 para una mesa normal).
--
-- select m.numero, m.nombre,
--        descuento_duenos_pct(m.id, m.restaurante_id) as pct
-- from mesas m
-- where m.restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
--   and m.numero in (1, 101, 102)
-- order by m.numero;

-- 4) Las cuatro funciones quedaron con UNA sola version cada una (ningun
--    create or replace cambio firmas).
--
-- select p.proname, pg_get_function_identity_arguments(p.oid) as args
-- from pg_proc p join pg_namespace n on n.oid = p.pronamespace
-- where n.nspname = 'public'
--   and p.proname in ('cerrar_cuenta','cuentas_para_imprimir','resumen_turno',
--                     'ventas_por_dia','descuento_duenos_pct','consumo_duenos_por_mesa')
-- order by p.proname, args;

-- 5) CUANTAS CUENTAS SIN COBRO QUEDARON del periodo anterior. Son las que
--    quedan excluidas para siempre de ingresos, mesas cerradas y tickets. No
--    se borran ni se recalculan (ver el encabezado).
--
-- select count(*)                                        as cuentas,
--        coalesce(sum(coalesce(total_lista, 0)), 0)       as consumido_a_lista,
--        min(to_timestamp(fecha/1000) at time zone 'America/Argentina/Buenos_Aires') as primera,
--        max(to_timestamp(fecha/1000) at time zone 'America/Argentina/Buenos_Aires') as ultima
-- from historial
-- where restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
--   and coalesce(cortesia, false);
--
--    Y el detalle, si hace falta mirarlas una por una:
--
-- select h.id, h.mesa_id, m.nombre, h.total, h.total_lista, h.descuento,
--        to_timestamp(h.fecha/1000) at time zone 'America/Argentina/Buenos_Aires' as cuando,
--        h.metodo_pago
-- from historial h
-- left join mesas m on m.id = h.mesa_id
-- where h.restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
--   and coalesce(h.cortesia, false)
-- order by h.fecha desc;
