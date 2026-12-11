-- ============================================================================
-- VERIFICACION de la promo horaria  -  NO deja datos (termina en rollback)
-- ============================================================================
-- Correr DESPUES de supabase/promo_horaria.sql y ANTES del seed (no depende de
-- el: se crea su propia configuracion adentro de la transaccion).
--
-- CORRE CONTRA RABBIT (362e62d2-d224-4004-a6ff-6df131f339c3), la base de
-- produccion: no hay restaurante de prueba. Lo que lo hace seguro es que TODO
-- va dentro de una transaccion que termina en ROLLBACK.
--
-- !!! POR ESO: PEGALO COMPLETO DE UNA SOLA VEZ, con el "rollback;" del final
-- !!! incluido. Si se ejecutara solo una parte quedarian guardados en Rabbit los
-- !!! productos "ZZ PROMO ...", las mesas 9994 y 9995, una fila en
-- !!! promo_horaria (o sea LA PROMO PRENDIDA) y varias ventas de prueba.
--
-- No toca ninguna fila real: crea sus propios productos, mesas y pedidos. La
-- fila de promo_horaria se inserta con "on conflict do update", asi que si el
-- seed ya hubiera corrido, el rollback devuelve la configuracion original. El
-- unico rastro que queda son los contadores de id, que no se revierten.
--
-- NO TOCA NI LEE OTROS RESTAURANTES: donde hace falta un "restaurante
-- equivocado" se usa un uuid inexistente, no Vuelos Bar.
--
-- INDEPENDIENTE DEL RELOJ: la ventana horaria se prueba con promo_aplica_en,
-- que recibe el instante por parametro. Para las pruebas que pasan por
-- pedido_agregar (que usa now()) se fuerza el resultado con una ventana de
-- 00:00 a 23:59 -- que contiene cualquier hora -- o apagando la promo, nunca
-- dependiendo de a que hora se corra esto.
--
-- QUE VERIFICA
--    1) Ventana: 18:59:59 fuera, 19:00:00 dentro, 20:30:59 dentro, 20:31:00
--       fuera. Mas: restaurante sin fila de config, producto no elegible, otro
--       restaurante y promo desactivada.
--    2) pedido_agregar sella en_promo con el reloj del SERVIDOR.
--    3) Dos llamadas dan cantidad +2 en UNA fila, y el indice unico rechaza un
--       insert duplicado hecho a mano (la garantia estructural).
--    4) pedido_agregar y pedido_quitar rechazan el restaurante equivocado, la
--       mesa ajena y el producto ajeno.
--    5) pedido_quitar baja de a uno y BORRA la fila al llegar a 0.
--    6) Una cuenta con filas con y sin promo del MISMO producto: el 25% va solo
--       sobre la base en promo y el resto queda a precio de lista.
--    7) El stock se descuenta una vez por unidad, sumando las dos filas.
--    8) El detalle guardado conserva en_promo por item.
--    9) Prioridad dueños > promo > efectivo, una sola, sin acumular.
--   10) Mixto, transferencia y tarjeta: sin promo. El mixto reconcilia contra el
--       total COBRADO.
--   11) historial sella descuento_tipo, descuento_pct y promo_base.
--   12) cuentas_para_imprimir usa lo sellado y lo infiere en las filas viejas.
-- ============================================================================

begin;

do $prueba$
declare
  -- Rabbit (produccion). No hace falta cambiarlo: nada de lo que hace este
  -- bloque sobrevive al rollback del final.
  v_rest  uuid := '362e62d2-d224-4004-a6ff-6df131f339c3';
  -- Restaurante inexistente, para los casos de "otro restaurante".
  v_otro  uuid := '00000000-0000-0000-0000-000000000000';
  v_zona  text := 'America/Argentina/Buenos_Aires';

  v_prod_si  bigint;   -- producto elegible
  v_prod_no  bigint;   -- producto NO elegible
  v_mesa_n   bigint;   -- mesa normal
  v_mesa_d   bigint;   -- mesa de dueños

  v_pct_ef   int;
  v_pct_duenos int;

  v_r        jsonb;
  v_fila_promo  bigint;
  v_fila_normal bigint;
  v_hid      bigint;

  v_cantidad     int;
  v_total        numeric;
  v_total_lista  numeric;
  v_descuento    numeric;
  v_tipo         text;
  v_pct          int;
  v_promo_base   numeric;
  v_metodo       jsonb;
  v_detalle      jsonb;
  v_stock        int;
  v_item         jsonb;
  v_filas        int;
  v_nombre_rest  text;

  -- Cada fallo se acumula ACA, no solo en un raise warning: Supabase no muestra
  -- los warnings cuando la consulta termina en error, y esto termina en error a
  -- proposito (para que el rollback no quede como un exito). El raise exception
  -- final imprime v_fallos completo, asi se ve QUE fallo sin tener que mirar los
  -- logs del servidor.
  --
  -- No hay un booleano aparte: la condicion del final es v_fallos <> '', asi es
  -- imposible marcar un fallo sin dejar el mensaje -- que es justo lo que paso
  -- la primera vez que se corrio esto.
  v_fallos text := '';
  v_msg    text;

  -- Instantes fijos para la ventana (un viernes cualquiera, hora de pared de
  -- Buenos Aires convertida a timestamptz).
  v_t_185959 timestamptz := timestamp '2026-12-11 18:59:59' at time zone 'America/Argentina/Buenos_Aires';
  v_t_190000 timestamptz := timestamp '2026-12-11 19:00:00' at time zone 'America/Argentina/Buenos_Aires';
  v_t_203059 timestamptz := timestamp '2026-12-11 20:30:59' at time zone 'America/Argentina/Buenos_Aires';
  v_t_203100 timestamptz := timestamp '2026-12-11 20:31:00' at time zone 'America/Argentina/Buenos_Aires';
