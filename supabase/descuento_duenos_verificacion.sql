-- ============================================================================
-- VERIFICACION del descuento de dueños  -  NO deja datos (termina en rollback)
-- ============================================================================
-- Correr DESPUES de supabase/descuento_duenos.sql.
--
-- CORRE CONTRA RABBIT (362e62d2-d224-4004-a6ff-6df131f339c3), la base de
-- produccion: no hay restaurante de prueba. Lo que lo hace seguro es que TODO
-- va dentro de una transaccion que termina en ROLLBACK.
--
-- !!! POR ESO: PEGALO COMPLETO DE UNA SOLA VEZ, con el "rollback;" del final
-- !!! incluido. Si se ejecutara solo una parte, quedarian guardados en Rabbit
-- !!! el producto "ZZ PRUEBA DUENOS", las mesas 9996 y 9997, y varias ventas
-- !!! de prueba en el historial.
--
-- Mientras corre no toca ni una fila real: se crea su propio producto, sus dos
-- mesas y sus propios pedidos; las ventas con fecha fija van a marzo de 2030
-- (ventana vacia, que chequea antes de empezar) y las que pasan por
-- cerrar_cuenta quedan con la fecha de hoy pero sobre mesas que no existen
-- fuera de esta transaccion. El unico rastro que deja el rollback es que
-- avanzan los contadores de id: las secuencias no se revierten. Es inofensivo.
--
-- Igual conviene correrlo con el bar cerrado: mientras la transaccion esta
-- abierta toma locks sobre las tablas, y si queda abierta por error (sin
-- llegar al rollback) puede trabar la app.
--
-- ES EL MOZO EL QUE CIERRA: el bloque arranca vaciando los claims del JWT
-- (set_config('request.jwt.claims', '', true)), que es exactamente como se ve
-- un mozo con la anon key. Todos los cierres de abajo corren asi, sin sesion
-- de dueño: si el guard de dueño siguiera existiendo, el test fallaria entero.
--
-- QUE VERIFICA
--    1) 40% con CUALQUIER metodo (efectivo, transferencia, tarjeta).
--    2) No se acumula con el 10% de efectivo: en una mesa de dueños pagada en
--       efectivo el descuento es 40%, no 50% ni 46%.
--    3) El 10% de efectivo sigue intacto en una mesa normal.
--    4) p_cliente_soporta_descuento = false: se cobra el total de lista.
--    5) Mixto: reconcilia contra el COBRADO (60%), no contra el de lista.
--    6) El metodo "cortesia" se rechaza (solo y escondido en un mixto).
--    7) El porcentaje sale de mesas_cortesia.descuento_pct, no de una
--       constante, y descuento_duenos_pct devuelve lo mismo.
--    8) El check del rango (0..100) rechaza un 101.
--    9) Ticket: cuentas_para_imprimir devuelve la venta de dueños con
--       descuento_tipo = 'duenos', el pct correcto y mesa_nombre cargado; y una
--       venta normal con descuento de efectivo sale con 'efectivo'.
--   10) Las ventas de dueños CUENTAN como ingreso, como mesa cerrada y en el
--       ticket promedio (resumen_turno y ventas_por_dia).
--   11) Las cuentas viejas sin cobro (cortesia = true, total 0) siguen fuera de
--       todo: ingresos, mesas cerradas, dias y tickets.
--   12) consumo_duenos_por_mesa y resumen_turno.duenos: una linea por mesa con
--       lista, descuento y cobrado.
-- ============================================================================

begin;

do $prueba$
declare
  -- Rabbit (produccion). No hace falta cambiarlo: nada de lo que hace este
  -- bloque sobrevive al rollback del final.
  v_rest uuid := '362e62d2-d224-4004-a6ff-6df131f339c3';
  v_zona text := 'America/Argentina/Buenos_Aires';

  v_prod   bigint;
  v_mesa_n bigint;   -- mesa normal
  v_mesa_d bigint;   -- mesa de dueños

  v_pct_ef int;      -- porcentaje del descuento por efectivo de este restaurante

  v_casos  jsonb;
  v_caso   jsonb;
  v_mesa   bigint;
  v_nombre text;

  v_res    jsonb;
  v_hid    bigint;
  v_hid_duenos  bigint;
  v_hid_efectivo bigint;
  v_hid_vieja    bigint;

  v_total       numeric;
  v_total_lista numeric;
  v_descuento   numeric;
  v_cortesia    boolean;
  v_metodo      jsonb;
  v_suma        numeric;
  v_stock       int;

  v_esp_total     numeric;
  v_esp_descuento numeric;

  -- Ventana del mes de caja de prueba (marzo 2030: lejos de cualquier dato real)
  v_desde bigint;
  v_hasta bigint;

  v_vpd jsonb;
  v_rt  jsonb;
  v_cd  jsonb;
  v_dia jsonb;
  v_fila jsonb;

  v_fallo boolean := false;
