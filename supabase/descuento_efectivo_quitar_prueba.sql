-- ============================================================================
-- Saca el restaurante de prueba de la lista de permitidos del descuento
-- ============================================================================
-- Correr DESPUES de terminar de probar el descuento (ver
-- supabase/descuento_efectivo.sql), para que el descuento quede activo SOLO en
-- Rabbit.
--
-- Es un create or replace de la funcion del porcentaje y nada mas: no toca
-- cerrar_cuenta, ni las columnas de historial, ni ningun dato. No repite el
-- drop/create de cerrar_cuenta, asi que no tiene la ventana de caida que tiene
-- el script principal: se puede correr en cualquier momento.
--
-- Para verificar despues de correrlo:
--   select descuento_efectivo_pct('362e62d2-d224-4004-a6ff-6df131f339c3');  -- 10 (Rabbit)
--   select descuento_efectivo_pct('<id del restaurante de prueba>');        -- 0
-- ============================================================================

create or replace function descuento_efectivo_pct(p_restaurante_id uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  select case
    when p_restaurante_id = any (array[
      '362e62d2-d224-4004-a6ff-6df131f339c3'::uuid   -- Rabbit
    ]::uuid[])
    then 10   -- <<<<<<<<<< UNICO lugar donde vive el porcentaje
    else 0    -- sin descuento (Vuelos Bar y cualquier restaurante nuevo)
  end;
$$;

revoke all on function descuento_efectivo_pct(uuid) from public;
grant execute on function descuento_efectivo_pct(uuid) to anon, authenticated;
