-- R8 — contrôle de l'âge à l'importation piloté par le pays de destination.
--   Sénégal : limites 10 ans (tourisme, utilitaire léger) ou 15 ans (camions/transport de personnes).
--   Gambie (import.age_exempt_countries) : aucune limite d'âge maximum.
-- Les millésimes sont choisis pour 2026 (même convention que le test 006 : 2010 = trop âgé pour 10 ans).
-- Chaque dossier est créé dans une instruction distincte de l'assertion : l'INSERT doit être visible du
-- SELECT interne de vehicle_age_check (une création en ligne partagerait le même snapshot et ne le serait pas).
begin;
create extension if not exists pgtap with schema extensions;

select plan(12);

insert into auth.users (id, email) values
  ('c1111111-1111-1111-1111-111111111111', 'pgtap25.ops@exemple.test');
insert into public.profiles (id, email, full_name, role) values
  ('c1111111-1111-1111-1111-111111111111', 'pgtap25.ops@exemple.test', 'Agent Test', 'ops');

create temporary table t (name text primary key, id uuid);
grant all on t to authenticated;

-- Contexte : agent opérations (rôle interne requis par vehicle_age_check).
select set_config('request.jwt.claims', '{"sub":"c1111111-1111-1111-1111-111111111111","role":"authenticated","aal":"aal1"}', true);
set local role authenticated;

with x as (
  insert into public.clients (kind, name, address, notify_phone)
  values ('person', 'Client Destination (test)', 'Dakar', '+221770000231') returning id
) insert into t select 'client', id from x;

-- Crée un dossier (platform/lot/vin renseignés pour tester aussi la garde de l'ordre d'achat) et mémorise son id.
create or replace procedure pg_temp.new_dossier(p_name text, p_year int, p_cat public.vehicle_category, p_dest public.destination_country)
language plpgsql as $$
declare
  v_id uuid;
begin
  insert into public.dossiers (client_id, platform, lot_number, vin, make, model, model_year, vehicle_category, destination_country)
  values ((select id from t where t.name = 'client'), 'copart', 'LOT-' || p_name,
          '1TESTDEST' || lpad((abs(hashtext(p_name)) % 100000000)::text, 8, '0'),
          'Toyota', 'Hilux', p_year, p_cat, p_dest)
  returning id into v_id;
  insert into t values (p_name, v_id);
end;
$$;

call pg_temp.new_dossier('sn_8_pass', 2018, 'passenger', 'senegal');
call pg_temp.new_dossier('sn_12_pass', 2014, 'passenger', 'senegal');
call pg_temp.new_dossier('sn_12_truck', 2014, 'truck_or_bus', 'senegal');
call pg_temp.new_dossier('sn_16_pass', 2010, 'passenger', 'senegal');
call pg_temp.new_dossier('gm_20_pass', 2006, 'passenger', 'gambia');
call pg_temp.new_dossier('gm_25_truck', 2001, 'truck_or_bus', 'gambia');
call pg_temp.new_dossier('bascule', 2006, 'passenger', 'senegal');
call pg_temp.new_dossier('gm_po', 2006, 'passenger', 'gambia');
call pg_temp.new_dossier('sn_po', 2006, 'passenger', 'senegal');

-- 1. Sénégal, 8 ans, tourisme (limite 10) : accepté.
select is((select status from public.vehicle_age_check((select id from t where name = 'sn_8_pass'))), 'ok',
  'Sénégal — 8 ans, tourisme (limite 10) : conforme');

-- 2. Sénégal, 12 ans, tourisme (limite 10) : refusé.
select is((select status from public.vehicle_age_check((select id from t where name = 'sn_12_pass'))), 'too_old',
  'Sénégal — 12 ans, tourisme (limite 10) : trop âgé');

-- 3. Sénégal, 12 ans, camions/transport de personnes (limite 15) : accepté.
select is((select status from public.vehicle_age_check((select id from t where name = 'sn_12_truck'))), 'ok',
  'Sénégal — 12 ans, camion/bus (limite 15) : conforme');

-- 4. Sénégal, 16 ans, tourisme (limite 10) : refusé.
select is((select status from public.vehicle_age_check((select id from t where name = 'sn_16_pass'))), 'too_old',
  'Sénégal — 16 ans, tourisme (limite 10) : trop âgé');

-- 5. Gambie, 20 ans, tourisme : accepté (aucune limite).
select is((select status from public.vehicle_age_check((select id from t where name = 'gm_20_pass'))), 'ok',
  'Gambie — 20 ans, tourisme : accepté (aucune limite)');

-- 6. Gambie : la fonction ne renvoie aucune limite (max_age null), marqueur de l'exemption.
select ok((select max_age from public.vehicle_age_check((select id from t where name = 'gm_20_pass'))) is null,
  'Gambie — aucune limite d’âge renvoyée (max_age null)');

-- 7. Gambie, 25 ans, camions/transport de personnes : accepté (aucune limite).
select is((select status from public.vehicle_age_check((select id from t where name = 'gm_25_truck'))), 'ok',
  'Gambie — 25 ans, camion/bus : accepté (aucune limite)');

-- 8-10. Bascule du pays de destination : la validation se refait selon le pays sélectionné.
select is((select status from public.vehicle_age_check((select id from t where name = 'bascule'))), 'too_old',
  'Bascule — Sénégal, 20 ans, tourisme : trop âgé');
update public.dossiers set destination_country = 'gambia' where id = (select id from t where name = 'bascule');
select is((select status from public.vehicle_age_check((select id from t where name = 'bascule'))), 'ok',
  'Bascule — passage à la Gambie : revalidé et accepté');
update public.dossiers set destination_country = 'senegal' where id = (select id from t where name = 'bascule');
select is((select status from public.vehicle_age_check((select id from t where name = 'bascule'))), 'too_old',
  'Bascule — retour au Sénégal : revalidé et de nouveau refusé');

-- 11. Garde de l'ordre d'achat : un véhicule de 20 ans destiné à la Gambie passe (aucune limite).
insert into public.purchase_orders (dossier_id, max_bid_cents, deposit_cents)
  values ((select id from t where name = 'gm_po'), 500000, 150000);
select lives_ok(
  $$ select public.register_purchase_order_document((select id from t where name = 'gm_po'), 'test/25/oa-gm.docx', 'oa.docx', 100, repeat('a', 64), 'v') $$,
  'Garde — ordre d’achat généré pour un véhicule de 20 ans destiné à la Gambie');

-- 12. Même véhicule destiné au Sénégal : la garde bloque (trop âgé, sans dérogation).
insert into public.purchase_orders (dossier_id, max_bid_cents, deposit_cents)
  values ((select id from t where name = 'sn_po'), 500000, 150000);
select throws_ok(
  $$ select public.register_purchase_order_document((select id from t where name = 'sn_po'), 'test/25/oa-sn.docx', 'oa.docx', 100, repeat('b', 64), 'v') $$,
  '22023', null, 'Garde — ordre d’achat bloqué pour un véhicule de 20 ans destiné au Sénégal');

select * from finish();
rollback;
