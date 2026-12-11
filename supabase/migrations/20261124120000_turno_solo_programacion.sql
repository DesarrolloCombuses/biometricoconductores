-- 24-nov-2026: «TURNO SOLO» en la programación = el conductor 1 se dobla y maneja hasta la HORA FIN.
--
-- La programación no lo dice en una columna sino en el COMENTARIO de la celda del conductor, que llega en
-- programacion_filas.row_data como '__NOTE__CONDUCTOR 1' / '__NOTE__CONDUCTOR 2'.
-- Hasta el 14-jul escribían «CONDUCTOR SE DOBLA (TURNO SOLO)»; desde el 16-jul, «TURNO SOLO».
-- En esas filas la celda CONDUCTOR 2 va vacía o con «SIN CONDUCTOR PROGRAMADO».
--
-- Antes, a ese conductor se le programaba solo de INICIA a INICIA 2 (el relevo que ese día no hay).
-- Medido desde el 1-ago (104 casos con salida): sale en mediana 5 h 11 min DESPUÉS de INICIA 2; y cuando
-- CONDUCTOR 2 va vacío SIN comentario, sale en INICIA 2 (+4 min): ahí el bus no tiene turno 2. Por eso
-- manda el comentario y no la celda vacía.
--
-- Ahora el turno 1 de esas filas va de INICIA a HORA FIN, con un tope de 16 h desde INICIA: más de 16 h
-- Buk lo rechaza, y en la práctica nadie llega a la HORA FIN. Medido desde el 1-ago (102 turnos solo): de
-- INICIA a HORA FIN hay en mediana 18,3 h (81 pasan de 16 h); la jornada real fue de 14,3 h en mediana
-- (p90 15,2 h, solo 1 pasó de 16 h). Con el tope, solo 2 salidas quedan a más de 6 h de la programada;
-- sin él, 19.
-- Sigue siendo turno 1: su salida no se juzga (no_evaluable), así que esto no crea faltas nuevas; lo que
-- cambia es que la app sabe que sigue manejando (avisos de horario, cierre declarado, verificador,
-- tarjeta de viajes y afiliados).

create or replace function public.es_turno_solo(p_fila jsonb)
returns boolean
language sql
immutable
set search_path to 'public'
as $function$
  select coalesce(
    -- El comentario dice que se dobla / turno solo (en cualquiera de las dos celdas).
    (coalesce(p_fila ->> '__NOTE__CONDUCTOR 1', '') || ' ' || coalesce(p_fila ->> '__NOTE__CONDUCTOR 2', ''))
      ~* '\m(turno|tuno)\s+solo\M|\mdobla\M|\mdoble\s+turno\M'
    -- Hay conductor 1 de verdad...
    and nullif(btrim(p_fila ->> 'CONDUCTOR 1'), '') is not null
    and upper(btrim(p_fila ->> 'CONDUCTOR 1')) not like 'SIN CONDUCTOR%'
    -- ...y nadie lo releva (si hay otro nombre en CONDUCTOR 2, no se adivina quién se dobla).
    and (nullif(btrim(p_fila ->> 'CONDUCTOR 2'), '') is null
         or upper(btrim(p_fila ->> 'CONDUCTOR 2')) like 'SIN CONDUCTOR%'
         or upper(btrim(p_fila ->> 'CONDUCTOR 2')) = upper(btrim(p_fila ->> 'CONDUCTOR 1'))),
    false);
$function$;

comment on function public.es_turno_solo(jsonb) is
  'true si la fila de programación es de turno solo: comentario «turno solo»/«se dobla» y sin conductor 2 que releve.';

create or replace view public.v_programacion_turnos as
 with base as (
         select f.fecha,
            coalesce(nullif(trim(both from f.vehiculo), ''::text), nullif(trim(both from f.row_data ->> 'VEH'::text), ''::text)) as vehiculo,
            coalesce(nullif(trim(both from f.base), ''::text), nullif(trim(both from f.row_data ->> 'BASE'::text), ''::text)) as base,
            nullif(trim(both from f.row_data ->> 'PUESTO'::text), ''::text) as puesto,
            hora_programada_a_time(f.row_data ->> 'INICIA'::text) as ini1,
            hora_programada_a_time(f.row_data ->> 'INICIA 2'::text) as ini2,
            hora_programada_a_time(f.row_data ->> 'HORA FIN'::text) as fin,
            nullif(trim(both from f.row_data ->> 'CONDUCTOR 1'::text), ''::text) as c1,
            nullif(trim(both from f.row_data ->> 'CONDUCTOR 2'::text), ''::text) as c2,
            public.es_turno_solo(f.row_data) as solo
           from programacion_filas f
          where f.fecha is not null
        )
 select base.fecha,
    1::smallint as turno,
    base.c1 as nombre_programacion,
    base.ini1 as hora_entrada,
    -- Turno solo: el conductor 1 sigue hasta la HORA FIN, pero no más de 16 h desde INICIA.
    case when base.solo and base.fin is not null then
           case when (case when base.fin >= base.ini1 then base.fin - base.ini1
                           else base.fin - base.ini1 + interval '24 hours' end) > interval '16 hours'
                then base.ini1 + interval '16 hours'
                else base.fin end
         else base.ini2 end as hora_salida,
    base.vehiculo,
    base.base,
    base.puesto
   from base
  where base.c1 is not null and base.ini1 is not null
union all
 select base.fecha,
    2::smallint as turno,
    base.c2 as nombre_programacion,
    base.ini2 as hora_entrada,
    base.fin as hora_salida,
    base.vehiculo,
    base.base,
    base.puesto
   from base
  where base.c2 is not null and base.ini2 is not null and not base.solo;

-- Se rehace la programación de las fechas con turno solo...
select public.refrescar_programacion_turnos(
  (select array_agg(distinct f.fecha) from public.programacion_filas f
    where f.fecha is not null and public.es_turno_solo(f.row_data)));

-- ...y se recalcula la puntualidad de las SALIDAS de esos conductores desde la fecha de corte
-- (trg_puntualidad_asistencia corre con el UPDATE de hora; es el único trigger de UPDATE en asistencias).
-- Solo salidas que caen dentro de un turno solo: la entrada no cambia, y recalcular otras marcas viejas
-- movería faltas por cambios de la programación que no tienen que ver con esto.
update public.asistencias a
   set hora = a.hora
  from public.colaboradores c
 where c.id = a.colaborador_id
   and a.sentido = 'salida'
   and a.fecha >= public.fecha_corte_verificacion()
   and exists (select 1
                 from public.programacion_filas f
                 join public.programacion_conductor_dni p
                   on p.nombre_norm = public.normalizar_nombre(f.row_data ->> 'CONDUCTOR 1')
                 join public.programacion_turnos pt
                   on pt.dni = p.dni and pt.fecha = f.fecha and pt.turno = 1
                  and pt.hora_entrada = public.hora_programada_a_time(f.row_data ->> 'INICIA')
                where public.es_turno_solo(f.row_data)
                  and p.dni = c.dni
                  and f.fecha between a.fecha - 1 and a.fecha
                  and (a.fecha + a.hora)::timestamp between pt.entrada_ts and pt.salida_ts + interval '6 hours');
