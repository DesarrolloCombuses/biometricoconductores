-- 29-nov-2026: el cierre declarado se guardaba dos veces (8 turnos en nov). Dos llamadas casi simultáneas a cerrar_turno_automatico pasaban
-- las dos el `exists` antes de que la otra insertara. Ahora la fila de la ENTRADA se
-- bloquea (for update): la segunda llamada espera a la primera y luego ve la salida
-- que esta dejó, y responde ya_cerrado.

-- 1 -------------------------------------------------------------------------------
create or replace function public.cerrar_turno_automatico(p_entrada_id uuid, p_hora time without time zone default null::time without time zone, p_motivo text default null::text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_ent public.asistencias%rowtype;
  v_dni text;
  v_nombre text;
  v_quien text;
  v_salida_ts timestamp;
  v_prog time;
  v_fecha date;
  v_hora time;
  v_motivo text;
  v_ahora timestamp;
  v_row public.asistencias%rowtype;
  v_jornada numeric(5,2);
  v_retraso numeric(6,2);
  v_ajuste integer;
begin
  if auth.uid() is null then
    raise exception 'No autorizado: debes iniciar sesion.';
  end if;

  v_motivo := nullif(btrim(coalesce(p_motivo, '')), '');
  if v_motivo is null or length(v_motivo) < 4 then
    return jsonb_build_object('ok', false,
      'error', 'Falta el motivo por el que no quedo registrada la salida.');
  end if;

  -- for update: si llegan dos cierres del mismo turno a la vez, el segundo espera aqui
  -- y, cuando sigue, el `exists` de abajo ya ve la salida que dejo el primero.
  select * into v_ent from public.asistencias where id = p_entrada_id for update;
  if v_ent.id is null then
    return jsonb_build_object('ok', false, 'error', 'La marca de entrada no existe.');
  end if;
  if v_ent.sentido <> 'entrada' then
    return jsonb_build_object('ok', false, 'error', 'La marca indicada no es una entrada.');
  end if;

  if exists (
    select 1 from public.asistencias s
     where s.colaborador_id = v_ent.colaborador_id
       and s.sentido = 'salida'
       and (s.fecha + s.hora)::timestamp > (v_ent.fecha + v_ent.hora)::timestamp
  ) then
    return jsonb_build_object('ok', false, 'ya_cerrado', true,
      'error', 'Ese turno ya tiene una salida registrada.');
  end if;

  select c.dni, c.nombre into v_dni, v_nombre
    from public.colaboradores c where c.id = v_ent.colaborador_id;

  -- Turno de ESTA entrada: su hora programada de entrada tiene que estar a menos de
  -- 3 h de la marca real. Si no, no es su turno y no sirve como referencia.
  select pt.salida_ts into v_salida_ts
    from public.programacion_turnos pt
   where pt.dni = v_dni
     and pt.fecha between v_ent.fecha - 1 and v_ent.fecha
     and pt.entrada_ts is not null and pt.salida_ts is not null
     and abs(extract(epoch from ((v_ent.fecha + v_ent.hora)::timestamp - pt.entrada_ts))) <= 3 * 3600
   order by abs(extract(epoch from ((v_ent.fecha + v_ent.hora)::timestamp - pt.entrada_ts)))
   limit 1;
  v_prog := v_salida_ts::time;

  if p_hora is not null then
    v_fecha := v_ent.fecha;
    v_hora := p_hora;
    if p_hora <= v_ent.hora then
      v_fecha := v_ent.fecha + 1;
    end if;
  elsif v_salida_ts is not null then
    v_fecha := v_salida_ts::date;
    v_hora := v_salida_ts::time;
  else
    return jsonb_build_object('ok', false, 'sin_programacion', true,
      'error', 'Ese turno no tiene hora de salida programada. Indica la hora a mano.');
  end if;

  v_ahora   := (now() at time zone 'America/Bogota');
  v_jornada := round(extract(epoch from
                 ((v_fecha + v_hora)::timestamp - (v_ent.fecha + v_ent.hora)::timestamp)
               )::numeric / 3600, 2);
  v_retraso := round(extract(epoch from (v_ahora - (v_fecha + v_hora)::timestamp))::numeric / 3600, 2);
  v_ajuste  := case when v_prog is null then null
                    else round(extract(epoch from (v_hora - v_prog)) / 60)::integer end;

  if v_jornada <= 0 then
    return jsonb_build_object('ok', false,
      'error', 'La hora indicada queda antes de la entrada. Revisala.');
  end if;
  if v_jornada > 24 then
    return jsonb_build_object('ok', false,
      'error', 'Esa hora daria una jornada de mas de 24 h. Revisala.');
  end if;
  if v_retraso < -0.25 then
    return jsonb_build_object('ok', false,
      'error', 'Esa hora todavia no ha llegado. Solo se declara una salida ya ocurrida.');
  end if;

  select coalesce(pf.nombre, pr.full_name, split_part(u.email, '@', 1)) into v_quien
    from auth.users u
    left join public.perfiles pf on pf.user_id = u.id
    left join public.profiles pr on pr.id      = u.id
   where u.id = auth.uid();

  insert into public.asistencias (
    colaborador_id, obra_id, fecha, hora, jornada, sentido,
    origen, registrado_por, observacion, enviado_buk,
    vehiculo_reporte, base_operativa, punto_operativo, hora_programada
  ) values (
    v_ent.colaborador_id, v_ent.obra_id, v_fecha, v_hora,
    coalesce(v_ent.jornada, v_ent.fecha), 'salida',
    'cierre_declarado', auth.uid(),
    'Cierre declarado: la entrada del ' || v_ent.fecha || ' ' || to_char(v_ent.hora, 'HH24:MI')
      || ' quedo sin salida. Hora declarada por quien registra: ' || to_char(v_hora, 'HH24:MI')
      || coalesce(' (programada ' || to_char(v_prog, 'HH24:MI') || ')', ' (sin hora programada)')
      || ' | Jornada ' || v_jornada || ' h'
      || ' | Declarado ' || v_retraso || ' h despues por '
      || coalesce(v_quien, 'usuario ' || left(auth.uid()::text, 8))
      || ' | Motivo: ' || v_motivo,
    false,
    v_ent.vehiculo_reporte, v_ent.base_operativa, v_ent.punto_operativo, v_prog
  ) returning * into v_row;

  insert into public.cierres_turno (
    entrada_id, salida_id, colaborador_id, dni,
    entrada_fecha, entrada_hora, salida_fecha,
    hora_declarada, hora_programada, minutos_ajuste,
    horas_jornada, horas_retraso, motivo, declarado_nombre
  ) values (
    v_ent.id, v_row.id, v_ent.colaborador_id, v_dni,
    v_ent.fecha, v_ent.hora, v_fecha,
    v_hora, v_prog, v_ajuste,
    v_jornada, v_retraso, v_motivo, v_quien
  );

  return jsonb_build_object(
    'ok', true,
    'id', v_row.id,
    'fecha', v_row.fecha,
    'hora', to_char(v_row.hora, 'HH24:MI'),
    'hora_programada', to_char(v_prog, 'HH24:MI'),
    'minutos_ajuste', v_ajuste,
    'horas_jornada', v_jornada,
    'horas_retraso', v_retraso,
    'declarado_por', v_quien,
    'entrada_fecha', v_ent.fecha,
    'entrada_hora', to_char(v_ent.hora, 'HH24:MI'),
    'nombre', v_nombre,
    'motivo', v_motivo
  );
end;
$function$;
