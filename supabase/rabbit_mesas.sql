-- Siembra las mesas 1..21 del plano fijo de Rabbit (ver POSICIONES_RABBIT en
-- src/components/MesasRabbit.jsx) para el restaurante
-- 362e62d2-d224-4004-a6ff-6df131f339c3, solo las que todavia no existan.
--
-- Mismos valores de columnas que usa crear_restaurante() para sus mesas
-- iniciales (estado 'libre', nombre null, fija 1: ver supabase/schema.sql).
-- "where not exists" evita duplicar mesas ya creadas; no borra ni modifica
-- ninguna mesa existente (ni siquiera las que tengan un numero fuera de
-- 1..21, que quedarian como "Mesas extra" en el layout).
--
-- NO SE EJECUTA SOLO: lo corre el dueño a mano en el SQL editor de Supabase.

insert into mesas (numero, estado, nombre, fija, restaurante_id)
select n, 'libre', null, 1, '362e62d2-d224-4004-a6ff-6df131f339c3'
from generate_series(1, 21) as n
where not exists (
  select 1 from mesas
  where mesas.numero = n
    and mesas.restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
);

-- La mesa 20 ya existia (se habia creado como "Mesa extra" en pruebas, con
-- fija=0): con el plano nuevo (1..21) pasa a ser una mesa del plano, asi que
-- su columna "fija" tiene que quedar igual a la de las demas (1). Acotado a
-- las mesas 1..21 de ESTE restaurante para no tocar ninguna mesa extra real
-- que exista por fuera del plano (numero > 21); no toca pedidos ni ninguna
-- otra columna.
update mesas
set fija = 1
where restaurante_id = '362e62d2-d224-4004-a6ff-6df131f339c3'
  and numero between 1 and 21
  and fija <> 1;