begin
  -- =========================================================================
  -- 0) Pre-requisitos
  -- =========================================================================
  select nombre into v_nombre_rest from restaurantes where id = v_rest;

  if v_nombre_rest is null then
    raise exception 'FALLO: el restaurante % no existe. Revisa el id de v_rest arriba.', v_rest;
  end if;

  -- Guard de identidad: el id tiene que ser el de Rabbit. Si alguien copia este
  -- archivo y cambia el uuid por el de otro bar, esto corta antes de crear
  -- productos, mesas y ventas de prueba en el lugar equivocado.
  if v_nombre_rest not ilike '%rabbit%' then
    raise exception 'FALLO: el restaurante % se llama "%" y no parece ser Rabbit. Esta verificacion es solo para Rabbit. No se modifico nada.',
      v_rest, v_nombre_rest;
  end if;
  raise notice 'Restaurante: "%"', v_nombre_rest;

  if exists (select 1 from restaurantes where id = v_otro) then
    raise exception 'FALLO: v_otro (%) existe como restaurante y tiene que ser inexistente para las pruebas de aislamiento.', v_otro;
  end if;

  if to_regclass('public.promo_horaria') is null
     or to_regprocedure('public.promo_aplica_en(uuid, bigint, timestamptz)') is null
     or to_regprocedure('public.pedido_agregar(bigint, bigint, uuid)') is null
     or to_regprocedure('public.pedido_quitar(bigint, uuid)') is null then
    raise exception 'FALLO: falta algo de supabase/promo_horaria.sql. Corre primero esa migracion.';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_name = 'pedidos' and column_name = 'en_promo'
  ) then
    raise exception 'FALLO: falta pedidos.en_promo. Corre primero supabase/promo_horaria.sql.';
  end if;

  v_pct_ef := descuento_efectivo_pct(v_rest);
  raise notice 'Descuento por efectivo de este restaurante: %%%', v_pct_ef;

  -- Dos productos de precio 1: el total de lista es la cantidad de unidades.
  insert into productos (nombre, precio, stock, "stockMinimo", restaurante_id, promo_elegible)
  values ('ZZ PROMO ELEGIBLE', 1, 0, 0, v_rest, true)
  returning id into v_prod_si;

  insert into productos (nombre, precio, stock, "stockMinimo", restaurante_id, promo_elegible)
  values ('ZZ PROMO NO ELEGIBLE', 1, 0, 0, v_rest, false)
  returning id into v_prod_no;

  insert into mesas (numero, estado, nombre, fija, restaurante_id)
  values (9995, 'libre', null, 1, v_rest) returning id into v_mesa_n;

  insert into mesas (numero, estado, nombre, fija, restaurante_id)
  values (9994, 'libre', 'ZZ Duenos Promo', 1, v_rest) returning id into v_mesa_d;

  insert into mesas_cortesia (mesa_id, restaurante_id) values (v_mesa_d, v_rest);
  select descuento_pct into v_pct_duenos from mesas_cortesia where mesa_id = v_mesa_d;

  -- Configuracion de la promo para el test. "on conflict do update" para que
  -- funcione tanto antes como despues del seed; el rollback restaura lo que
  -- hubiera.
  insert into promo_horaria (restaurante_id, descuento_pct, hora_desde, hora_hasta, zona, activa)
  values (v_rest, 25, '19:00', '20:30', v_zona, true)
  on conflict (restaurante_id) do update
  set descuento_pct = 25, hora_desde = '19:00', hora_hasta = '20:30',
      zona = v_zona, activa = true;

  -- =========================================================================
  -- (1) La ventana, con instantes fijos
  -- =========================================================================
  if promo_aplica_en(v_rest, v_prod_si, v_t_185959) then
    v_msg := format('FALLO [ventana]: 18:59:59 entro y no deberia');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if not promo_aplica_en(v_rest, v_prod_si, v_t_190000) then
    v_msg := format('FALLO [ventana]: 19:00:00 no entro y deberia');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if not promo_aplica_en(v_rest, v_prod_si, v_t_203059) then
    v_msg := format('FALLO [ventana]: 20:30:59 no entro y deberia (el minuto se trunca)');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if promo_aplica_en(v_rest, v_prod_si, v_t_203100) then
    v_msg := format('FALLO [ventana]: 20:31:00 entro y no deberia');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  -- Producto NO elegible, dentro de la ventana
  if promo_aplica_en(v_rest, v_prod_no, v_t_190000) then
    v_msg := format('FALLO [ventana]: un producto no elegible entro en la promo');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  -- Otro restaurante (sin fila de config): ni con el producto de Rabbit
  if promo_aplica_en(v_otro, v_prod_si, v_t_190000) then
    v_msg := format('FALLO [aislamiento]: la promo aplico para un restaurante sin configuracion');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  -- Producto inexistente
  if promo_aplica_en(v_rest, -1::bigint, v_t_190000) then
    v_msg := format('FALLO [ventana]: un producto inexistente entro en la promo');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  -- Promo desactivada
  update promo_horaria set activa = false where restaurante_id = v_rest;
  if promo_aplica_en(v_rest, v_prod_si, v_t_190000) then
    v_msg := format('FALLO [ventana]: la promo aplico estando desactivada');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if promo_pct(v_rest) <> 0 then
    v_msg := format('FALLO [ventana]: promo_pct devolvio %s con la promo desactivada, esperado 0', promo_pct(v_rest));
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  update promo_horaria set activa = true where restaurante_id = v_rest;

  if promo_pct(v_rest) <> 25 then
    v_msg := format('FALLO [config]: promo_pct = %s, esperado 25', promo_pct(v_rest));
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  raise notice 'OK [ventana] 18:59:59 fuera / 19:00:00 dentro / 20:30:59 dentro / 20:31:00 fuera';

  -- =========================================================================
  -- (4) Seguridad de las dos RPC
  -- =========================================================================
  -- Mesa de Rabbit con el restaurante equivocado
  begin
    v_r := pedido_agregar(v_mesa_n, v_prod_si, v_otro);
    v_msg := format('FALLO [seguridad]: pedido_agregar acepto una mesa de otro restaurante');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  exception
    -- Atrapar aca significa "paso": la operacion TENIA que ser rechazada.
    -- Pero estos errores no son un rechazo legitimo, son el test o el
    -- esquema roto, y antes se reportaban como OK.
    when undefined_function or undefined_table or undefined_column or syntax_error then
      v_msg := format('FALLO [seguridad]: no fue un rechazo legitimo (falta algo del esquema o el test esta mal): %s', sqlerrm);
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    when others then
      raise notice 'OK [seguridad] mesa ajena rechazada: %', sqlerrm;
  end;

  -- Producto que no es de este restaurante
  begin
    v_r := pedido_agregar(v_mesa_n, -1::bigint, v_rest);
    v_msg := format('FALLO [seguridad]: pedido_agregar acepto un producto que no es del restaurante');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  exception
    -- Atrapar aca significa "paso": la operacion TENIA que ser rechazada.
    -- Pero estos errores no son un rechazo legitimo, son el test o el
    -- esquema roto, y antes se reportaban como OK.
    when undefined_function or undefined_table or undefined_column or syntax_error then
      v_msg := format('FALLO [seguridad]: no fue un rechazo legitimo (falta algo del esquema o el test esta mal): %s', sqlerrm);
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    when others then
      raise notice 'OK [seguridad] producto ajeno rechazado: %', sqlerrm;
  end;

  if exists (select 1 from pedidos where mesa_id = v_mesa_n) then
    v_msg := format('FALLO [seguridad]: los rechazos dejaron pedidos cargados');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  -- =========================================================================
  -- (2) y (3) pedido_agregar: sella, suma y no duplica
  -- =========================================================================
  -- Ventana de 00:00 a 23:59: contiene cualquier hora, asi que pedido_agregar
  -- tiene que sellar true sin importar cuando se corra esto.
  update promo_horaria set hora_desde = '00:00', hora_hasta = '23:59'
  where restaurante_id = v_rest;

  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
  if (v_r->>'en_promo')::boolean is not true then
    v_msg := format('FALLO [sello]: la primera unidad no quedo en promo: %s', v_r);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if (v_r->>'cantidad')::int <> 1 then
    v_msg := format('FALLO [sello]: cantidad = %s, esperado 1', v_r->>'cantidad');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  v_fila_promo := (v_r->>'id')::bigint;

  -- Segunda llamada: misma fila, cantidad 2 (es el "+2" sin filas duplicadas).
  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
  if (v_r->>'id')::bigint <> v_fila_promo then
    v_msg := format('FALLO [+2]: la segunda llamada creo otra fila (%s vs %s)', v_r->>'id', v_fila_promo);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if (v_r->>'cantidad')::int <> 2 then
    v_msg := format('FALLO [+2]: cantidad = %s, esperado 2', v_r->>'cantidad');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  select count(*) into v_filas from pedidos
  where mesa_id = v_mesa_n and producto_id = v_prod_si;
  if v_filas <> 1 then
    v_msg := format('FALLO [+2]: quedaron %s filas del mismo producto y sello, esperado 1', v_filas);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  else
    raise notice 'OK [+2] dos llamadas dieron cantidad 2 en una sola fila';
  end if;

  -- La garantia estructural: un insert a mano con la misma clave tiene que ser
  -- rechazado por el indice unico. Esto es lo que hace imposible el "2 se
  -- vuelve 4" aunque dos dispositivos escriban a la vez.
  begin
    insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id, en_promo)
    values (v_mesa_n, v_prod_si, 1, (extract(epoch from now()) * 1000)::bigint, v_rest, true);
    v_msg := format('FALLO [indice unico]: se pudo insertar una segunda fila con (mesa, producto, en_promo) repetido');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  exception when unique_violation then
    raise notice 'OK [indice unico] insert duplicado rechazado';
  end;

  -- Ahora, con la promo apagada, el MISMO producto tiene que generar una
  -- SEGUNDA fila, sin promo. Apagarla es la forma de forzar en_promo = false
  -- sin depender de la hora.
  update promo_horaria set activa = false where restaurante_id = v_rest;

  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
  if (v_r->>'en_promo')::boolean is not false then
    v_msg := format('FALLO [sello]: con la promo apagada la fila quedo en promo: %s', v_r);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  v_fila_normal := (v_r->>'id')::bigint;
  if v_fila_normal = v_fila_promo then
    v_msg := format('FALLO [dos filas]: la unidad sin promo se sumo a la fila en promo');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  select count(*) into v_filas from pedidos
  where mesa_id = v_mesa_n and producto_id = v_prod_si;
  if v_filas <> 2 then
    v_msg := format('FALLO [dos filas]: hay %s filas del producto, esperado 2 (una con promo y una sin)', v_filas);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  else
    raise notice 'OK [dos filas] el mismo producto con y sin promo no se fusiona';
  end if;

  update promo_horaria set activa = true where restaurante_id = v_rest;

  -- =========================================================================
  -- (5) pedido_quitar
  -- =========================================================================
  -- Restaurante equivocado
  begin
    v_r := pedido_quitar(v_fila_normal, v_otro);
    v_msg := format('FALLO [seguridad]: pedido_quitar acepto el restaurante equivocado');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  exception
    -- Atrapar aca significa "paso": la operacion TENIA que ser rechazada.
    -- Pero estos errores no son un rechazo legitimo, son el test o el
    -- esquema roto, y antes se reportaban como OK.
    when undefined_function or undefined_table or undefined_column or syntax_error then
      v_msg := format('FALLO [seguridad]: no fue un rechazo legitimo (falta algo del esquema o el test esta mal): %s', sqlerrm);
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    when others then
      raise notice 'OK [seguridad] pedido_quitar con restaurante ajeno rechazado';
  end;

  -- La fila sin promo tiene 1 unidad: quitarla tiene que BORRARLA.
  v_r := pedido_quitar(v_fila_normal, v_rest);
  if (v_r->>'borrada')::boolean is not true or (v_r->>'cantidad')::int <> 0 then
    v_msg := format('FALLO [quitar]: %s, esperado borrada=true cantidad=0', v_r);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if exists (select 1 from pedidos where id = v_fila_normal) then
    v_msg := format('FALLO [quitar]: la fila sigue existiendo despues de llegar a 0');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  else
    raise notice 'OK [quitar] la fila se borro al llegar a 0';
  end if;

  -- La fila en promo tiene 2: quitar una la deja en 1 y NO la borra.
  v_r := pedido_quitar(v_fila_promo, v_rest);
  if (v_r->>'borrada')::boolean is not false or (v_r->>'cantidad')::int <> 1 then
    v_msg := format('FALLO [quitar]: %s, esperado borrada=false cantidad=1', v_r);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  -- Una fila ya borrada no se puede volver a quitar.
  begin
    v_r := pedido_quitar(v_fila_normal, v_rest);
    v_msg := format('FALLO [quitar]: se pudo quitar una fila que ya no existe');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  exception
    -- Atrapar aca significa "paso": la operacion TENIA que ser rechazada.
    -- Pero estos errores no son un rechazo legitimo, son el test o el
    -- esquema roto, y antes se reportaban como OK.
    when undefined_function or undefined_table or undefined_column or syntax_error then
      v_msg := format('FALLO [quitar]: no fue un rechazo legitimo (falta algo del esquema o el test esta mal): %s', sqlerrm);
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    when others then
      raise notice 'OK [quitar] fila inexistente rechazada';
  end;

  -- Mesa limpia antes de seguir. El bloque de arriba dejo a proposito la fila
  -- en promo con cantidad 1 (es lo que verifica: quitar una de dos no borra la
  -- fila), y pedido_agregar cae SOBRE esa misma fila por el "on conflict": sin
  -- este delete, el bloque de abajo arrancaba en 3 en vez de 2 y fallaba entero
  -- aunque la migracion estuviera bien. Cada bloque arma su propio estado.
  delete from pedidos where mesa_id = v_mesa_n;

  -- Quitar hasta el final NUNCA puede dejar una fila en 0 o negativa. Es el
  -- caso de la carrera que arreglo el "for update of p": sin el lock, dos
  -- toques simultaneos sobre una fila de cantidad 2 tomaban los dos la rama
  -- "bajar uno" y la fila quedaba en 0 sin borrarse.
  --   fila de cantidad 2 -> quitar, quitar -> borrada
  --   fila de cantidad 1 -> quitar          -> borrada
  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);   -- 1
  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);   -- 2
  v_fila_promo := (v_r->>'id')::bigint;
  if (v_r->>'cantidad')::int <> 2 then
    v_msg := format('FALLO [hasta 0]: la fila deberia tener cantidad 2, tiene %s', v_r->>'cantidad');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  v_r := pedido_quitar(v_fila_promo, v_rest);
  if (v_r->>'cantidad')::int <> 1 or (v_r->>'borrada')::boolean then
    v_msg := format('FALLO [hasta 0]: el primer quitar dio %s, esperado cantidad 1 sin borrar', v_r);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  v_r := pedido_quitar(v_fila_promo, v_rest);
  if (v_r->>'cantidad')::int <> 0 or not (v_r->>'borrada')::boolean then
    v_msg := format('FALLO [hasta 0]: el segundo quitar dio %s, esperado cantidad 0 y borrada', v_r);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);   -- fila de cantidad 1
  v_r := pedido_quitar((v_r->>'id')::bigint, v_rest);
  if not (v_r->>'borrada')::boolean then
    v_msg := format('FALLO [hasta 0]: una fila de cantidad 1 no se borro al quitarla: %s', v_r);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  if exists (select 1 from pedidos where mesa_id = v_mesa_n and cantidad <= 0) then
    v_msg := format('FALLO [hasta 0]: quedo una fila con cantidad <= 0 en la mesa');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  elsif exists (select 1 from pedidos where mesa_id = v_mesa_n) then
    v_msg := format('FALLO [hasta 0]: la mesa tendria que haber quedado vacia');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  else
    raise notice 'OK [hasta 0] quitar hasta el final borra la fila y nunca deja cantidad <= 0';
  end if;

  -- =========================================================================
  -- (6) (7) (8) (11) Cierre con filas con y sin promo
  -- =========================================================================
  -- Se arma la cuenta: 1000 unidades en promo + 500 sin promo del MISMO
  -- producto. Las cantidades se suben con un update directo (no cambia el sello)
  -- para tener numeros redondos sin llamar mil veces a la RPC.
  --   total de lista = 1500,  base en promo = 1000
  --   descuento      = 25% de 1000 = 250
  --   cobrado        = 1250
  --
  -- Este bloque crea sus DOS filas, no hereda ninguna: los numeros de arriba
  -- son exactos y una fila que sobrara de antes los correria sin que se note
  -- de donde viene el error.
  if exists (select 1 from pedidos where mesa_id = v_mesa_n) then
    v_msg := format('FALLO [promo]: la mesa no estaba vacia al empezar el bloque del cierre (quedaron filas de un bloque anterior)');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
    delete from pedidos where mesa_id = v_mesa_n;
  end if;

  -- La fila en promo (la promo esta activa y la ventana es 00:00-23:59).
  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
  v_fila_promo := (v_r->>'id')::bigint;
  if (v_r->>'en_promo')::boolean is not true then
    v_msg := format('FALLO [promo]: la fila que tenia que ir en promo no quedo sellada: %s', v_r);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  update pedidos set cantidad = 1000 where id = v_fila_promo;

  -- Y la fila sin promo del MISMO producto, apagando la promo un instante.
  update promo_horaria set activa = false where restaurante_id = v_rest;
  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
  v_fila_normal := (v_r->>'id')::bigint;
  update promo_horaria set activa = true where restaurante_id = v_rest;
  if v_fila_normal = v_fila_promo then
    v_msg := format('FALLO [promo]: la unidad sin promo se sumo a la fila en promo en vez de crear otra');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  update pedidos set cantidad = 500 where id = v_fila_normal;

  v_r := cerrar_cuenta(
    v_mesa_n, v_rest,
    jsonb_build_array(jsonb_build_object('metodo', 'efectivo', 'monto', 1250)),
    true
  );
  v_hid := (v_r->>'historial_id')::bigint;

  select h.total, h.total_lista, h.descuento, h.descuento_tipo, h.descuento_pct,
         h.promo_base, h.metodo_pago, h.detalle
    into v_total, v_total_lista, v_descuento, v_tipo, v_pct,
         v_promo_base, v_metodo, v_detalle
  from historial h where h.id = v_hid;

  if v_total_lista <> 1500 then
    v_msg := format('FALLO [promo]: total_lista = %s, esperado 1500', v_total_lista);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if v_promo_base <> 1000 then
    v_msg := format('FALLO [promo]: promo_base = %s, esperado 1000', v_promo_base);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if v_descuento <> 250 then
    v_msg := format('FALLO [promo]: descuento = %s, esperado 250 (25%% de 1000, NO de 1500)', v_descuento);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if v_total <> 1250 then
    v_msg := format('FALLO [promo]: total cobrado = %s, esperado 1250', v_total);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if v_tipo is distinct from 'promo' then
    v_msg := format('FALLO [promo]: descuento_tipo = %s, esperado promo', v_tipo);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if v_pct <> 25 then
    v_msg := format('FALLO [promo]: descuento_pct = %s, esperado 25', v_pct);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  if (v_metodo->0->>'monto')::numeric <> 1250 then
    v_msg := format('FALLO [promo]: el monto guardado en metodo_pago es %s, esperado 1250', v_metodo->0->>'monto');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  -- (8) El detalle conserva en_promo por item: dos lineas del mismo producto.
  if jsonb_array_length(v_detalle) <> 2 then
    v_msg := format('FALLO [detalle]: %s items, esperado 2 (uno en promo y uno sin)', jsonb_array_length(v_detalle));
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  select e into v_item from jsonb_array_elements(v_detalle) e
    where (e->>'en_promo')::boolean is true;
  if v_item is null or (v_item->>'cantidad')::int <> 1000 then
    v_msg := format('FALLO [detalle]: el item en promo esta mal: %s', v_item);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  select e into v_item from jsonb_array_elements(v_detalle) e
    where (e->>'en_promo')::boolean is false;
  if v_item is null or (v_item->>'cantidad')::int <> 500 then
    v_msg := format('FALLO [detalle]: el item sin promo esta mal: %s', v_item);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  -- (7) El stock bajo 1500: una vez por unidad, sumando las dos filas.
  select stock into v_stock from productos where id = v_prod_si;
  if v_stock <> -1500 then
    v_msg := format('FALLO [stock]: stock = %s, esperado -1500 (1000 + 500, una vez por unidad)', v_stock);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  if exists (select 1 from pedidos where mesa_id = v_mesa_n) then
    v_msg := format('FALLO [cierre]: quedaron pedidos sin borrar');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  raise notice 'OK [promo] lista=1500 base=1000 descuento=250 cobrado=1250 tipo=promo';

  -- =========================================================================
  -- (10) Mixto, tarjeta y transferencia: sin promo
  -- =========================================================================
  -- La mesa tiene que estar vacia: el bloque anterior la cerro. Si no lo
  -- esta, los montos de abajo saldrian corridos y el error no diria por que.
  if exists (select 1 from pedidos where mesa_id = v_mesa_n) then
    v_msg := format('FALLO [mixto]: la mesa no estaba vacia al empezar el bloque (sobraron filas de un bloque anterior)');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
    delete from pedidos where mesa_id = v_mesa_n;
  end if;
  -- Mixto en una mesa con filas en promo: NO lleva promo, y los pagos
  -- reconcilian contra el cobrado, que aca es igual al de lista (1000).
  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
  update pedidos set cantidad = 1000 where id = (v_r->>'id')::bigint;

  begin
    v_r := cerrar_cuenta(
      v_mesa_n, v_rest,
      jsonb_build_array(
        jsonb_build_object('metodo', 'efectivo', 'monto', 375),
        jsonb_build_object('metodo', 'tarjeta',  'monto', 375)
      ),
      true
    );
    v_msg := format('FALLO [mixto]: se acepto un mixto que suma 750 (como si hubiera promo) en vez de 1000');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  exception
    -- Atrapar aca significa "paso": la operacion TENIA que ser rechazada.
    -- Pero estos errores no son un rechazo legitimo, son el test o el
    -- esquema roto, y antes se reportaban como OK.
    when undefined_function or undefined_table or undefined_column or syntax_error then
      v_msg := format('FALLO [mixto]: no fue un rechazo legitimo (falta algo del esquema o el test esta mal): %s', sqlerrm);
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    when others then
      raise notice 'OK [mixto] rechazado el mixto que suma el total con promo: %', sqlerrm;
  end;

  v_r := cerrar_cuenta(
    v_mesa_n, v_rest,
    jsonb_build_array(
      jsonb_build_object('metodo', 'efectivo', 'monto', 400),
      jsonb_build_object('metodo', 'tarjeta',  'monto', 600)
    ),
    true
  );
  v_hid := (v_r->>'historial_id')::bigint;
  select h.total, h.descuento, h.descuento_tipo, h.promo_base
    into v_total, v_descuento, v_tipo, v_promo_base
  from historial h where h.id = v_hid;

  if v_total <> 1000 or v_descuento <> 0 or v_tipo is not null then
    v_msg := format('FALLO [mixto]: total=%s descuento=%s tipo=%s, esperado 1000/0/null', v_total, v_descuento, v_tipo);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;
  -- promo_base se guarda igual, para poder auditar que habia consumo elegible
  -- que se pago sin promo.
  if v_promo_base is distinct from 1000 then
    v_msg := format('FALLO [mixto]: promo_base = %s, esperado 1000 (se guarda aunque no se aplique)', v_promo_base);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  else
    raise notice 'OK [mixto] sin promo, reconcilia contra el cobrado, y queda promo_base para auditar';
  end if;

  -- Tarjeta sola, con filas en promo: tampoco lleva descuento.
  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
  update pedidos set cantidad = 1000 where id = (v_r->>'id')::bigint;
  v_r := cerrar_cuenta(
    v_mesa_n, v_rest,
    jsonb_build_array(jsonb_build_object('metodo', 'tarjeta', 'monto', 1000)),
    true
  );
  select h.total, h.descuento, h.descuento_tipo into v_total, v_descuento, v_tipo
  from historial h where h.id = (v_r->>'historial_id')::bigint;
  if v_total <> 1000 or v_descuento <> 0 or v_tipo is not null then
    v_msg := format('FALLO [tarjeta]: total=%s descuento=%s tipo=%s, esperado 1000/0/null', v_total, v_descuento, v_tipo);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  else
    raise notice 'OK [tarjeta] sin promo';
  end if;

  -- =========================================================================
  -- (9) Prioridad: dueños > promo > efectivo
  -- =========================================================================
  -- (9.a) Mesa de dueños CON filas en promo: gana el 40%, sobre el total.
  v_r := pedido_agregar(v_mesa_d, v_prod_si, v_rest);
  update pedidos set cantidad = 1000 where id = (v_r->>'id')::bigint;

  v_r := cerrar_cuenta(
    v_mesa_d, v_rest,
    jsonb_build_array(jsonb_build_object('metodo', 'efectivo', 'monto', 600)),
    true
  );
  select h.total, h.descuento, h.descuento_tipo, h.descuento_pct, h.promo_base
    into v_total, v_descuento, v_tipo, v_pct, v_promo_base
  from historial h where h.id = (v_r->>'historial_id')::bigint;

  if v_tipo is distinct from 'duenos' then
    v_msg := format('FALLO [prioridad]: en una mesa de dueños con promo el tipo fue %s, esperado duenos', v_tipo);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  elsif v_pct <> v_pct_duenos
     or v_descuento <> round(1000 * v_pct_duenos / 100.0)
     or v_total <> 1000 - round(1000 * v_pct_duenos / 100.0) then
    v_msg := format('FALLO [prioridad]: dueños mal: pct=%s descuento=%s total=%s', v_pct, v_descuento, v_total);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  else
    raise notice 'OK [prioridad] dueños (%%%) le gana a la promo y no se acumulan', v_pct_duenos;
  end if;

  -- La mesa tiene que estar vacia: el bloque anterior la cerro. Si no lo
  -- esta, los montos de abajo saldrian corridos y el error no diria por que.
  if exists (select 1 from pedidos where mesa_id = v_mesa_n) then
    v_msg := format('FALLO [efectivo]: la mesa no estaba vacia al empezar el bloque (sobraron filas de un bloque anterior)');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
    delete from pedidos where mesa_id = v_mesa_n;
  end if;
  -- (9.b) Mesa normal SIN filas en promo, 100% efectivo: el 10% de siempre.
  update promo_horaria set activa = false where restaurante_id = v_rest;
  v_r := pedido_agregar(v_mesa_n, v_prod_no, v_rest);
  update pedidos set cantidad = 1000 where id = (v_r->>'id')::bigint;
  update promo_horaria set activa = true where restaurante_id = v_rest;

  v_r := cerrar_cuenta(
    v_mesa_n, v_rest,
    jsonb_build_array(jsonb_build_object('metodo', 'efectivo', 'monto', 1000)),
    true
  );
  v_hid := (v_r->>'historial_id')::bigint;
  select h.total, h.descuento, h.descuento_tipo, h.descuento_pct, h.promo_base
    into v_total, v_descuento, v_tipo, v_pct, v_promo_base
  from historial h where h.id = v_hid;

  if v_pct_ef > 0 then
    if v_tipo is distinct from 'efectivo' then
      v_msg := format('FALLO [prioridad]: sin filas en promo el tipo fue %s, esperado efectivo', v_tipo);
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    elsif v_descuento <> round(1000 * v_pct_ef / 100.0) then
      v_msg := format('FALLO [prioridad]: el 10%% de efectivo dio %s, esperado %s', v_descuento, round(1000 * v_pct_ef / 100.0));
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    else
      raise notice 'OK [prioridad] sin promo rige el descuento por efectivo (%%%)', v_pct_ef;
    end if;
  end if;
  if v_promo_base is not null then
    v_msg := format('FALLO [prioridad]: promo_base = %s en una cuenta sin filas en promo, esperado null', v_promo_base);
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  end if;

  -- (9.c) Con promo y pago en efectivo, el 10% NO se suma: el descuento es
  -- exactamente el 25% de la base y nada mas. Ya verificado en el bloque (6)
  -- (descuento = 250 = 25% de 1000; si se hubiera sumado el 10% del resto
  -- serian 250 + 50 = 300).

  -- (9.d) Promo apagada al cerrar, con filas ya selladas: NO hay descuento.
  -- La mesa tiene que estar vacia: el bloque anterior la cerro. Si no lo
  -- esta, los montos de abajo saldrian corridos y el error no diria por que.
  if exists (select 1 from pedidos where mesa_id = v_mesa_n) then
    v_msg := format('FALLO [apagada]: la mesa no estaba vacia al empezar el bloque (sobraron filas de un bloque anterior)');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
    delete from pedidos where mesa_id = v_mesa_n;
  end if;
  -- Documenta que apagar la promo es un corte inmediato en los dos lados.
  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
  update pedidos set cantidad = 1000 where id = (v_r->>'id')::bigint;
  update promo_horaria set activa = false where restaurante_id = v_rest;

  v_r := cerrar_cuenta(
    v_mesa_n, v_rest,
    jsonb_build_array(jsonb_build_object('metodo', 'efectivo', 'monto', 900)),
    true
  );
  select h.descuento_tipo into v_tipo
  from historial h where h.id = (v_r->>'historial_id')::bigint;
  if v_tipo = 'promo' then
    v_msg := format('FALLO [apagada]: se aplico la promo estando desactivada al cerrar');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  else
    raise notice 'OK [apagada] con la promo desactivada la cuenta no lleva promo (tipo=%)', coalesce(v_tipo, 'null');
  end if;
  update promo_horaria set activa = true where restaurante_id = v_rest;

  -- =========================================================================
  -- (12) cuentas_para_imprimir: usa lo sellado, infiere lo viejo
  -- =========================================================================
  -- La mesa tiene que estar vacia: el bloque anterior la cerro. Si no lo
  -- esta, los montos de abajo saldrian corridos y el error no diria por que.
  if exists (select 1 from pedidos where mesa_id = v_mesa_n) then
    v_msg := format('FALLO [ticket]: la mesa no estaba vacia al empezar el bloque (sobraron filas de un bloque anterior)');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
    delete from pedidos where mesa_id = v_mesa_n;
  end if;
  -- Una venta nueva con promo (sellada) y una fila "vieja" simulada con
  -- descuento_tipo en NULL, las dos dentro de la ventana de 24hs.
  v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
  update pedidos set cantidad = 1000 where id = (v_r->>'id')::bigint;
  v_r := cerrar_cuenta(
    v_mesa_n, v_rest,
    jsonb_build_array(jsonb_build_object('metodo', 'efectivo', 'monto', 750)),
    true
  );
  v_hid := (v_r->>'historial_id')::bigint;

  select e into v_item
  from jsonb_array_elements(cuentas_para_imprimir(v_rest)) e
  where (e->>'id')::bigint = v_hid;

  if v_item is null then
    v_msg := format('FALLO [ticket]: la venta con promo no aparece en cuentas_para_imprimir');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  elsif v_item->>'descuento_tipo' <> 'promo' or (v_item->>'descuento_pct')::int <> 25 then
    v_msg := format('FALLO [ticket]: tipo=%s pct=%s, esperado promo/25', v_item->>'descuento_tipo', v_item->>'descuento_pct');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  else
    raise notice 'OK [ticket] usa el tipo y el pct sellados en la fila';
  end if;

  -- Fila "vieja": descuento cargado pero sin sellar el tipo. Tiene que
  -- inferirse como efectivo (la mesa no es de dueños), igual que antes.
  insert into historial (mesa_id, restaurante_id, total, total_lista, descuento,
                         fecha, detalle, metodo_pago, cortesia)
  values (v_mesa_n, v_rest, 900, 1000, 100,
          (extract(epoch from now()) * 1000)::bigint,
          '[]'::jsonb,
          jsonb_build_array(jsonb_build_object('metodo','efectivo','monto',900)),
          false)
  returning id into v_hid;

  select e into v_item
  from jsonb_array_elements(cuentas_para_imprimir(v_rest)) e
  where (e->>'id')::bigint = v_hid;

  if v_item is null then
    v_msg := format('FALLO [ticket viejo]: la fila vieja no aparece');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  elsif v_item->>'descuento_tipo' <> 'efectivo' then
    v_msg := format('FALLO [ticket viejo]: tipo = %s, esperado efectivo (inferido)', v_item->>'descuento_tipo');
    raise warning '%', v_msg;
    v_fallos := v_fallos || v_msg || chr(10);
  else
    raise notice 'OK [ticket viejo] con descuento_tipo en NULL se infiere como antes';
  end if;

  -- =========================================================================
  -- (13) El candado de en_promo (supabase/promo_horaria_candado.sql)
  -- =========================================================================
  -- Se corre solo si el trigger esta instalado: asi este mismo archivo sirve
  -- antes y despues de poner el candado.
  if not exists (
    select 1 from pg_trigger t
    join pg_class c on c.oid = t.tgrelid
    where not t.tgisinternal
      and c.relname = 'pedidos'
      and t.tgname  = 'trg_pedidos_promo_solo_rpc'
  ) then
    raise notice 'SALTEADO [candado] el trigger no esta instalado (ver supabase/promo_horaria_candado.sql)';
  elsif not exists (select 1 from pg_roles where rolname = 'anon') then
    raise notice 'SALTEADO [candado] no existe el rol anon en esta base';
  else
    -- Una fila en promo para atacar.
    v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
    v_fila_promo := (v_r->>'id')::bigint;
    if (v_r->>'en_promo')::boolean is not true then
      v_msg := format('FALLO [candado]: la fila de prueba no quedo en promo');
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    end if;

    -- (a) UPDATE directo como anon sobre una fila en promo: bloqueado.
    begin
      execute 'set local role anon';
      update pedidos set cantidad = cantidad + 1 where id = v_fila_promo;
      execute 'reset role';
      v_msg := format('FALLO [candado]: anon pudo modificar una fila en promo');
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    exception
      -- Atrapar aca significa "paso": la operacion TENIA que ser rechazada.
      -- Pero estos errores no son un rechazo legitimo, son el test o el
      -- esquema roto, y antes se reportaban como OK.
      when undefined_function or undefined_table or undefined_column or syntax_error then
        begin execute 'reset role'; exception when others then null; end;
        v_msg := format('FALLO [candado]: no fue un rechazo legitimo (falta algo del esquema o el test esta mal): %s', sqlerrm);
        raise warning '%', v_msg;
        v_fallos := v_fallos || v_msg || chr(10);
      when others then
        begin execute 'reset role'; exception when others then null; end;
        raise notice 'OK [candado] update de anon sobre fila en promo bloqueado';
    end;

    -- (b) INSERT directo como anon de una fila en promo: bloqueado.
    begin
      execute 'set local role anon';
      insert into pedidos (mesa_id, producto_id, cantidad, "timestamp", restaurante_id, en_promo)
      values (v_mesa_n, v_prod_no, 1, (extract(epoch from now()) * 1000)::bigint, v_rest, true);
      execute 'reset role';
      v_msg := format('FALLO [candado]: anon pudo insertar una fila en promo');
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    exception
      -- Atrapar aca significa "paso": la operacion TENIA que ser rechazada.
      -- Pero estos errores no son un rechazo legitimo, son el test o el
      -- esquema roto, y antes se reportaban como OK.
      when undefined_function or undefined_table or undefined_column or syntax_error then
        begin execute 'reset role'; exception when others then null; end;
        v_msg := format('FALLO [candado]: no fue un rechazo legitimo (falta algo del esquema o el test esta mal): %s', sqlerrm);
        raise warning '%', v_msg;
        v_fallos := v_fallos || v_msg || chr(10);
      when others then
        begin execute 'reset role'; exception when others then null; end;
        raise notice 'OK [candado] insert de anon con en_promo bloqueado';
    end;

    -- (c) Una fila SIN promo si se puede tocar: el candado no rompe el camino
    -- normal del cliente viejo.
    update promo_horaria set activa = false where restaurante_id = v_rest;
    v_r := pedido_agregar(v_mesa_n, v_prod_no, v_rest);
    v_fila_normal := (v_r->>'id')::bigint;
    update promo_horaria set activa = true where restaurante_id = v_rest;

    begin
      execute 'set local role anon';
      update pedidos set cantidad = cantidad + 1 where id = v_fila_normal;
      execute 'reset role';
      raise notice 'OK [candado] una fila sin promo se sigue pudiendo tocar';
    exception when others then
      begin execute 'reset role'; exception when others then null; end;
      v_msg := format('FALLO [candado]: se bloqueo una fila SIN promo, que tendria que pasar');
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    end;

    -- (d) Las RPC y el cierre siguen funcionando CON el candado puesto, incluso
    -- llamadas como anon: son SECURITY DEFINER, asi que escriben como el dueño.
    begin
      execute 'set local role anon';
      v_r := pedido_agregar(v_mesa_n, v_prod_si, v_rest);
      v_r := pedido_quitar((v_r->>'id')::bigint, v_rest);
      execute 'reset role';
      raise notice 'OK [candado] pedido_agregar y pedido_quitar funcionan como anon';
    exception when others then
      begin execute 'reset role'; exception when others then null; end;
      v_msg := format('FALLO [candado]: las RPC dejaron de funcionar como anon: %s', sqlerrm);
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    end;

    -- cerrar_cuenta tambien, con la fila en promo cargada.
    begin
      execute 'set local role anon';
      v_r := cerrar_cuenta(
        v_mesa_n, v_rest,
        jsonb_build_array(jsonb_build_object('metodo', 'efectivo', 'monto', 1)),
        true
      );
      execute 'reset role';
      if (v_r->>'historial_id') is null then
        v_msg := format('FALLO [candado]: cerrar_cuenta no devolvio historial_id');
        raise warning '%', v_msg;
        v_fallos := v_fallos || v_msg || chr(10);
      else
        raise notice 'OK [candado] cerrar_cuenta funciona como anon con el candado puesto';
      end if;
    exception when others then
      begin execute 'reset role'; exception when others then null; end;
      v_msg := format('FALLO [candado]: cerrar_cuenta fallo como anon: %s', sqlerrm);
      raise warning '%', v_msg;
      v_fallos := v_fallos || v_msg || chr(10);
    end;
  end if;

  -- =========================================================================
  -- Todos los fallos van EN EL MENSAJE del error, uno por linea: es lo unico
  -- que Supabase muestra cuando la consulta termina en error. Nada se guardo:
  -- la transaccion se revierte igual.
  if v_fallos <> '' then
    raise exception E'HAY FALLOS (%):\n%\n(nada se guardo: la transaccion se revierte)',
      array_length(string_to_array(btrim(v_fallos, chr(10)), chr(10)), 1),
      btrim(v_fallos, chr(10));
  end if;

  raise notice '===== CASO DE PRUEBA OK =====';
