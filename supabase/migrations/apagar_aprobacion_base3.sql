-- APAGAR la aprobacion de horas de la Base 3: las marcas NUEVAS vuelven a ir directo a Buk.
-- Las que ya estaban esperando NO se pierden: siguen en CombuAsigna > Mi base > Aprobar horas
-- y la base las aprueba alli (el boton se sigue viendo mientras queden por aprobar).
update public.aprobacion_bases
   set activa = false
 where base_erp = '3';

select b.base_nombre, b.activa,
       (select count(*) from public.asistencias a
         where a.aprobacion_base = 'pendiente' and a.base_aprueba = b.base_nombre) as siguen_por_aprobar
  from public.aprobacion_bases b
 order by b.base_erp;
