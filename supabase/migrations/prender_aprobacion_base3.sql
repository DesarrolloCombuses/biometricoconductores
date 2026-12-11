-- PRENDER la aprobacion de horas de la Base 3 (despues de correr las dos migraciones y de
-- publicar el biometrico y CombuAsigna 2.16.0, y con los biometricos recargados).
-- Desde este momento las entradas y salidas de los conductores de la Base 3 esperan a
-- que la base las apruebe en CombuAsigna > Mi base > Aprobar horas.
update public.aprobacion_bases
   set activa = true, desde = now()
 where base_erp = '3';

select base_nombre, activa, desde from public.aprobacion_bases order by base_erp;
