-- ============================================================================
-- RPC: ventas_por_dia  -  ventas agrupadas por DIA DE CAJA, para el Dashboard
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
-- Agrega UNA funcion de solo lectura. No modifica tablas, ni policies, ni
-- permisos de tablas, ni ninguna otra funcion.
--
-- POR QUE EXISTE
-- El Dashboard traia el historial del mes fila por fila (getEntreFechas ->
-- select * from historial) y sumaba en el cliente. Eso tiene dos problemas:
--   1) El tope de filas de PostgREST (1000 por defecto en Supabase) trunca
--      el resultado EN SILENCIO: un mes con mas de 1000 cuentas cerradas
--      mostraria un total mas bajo que el real, sin ningun error. Con ~30
--      cuentas por dia eso son ~900 al mes: demasiado cerca del tope.
--   2) El dia de caja no es el dia calendario (el bar cierra de madrugada),
--      asi que agrupar por fecha en el cliente obliga a bajar todas las
--      filas igual.
-- Esta funcion agrega del lado del servidor y devuelve UNA fila por dia.
--
-- DIA DE CAJA
-- Va de p_hora_corte de un dia a la misma hora del dia siguiente, en la zona
-- p_zona. Una venta de las 2:00 pertenece al dia ANTERIOR; una de las 10:00,
-- al dia en curso. El corte se hace restandole las horas de corte a la hora
-- de pared de la zona y quedandose con la fecha:
--     (to_timestamp(fecha/1000) at time zone p_zona - p_hora_corte horas)::date
-- Es exactamente lo mismo que hace diaCajaDe() en src/turnos.js.
--
-- SEGURIDAD
-- SECURITY INVOKER a proposito (al reves que resumen_turno y
-- cuentas_para_imprimir, que son DEFINER porque las usa el mozo sin auth):
-- aca corre con los permisos del que llama, asi que el RLS del dueño se
-- aplica tal cual y nunca puede devolver el historial de otro restaurante,
-- ni siquiera si alguien le pasa un restaurante_id ajeno. El filtro por
-- p_restaurante_id ademas esta escrito explicito, como segunda barrera.
-- Execute SOLO para authenticated: el mozo (anon) no la puede llamar.
-- ============================================================================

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

-- Permisos: solo el dueño autenticado. El mozo (anon) no la puede ejecutar.
revoke all on function ventas_por_dia(uuid, bigint, bigint, int, text) from public;
revoke all on function ventas_por_dia(uuid, bigint, bigint, int, text) from anon;
grant execute on function ventas_por_dia(uuid, bigint, bigint, int, text) to authenticated;


-- ============================================================================
-- COMPROBACIONES (correr aparte, despues de crear la funcion)
-- ============================================================================

-- 1) Permisos de la funcion: tiene que figurar authenticated y NO anon.
--
-- select grantee, privilege_type
-- from information_schema.role_routine_grants
-- where routine_name = 'ventas_por_dia';

-- 2) La policy del dueño sobre historial (la que hace que SECURITY INVOKER
--    alcance). Tiene que existir "dueño: historial" con
--    es_mi_restaurante(restaurante_id).
--
-- select polname, polcmd, pg_get_expr(polqual, polrelid) as using_expr
-- from pg_policy where polrelid = 'historial'::regclass;

-- 3) Que el rol authenticated tenga SELECT sobre historial:
--
-- select grantee, privilege_type from information_schema.role_table_grants
-- where table_name = 'historial' and privilege_type = 'SELECT';


