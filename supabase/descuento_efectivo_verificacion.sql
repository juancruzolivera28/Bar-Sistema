-- ============================================================================
-- Verificacion del descuento por efectivo (cerrar_cuenta)  -  NO deja datos
-- ============================================================================
-- Correr DESPUES de supabase/descuento_efectivo.sql.
--
-- !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
-- IMPORTANTE: este script ABRE una transaccion y termina en ROLLBACK, asi que
-- no deja ninguna fila: ni historial, ni la mesa de prueba, ni el producto de
-- prueba, ni el stock descontado. Pero NO LO CORRAS A MEDIAS ni cambies el
-- rollback final por un commit. Pegalo COMPLETO de una sola vez.
--
-- Usalo con el id del restaurante DE PRUEBA. No hace falta correrlo contra
-- Rabbit: la aritmetica no depende del restaurante, solo del porcentaje, y el
-- caso "Rabbit tiene 10%" se verifica en el bloque 1 sin escribir nada.
-- !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
--
-- Cubre, con valores a mano:
--   100% efectivo / 100% tarjeta / 100% transferencia / mixto con efectivo /
--   total de lista impar (redondeo) / restaurante excluido / cliente viejo
--   (sin el 4to parametro) / metodo con mayusculas y espacios /
--   monto falsificado por el cliente / pagos mixtos que no suman.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- BLOQUE 1: el porcentaje por restaurante. Solo lee, no escribe nada.
-- ----------------------------------------------------------------------------
do $$
declare
  v_rabbit     uuid := '362e62d2-d224-4004-a6ff-6df131f339c3';  -- Rabbit
  v_vuelos     uuid := '6b6a9ff9-4a10-4e95-9474-c6feb6a5307f';  -- Vuelos Bar
  v_cualquiera uuid := '11111111-2222-3333-4444-555555555555';  -- inexistente
begin
  if descuento_efectivo_pct(v_rabbit) <> 10 then
    raise exception 'FALLO: Rabbit deberia tener 10%%, tiene %',
      descuento_efectivo_pct(v_rabbit);
  end if;

  -- Caso "restaurante excluido": Vuelos Bar y cualquier restaurante que no
  -- este en la lista de permitidos tienen que dar 0.
  if descuento_efectivo_pct(v_vuelos) <> 0 then
    raise exception 'FALLO: Vuelos Bar deberia tener 0%%, tiene %',
      descuento_efectivo_pct(v_vuelos);
  end if;
  if descuento_efectivo_pct(v_cualquiera) <> 0 then
    raise exception 'FALLO: un restaurante fuera de la lista deberia tener 0%%, tiene %',
      descuento_efectivo_pct(v_cualquiera);
  end if;
  if descuento_efectivo_pct(null) <> 0 then
    raise exception 'FALLO: restaurante null deberia dar 0';
  end if;

  raise notice 'OK bloque 1 - porcentaje por restaurante (Rabbit 10, excluidos 0)';
end;
$$;


-- ----------------------------------------------------------------------------
-- BLOQUE 2: cerrar_cuenta de punta a punta, contra el restaurante de prueba.
-- ----------------------------------------------------------------------------
begin;

do $$
declare
  -- <<<<<<<<<< PONER ACA EL ID DEL RESTAURANTE DE PRUEBA >>>>>>>>>>
  -- Tiene que estar en la lista de permitidos de descuento_efectivo_pct para
  -- que los casos con descuento den != 0.
  v_rest  uuid := '00000000-0000-0000-0000-000000000000';

  v_pct    int;
  v_mesa   bigint;
  v_prod   bigint;
  v_casos  jsonb;
  v_caso   jsonb;
  v_res    jsonb;
  v_hid    bigint;

  v_total       numeric;
  v_total_lista numeric;
  v_descuento   numeric;
  v_metodo      jsonb;
  v_suma        numeric;

  v_esp_total     numeric;
  v_esp_descuento numeric;
  v_nombre        text;
  v_fallo         boolean := false;
