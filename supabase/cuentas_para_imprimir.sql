-- ============================================================================
-- RPC: cuentas_para_imprimir  -  cuentas cerradas recientes, para el Puesto de
-- impresion (accesible por mozo y dueño)
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
-- No modifica el esquema de tablas ni los permisos de 'historial'. Agrega
-- UNA funcion nueva, de solo lectura, acotada.
--
-- POR QUE EXISTE: Puesto de impresion necesita, ademas de lo que ya devuelve
-- resumen_turno (fecha/total/detalle/metodo_pago), el "id" de cada cuenta
-- (para no reimprimir dos veces la misma, marcarla como "Nueva"/"Impreso")
-- y el numero de mesa (para el ticket y la lista). resumen_turno no los
-- expone a proposito (ver cerrar_historial_publico.sql). En vez de darle a
-- anon el SELECT crudo de historial otra vez, se agrega esta funcion
-- SECURITY DEFINER, con su propio limite de filas y de tiempo fijo en el
-- codigo (no en un parametro), asi el llamante no puede pedir "mas".
--
-- Devuelve SOLO: id, mesa_id, mesa_numero, fecha, total, detalle, metodo_pago
-- de las ULTIMAS 20 cuentas cerradas de un restaurante en las ULTIMAS 24
-- HORAS. Nada de nombre del restaurante, codigo_acceso, stock, ni ninguna
-- otra tabla.
--
-- 'historial' SIGUE sin SELECT para anon (eso no se toca). Esta funcion es
-- la UNICA via de lectura de historial para anon ademas de resumen_turno, y
-- es igual de acotada que esa: un solo parametro (el restaurante), limite y
-- ventana de tiempo fijos del lado del servidor.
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
    select h.id, h.mesa_id, h.fecha, h.total, h.detalle, h.metodo_pago
    from historial h
    where h.restaurante_id = p_restaurante_id
      -- Restaurante valido: si p_restaurante_id no existe en absoluto, esta
      -- condicion (ademas de la FK historial.restaurante_id -> restaurantes)
      -- ya deja esto vacio; se deja explicito por claridad/auditoria.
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
    -- Doble scoping defensivo: aunque c.mesa_id ya viene de una fila de ESTE
    -- restaurante, se vuelve a exigir restaurante_id aca para que el numero
    -- de mesa jamas pueda resolverse contra la mesa de otro tenant.
    and m.restaurante_id = p_restaurante_id;
$$;

-- Permisos: mismo criterio que resumen_turno (anon la necesita porque el
-- mozo, sin auth real, es quien mas usa Puesto de impresion en el dia a dia;
-- el dueño autenticado tambien puede llamarla igual).
revoke all on function cuentas_para_imprimir(uuid) from public;
grant execute on function cuentas_para_imprimir(uuid) to anon, authenticated;
