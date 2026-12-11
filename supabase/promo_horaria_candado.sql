-- ============================================================================
-- Candado de pedidos.en_promo: que el sello solo lo toquen las RPC
-- ============================================================================
-- Correr en Supabase: SQL Editor > New query > pegar TODO > Run.
-- Va en UNA transaccion. IDEMPOTENTE: se puede correr de nuevo sin efecto.
--
-- ORDEN DE DESPLIEGUE (ver supabase/promo_horaria.sql)
--   1) promo_horaria_duplicados.sql   (solo lectura)
--   2) promo_horaria.sql
--   3) promo_horaria_verificacion.sql (termina en rollback)
--   4) desplegar el cliente
--   5) RECARGAR la app en los celulares del local
--   6) ESTE ARCHIVO
--   7) promo_horaria_seed.sql         (PRENDE la promo)
--
-- Va junto con el seed y antes que el: asi, en el momento en que la promo se
-- enciende, el candado ya esta puesto.
--
-- ----------------------------------------------------------------------------
-- QUE PROBLEMA RESUELVE
-- ----------------------------------------------------------------------------
-- Un celular con el bundle viejo en cache escribe la tabla pedidos directo, sin
-- pasar por pedido_agregar. Mientras no haya filas en promo eso es inofensivo.
-- Pero con la promo prendida pueden convivir dos filas del mismo producto (una
-- en promo y una sin), y la logica vieja le suma la unidad a la primera que
-- encuentra: a las 20:40 podria sumarle una unidad a la fila en promo y regalar
-- un 25% que no corresponde.
--
-- Recargar los celulares alcanza. El candado es para no DEPENDER de que todos
-- hayan recargado.
--
-- ----------------------------------------------------------------------------
-- COMO FUNCIONA
-- ----------------------------------------------------------------------------
-- PostgREST hace "set role" a anon o a authenticated para atender cada request,
-- asi que una escritura directa del cliente llega con uno de esos dos roles.
-- pedido_agregar, pedido_quitar y cerrar_cuenta son SECURITY DEFINER: sus
-- escrituras llegan como el dueño de la funcion, que no es ninguno de esos dos.
--
-- El trigger bloquea insert/update de una fila con en_promo = true cuando el
-- rol es anon o authenticated, y deja pasar todo lo demas. En concreto:
--   * el cliente viejo NUNCA crea filas en promo (su insert cae en el default
--     false), asi que eso sigue funcionando;
--   * lo unico que le bloquea es tocar una fila en promo que ya existia, que es
--     justo el caso de la plata;
--   * pedido_agregar / pedido_quitar / cerrar_cuenta siguen funcionando igual.
--
-- SECURITY INVOKER a proposito (es el default): el trigger necesita ver el rol
-- de quien llama. Con security definer, current_user seria siempre el dueño de
-- la funcion y el guard no distinguiria nada.
--
-- CONTRA: tambien bloquea editar a mano una fila en promo desde el panel de
-- Supabase si la sesion esta con el rol anon o authenticated. Con el rol de
-- servicio o postgres no molesta.
--
-- El DELETE no se bloquea: borrar una fila en promo no regala nada, y
-- cerrar_cuenta borra los pedidos al cerrar.
-- ============================================================================

begin;

create or replace function pedidos_promo_solo_rpc()
returns trigger
language plpgsql
set search_path = public
as $trg$
begin
  if coalesce(new.en_promo, false)
     and current_user in ('anon', 'authenticated')
  then
    raise exception
      'Las filas en promo solo se tocan con pedido_agregar / pedido_quitar. Recarga la app para actualizarla.';
  end if;
  return new;
end;
$trg$;

comment on function pedidos_promo_solo_rpc() is
  'Candado de pedidos.en_promo: impide que una escritura directa de anon/authenticated cree o modifique una fila en promo. Ver supabase/promo_horaria_candado.sql.';

drop trigger if exists trg_pedidos_promo_solo_rpc on pedidos;
create trigger trg_pedidos_promo_solo_rpc
  before insert or update on pedidos
  for each row execute function pedidos_promo_solo_rpc();

commit;


-- ============================================================================
-- QUITARLO
-- ============================================================================
-- Deja la funcion (no molesta) y saca el trigger. Tambien esta en
-- supabase/promo_horaria_quitar.sql, que lo saca como parte del rollback.
--
-- begin;
-- drop trigger if exists trg_pedidos_promo_solo_rpc on pedidos;
-- commit;
--
-- Y para borrar tambien la funcion:
--
-- drop function if exists pedidos_promo_solo_rpc();


-- ============================================================================
-- COMPROBACIONES (correr aparte, despues del commit)
-- ============================================================================

-- 1) El trigger existe y esta habilitado ('O' = habilitado en modo normal).
--
-- select t.tgname, t.tgenabled, c.relname as tabla
-- from pg_trigger t join pg_class c on c.oid = t.tgrelid
-- where not t.tgisinternal and c.relname = 'pedidos';

-- 2) La funcion NO es security definer (prosecdef tiene que ser false).
--
-- select proname, prosecdef as es_security_definer
-- from pg_proc where proname = 'pedidos_promo_solo_rpc';

-- 3) La prueba completa -con el rol anon y todo- esta en
--    supabase/promo_horaria_verificacion.sql: ese archivo detecta si el
--    trigger esta puesto y corre el bloque que lo verifica, o lo saltea
--    avisando si todavia no se instalo.
