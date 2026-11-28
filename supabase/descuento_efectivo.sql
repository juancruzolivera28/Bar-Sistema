-- ============================================================================
-- Descuento 10% por pago 100% en efectivo
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
-- Va todo en UNA transaccion (begin/commit al final): si algo falla, no queda
-- nada a medias.
--
-- ANTES DE CORRER, dos cosas:
--
--   1) Verificar los uuid de la lista de permitidos del paso (2):
--        select id, nombre from restaurantes order by nombre;
--      Si el uuid de Rabbit no coincide, el descuento NO se aplica en ningun
--      lado (falla del lado seguro, pero silenciosa: parece que no funciona).
--
--   2) Reemplazar el uuid placeholder del restaurante DE PRUEBA por el id real
--      del restaurante de prueba. El placeholder es el uuid nulo
--      (00000000-...), que no coincide con ningun restaurante: dejarlo asi
--      tambien es seguro, solo impide probar el descuento.
--      Al terminar las pruebas, correr:
--        supabase/descuento_efectivo_quitar_prueba.sql
--
-- QUE HACE
--   * historial suma dos columnas nullable: total_lista y descuento.
--     historial.total pasa a ser el total COBRADO (ya con descuento), que es
--     lo que Dashboard y resumen_turno cuentan como ingreso.
--     Las filas viejas quedan INTACTAS (total_lista y descuento en NULL); las
--     lecturas las resuelven con coalesce.
--   * Agrega descuento_efectivo_pct(uuid): el UNICO lugar del sistema donde
--     vive el porcentaje y la lista de restaurantes con descuento.
--   * cerrar_cuenta calcula el descuento del lado del servidor y reescribe el
--     monto de metodo_pago para que sume el total cobrado.
--   * cuentas_para_imprimir devuelve total_lista / descuento / descuento_pct
--     para que el ticket pueda imprimir Subtotal + Descuento + TOTAL.
--
-- QUE NO TOCA
--   * resumen_turno: no necesita cambios. totalGeneral suma historial.total
--     (que ya es el cobrado) y los totales por metodo salen de los montos de
--     metodo_pago (que ahora son netos). Verificado.
--   * Dashboard.jsx: lee historial con select('*'); las columnas nuevas vienen
--     solas y ingresos.reduce(total) ya es el neto. Sin cambios.
--   * RLS y permisos de tablas: nada. Lo unico es el grant execute de la
--     funcion nueva (no abre ninguna tabla) y restaurar los grants que
--     cerrar_cuenta ya tenia, despues del drop del paso (3).
--   * El descuento de stock, el borrado de pedidos y el guard de "mesa sin
--     pedidos" (backstop del doble submit): identicos a hoy.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- (1) Columnas nuevas en historial
-- ----------------------------------------------------------------------------
-- Nullable y sin default a proposito: ADD COLUMN de una columna nullable no
-- reescribe la tabla y no toca ninguna fila existente. Una fila con
-- descuento NULL es una venta de ANTES de esta funcionalidad, y se lee como
-- "sin descuento" via coalesce(descuento, 0). No se hace backfill: las filas
-- viejas quedan tal cual estaban.
alter table historial add column if not exists total_lista numeric;
alter table historial add column if not exists descuento   numeric;

comment on column historial.total_lista is
  'Total a precio de lista, antes del descuento. NULL = venta anterior al descuento por efectivo.';
comment on column historial.descuento is
  'Descuento aplicado (total_lista - total). 0 = sin descuento. NULL = venta anterior al descuento por efectivo.';


