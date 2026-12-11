-- 10-dic-2026: las marcas de los conductores de la Base 3 NO van directo a Buk.
--
-- Pedido del usuario: "los que hagan su inicio de labores y fin de labores este no llegue
-- a buk si no que pase a combuasigna para base 3 y que en base 3 apruben las horas y
-- corrigan en el caso que se necesite ... cuando ellos modifiquen y aprueben se envie en buk".
--
-- Decisiones del usuario (10-dic):
--   * Quienes: los conductores ACTIVOS del ERP (employees) con base 3.
--   * Sin aprobar: la marca se queda esperando a la Base 3 (no se manda sola a Buk).
--   * Regla de los 15 min al corregir la entrada: ver afiliados_aprobar_jornada
--     (migracion de CombuAsigna 20261210150000_aprobar_horas_mi_base.sql).
--
-- Como funciona:
--   1. aprobacion_bases dice que bases aprueban horas (por ahora solo la BASE 3).
--   2. El biometrico pregunta base_que_aprueba_horas() ANTES de llamar a Buk. Si contesta
--      una base, no llama a Buk y guarda la marca.
--   3. El trigger trg_02_retener_para_base marca la fila como aprobacion_base='pendiente'
--      (lo decide la base de datos, no el navegador). Si la marca ya viene enviada a Buk
--      (un biometrico viejo sin recargar) no se toca: ya esta en Buk.
--   4. La Base 3 la aprueba (o corrige y aprueba) en CombuAsigna > Mi base > Aprobar horas
--      y CombuAsigna la manda a Buk con la funcion Edge enviar-asistencia-buk.
--
-- ARRANCA APAGADA: correr esta migracion no cambia nada para nadie (las marcas siguen
-- yendo directo a Buk). La Base 3 se prende el dia escogido con prender_aprobacion_base3.sql
-- (y se apaga con apagar_aprobacion_base3.sql).
--
-- Se puede correr dos veces. Se quita con quitar_aprobacion_horas_base.sql.

-- 1. Que bases aprueban horas ------------------------------------------------------------
create table if not exists public.aprobacion_bases (
  base_erp    text primary key,                 -- como viene en employees.base ('3')
  base_nombre text not null unique,             -- como la nombran CombuAsigna y el biometrico ('BASE 3')
  activa      boolean not null default true,
  desde       timestamptz not null default now()
);
alter table public.aprobacion_bases enable row level security;
revoke all on public.aprobacion_bases from anon, authenticated;

-- Entra APAGADA; si ya existe (segunda corrida) no se toca como esta.
insert into public.aprobacion_bases (base_erp, base_nombre, activa)
values ('3', 'BASE 3', false)
on conflict (base_erp) do nothing;

-- 2. Columnas de la aprobacion en cada marca ---------------------------------------------
alter table public.asistencias
  add column if not exists aprobacion_base text,         -- null = va directo a Buk; 'pendiente'; 'aprobada'
  add column if not exists base_aprueba    text,         -- 'BASE 3'
  add column if not exists aprobada_por    text,         -- correo de la cuenta de la base
  add column if not exists aprobada_at     timestamptz,
  add column if not exists aprobacion_nota text,
  add column if not exists fecha_marcada   date,         -- la fecha y hora que marco el conductor,
  add column if not exists hora_marcada    time;         -- solo si la base la corrigio

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'asistencias_aprobacion_base_chk') then
    alter table public.asistencias
      add constraint asistencias_aprobacion_base_chk
      check (aprobacion_base is null or aprobacion_base in ('pendiente', 'aprobada')) not valid;
  end if;
end $$;

create index if not exists asistencias_por_aprobar_idx
  on public.asistencias (base_aprueba, fecha)
  where aprobacion_base = 'pendiente';
create index if not exists asistencias_base_aprueba_fecha_idx
  on public.asistencias (base_aprueba, fecha)
  where base_aprueba is not null;

