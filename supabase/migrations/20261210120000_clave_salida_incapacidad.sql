-- "Salida incapacidad" queda OCULTA: solo se abre con un código de acceso que tiene el coordinador.
-- El código NO queda en el código fuente: se guarda en Vault (secret 'clave_salida_incapacidad').
--
-- 1) verificar_clave_incapacidad(clave) -> true/false. La app solo muestra la pestaña si es true.
-- 2) generar_codigo_salida_manual ahora exige ese código (p_clave). Sin el código no se puede
--    registrar la salida, aunque alguien muestre la pestaña a la fuerza o llame la función directo.
--
-- PASO MANUAL (crear/cambiar el código; mayúsculas, minúsculas, espacios y guiones no importan):
--   select vault.create_secret('<código>', 'clave_salida_incapacidad', 'Código de acceso al módulo Salida incapacidad');
--   update vault.secrets set secret = '<nuevo código>' where name = 'clave_salida_incapacidad';

create or replace function public.verificar_clave_incapacidad(p_clave text)
returns boolean
language plpgsql
security definer
set search_path = public, vault
as $function$
declare
  v_clave text;
begin
  if auth.uid() is null or coalesce(p_clave, '') = '' then
    return false;
  end if;

  select decrypted_secret
    into v_clave
  from vault.decrypted_secrets
  where name = 'clave_salida_incapacidad'
  limit 1;

  if v_clave is null then
    return false; -- código no creado: nadie entra
  end if;

  return upper(regexp_replace(p_clave, '[^A-Za-z0-9]', '', 'g'))
       = upper(regexp_replace(v_clave, '[^A-Za-z0-9]', '', 'g'));
end;
$function$;

revoke all on function public.verificar_clave_incapacidad(text) from public, anon;
grant execute on function public.verificar_clave_incapacidad(text) to authenticated, service_role;

-- La versión anterior (2 parámetros) se cambia por esta (3 parámetros: + p_clave).
drop function if exists public.generar_codigo_salida_manual(text, text);

create function public.generar_codigo_salida_manual(
  p_colaborador_dni text,
  p_motivo text,
  p_clave text default null
) returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user  uuid := auth.uid();
  v_email text;
  v_codigo text;
  v_id    uuid;
  v_vence timestamptz;
begin
  if v_user is null then
    raise exception 'No autenticado' using errcode = 'P0001';
  end if;

  if not public.verificar_clave_incapacidad(p_clave) then
    raise exception 'Este módulo requiere el código de acceso.' using errcode = 'P0001';
  end if;

  select email into v_email from auth.users where id = v_user;

  v_codigo := lpad((floor(random() * 1000000))::int::text, 6, '0');
  v_vence  := now() + interval '5 minutes';

  insert into public.autorizaciones_salida_manual (
    usuario_id, usuario_email, colaborador_dni, motivo, codigo, vence_en
  ) values (
    v_user, v_email, p_colaborador_dni, p_motivo, v_codigo, v_vence
  ) returning id into v_id;

  return json_build_object('id', v_id, 'codigo', v_codigo, 'vence_en', v_vence);
end;
$$;

revoke all on function public.generar_codigo_salida_manual(text, text, text) from public, anon;
grant execute on function public.generar_codigo_salida_manual(text, text, text) to authenticated, service_role;

notify pgrst, 'reload schema';