end;
$prueba$;

-- Deshace TODO: historial, pedidos, las mesas 9994/9995, la fila de
-- mesas_cortesia, los dos productos, el stock descontado y la fila de
-- promo_horaria (incluida la configuracion que hubiera antes, que vuelve a su
-- valor original). No queda rastro.
rollback;


-- ============================================================================
-- NOTA SOBRE LA CONCURRENCIA
-- ============================================================================
-- El caso "dos toques simultaneos dan +2" se prueba arriba con dos llamadas
-- seguidas, que es lo que se puede hacer dentro de una sola transaccion. La
-- garantia real para dos dispositivos escribiendo al mismo tiempo es el indice
-- unico sobre (mesa_id, producto_id, en_promo) mas el "on conflict do update":
-- el segundo insert no puede crear una fila nueva, tiene que actualizar la
-- existente. Eso SI se prueba arriba, con el insert a mano que recibe
-- unique_violation.
--
-- Para verlo con dos sesiones de verdad: abrir dos pestañas del SQL editor y
-- correr en cada una
--   select pedido_agregar(<mesa>, <producto>, '<restaurante>');
-- sin transaccion explicita. La cantidad final tiene que ser 2 y las filas 1.
-- Ojo: eso SI deja datos, asi que hacerlo en una mesa libre y despues vaciarla.
