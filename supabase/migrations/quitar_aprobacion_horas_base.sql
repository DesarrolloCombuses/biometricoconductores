-- Quita la aprobacion de horas por la base (20261210150000_aprobacion_horas_base.sql).
-- Correr DESPUES de quitar_aprobar_horas_mi_base.sql (CombuAsigna), que usa estas columnas.
--
-- Las marcas que estaban esperando a la base quedan como cualquier marca que Buk no
-- tiene: salen en el biometrico > Administracion > Rechazos Buk para reenviarlas.
-- Las columnas y el historial NO se borran (son la constancia de lo que aprobo la base).

drop trigger if exists trg_02_retener_para_base on public.asistencias;
drop function if exists public.retener_marca_para_base();
drop function if exists public.base_que_aprueba_horas(uuid, text);

update public.asistencias
   set aprobacion_base = null
 where aprobacion_base = 'pendiente';

-- Para borrar tambien la configuracion (no hace falta):
-- drop table if exists public.aprobacion_bases;

notify pgrst, 'reload schema';