begin
  if not exists (select 1 from restaurantes where id = v_rest) then
    raise exception 'FALLO: el restaurante % no existe. Pone el id del restaurante de prueba arriba.', v_rest;
  end if;

  v_pct := descuento_efectivo_pct(v_rest);
  if v_pct <> 10 then
    raise exception 'FALLO: el restaurante de prueba da %%%, se esperaba 10%%. Agregalo a la lista de permitidos de descuento_efectivo_pct.', v_pct;
  end if;

  -- Producto de prueba con precio 1: asi el total de lista es exactamente la
  -- cantidad de unidades y los numeros esperados se escriben a mano sin
  -- multiplicar nada.
  insert into productos (nombre, precio, stock, "stockMinimo", restaurante_id)
  values ('ZZ PRUEBA DESCUENTO', 1, 0, 0, v_rest)
  returning id into v_prod;

  insert into mesas (numero, estado, restaurante_id)
  values (9999, 'libre', v_rest)
  returning id into v_mesa;

  -- cantidad == total de lista (porque precio = 1)
  v_casos := jsonb_build_array(
    jsonb_build_object(
      'nombre', '100% efectivo',
      'cantidad', 10000,
      'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','efectivo','monto',10000)),
      'esp_descuento', 1000, 'esp_total', 9000
    ),
    jsonb_build_object(
      'nombre', '100% tarjeta',
      'cantidad', 10000,
      'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','tarjeta','monto',10000)),
      'esp_descuento', 0, 'esp_total', 10000
    ),
    jsonb_build_object(
      'nombre', '100% transferencia',
      'cantidad', 10000,
      'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','transferencia','monto',10000)),
      'esp_descuento', 0, 'esp_total', 10000
    ),
    jsonb_build_object(
      'nombre', 'mixto efectivo + tarjeta (sin descuento ni sobre la parte en efectivo)',
      'cantidad', 10000,
      'flag', true,
      'metodo_pago', jsonb_build_array(
        jsonb_build_object('metodo','efectivo','monto',5000),
        jsonb_build_object('metodo','tarjeta','monto',5000)
      ),
      'esp_descuento', 0, 'esp_total', 10000
    ),
    jsonb_build_object(
      'nombre', 'total de lista impar: 10005 * 10 / 100 = 1000.5 -> round 1001',
      'cantidad', 10005,
      'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','efectivo','monto',10005)),
      'esp_descuento', 1001, 'esp_total', 9004
    ),
    jsonb_build_object(
      'nombre', 'cliente viejo (p_cliente_soporta_descuento = false)',
      'cantidad', 10000,
      'flag', false,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','efectivo','monto',10000)),
      'esp_descuento', 0, 'esp_total', 10000
    ),
    jsonb_build_object(
      'nombre', 'metodo con mayusculas y espacios: " Efectivo "',
      'cantidad', 10000,
      'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo',' Efectivo ','monto',10000)),
      'esp_descuento', 1000, 'esp_total', 9000
    ),
    jsonb_build_object(
      'nombre', 'ADVERSARIAL: un solo metodo con monto falsificado (1 en vez de 10000)',
      'cantidad', 10000,
      'flag', true,
      'metodo_pago', jsonb_build_array(jsonb_build_object('metodo','efectivo','monto',1)),
      'esp_descuento', 1000, 'esp_total', 9000
    )
  );

  for v_caso in select jsonb_array_elements(v_casos) loop
    v_nombre        := v_caso->>'nombre';
    v_esp_total     := (v_caso->>'esp_total')::numeric;
    v_esp_descuento := (v_caso->>'esp_descuento')::numeric;

    insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id)
    values (v_mesa, v_prod, (v_caso->>'cantidad')::int,
            (extract(epoch from now()) * 1000)::bigint, v_rest);

    v_res := cerrar_cuenta(v_mesa, v_rest, v_caso->'metodo_pago', (v_caso->>'flag')::boolean);
    v_hid := (v_res->>'historial_id')::bigint;

    select h.total, h.total_lista, h.descuento, h.metodo_pago
      into v_total, v_total_lista, v_descuento, v_metodo
      from historial h where h.id = v_hid;

    select coalesce(sum(coalesce((pg->>'monto')::numeric, 0)), 0)
      into v_suma
      from jsonb_array_elements(v_metodo) pg;

    if v_descuento <> v_esp_descuento then
      raise warning 'FALLO [%]: descuento = %, esperado %', v_nombre, v_descuento, v_esp_descuento;
      v_fallo := true;
    elsif v_total <> v_esp_total then
      raise warning 'FALLO [%]: total cobrado = %, esperado %', v_nombre, v_total, v_esp_total;
      v_fallo := true;
    elsif v_total_lista <> (v_caso->>'cantidad')::numeric then
      raise warning 'FALLO [%]: total_lista = %, esperado %', v_nombre, v_total_lista, v_caso->>'cantidad';
      v_fallo := true;
    elsif v_total_lista - v_descuento <> v_total then
      raise warning 'FALLO [%]: total_lista - descuento (%) no da total (%)',
        v_nombre, v_total_lista - v_descuento, v_total;
      v_fallo := true;
    elsif v_suma <> v_esp_total then
      -- Requisito: el monto guardado en metodo_pago tiene que sumar el cobrado.
      raise warning 'FALLO [%]: los montos de metodo_pago suman %, esperado %', v_nombre, v_suma, v_esp_total;
      v_fallo := true;
    else
      raise notice 'OK [%] lista=% descuento=% cobrado=% metodo_pago suma=%',
        v_nombre, v_total_lista, v_descuento, v_total, v_suma;
    end if;
  end loop;

  -- Caso adversarial que DEBE fallar: pagos mixtos que no suman el total.
  insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id)
  values (v_mesa, v_prod, 10000, (extract(epoch from now()) * 1000)::bigint, v_rest);
  begin
    v_res := cerrar_cuenta(
      v_mesa, v_rest,
      jsonb_build_array(
        jsonb_build_object('metodo','efectivo','monto',1),
        jsonb_build_object('metodo','tarjeta','monto',1)
      ),
      true
    );
    raise warning 'FALLO [ADVERSARIAL mixto descuadrado]: se guardo la venta y tendria que haber sido rechazada';
    v_fallo := true;
  exception when others then
    raise notice 'OK [ADVERSARIAL mixto descuadrado] rechazado: %', sqlerrm;
  end;

  -- El normalizado del metodo tambien se guarda limpio (sin espacios ni
  -- mayusculas), para que resumen_turno lo sume en el total de efectivo.
  if exists (
    select 1 from historial h
    cross join lateral jsonb_array_elements(h.metodo_pago) pg
    where h.restaurante_id = v_rest
      and h.mesa_id = v_mesa
      and (pg->>'metodo') <> lower(btrim(pg->>'metodo'))
  ) then
    raise warning 'FALLO: quedo un metodo de pago sin normalizar en historial';
    v_fallo := true;
  end if;

  if v_fallo then
    raise exception 'HAY FALLOS: revisa los warnings de arriba. Nada se guardo (la transaccion se revierte).';
  end if;

  raise notice '===== TODOS LOS CASOS OK =====';
end;
$$;

-- Deshace TODO lo del bloque 2: historial, mesa 9999, producto de prueba y el
-- stock descontado. No queda ningun rastro.
rollback;
