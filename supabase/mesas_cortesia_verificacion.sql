-- ============================================================================
-- VERIFICACION de las mesas de cortesia  -  NO deja datos (termina en rollback)
-- ============================================================================
-- Correr DESPUES de supabase/mesas_cortesia.sql.
--
-- CORRE CONTRA RABBIT (362e62d2-d224-4004-a6ff-6df131f339c3), la base de
-- produccion: no hay restaurante de prueba. Lo que lo hace seguro es que TODO
-- va dentro de una transaccion que termina en ROLLBACK.
--
-- !!! POR ESO: PEGALO COMPLETO DE UNA SOLA VEZ, con el "rollback;" del final
-- !!! incluido. Si se ejecutara solo una parte, quedarian guardados en Rabbit
-- !!! el producto "ZZ PRUEBA CORTESIA", las mesas 9996 y 9997, y una cuenta de
-- !!! cortesia de prueba en el historial.
--
-- Mientras corre no toca ni una fila real: se crea su propio producto, sus dos
-- mesas y sus propios pedidos, y las ventas que inserta van a marzo de 2030
-- (ventana vacia, que ademas chequea antes de empezar). El unico rastro que
-- deja un rollback es que avanzan los contadores de id de productos, mesas,
-- pedidos e historial: las secuencias no se revierten. Es inofensivo.
--
-- Igual conviene correrlo con el bar cerrado: mientras la transaccion esta
-- abierta toma locks sobre las tablas, y si queda abierta por error (sin
-- llegar al rollback) puede trabar la app.
--
-- QUE VERIFICA
--   1) Guard de dueño: sin sesion de dueño, cerrar una mesa de cortesia falla.
--   2) Guard inverso: una mesa que NO es de cortesia no se puede cerrar con el
--      metodo "cortesia".
--   3) Camino completo de una cortesia: total cobrado 0, total_lista con el
--      valor consumido, descuento = total_lista, marca cortesia = true,
--      metodo_pago forzado, stock descontado, pedidos borrados, mesa liberada.
--   4) Una venta normal sigue funcionando igual en la misma corrida.
--   5) cuentas_para_imprimir no devuelve la cortesia (= sin ticket automatico).
--   6) ventas_por_dia y resumen_turno: el total del mes da LO MISMO con y sin
--      las cortesias, y el consumo de dueños sale por su propia clave.
--   7) Un dia con SOLO cortesias aparece en la lista con total y cuentas en 0
--      (nunca null).
--
-- COMO SE AUTENTICA COMO DUEÑO
-- cerrar_cuenta exige es_mi_restaurante() para las mesas de cortesia, que usa
-- auth.uid(). En el SQL editor no hay JWT, asi que el bloque lo simula con
-- set_config('request.jwt.claims', '{"sub":"<user_id>"}', true) usando el
-- user_id real del dueño de Rabbit, que lee de la tabla restaurantes (no hay
-- que escribirlo). El tercer parametro (true) lo deja acotado a esta
-- transaccion, que ademas se revierte entera.
-- ============================================================================

begin;

do $prueba$
declare
  -- Rabbit (produccion). No hace falta cambiarlo: nada de lo que hace este
  -- bloque sobrevive al rollback del final.
  v_rest uuid := '362e62d2-d224-4004-a6ff-6df131f339c3';
  v_zona text := 'America/Argentina/Buenos_Aires';

  v_user   uuid;
  v_prod   bigint;
  v_mesa_n bigint;   -- mesa normal
  v_mesa_c bigint;   -- mesa de cortesia

  v_res        jsonb;
  v_hid_cort   bigint;
  v_hid_normal bigint;

  v_total       numeric;
  v_total_lista numeric;
  v_descuento   numeric;
  v_cortesia    boolean;
  v_metodo      jsonb;
  v_estado      text;
  v_stock       int;

  -- Ventana del mes de caja de prueba (marzo 2030: lejos de cualquier dato real)
  v_desde bigint;
  v_hasta bigint;

  v_vpd        jsonb;
  v_vpd_sin    jsonb;
  v_rt         jsonb;
  v_dia        jsonb;
  v_total_con  numeric;
  v_total_sin  numeric;

  v_fallo boolean := false;