-- ----------------------------------------------------------------------------
-- (2) El porcentaje: UNICO lugar donde vive
-- ----------------------------------------------------------------------------
-- Todos los demas lo leen de aca y nadie lo repite:
--   * cerrar_cuenta la llama para el calculo VERDADERO.
--   * cuentas_para_imprimir la devuelve para la etiqueta del ticket.
--   * el frontend la llama por RPC solo para MOSTRAR el preview en el modal
--     de pago (ModalPago.jsx no tiene ningun porcentaje escrito).
-- Asi es imposible que haya dos valores distintos dando vueltas.
--
-- Es una LISTA DE PERMITIDOS: el descuento se enciende solo donde esta
-- decidido. Un restaurante nuevo (o Vuelos Bar) devuelve 0 por defecto.
create or replace function descuento_efectivo_pct(p_restaurante_id uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  select case
    when p_restaurante_id = any (array[
      '362e62d2-d224-4004-a6ff-6df131f339c3'::uuid,  -- Rabbit
      '00000000-0000-0000-0000-000000000000'::uuid   -- PRUEBA: poner el id real
                                                     -- del restaurante de prueba
                                                     -- y borrar esta linea al
                                                     -- terminar de probar (ver
                                                     -- descuento_efectivo_quitar_prueba.sql)
    ]::uuid[])
    then 10   -- <<<<<<<<<< UNICO lugar donde vive el porcentaje
    else 0    -- sin descuento (Vuelos Bar y cualquier restaurante nuevo)
  end;
$$;

-- Mismo criterio que buscar_restaurante_por_codigo: el mozo (anon) la necesita
-- para que el modal de pago pueda mostrar el descuento antes de confirmar.
-- Exponer el porcentaje no filtra nada: ya va impreso en el ticket.
revoke all on function descuento_efectivo_pct(uuid) from public;
grant execute on function descuento_efectivo_pct(uuid) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (3) cerrar_cuenta con descuento
-- ----------------------------------------------------------------------------
-- POR QUE EL DROP: la version nueva agrega un 4to parametro con default. Si la
-- de 3 parametros siguiera existiendo, una llamada con 3 argumentos nombrados
-- matchearia las DOS y Postgres fallaria con "function cerrar_cuenta(...) is
-- not unique". Hay que dejar una sola.
--
-- POR QUE UN PARAMETRO DE CAPACIDAD (p_cliente_soporta_descuento):
-- un celular con el bundle viejo en cache llama con 3 argumentos, cae en el
-- default false y NO se le aplica descuento: muestra $10.000 en pantalla y
-- registra $10.000. Consistente. Si en cambio el servidor descontara siempre,
-- ese celular mostraria $10.000, el mozo cobraria $10.000 en efectivo y la
-- base registraria $9.000: sobrante de caja y efectivo sub-reportado hasta que
-- ese celular recargue la app (puede ser todo un turno).
--
-- El flag NO es una via para falsificar nada: el servidor sigue calculando el
-- total, el porcentaje y el monto. Lo unico que se puede hacer con el es
-- renunciar al descuento (cobrarse de mas a si mismo) o pedir un 10% que un
-- cliente legitimo obtiene igual.
--
-- El cliente nuevo manda true SOLO si pudo leer descuento_efectivo_pct; si esa
-- lectura fallo (sin conexion), manda false, asi nunca se descuenta algo que
-- el mozo no vio en pantalla.
drop function if exists cerrar_cuenta(bigint, uuid, jsonb);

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

  -- a) Detalle + total de LISTA, calculados server-side (pedidos join
  --    productos), agrupados por producto. Query identica a la anterior: el
  --    cliente no participa de este numero.
  --    detalle guarda los precios de LISTA; el descuento es una linea aparte.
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
  -- Solo si el pago es 100% efectivo: UN unico metodo y es efectivo. Si es
  -- mixto (mas de un metodo) o es otro metodo, no hay descuento, ni siquiera
  -- sobre la parte en efectivo.
  --
  -- v_total_lista es numeric, asi que  * v_pct / 100  NO trunca (si fueran
  -- int, la division entera se comeria los centavos).
  -- round() de Postgres redondea .5 alejandose de cero, igual que Math.round()
  -- de JS para valores positivos (un total siempre lo es): el preview del
  -- modal y este calculo dan el MISMO numero.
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
    -- Un solo metodo: el servidor FIJA el monto. El que informo el cliente se
    -- ignora por completo, asi que es imposible que monto y total queden
    -- desincronizados (ni por error ni a proposito: mandar
    -- [{"metodo":"efectivo","monto":1}] con un total de 10.000 no sirve de
    -- nada). El metodo se normaliza con lower(btrim()).
    v_metodo_pago := jsonb_build_array(
      jsonb_build_object(
        'metodo', lower(btrim(coalesce(p_metodo_pago->0->>'metodo', ''))),
        'monto',  v_total_cobrado
      )
    );
  else
    -- Mixto: nunca hay descuento, pero los montos informados DEBEN reconciliar
    -- con el total de lista. Esto es el "endurecimiento futuro" que el archivo
    -- original dejaba pendiente: antes se guardaba cualquier combinacion de
    -- montos sin chequear. Tolerancia de 1 centavo por el redondeo de los
    -- float del cliente (ModalPago ya exige falta === 0, asi que ningun flujo
    -- legitimo de hoy se acerca a este limite).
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
  -- total = el COBRADO. Es el numero que Dashboard y resumen_turno cuentan
  -- como ingreso, y el que imprime el ticket como TOTAL.
  insert into historial (
    mesa_id, restaurante_id, total, total_lista, descuento,
    fecha, detalle, metodo_pago
  )
  values (
    p_mesa_id, p_restaurante_id, v_total_cobrado, v_total_lista, v_descuento,
    v_fecha, v_detalle, v_metodo_pago
  )
  returning id into v_historial_id;

  -- e) Descontar stock: identico a la version anterior (stock = stock -
  --    cantidad sobre el valor real de la fila). El descuento de plata no
  --    afecta en nada a las unidades vendidas.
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

-- Mismos grants que tenia la version de 3 parametros (se restauran despues del
-- drop; no es un permiso nuevo).
revoke all on function cerrar_cuenta(bigint, uuid, jsonb, boolean) from public;
grant execute on function cerrar_cuenta(bigint, uuid, jsonb, boolean) to anon, authenticated;


-- ----------------------------------------------------------------------------
-- (4) cuentas_para_imprimir: 3 claves nuevas para el ticket
-- ----------------------------------------------------------------------------
-- Identica a la anterior salvo total_lista / descuento / descuento_pct.
-- Las filas viejas (total_lista y descuento en NULL) se leen igual que siempre
-- gracias al coalesce: total_lista cae a total y descuento a 0, con lo cual el
-- ticket de una venta vieja sale exactamente como sale hoy.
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
        -- El porcentaje sale de la misma funcion que el calculo real, no de
        -- una constante repetida. Solo se manda cuando hubo descuento.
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

commit;