-- 3. Historial de lo que hizo la base (quien, cuando, antes y despues) --------------------
create table if not exists public.asistencias_aprobaciones (
  id             bigint generated always as identity primary key,
  asistencia_id  uuid not null references public.asistencias(id) on delete cascade,
  base           text not null,
  accion         text not null,                 -- 'aprobada' | 'corregida'
  fecha_antes    date,
  hora_antes     time,
  fecha_despues  date,
  hora_despues   time,
  limite_entrada timestamp,                     -- la hora mas temprana permitida (solo entradas)
  nota           text,
  cuenta         text,
  creada_at      timestamptz not null default now()
);
alter table public.asistencias_aprobaciones enable row level security;
revoke all on public.asistencias_aprobaciones from anon, authenticated;
create index if not exists asistencias_aprobaciones_asistencia_idx
  on public.asistencias_aprobaciones (asistencia_id);

-- 4. Que base aprueba la marca de este colaborador ---------------------------------------
-- Devuelve 'BASE 3' o null. La salida de una jornada cuya entrada espera a la base
-- tambien espera (si no, Buk recibiria la salida sin su entrada).
create or replace function public.base_que_aprueba_horas(p_colaborador_id uuid, p_sentido text default null)
 returns text
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
declare
  v_dni  text;
  v_base text;
  v_ult  record;
begin
  if p_colaborador_id is null then
    return null;
  end if;

  if p_sentido = 'salida' then
    select a.aprobacion_base, a.base_aprueba
      into v_ult
      from public.asistencias a
     where a.colaborador_id = p_colaborador_id
       and a.sentido = 'entrada'
     order by a.fecha desc, a.hora desc, a.created_at desc
     limit 1;
    if v_ult.aprobacion_base = 'pendiente' and v_ult.base_aprueba is not null then
      return v_ult.base_aprueba;
    end if;
  end if;

  select regexp_replace(coalesce(c.dni, ''), '[^0-9]', '', 'g')
    into v_dni
    from public.colaboradores c
   where c.id = p_colaborador_id;
  if coalesce(v_dni, '') = '' then
    return null;
  end if;

  select b.base_nombre
    into v_base
    from public.aprobacion_bases b
   where b.activa
     and exists (
       select 1
         from public.employees e
        where e.activo
          and e.base = b.base_erp
          and upper(coalesce(e.cargo, '')) like '%CONDUCTOR%'
          and regexp_replace(coalesce(e.cedula, ''), '[^0-9]', '', 'g') = v_dni)
   order by b.base_nombre
   limit 1;

  return v_base;
end;
$function$;

revoke all on function public.base_que_aprueba_horas(uuid, text) from public, anon;
grant execute on function public.base_que_aprueba_horas(uuid, text) to authenticated, service_role;

-- 5. El trigger: la base de datos decide si la marca espera a la base ----------------------
create or replace function public.retener_marca_para_base()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_base text;
begin
  -- Nadie la puede poner "aprobada" ni "pendiente" desde afuera.
  new.aprobacion_base := null;
  new.base_aprueba := null;
  new.aprobada_por := null;
  new.aprobada_at := null;
  new.aprobacion_nota := null;
  new.fecha_marcada := null;
  new.hora_marcada := null;

  -- Ya entro a Buk (biometrico viejo sin recargar): no hay nada que retener.
  if coalesce(new.enviado_buk, false) then
    return new;
  end if;

  v_base := public.base_que_aprueba_horas(new.colaborador_id, new.sentido);
  if v_base is not null then
    new.aprobacion_base := 'pendiente';
    new.base_aprueba := v_base;
  end if;
  return new;
end;
$function$;

revoke all on function public.retener_marca_para_base() from public, anon, authenticated;

drop trigger if exists trg_02_retener_para_base on public.asistencias;
create trigger trg_02_retener_para_base
  before insert on public.asistencias
  for each row execute function public.retener_marca_para_base();

notify pgrst, 'reload schema';