begin
  -- 0) Pre-requisitos --------------------------------------------------------
  select r.user_id into v_user from restaurantes r where r.id = v_rest;
  if v_user is null then
    raise exception 'FALLO: el restaurante % no existe. Revisa el id de v_rest arriba.', v_rest;
  end if;

  if to_regclass('public.mesas_cortesia') is null then
    raise exception 'FALLO: no existe la tabla mesas_cortesia. Corre primero supabase/mesas_cortesia.sql.';
  end if;

  if not exists (
    select 1 from information_schema.columns
    where table_name = 'historial' and column_name = 'cortesia'
  ) then
    raise exception 'FALLO: no existe historial.cortesia. Corre primero supabase/mesas_cortesia.sql.';
  end if;

  v_desde := (extract(epoch from (timestamp '2030-03-01 07:00:00' at time zone v_zona)) * 1000)::bigint;
  v_hasta := (extract(epoch from (timestamp '2030-04-01 07:00:00' at time zone v_zona)) * 1000)::bigint;

  -- La ventana de prueba tiene que estar vacia, si no las cuentas exactas de
  -- abajo no valen. En Rabbit marzo de 2030 no tiene ni va a tener ventas; si
  -- algun dia las tuviera, este chequeo corta antes de insertar nada.
  if exists (
    select 1 from historial
    where restaurante_id = v_rest and fecha >= v_desde and fecha < v_hasta
  ) then
    raise exception 'FALLO: el restaurante % ya tiene ventas en marzo 2030. Cambia la ventana del test.', v_rest;
  end if;

  -- Producto con precio 1: el total de lista es exactamente la cantidad de
  -- unidades, asi los numeros esperados se escriben a mano (mismo truco que
  -- descuento_efectivo_verificacion.sql).
  insert into productos (nombre, precio, stock, "stockMinimo", restaurante_id)
  values ('ZZ PRUEBA CORTESIA', 1, 0, 0, v_rest)
  returning id into v_prod;

  insert into mesas (numero, estado, nombre, fija, restaurante_id)
  values (9997, 'libre', null, 1, v_rest)
  returning id into v_mesa_n;

  insert into mesas (numero, estado, nombre, fija, restaurante_id)
  values (9996, 'libre', 'ZZ Cortesia Prueba', 1, v_rest)
  returning id into v_mesa_c;

  insert into mesas_cortesia (mesa_id, restaurante_id)
  values (v_mesa_c, v_rest);

  -- =========================================================================
  -- (1) Guard de dueño: SIN sesion, cerrar la mesa de cortesia tiene que fallar
  -- =========================================================================
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);

  if es_mi_restaurante(v_rest) then
    raise exception 'FALLO: es_mi_restaurante da true sin sesion. El test no puede verificar el guard.';
  end if;

  insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id)
  values (v_mesa_c, v_prod, 300, (extract(epoch from now()) * 1000)::bigint, v_rest);

  begin
    v_res := cerrar_cuenta(
      v_mesa_c, v_rest,
      jsonb_build_array(jsonb_build_object('metodo', 'cortesia', 'monto', 0)),
      true
    );
    raise warning 'FALLO [guard de dueño]: se cerro la mesa de cortesia sin sesion de dueño';
    v_fallo := true;
  exception when others then
    raise notice 'OK [guard de dueño] rechazado: %', sqlerrm;
  end;

  -- Los pedidos tienen que seguir ahi: la transaccion de cerrar_cuenta se
  -- revirtio entera al lanzar la excepcion.
  if not exists (select 1 from pedidos where mesa_id = v_mesa_c) then
    raise warning 'FALLO [guard de dueño]: se perdieron los pedidos de la mesa rechazada';
    v_fallo := true;
  end if;

  -- =========================================================================
  -- (2) Guard inverso: una mesa normal no se cierra con metodo "cortesia"
  -- =========================================================================
  insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id)
  values (v_mesa_n, v_prod, 1000, (extract(epoch from now()) * 1000)::bigint, v_rest);

  begin
    v_res := cerrar_cuenta(
      v_mesa_n, v_rest,
      jsonb_build_array(jsonb_build_object('metodo', 'cortesia', 'monto', 0)),
      true
    );
    raise warning 'FALLO [guard inverso]: se cerro una mesa normal con metodo cortesia';
    v_fallo := true;
  exception when others then
    raise notice 'OK [guard inverso] rechazado: %', sqlerrm;
  end;

  -- Tambien tiene que rechazarlo si viene escondido en un pago mixto.
  begin
    v_res := cerrar_cuenta(
      v_mesa_n, v_rest,
      jsonb_build_array(
        jsonb_build_object('metodo', 'efectivo', 'monto', 500),
        jsonb_build_object('metodo', 'cortesia', 'monto', 500)
      ),
      true
    );
    raise warning 'FALLO [guard inverso mixto]: se cerro una mesa normal con cortesia en el mixto';
    v_fallo := true;
  exception when others then
    raise notice 'OK [guard inverso mixto] rechazado: %', sqlerrm;
  end;

  -- =========================================================================
  -- (3) Camino completo de la cortesia, autenticado como el dueño
  -- =========================================================================
  perform set_config('request.jwt.claims',
                     json_build_object('sub', v_user::text)::text, true);

  if not es_mi_restaurante(v_rest) then
    raise exception 'FALLO: no se pudo simular la sesion del dueño (auth.uid() = %).', auth.uid();
  end if;

  -- La mesa de cortesia ya tiene sus 300 unidades cargadas de (1).
  v_res := cerrar_cuenta(
    v_mesa_c, v_rest,
    jsonb_build_array(jsonb_build_object('metodo', 'cortesia', 'monto', 0)),
    true
  );
  v_hid_cort := (v_res->>'historial_id')::bigint;

  select h.total, h.total_lista, h.descuento, h.cortesia, h.metodo_pago
    into v_total, v_total_lista, v_descuento, v_cortesia, v_metodo
    from historial h where h.id = v_hid_cort;

  if v_total <> 0 then
    raise warning 'FALLO [cortesia]: total cobrado = %, esperado 0', v_total;
    v_fallo := true;
  end if;
  if v_total_lista <> 300 then
    raise warning 'FALLO [cortesia]: total_lista = %, esperado 300', v_total_lista;
    v_fallo := true;
  end if;
  if v_descuento <> v_total_lista then
    raise warning 'FALLO [cortesia]: descuento = %, esperado % (= total_lista)', v_descuento, v_total_lista;
    v_fallo := true;
  end if;
  if v_total_lista - v_descuento <> v_total then
    raise warning 'FALLO [cortesia]: total_lista - descuento no da el total cobrado';
    v_fallo := true;
  end if;
  if v_cortesia is not true then
    raise warning 'FALLO [cortesia]: la marca cortesia quedo en %, esperado true', v_cortesia;
    v_fallo := true;
  end if;
  if v_metodo <> '[{"metodo": "cortesia", "monto": 0}]'::jsonb then
    raise warning 'FALLO [cortesia]: metodo_pago = %, esperado [{"metodo":"cortesia","monto":0}]', v_metodo;
    v_fallo := true;
  end if;
  if (v_res->>'cortesia')::boolean is not true then
    raise warning 'FALLO [cortesia]: la RPC no devolvio cortesia = true';
    v_fallo := true;
  end if;

  -- El consumo baja stock igual que una venta (el producto arranco en 0, queda
  -- negativo: igual que el resto del sistema, sin clamp).
  select stock into v_stock from productos where id = v_prod;
  if v_stock <> -300 then
    raise warning 'FALLO [cortesia]: stock = %, esperado -300 (no se descontaron las unidades)', v_stock;
    v_fallo := true;
  end if;

  if exists (select 1 from pedidos where mesa_id = v_mesa_c) then
    raise warning 'FALLO [cortesia]: quedaron pedidos sin borrar';
    v_fallo := true;
  end if;

  select estado into v_estado from mesas where id = v_mesa_c;
  if v_estado <> 'libre' then
    raise warning 'FALLO [cortesia]: la mesa quedo en %, esperado libre', v_estado;
    v_fallo := true;
  end if;

  raise notice 'OK [cortesia] lista=% cobrado=% descuento=% marca=%',
    v_total_lista, v_total, v_descuento, v_cortesia;

  -- =========================================================================
  -- (4) Una venta normal sigue andando igual
  -- =========================================================================
  -- Con tarjeta a proposito: Rabbit SI tiene el descuento del 10% por pago en
  -- efectivo, asi el total esperado (1000, sin descuento) no depende de eso.
  v_res := cerrar_cuenta(
    v_mesa_n, v_rest,
    jsonb_build_array(jsonb_build_object('metodo', 'tarjeta', 'monto', 1000)),
    true
  );
  v_hid_normal := (v_res->>'historial_id')::bigint;

  select h.total, h.total_lista, h.descuento, h.cortesia
    into v_total, v_total_lista, v_descuento, v_cortesia
    from historial h where h.id = v_hid_normal;

  if v_total <> 1000 or v_total_lista <> 1000 or v_descuento <> 0 then
    raise warning 'FALLO [venta normal]: total=% lista=% descuento=%, esperado 1000/1000/0',
      v_total, v_total_lista, v_descuento;
    v_fallo := true;
  end if;
  if coalesce(v_cortesia, false) then
    raise warning 'FALLO [venta normal]: quedo marcada como cortesia';
    v_fallo := true;
  end if;

  select stock into v_stock from productos where id = v_prod;
  if v_stock <> -1300 then
    raise warning 'FALLO [venta normal]: stock = %, esperado -1300', v_stock;
    v_fallo := true;
  end if;

  raise notice 'OK [venta normal] total=% (sin cambios respecto de hoy)', v_total;

  -- =========================================================================
  -- (5) cuentas_para_imprimir: la cortesia no genera ticket
  -- =========================================================================
  v_res := cuentas_para_imprimir(v_rest);

  if exists (
    select 1 from jsonb_array_elements(v_res) c
    where (c->>'id')::bigint = v_hid_cort
  ) then
    raise warning 'FALLO [ticket]: cuentas_para_imprimir devolvio la cortesia (se imprimiria un ticket)';
    v_fallo := true;
  end if;

  if not exists (
    select 1 from jsonb_array_elements(v_res) c
    where (c->>'id')::bigint = v_hid_normal
  ) then
    raise warning 'FALLO [ticket]: cuentas_para_imprimir NO devolvio la venta normal';
    v_fallo := true;
  end if;

  raise notice 'OK [ticket] la cortesia no entra en cuentas_para_imprimir y la venta normal si';

  -- =========================================================================
  -- (6) El total del mes da lo mismo con y sin cortesias
  -- =========================================================================
  -- Se insertan filas de historial a mano (no via cerrar_cuenta) para fijar las
  -- fechas y repartirlas en tres dias de caja distintos de marzo 2030:
  --   10/03: venta 1000 efectivo   + cortesia 500
  --   11/03: venta 2000 tarjeta    + cortesia 700
  --   12/03: SOLO cortesia 300     (dia sin ninguna venta cobrada)
  -- Total cobrado del mes: 3000. Consumo de dueños: 1500.
  insert into historial (mesa_id, restaurante_id, total, total_lista, descuento,
                         fecha, detalle, metodo_pago, cortesia)
  select
    case when m.cortesia then v_mesa_c else v_mesa_n end,
    v_rest,
    m.total,
    m.total_lista,
    m.total_lista - m.total,
    (extract(epoch from (m.cuando at time zone v_zona)) * 1000)::bigint,
    jsonb_build_array(jsonb_build_object(
      'nombre', 'ZZ PRUEBA CORTESIA', 'cantidad', m.unidades, 'precio', 1)),
    jsonb_build_array(jsonb_build_object('metodo', m.metodo, 'monto', m.total)),
    m.cortesia
  from (values
    (timestamp '2030-03-10 10:00:00', 1000::numeric, 1000::numeric, 'efectivo', 10, false),
    (timestamp '2030-03-10 11:00:00',    0::numeric,  500::numeric, 'cortesia',  5, true),
    (timestamp '2030-03-11 10:00:00', 2000::numeric, 2000::numeric, 'tarjeta',  10, false),
    (timestamp '2030-03-11 11:00:00',    0::numeric,  700::numeric, 'cortesia',  5, true),
    (timestamp '2030-03-12 10:00:00',    0::numeric,  300::numeric, 'cortesia',  5, true)
  ) as m(cuando, total, total_lista, metodo, unidades, cortesia);

  v_vpd := ventas_por_dia(v_rest, v_desde, v_hasta, 7, v_zona);
  raise notice 'ventas_por_dia CON cortesias: %', jsonb_pretty(v_vpd);

  if jsonb_array_length(v_vpd) <> 3 then
    raise warning 'FALLO [por dia]: % dias, esperado 3', jsonb_array_length(v_vpd);
    v_fallo := true;
  end if;

  select sum((e->>'total')::numeric) into v_total_con
    from jsonb_array_elements(v_vpd) e;
  if v_total_con <> 3000 then
    raise warning 'FALLO [por dia]: total del mes = %, esperado 3000 (las cortesias no son ingreso)', v_total_con;
    v_fallo := true;
  end if;

  if (select sum((e->>'cortesia_total')::numeric) from jsonb_array_elements(v_vpd) e) <> 1500 then
    raise warning 'FALLO [por dia]: cortesia_total del mes = %, esperado 1500',
      (select sum((e->>'cortesia_total')::numeric) from jsonb_array_elements(v_vpd) e);
    v_fallo := true;
  end if;

  if (select sum((e->>'cuentas')::int) from jsonb_array_elements(v_vpd) e) <> 2 then
    raise warning 'FALLO [por dia]: cuentas del mes = %, esperado 2 (sin contar cortesias)',
      (select sum((e->>'cuentas')::int) from jsonb_array_elements(v_vpd) e);
    v_fallo := true;
  end if;

  -- Dia con venta Y cortesia
  select e into v_dia from jsonb_array_elements(v_vpd) e where e->>'fecha' = '2030-03-10';
  if v_dia is null then
    raise warning 'FALLO [por dia]: falta el dia 2030-03-10';
    v_fallo := true;
  elsif (v_dia->>'total')::numeric <> 1000
     or (v_dia->>'cuentas')::int <> 1
     or (v_dia->>'efectivo')::numeric <> 1000
     or (v_dia->>'cortesia_total')::numeric <> 500
     or (v_dia->>'cortesia_cuentas')::int <> 1 then
    raise warning 'FALLO [por dia] 10/03 mal: %', v_dia;
    v_fallo := true;
  end if;

  -- (7) Dia de SOLO cortesias: los numeros de ingreso tienen que ser 0, nunca
  --     null (si fueran null, el Dashboard mostraria "$NaN" y "null cuentas").
  select e into v_dia from jsonb_array_elements(v_vpd) e where e->>'fecha' = '2030-03-12';
  if v_dia is null then
    raise warning 'FALLO [solo cortesias]: el dia 2030-03-12 no aparece en la lista';
    v_fallo := true;
  else
    if (v_dia->>'total')::numeric <> 0
       or (v_dia->>'cuentas')::int <> 0
       or (v_dia->>'descuentos')::numeric <> 0
       or (v_dia->>'efectivo')::numeric <> 0
       or (v_dia->>'transferencia')::numeric <> 0
       or (v_dia->>'tarjeta')::numeric <> 0
       or (v_dia->>'otros')::numeric <> 0 then
      raise warning 'FALLO [solo cortesias]: los importes cobrados del 12/03 no son 0: %', v_dia;
      v_fallo := true;
    end if;
    if (v_dia->>'cortesia_total')::numeric <> 300
       or (v_dia->>'cortesia_cuentas')::int <> 1 then
      raise warning 'FALLO [solo cortesias]: el consumo del 12/03 esta mal: %', v_dia;
      v_fallo := true;
    end if;
    -- Ninguna clave puede venir como null de json.
    if exists (
      select 1 from jsonb_each(v_dia) kv where jsonb_typeof(kv.value) = 'null'
    ) then
      raise warning 'FALLO [solo cortesias]: el dia 12/03 trae claves en null: %', v_dia;
      v_fallo := true;
    end if;
  end if;

  -- resumen_turno sobre la misma ventana
  v_rt := resumen_turno(v_rest, v_desde, v_hasta);
  raise notice 'resumen_turno CON cortesias: %', jsonb_pretty(v_rt);

  if (v_rt->>'totalGeneral')::numeric <> 3000 then
    raise warning 'FALLO [resumen]: totalGeneral = %, esperado 3000', v_rt->>'totalGeneral';
    v_fallo := true;
  end if;
  if (v_rt->>'cantidadMesas')::int <> 2 then
    raise warning 'FALLO [resumen]: cantidadMesas = %, esperado 2 (las cortesias no son mesas cerradas)',
      v_rt->>'cantidadMesas';
    v_fallo := true;
  end if;
  if (v_rt->>'ticketPromedio')::numeric <> 1500 then
    raise warning 'FALLO [resumen]: ticketPromedio = %, esperado 1500 (3000 / 2)', v_rt->>'ticketPromedio';
    v_fallo := true;
  end if;
  if jsonb_array_length(v_rt->'cuentas') <> 2 then
    raise warning 'FALLO [resumen]: el listado de cuentas trae %, esperado 2', jsonb_array_length(v_rt->'cuentas');
    v_fallo := true;
  end if;
  if (v_rt->'totales'->>'efectivo')::numeric <> 1000
     or (v_rt->'totales'->>'tarjeta')::numeric <> 2000
     or (v_rt->'totales'->>'transferencia')::numeric <> 0 then
    raise warning 'FALLO [resumen]: los totales por metodo estan mal: %', v_rt->'totales';
    v_fallo := true;
  end if;

  -- Consumo de dueños, en su propia clave
  if (v_rt->'cortesias'->>'total')::numeric <> 1500 then
    raise warning 'FALLO [resumen]: cortesias.total = %, esperado 1500', v_rt->'cortesias'->>'total';
    v_fallo := true;
  end if;
  if (v_rt->'cortesias'->>'cantidad')::int <> 3 then
    raise warning 'FALLO [resumen]: cortesias.cantidad = %, esperado 3', v_rt->'cortesias'->>'cantidad';
    v_fallo := true;
  end if;
  if jsonb_array_length(v_rt->'cortesias'->'cuentas') <> 3 then
    raise warning 'FALLO [resumen]: el listado de auditoria trae %, esperado 3',
      jsonb_array_length(v_rt->'cortesias'->'cuentas');
    v_fallo := true;
  end if;
  -- El listado de auditoria identifica la mesa por nombre.
  if not exists (
    select 1 from jsonb_array_elements(v_rt->'cortesias'->'cuentas') c
    where c->>'mesa' = 'ZZ Cortesia Prueba'
  ) then
    raise warning 'FALLO [resumen]: el listado de auditoria no trae el nombre de la mesa: %',
      v_rt->'cortesias'->'cuentas';
    v_fallo := true;
  end if;

  -- Productos: las cortesias SI cuentan (esas unidades salieron del deposito).
  -- 10 + 10 de las ventas + 5 + 5 + 5 de las cortesias = 35.
  if (v_rt->'productos'->>'ZZ PRUEBA CORTESIA')::numeric <> 35 then
    raise warning 'FALLO [resumen]: productos = %, esperado 35 unidades (20 vendidas + 15 de cortesia)',
      v_rt->'productos';
    v_fallo := true;
  end if;

  -- =========================================================================
  -- (6.b) El mismo mes, SIN las filas de cortesia: el total no se mueve
  -- =========================================================================
  delete from historial
  where restaurante_id = v_rest
    and fecha >= v_desde and fecha < v_hasta
    and coalesce(cortesia, false);

  v_vpd_sin := ventas_por_dia(v_rest, v_desde, v_hasta, 7, v_zona);

  select sum((e->>'total')::numeric) into v_total_sin
    from jsonb_array_elements(v_vpd_sin) e;

  if v_total_sin is distinct from v_total_con then
    raise warning 'FALLO [con y sin cortesias]: el total del mes cambio: con = %, sin = %',
      v_total_con, v_total_sin;
    v_fallo := true;
  else
    raise notice 'OK [con y sin cortesias] el total del mes da % en los dos casos', v_total_con;
  end if;

  -- Sin cortesias, el dia que solo tenia consumo de dueños desaparece.
  if jsonb_array_length(v_vpd_sin) <> 2 then
    raise warning 'FALLO [con y sin cortesias]: % dias sin cortesias, esperado 2',
      jsonb_array_length(v_vpd_sin);
    v_fallo := true;
  end if;
  if (select sum((e->>'cortesia_total')::numeric) from jsonb_array_elements(v_vpd_sin) e) <> 0 then
    raise warning 'FALLO [con y sin cortesias]: quedo consumo de dueños despues de borrarlo';
    v_fallo := true;
  end if;

  v_rt := resumen_turno(v_rest, v_desde, v_hasta);
  if (v_rt->>'totalGeneral')::numeric <> 3000
     or (v_rt->>'cantidadMesas')::int <> 2
     or (v_rt->>'ticketPromedio')::numeric <> 1500 then
    raise warning 'FALLO [con y sin cortesias]: resumen_turno cambio al sacar las cortesias: total=% mesas=% ticket=%',
      v_rt->>'totalGeneral', v_rt->>'cantidadMesas', v_rt->>'ticketPromedio';
    v_fallo := true;
  end if;
  -- Lo unico que cambia: ya no hay consumo de dueños, y los productos bajan a
  -- las 20 unidades efectivamente vendidas.
  if (v_rt->'cortesias'->>'cantidad')::int <> 0
     or (v_rt->'cortesias'->>'total')::numeric <> 0 then
    raise warning 'FALLO [con y sin cortesias]: quedo cortesia en el resumen: %', v_rt->'cortesias';
    v_fallo := true;
  end if;
  if (v_rt->'productos'->>'ZZ PRUEBA CORTESIA')::numeric <> 20 then
    raise warning 'FALLO [con y sin cortesias]: productos = %, esperado 20', v_rt->'productos';
    v_fallo := true;
  end if;

  -- =========================================================================
  if v_fallo then
    raise exception 'HAY FALLOS: revisa los warnings de arriba. Nada se guardo (la transaccion se revierte).';
  end if;

  raise notice '===== CASO DE PRUEBA OK =====';
