-- 24-nov-2026: el cruce automático nombre -> cédula de la programación no funcionaba desde el 23-oct.
--
-- La programación trae solo nombres; el puente programacion_conductor_dni dice qué cédula es cada nombre.
-- Desde el 22-oct (20261022120000_cruce_nombres_automatico.sql) un trigger en programacion_filas cruza los
-- nombres nuevos al subir programación. Pero al meter un nombre al puente, trg_puente_cache reconstruía
-- TODA programacion_turnos (~21.000 filas, 19-23 s), y la subida corre como 'authenticated' con
-- statement_timeout = 8 s: la operación se cancelaba y el nombre nunca entraba.
-- Resultado: 0 nombres nuevos desde el 23-oct; 7 conductores nuevos (creados del 23-oct al 14-nov, con su
-- cédula en colaboradores) sin turnos en programacion_turnos y con todas sus marcas 'sin_programacion'.
-- Medido: 5.825 subidas exitosas, máximo 2,2 s; reproducido como la app: cancelada a los 8,09 s.
--
-- Arreglo:
--   1. El puente rehace solo las FECHAS donde aparecen los nombres que cambiaron (no todo).
--   2. Se cruzan ahora los nombres pendientes (mismas reglas: nombre exacto o mismas palabras en otro orden,
--      y una sola cédula posible).
--   3. Se recalcula la puntualidad de las marcas de esas personas desde la fecha de corte.

create or replace function public.trg_refrescar_turnos_puente()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_nombres text[];
  v_fechas date[];
begin
  -- Nombres que cambiaron (el ramo que no corresponde al evento no se ejecuta, así que no exige su tabla).
  if tg_op = 'INSERT' then
    select array_agg(distinct nombre_norm) into v_nombres from nuevas;
  elsif tg_op = 'DELETE' then
    select array_agg(distinct nombre_norm) into v_nombres from viejas;
  else
    select array_agg(distinct x.nombre_norm) into v_nombres
      from (select n.nombre_norm from nuevas n
             join viejas o on o.nombre_norm = n.nombre_norm
            where n.dni is distinct from o.dni
            union all
            select n.nombre_norm from nuevas n
             where not exists (select 1 from viejas o where o.nombre_norm = n.nombre_norm)
            union all
            select o.nombre_norm from viejas o
             where not exists (select 1 from nuevas n where n.nombre_norm = o.nombre_norm)) x;
  end if;

  if v_nombres is null then
    return null;
  end if;

  select array_agg(distinct f.fecha) into v_fechas
    from public.programacion_filas f
   where f.fecha is not null
     and (public.normalizar_nombre(f.row_data ->> 'CONDUCTOR 1') = any(v_nombres)
          or public.normalizar_nombre(f.row_data ->> 'CONDUCTOR 2') = any(v_nombres));

  if v_fechas is not null then
    perform public.refrescar_programacion_turnos(v_fechas);
  end if;
  return null;
end;
$function$;

revoke all on function public.trg_refrescar_turnos_puente() from public, anon, authenticated;

-- Las tablas de transición no admiten varios eventos ni lista de columnas: un trigger por evento.
drop trigger if exists trg_puente_cache on public.programacion_conductor_dni;
drop trigger if exists trg_puente_cache_ins on public.programacion_conductor_dni;
drop trigger if exists trg_puente_cache_upd on public.programacion_conductor_dni;
drop trigger if exists trg_puente_cache_del on public.programacion_conductor_dni;

create trigger trg_puente_cache_ins after insert on public.programacion_conductor_dni
  referencing new table as nuevas for each statement execute function public.trg_refrescar_turnos_puente();
create trigger trg_puente_cache_upd after update on public.programacion_conductor_dni
  referencing old table as viejas new table as nuevas for each statement execute function public.trg_refrescar_turnos_puente();
create trigger trg_puente_cache_del after delete on public.programacion_conductor_dni
  referencing old table as viejas for each statement execute function public.trg_refrescar_turnos_puente();

-- Los nombres que quedaron pendientes desde el 23-oct (el trigger de arriba rehace sus fechas).
create temp table _puente_antes on commit drop as
  select nombre_norm, dni from public.programacion_conductor_dni;

select public.programacion_cruzar_nombres(null);

-- Puntualidad de las marcas de quienes acaban de quedar con cédula, desde la fecha de corte.
update public.asistencias a
   set hora = a.hora
  from public.colaboradores c
 where c.id = a.colaborador_id
   and a.fecha >= public.fecha_corte_verificacion()
   and c.dni in (select p.dni from public.programacion_conductor_dni p
                  where p.dni is not null
                    and not exists (select 1 from _puente_antes b where b.nombre_norm = p.nombre_norm and b.dni is not distinct from p.dni));