-- ============================================================================
-- CASO DE PRUEBA con valores a mano  -  NO deja datos (termina en rollback)
-- ============================================================================
-- Dos ventas del MISMO dia calendario que tienen que caer en dias de caja
-- DISTINTOS: una a las 02:00 (pertenece a la noche anterior) y otra a las
-- 10:00 (pertenece al dia en curso). Mas los dos bordes: 06:59 y 07:00.
--
-- !!! Pegalo COMPLETO de una sola vez. Termina en ROLLBACK: no guarda nada.
-- !!! Usalo con el restaurante de PRUEBA, no con Rabbit.
/*
begin;

do $prueba$
declare
  v_rest uuid := '00000000-0000-0000-0000-000000000000';  -- <<< id del restaurante de prueba
  v_zona text := 'America/Argentina/Buenos_Aires';
  v_mesa bigint;
  v_r    jsonb;
  v_dia  jsonb;
begin
  if not exists (select 1 from restaurantes where id = v_rest) then
    raise exception 'Pone el id del restaurante de prueba en v_rest';
  end if;

  insert into mesas (numero, estado, restaurante_id)
  values (9998, 'libre', v_rest) returning id into v_mesa;

  -- 4 ventas: 2026-03-10 02:00, 06:59, 07:00 y 10:00 (hora de Buenos Aires)
  insert into historial (mesa_id, restaurante_id, total, total_lista, descuento, fecha, detalle, metodo_pago)
  select v_mesa, v_rest, m.total, m.total, 0,
         (extract(epoch from (m.cuando at time zone v_zona)) * 1000)::bigint,
         '[]'::jsonb,
         jsonb_build_array(jsonb_build_object('metodo', m.metodo, 'monto', m.total))
  from (values
    (timestamp '2026-03-10 02:00:00', 1000::numeric, 'efectivo'),
    (timestamp '2026-03-10 06:59:00', 2000::numeric, 'tarjeta'),
    (timestamp '2026-03-10 07:00:00', 4000::numeric, 'efectivo'),
    (timestamp '2026-03-10 10:00:00', 8000::numeric, 'transferencia')
  ) as m(cuando, total, metodo);

  v_r := ventas_por_dia(
    v_rest,
    (extract(epoch from (timestamp '2026-03-01 07:00:00' at time zone v_zona)) * 1000)::bigint,
    (extract(epoch from (timestamp '2026-04-01 07:00:00' at time zone v_zona)) * 1000)::bigint,
    7, v_zona);

  raise notice 'resultado: %', jsonb_pretty(v_r);

  -- 2026-03-09: las de las 02:00 y 06:59  -> 3000, 2 cuentas
  select e into v_dia from jsonb_array_elements(v_r) e where e->>'fecha' = '2026-03-09';
  if v_dia is null then raise exception 'FALLA: falta el dia 2026-03-09'; end if;
  if (v_dia->>'total')::numeric <> 3000 then
    raise exception 'FALLA: 09/03 total = %, esperado 3000', v_dia->>'total';
  end if;
  if (v_dia->>'cuentas')::int <> 2 then
    raise exception 'FALLA: 09/03 cuentas = %, esperado 2', v_dia->>'cuentas';
  end if;
  if (v_dia->>'efectivo')::numeric <> 1000 or (v_dia->>'tarjeta')::numeric <> 2000 then
    raise exception 'FALLA: 09/03 metodos mal: %', v_dia;
  end if;

  -- 2026-03-10: las de las 07:00 y 10:00  -> 12000, 2 cuentas
  select e into v_dia from jsonb_array_elements(v_r) e where e->>'fecha' = '2026-03-10';
  if v_dia is null then raise exception 'FALLA: falta el dia 2026-03-10'; end if;
  if (v_dia->>'total')::numeric <> 12000 then
    raise exception 'FALLA: 10/03 total = %, esperado 12000', v_dia->>'total';
  end if;
  if (v_dia->>'efectivo')::numeric <> 4000 or (v_dia->>'transferencia')::numeric <> 8000 then
    raise exception 'FALLA: 10/03 metodos mal: %', v_dia;
  end if;

  -- La suma de los dias tiene que dar el total del rango
  if (select sum((e->>'total')::numeric) from jsonb_array_elements(v_r) e) <> 15000 then
    raise exception 'FALLA: la suma de los dias no da 15000';
  end if;

  raise notice '===== CASO DE PRUEBA OK =====';
end;
$prueba$;

rollback;
*/