end;
$prueba$;

-- Deshace TODO: historial, pedidos, las mesas 9996/9997, la fila de
-- mesas_cortesia, el producto de prueba y el stock descontado. No queda rastro.
rollback;


-- ============================================================================
-- COMPROBACION APARTE (opcional): el total de un mes REAL no se movio
-- ============================================================================
-- Solo lectura, se puede correr sobre Rabbit. Compara el total que devuelve
-- ventas_por_dia contra la suma cruda de historial excluyendo cortesias: los
-- dos numeros tienen que ser iguales.
--
-- Cambiar las dos fechas por el mes que se quiera revisar.
/*
with ventana as (
  select
    (extract(epoch from (timestamp '2026-12-01 07:00:00' at time zone 'America/Argentina/Buenos_Aires')) * 1000)::bigint as desde,
    (extract(epoch from (timestamp '2027-01-01 07:00:00' at time zone 'America/Argentina/Buenos_Aires')) * 1000)::bigint as hasta
),
por_rpc as (
  select coalesce(sum((e->>'total')::numeric), 0) as total,
         coalesce(sum((e->>'cortesia_total')::numeric), 0) as cortesias
  from ventana v,
       jsonb_array_elements(ventas_por_dia(
         '362e62d2-d224-4004-a6ff-6df131f339c3', v.desde, v.hasta,
         7, 'America/Argentina/Buenos_Aires')) e
),
cruda as (
  select coalesce(sum(h.total) filter (where not coalesce(h.cortesia, false)), 0) as total,
         coalesce(sum(coalesce(h.total_lista, h.total)) filter (where coalesce(h.cortesia, false)), 0) as cortesias
  from historial h, ventana v
  where h.restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
    and h.fecha >= v.desde and h.fecha < v.hasta
)
select por_rpc.total      as total_rpc,
       cruda.total        as total_crudo,
       por_rpc.total = cruda.total as coinciden_total,
       por_rpc.cortesias  as cortesias_rpc,
       cruda.cortesias    as cortesias_crudo,
       por_rpc.cortesias = cruda.cortesias as coinciden_cortesias
from por_rpc, cruda;
*/