begin
  -- =========================================================================
  -- 0) Pre-requisitos
  -- =========================================================================
  if not exists (select 1 from restaurantes where id = v_rest) then
    raise exception 'FALLO: el restaurante % no existe. Revisa el id de v_rest arriba.', v_rest;
  end if;

  if not exists (
    select 1 from information_schema.columns
    where table_name = 'mesas_cortesia' and column_name = 'descuento_pct'
  ) then
    raise exception 'FALLO: falta mesas_cortesia.descuento_pct. Corre primero supabase/descuento_duenos.sql.';
  end if;

  if to_regprocedure('public.descuento_duenos_pct(bigint, uuid)') is null then
    raise exception 'FALLO: falta descuento_duenos_pct. Corre primero supabase/descuento_duenos.sql.';
  end if;

  if to_regprocedure('public.consumo_duenos_por_mesa(uuid, bigint, bigint)') is null then
    raise exception 'FALLO: falta consumo_duenos_por_mesa. Corre primero supabase/descuento_duenos.sql.';
  end if;

  v_desde := (extract(epoch from (timestamp '2030-03-01 07:00:00' at time zone v_zona)) * 1000)::bigint;
  v_hasta := (extract(epoch from (timestamp '2030-04-01 07:00:00' at time zone v_zona)) * 1000)::bigint;

  if exists (
    select 1 from historial
    where restaurante_id = v_rest and fecha >= v_desde and fecha < v_hasta
  ) then
    raise exception 'FALLO: el restaurante % ya tiene ventas en marzo 2030. Cambia la ventana del test.', v_rest;
  end if;

  -- SIN sesion de dueño: asi se ve un mozo. Todos los cierres de abajo corren
  -- en estas condiciones.
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);

  if es_mi_restaurante(v_rest) then
    raise exception 'FALLO: es_mi_restaurante da true. El test tiene que correr como mozo (sin sesion).';
  end if;

  v_pct_ef := descuento_efectivo_pct(v_rest);
  raise notice 'Descuento por efectivo de este restaurante: %%%', v_pct_ef;

  -- Producto con precio 1: el total de lista es exactamente la cantidad de
  -- unidades, asi los numeros esperados se escriben a mano (mismo truco que
  -- descuento_efectivo_verificacion.sql).
  insert into productos (nombre, precio, stock, "stockMinimo", restaurante_id)
  values ('ZZ PRUEBA DUENOS', 1, 0, 0, v_rest)
  returning id into v_prod;

  insert into mesas (numero, estado, nombre, fija, restaurante_id)
  values (9997, 'libre', null, 1, v_rest)
  returning id into v_mesa_n;

  insert into mesas (numero, estado, nombre, fija, restaurante_id)
  values (9996, 'libre', 'ZZ Duenos Prueba', 1, v_rest)
  returning id into v_mesa_d;

  -- descuento_pct toma el default (40): es parte de lo que se verifica.
  insert into mesas_cortesia (mesa_id, restaurante_id)
  values (v_mesa_d, v_rest);

  if (select descuento_pct from mesas_cortesia where mesa_id = v_mesa_d) <> 40 then
    raise warning 'FALLO [default]: descuento_pct de una mesa nueva = %, esperado 40',
      (select descuento_pct from mesas_cortesia where mesa_id = v_mesa_d);
    v_fallo := true;
  end if;

  -- =========================================================================
  -- (1..4) Un solo metodo de pago
  -- =========================================================================
  -- cantidad == total de lista (porque el producto vale 1).
  v_casos := jsonb_build_array(
    jsonb_build_object(
      'ref', 'duenos_efectivo', 'nombre', 'DUEÑOS 100% efectivo -> 40%, NO 40+10',
      'mesa', 'duenos', 'unidades', 1000, 'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','efectivo','monto',1000)),
      'esp_descuento', 400, 'esp_total', 600
    ),
    jsonb_build_object(
      'nombre', 'DUEÑOS 100% transferencia -> 40%',
      'mesa', 'duenos', 'unidades', 1000, 'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','transferencia','monto',1000)),
      'esp_descuento', 400, 'esp_total', 600
    ),
    jsonb_build_object(
      'nombre', 'DUEÑOS 100% tarjeta -> 40%',
      'mesa', 'duenos', 'unidades', 1000, 'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','tarjeta','monto',1000)),
      'esp_descuento', 400, 'esp_total', 600
    ),
    jsonb_build_object(
      'nombre', 'DUEÑOS metodo con mayusculas y espacios: " Tarjeta "',
      'mesa', 'duenos', 'unidades', 1000, 'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo',' Tarjeta ','monto',1000)),
      'esp_descuento', 400, 'esp_total', 600
    ),
    jsonb_build_object(
      'nombre', 'DUEÑOS con cliente viejo (flag false) -> sin descuento',
      'mesa', 'duenos', 'unidades', 1000, 'flag', false,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','tarjeta','monto',1000)),
      'esp_descuento', 0, 'esp_total', 1000
    ),
    jsonb_build_object(
      'nombre', 'DUEÑOS monto falsificado (1 en vez de 1000) -> el servidor fija 600',
      'mesa', 'duenos', 'unidades', 1000, 'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','efectivo','monto',1)),
      'esp_descuento', 400, 'esp_total', 600
    ),
    jsonb_build_object(
      'ref', 'normal_efectivo', 'nombre', 'NORMAL 100% efectivo -> sigue el descuento de efectivo',
      'mesa', 'normal', 'unidades', 1000, 'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','efectivo','monto',1000)),
      'esp_descuento', round(1000 * v_pct_ef / 100.0),
      'esp_total', 1000 - round(1000 * v_pct_ef / 100.0)
    ),
    jsonb_build_object(
      'nombre', 'NORMAL 100% tarjeta -> sin descuento',
      'mesa', 'normal', 'unidades', 1000, 'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','tarjeta','monto',1000)),
      'esp_descuento', 0, 'esp_total', 1000
    )
  );

  for v_caso in select jsonb_array_elements(v_casos) loop
    v_nombre        := v_caso->>'nombre';
    v_esp_total     := (v_caso->>'esp_total')::numeric;
    v_esp_descuento := (v_caso->>'esp_descuento')::numeric;
    v_mesa          := case when v_caso->>'mesa' = 'duenos' then v_mesa_d else v_mesa_n end;

    insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id)
    values (v_mesa, v_prod, (v_caso->>'unidades')::int,
            (extract(epoch from now()) * 1000)::bigint, v_rest);

    v_res := cerrar_cuenta(v_mesa, v_rest, v_caso->'metodo_pago', (v_caso->>'flag')::boolean);
    v_hid := (v_res->>'historial_id')::bigint;

    select h.total, h.total_lista, h.descuento, h.cortesia, h.metodo_pago
      into v_total, v_total_lista, v_descuento, v_cortesia, v_metodo
      from historial h where h.id = v_hid;

    select coalesce(sum(coalesce((pg->>'monto')::numeric, 0)), 0)
      into v_suma from jsonb_array_elements(v_metodo) pg;

    if v_descuento <> v_esp_descuento then
      raise warning 'FALLO [%]: descuento = %, esperado %', v_nombre, v_descuento, v_esp_descuento;
      v_fallo := true;
    elsif v_total <> v_esp_total then
      raise warning 'FALLO [%]: total cobrado = %, esperado %', v_nombre, v_total, v_esp_total;
      v_fallo := true;
    elsif v_total_lista <> (v_caso->>'unidades')::numeric then
      raise warning 'FALLO [%]: total_lista = %, esperado %', v_nombre, v_total_lista, v_caso->>'unidades';
      v_fallo := true;
    elsif v_total_lista - v_descuento <> v_total then
      raise warning 'FALLO [%]: total_lista - descuento no da el total cobrado', v_nombre;
      v_fallo := true;
    elsif v_suma <> v_esp_total then
      -- El monto guardado en metodo_pago tiene que sumar el COBRADO.
      raise warning 'FALLO [%]: los montos de metodo_pago suman %, esperado %', v_nombre, v_suma, v_esp_total;
      v_fallo := true;
    elsif coalesce(v_cortesia, false) then
      raise warning 'FALLO [%]: la venta quedo marcada como cortesia', v_nombre;
      v_fallo := true;
    elsif jsonb_array_length(v_metodo) <> 1
       or (v_metodo->0->>'metodo') <> lower(btrim(v_caso->'metodo_pago'->0->>'metodo')) then
      raise warning 'FALLO [%]: metodo_pago guardado mal: %', v_nombre, v_metodo;
      v_fallo := true;
    else
      raise notice 'OK [%] lista=% descuento=% cobrado=%', v_nombre, v_total_lista, v_descuento, v_total;
    end if;

    -- Guardo dos ids para el test del ticket (9). Por la clave 'ref' y no por
    -- el nombre: los nombres tienen "%" y un LIKE se volveria confuso.
    if v_caso->>'ref' = 'duenos_efectivo' then
      v_hid_duenos := v_hid;
    end if;
    if v_caso->>'ref' = 'normal_efectivo' and v_esp_descuento > 0 then
      v_hid_efectivo := v_hid;
    end if;
  end loop;

  -- El stock se sigue descontando como en cualquier venta: 8 cierres de 1000.
  select stock into v_stock from productos where id = v_prod;
  if v_stock <> -8000 then
    raise warning 'FALLO [stock]: stock = %, esperado -8000', v_stock;
    v_fallo := true;
  else
    raise notice 'OK [stock] se descontaron las 8000 unidades';
  end if;

  -- =========================================================================
  -- (5) Mixto: reconcilia contra el COBRADO
  -- =========================================================================
  -- Mesa de dueños, lista 1000, cobrado 600: dos pagos que suman 600.
  insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id)
  values (v_mesa_d, v_prod, 1000, (extract(epoch from now()) * 1000)::bigint, v_rest);

  v_res := cerrar_cuenta(
    v_mesa_d, v_rest,
    jsonb_build_array(
      jsonb_build_object('metodo','efectivo','monto',300),
      jsonb_build_object('metodo','tarjeta','monto',300)
    ),
    true
  );
  v_hid := (v_res->>'historial_id')::bigint;

  select h.total, h.total_lista, h.descuento, h.metodo_pago
    into v_total, v_total_lista, v_descuento, v_metodo
    from historial h where h.id = v_hid;

  if v_total <> 600 or v_descuento <> 400 or v_total_lista <> 1000 then
    raise warning 'FALLO [mixto dueños]: lista=% descuento=% total=%, esperado 1000/400/600',
      v_total_lista, v_descuento, v_total;
    v_fallo := true;
  elsif jsonb_array_length(v_metodo) <> 2 then
    raise warning 'FALLO [mixto dueños]: se perdieron los metodos del mixto: %', v_metodo;
    v_fallo := true;
  else
    raise notice 'OK [mixto dueños] dos pagos de 300 contra un cobrado de 600';
  end if;

  -- Mismo caso pero con los pagos sumando el total de LISTA: tiene que fallar.
  insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id)
  values (v_mesa_d, v_prod, 1000, (extract(epoch from now()) * 1000)::bigint, v_rest);
  begin
    v_res := cerrar_cuenta(
      v_mesa_d, v_rest,
      jsonb_build_array(
        jsonb_build_object('metodo','efectivo','monto',500),
        jsonb_build_object('metodo','tarjeta','monto',500)
      ),
      true
    );
    raise warning 'FALLO [mixto dueños descuadrado]: se acepto un mixto que suma el total de lista (1000) en vez del cobrado (600)';
    v_fallo := true;
  exception when others then
    raise notice 'OK [mixto dueños descuadrado] rechazado: %', sqlerrm;
  end;

  -- El caso rechazado dejo sus 1000 unidades cargadas (el insert de los
  -- pedidos esta FUERA del bloque que captura la excepcion, asi que no se
  -- revirtio): se cierra bien para dejar la mesa limpia.
  v_res := cerrar_cuenta(
    v_mesa_d, v_rest,
    jsonb_build_array(jsonb_build_object('metodo','efectivo','monto',600)),
    true
  );
  if exists (select 1 from pedidos where mesa_id = v_mesa_d) then
    raise warning 'FALLO [mixto dueños descuadrado]: quedaron pedidos despues de limpiar la mesa';
    v_fallo := true;
  end if;

  -- En una mesa normal el mixto sigue reconciliando contra el total de lista
  -- (que ahi es igual al cobrado, porque el mixto nunca lleva descuento).
  insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id)
  values (v_mesa_n, v_prod, 1000, (extract(epoch from now()) * 1000)::bigint, v_rest);
  v_res := cerrar_cuenta(
    v_mesa_n, v_rest,
    jsonb_build_array(
      jsonb_build_object('metodo','efectivo','monto',400),
      jsonb_build_object('metodo','tarjeta','monto',600)
    ),
    true
  );
  v_hid := (v_res->>'historial_id')::bigint;
  select h.total, h.descuento into v_total, v_descuento from historial h where h.id = v_hid;
  if v_total <> 1000 or v_descuento <> 0 then
    raise warning 'FALLO [mixto normal]: total=% descuento=%, esperado 1000/0', v_total, v_descuento;
    v_fallo := true;
  else
    raise notice 'OK [mixto normal] sin cambios respecto de hoy';
  end if;

  -- =========================================================================
  -- (6) El metodo "cortesia" ya no existe
  -- =========================================================================
  insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id)
  values (v_mesa_d, v_prod, 1000, (extract(epoch from now()) * 1000)::bigint, v_rest);

  begin
    v_res := cerrar_cuenta(
      v_mesa_d, v_rest,
      jsonb_build_array(jsonb_build_object('metodo','cortesia','monto',0)),
      true
    );
    raise warning 'FALLO [cortesia rechazada]: se acepto el metodo cortesia en una mesa de dueños';
    v_fallo := true;
  exception when others then
    raise notice 'OK [cortesia rechazada] %', sqlerrm;
  end;

  begin
    v_res := cerrar_cuenta(
      v_mesa_d, v_rest,
      jsonb_build_array(
        jsonb_build_object('metodo','efectivo','monto',600),
        jsonb_build_object('metodo','cortesia','monto',0)
      ),
      true
    );
    raise warning 'FALLO [cortesia en mixto]: se acepto el metodo cortesia escondido en un mixto';
    v_fallo := true;
  exception when others then
    raise notice 'OK [cortesia en mixto] rechazado';
  end;

  -- =========================================================================
  -- (7) El porcentaje sale de la tabla, no de una constante
  -- =========================================================================
  if descuento_duenos_pct(v_mesa_d, v_rest) <> 40 then
    raise warning 'FALLO [pct]: descuento_duenos_pct de la mesa de dueños = %, esperado 40',
      descuento_duenos_pct(v_mesa_d, v_rest);
    v_fallo := true;
  end if;
  if descuento_duenos_pct(v_mesa_n, v_rest) <> 0 then
    raise warning 'FALLO [pct]: descuento_duenos_pct de una mesa normal = %, esperado 0',
      descuento_duenos_pct(v_mesa_n, v_rest);
    v_fallo := true;
  end if;

  update mesas_cortesia set descuento_pct = 25 where mesa_id = v_mesa_d;

  if descuento_duenos_pct(v_mesa_d, v_rest) <> 25 then
    raise warning 'FALLO [pct]: despues de poner 25, descuento_duenos_pct devuelve %',
      descuento_duenos_pct(v_mesa_d, v_rest);
    v_fallo := true;
  end if;

  -- Los pedidos del caso rechazado de (6) siguen cargados: 1000 unidades.
  v_res := cerrar_cuenta(
    v_mesa_d, v_rest,
    jsonb_build_array(jsonb_build_object('metodo','tarjeta','monto',1000)),
    true
  );
  v_hid := (v_res->>'historial_id')::bigint;
  select h.total, h.descuento into v_total, v_descuento from historial h where h.id = v_hid;
  if v_descuento <> 250 or v_total <> 750 then
    raise warning 'FALLO [pct 25]: descuento=% total=%, esperado 250/750 (el 25%% de la tabla)',
      v_descuento, v_total;
    v_fallo := true;
  else
    raise notice 'OK [pct 25] el porcentaje sale de mesas_cortesia.descuento_pct';
  end if;

  -- (8) El check del rango
  begin
    update mesas_cortesia set descuento_pct = 101 where mesa_id = v_mesa_d;
    raise warning 'FALLO [check]: se acepto descuento_pct = 101';
    v_fallo := true;
  exception when others then
    raise notice 'OK [check] 101 rechazado por el check del rango';
  end;

  -- Vuelve a 40 para el test del ticket.
  update mesas_cortesia set descuento_pct = 40 where mesa_id = v_mesa_d;

  -- =========================================================================
  -- (9) Ticket
  -- =========================================================================
  -- Una cuenta vieja sin cobro, con fecha de hoy, para confirmar que sigue sin
  -- imprimirse.
  insert into historial (mesa_id, restaurante_id, total, total_lista, descuento,
                         fecha, detalle, metodo_pago, cortesia)
  values (v_mesa_d, v_rest, 0, 500, 500,
          (extract(epoch from now()) * 1000)::bigint,
          jsonb_build_array(jsonb_build_object('nombre','ZZ PRUEBA DUENOS','cantidad',500,'precio',1)),
          jsonb_build_array(jsonb_build_object('metodo','cortesia','monto',0)),
          true)
  returning id into v_hid_vieja;

  v_res := cuentas_para_imprimir(v_rest);

  select e into v_fila from jsonb_array_elements(v_res) e
    where (e->>'id')::bigint = v_hid_duenos;
  if v_fila is null then
    raise warning 'FALLO [ticket]: la venta de dueños NO aparece en cuentas_para_imprimir';
    v_fallo := true;
  elsif v_fila->>'descuento_tipo' <> 'duenos' then
    raise warning 'FALLO [ticket]: descuento_tipo = %, esperado duenos', v_fila->>'descuento_tipo';
    v_fallo := true;
  elsif (v_fila->>'descuento_pct')::int <> 40 then
    raise warning 'FALLO [ticket]: descuento_pct = %, esperado 40', v_fila->>'descuento_pct';
    v_fallo := true;
  elsif v_fila->>'mesa_nombre' <> 'ZZ Duenos Prueba' then
    raise warning 'FALLO [ticket]: mesa_nombre = %, esperado el nombre de la mesa', v_fila->>'mesa_nombre';
    v_fallo := true;
  else
    raise notice 'OK [ticket dueños] tipo=% pct=% mesa=%',
      v_fila->>'descuento_tipo', v_fila->>'descuento_pct', v_fila->>'mesa_nombre';
  end if;

  if v_pct_ef > 0 then
    select e into v_fila from jsonb_array_elements(v_res) e
      where (e->>'id')::bigint = v_hid_efectivo;
    if v_fila is null then
      raise warning 'FALLO [ticket]: la venta normal con descuento de efectivo no aparece';
      v_fallo := true;
    elsif v_fila->>'descuento_tipo' <> 'efectivo' then
      raise warning 'FALLO [ticket]: la venta normal salio con descuento_tipo = %, esperado efectivo',
        v_fila->>'descuento_tipo';
      v_fallo := true;
    elsif (v_fila->>'descuento_pct')::int <> v_pct_ef then
      raise warning 'FALLO [ticket]: la venta normal salio con pct = %, esperado %',
        v_fila->>'descuento_pct', v_pct_ef;
      v_fallo := true;
    else
      raise notice 'OK [ticket efectivo] tipo=efectivo pct=%', v_pct_ef;
    end if;
  end if;

  if exists (
    select 1 from jsonb_array_elements(v_res) e where (e->>'id')::bigint = v_hid_vieja
  ) then
    raise warning 'FALLO [ticket]: una cuenta vieja sin cobro aparece para imprimir';
    v_fallo := true;
  else
    raise notice 'OK [ticket] las cuentas viejas sin cobro no se imprimen';
  end if;

  -- =========================================================================
  -- (10..12) Agregados: las de dueños cuentan, las viejas no
  -- =========================================================================
  -- Filas con fecha fija en marzo 2030, para controlar los dias de caja:
  --   10/03: dueños 1000 -> 600 cobrado   +   normal 2000 cobrado
  --   11/03: dueños 1000 -> 600 cobrado
  --   10/03: una cuenta VIEJA sin cobro (total 0, cortesia = true)
  -- Esperado: 3200 cobrado, 3 cuentas, 2 dias.
  insert into historial (mesa_id, restaurante_id, total, total_lista, descuento,
                         fecha, detalle, metodo_pago, cortesia)
  select
    case when m.es_duenos then v_mesa_d else v_mesa_n end,
    v_rest, m.total, m.total_lista, m.total_lista - m.total,
    (extract(epoch from (m.cuando at time zone v_zona)) * 1000)::bigint,
    jsonb_build_array(jsonb_build_object(
      'nombre','ZZ PRUEBA DUENOS','cantidad',m.unidades,'precio',1)),
    jsonb_build_array(jsonb_build_object('metodo', m.metodo, 'monto', m.total)),
    m.cortesia
  from (values
    (timestamp '2030-03-10 10:00:00',  600::numeric, 1000::numeric, 'efectivo', 10, true,  false),
    (timestamp '2030-03-10 11:00:00', 2000::numeric, 2000::numeric, 'tarjeta',  20, false, false),
    (timestamp '2030-03-11 10:00:00',  600::numeric, 1000::numeric, 'tarjeta',  10, true,  false),
    (timestamp '2030-03-10 12:00:00',    0::numeric,  500::numeric, 'cortesia',  5, true,  true)
  ) as m(cuando, total, total_lista, metodo, unidades, es_duenos, cortesia);

  -- ventas_por_dia
  v_vpd := ventas_por_dia(v_rest, v_desde, v_hasta, 7, v_zona);
  raise notice 'ventas_por_dia: %', jsonb_pretty(v_vpd);

  if jsonb_array_length(v_vpd) <> 2 then
    raise warning 'FALLO [por dia]: % dias, esperado 2 (la cuenta vieja no crea dia)',
      jsonb_array_length(v_vpd);
    v_fallo := true;
  end if;
  if (select coalesce(sum((e->>'total')::numeric),0) from jsonb_array_elements(v_vpd) e) <> 3200 then
    raise warning 'FALLO [por dia]: total del mes = %, esperado 3200',
      (select sum((e->>'total')::numeric) from jsonb_array_elements(v_vpd) e);
    v_fallo := true;
  end if;
  if (select coalesce(sum((e->>'cuentas')::int),0) from jsonb_array_elements(v_vpd) e) <> 3 then
    raise warning 'FALLO [por dia]: cuentas del mes = %, esperado 3',
      (select sum((e->>'cuentas')::int) from jsonb_array_elements(v_vpd) e);
    v_fallo := true;
  end if;

  select e into v_dia from jsonb_array_elements(v_vpd) e where e->>'fecha' = '2030-03-10';
  if v_dia is null then
    raise warning 'FALLO [por dia]: falta el dia 2030-03-10';
    v_fallo := true;
  elsif (v_dia->>'total')::numeric <> 2600
     or (v_dia->>'cuentas')::int <> 2
     or (v_dia->>'efectivo')::numeric <> 600
     or (v_dia->>'tarjeta')::numeric <> 2000
     or (v_dia->>'otros')::numeric <> 0 then
    raise warning 'FALLO [por dia] 10/03 mal: %', v_dia;
    v_fallo := true;
  else
    raise notice 'OK [por dia] la venta de dueños cuenta como ingreso del dia';
  end if;

  -- resumen_turno
  v_rt := resumen_turno(v_rest, v_desde, v_hasta);
  raise notice 'resumen_turno: %', jsonb_pretty(v_rt);

  if (v_rt->>'totalGeneral')::numeric <> 3200 then
    raise warning 'FALLO [resumen]: totalGeneral = %, esperado 3200', v_rt->>'totalGeneral';
    v_fallo := true;
  end if;
  if (v_rt->>'cantidadMesas')::int <> 3 then
    raise warning 'FALLO [resumen]: cantidadMesas = %, esperado 3 (las de dueños cuentan, la vieja no)',
      v_rt->>'cantidadMesas';
    v_fallo := true;
  end if;
  -- round(3200/3) = 1067
  if (v_rt->>'ticketPromedio')::numeric <> 1067 then
    raise warning 'FALLO [resumen]: ticketPromedio = %, esperado 1067', v_rt->>'ticketPromedio';
    v_fallo := true;
  end if;
  if (v_rt->'totales'->>'efectivo')::numeric <> 600
     or (v_rt->'totales'->>'tarjeta')::numeric <> 2600 then
    raise warning 'FALLO [resumen]: totales por metodo mal: %', v_rt->'totales';
    v_fallo := true;
  end if;
  if jsonb_array_length(v_rt->'cuentas') <> 3 then
    raise warning 'FALLO [resumen]: el listado trae % cuentas, esperado 3', jsonb_array_length(v_rt->'cuentas');
    v_fallo := true;
  end if;
  -- Los productos de la cuenta vieja sin cobro tampoco cuentan: 10 + 20 + 10 = 40
  if (v_rt->'productos'->>'ZZ PRUEBA DUENOS')::numeric <> 40 then
    raise warning 'FALLO [resumen]: productos = %, esperado 40 unidades', v_rt->'productos';
    v_fallo := true;
  end if;

  -- resumen_turno.duenos
  if jsonb_array_length(v_rt->'duenos') <> 1 then
    raise warning 'FALLO [resumen duenos]: % lineas, esperado 1', jsonb_array_length(v_rt->'duenos');
    v_fallo := true;
  else
    v_fila := v_rt->'duenos'->0;
    if v_fila->>'mesa' <> 'ZZ Duenos Prueba'
       or (v_fila->>'cuentas')::int <> 2
       or (v_fila->>'total_lista')::numeric <> 2000
       or (v_fila->>'descuento')::numeric <> 800
       or (v_fila->>'cobrado')::numeric <> 1200 then
      raise warning 'FALLO [resumen duenos]: %, esperado mesa/2/2000/800/1200', v_fila;
      v_fallo := true;
    else
      raise notice 'OK [resumen duenos] %', v_fila;
    end if;
  end if;

  -- consumo_duenos_por_mesa
  v_cd := consumo_duenos_por_mesa(v_rest, v_desde, v_hasta);
  raise notice 'consumo_duenos_por_mesa: %', jsonb_pretty(v_cd);

  if jsonb_array_length(v_cd) <> 1 then
    raise warning 'FALLO [consumo por mesa]: % filas, esperado 1', jsonb_array_length(v_cd);
    v_fallo := true;
  else
    v_fila := v_cd->0;
    if v_fila->>'mesa' <> 'ZZ Duenos Prueba'
       or (v_fila->>'cuentas')::int <> 2
       or (v_fila->>'total_lista')::numeric <> 2000
       or (v_fila->>'descuento')::numeric <> 800
       or (v_fila->>'cobrado')::numeric <> 1200 then
      raise warning 'FALLO [consumo por mesa]: %, esperado mesa/2/2000/800/1200', v_fila;
      v_fallo := true;
    elsif (v_fila->>'cobrado')::numeric
          <> (v_fila->>'total_lista')::numeric - (v_fila->>'descuento')::numeric then
      raise warning 'FALLO [consumo por mesa]: cobrado no es lista - descuento: %', v_fila;
      v_fallo := true;
    else
      raise notice 'OK [consumo por mesa] %', v_fila;
    end if;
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
-- COMPROBACION APARTE (opcional): cuentas viejas sin cobro que quedaron
-- ============================================================================
-- Solo lectura, se puede correr sobre Rabbit. Son las cuentas del periodo de
-- cortesia: quedan excluidas para siempre de ingresos, mesas cerradas y
-- tickets, sin borrarse ni recalcularse.
/*
select count(*)                                  as cuentas,
       coalesce(sum(coalesce(total_lista, 0)), 0) as consumido_a_lista,
       min(to_timestamp(fecha/1000) at time zone 'America/Argentina/Buenos_Aires') as primera,
       max(to_timestamp(fecha/1000) at time zone 'America/Argentina/Buenos_Aires') as ultima
from historial
where restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
  and coalesce(cortesia, false);
*/
