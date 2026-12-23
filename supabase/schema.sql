-- Schema area riservata Crewin (crewin.it) — Supabase free tier.
-- Idempotente: si può rilanciare per intero nello SQL Editor di Supabase.
--
-- Modello: il sito resta statico e pubblico; qui vivono SOLO i dati riservati.
--   members         chi può entrare (email → crew_id), stato richiesta, ruolo admin
--   access_requests richieste di accesso dal form pubblico di unisciti.html
--   profiles        campi profilo EDITABILI dal membro (mai stats/gradi: quelli
--                   restano calcolati nel crew.json statico; mai dieta/allergie)
--   private_blobs   payload JSON riservati scritti dalla CI (oggi solo 'conti';
--                   gli arrivi sono tornati pubblici in site/data/arrivi.json)
--
-- Identità: auth.users si aggancia a members SOLO per email (auth.jwt()->>'email').
-- Niente user_id da mantenere, niente trigger di linkage.

-- ── Tabelle ────────────────────────────────────────────────────────────────

create table if not exists public.members (
  crew_id    text primary key,
  email      text not null unique,
  role       text not null default 'member' check (role in ('member','admin')),
  status     text not null default 'pending' check (status in ('pending','approved','blocked')),
  created_at timestamptz not null default now()
);

create table if not exists public.access_requests (
  id         bigint generated always as identity primary key,
  name       text not null,
  email      text not null,
  message    text,
  status     text not null default 'new' check (status in ('new','approved','rejected')),
  created_at timestamptz not null default now()
);

create table if not exists public.profiles (
  crew_id    text primary key,
  nick       text,
  instagram  text,
  motto      text,
  funfact    text,
  valigia    text,
  specialita text,
  esperienza text,
  ruolo      text,
  birth_md   text,  -- compleanno "MM-GG", MAI l'anno (oroscopo di bordo)
  updated_at timestamptz not null default now()
);
alter table public.profiles add column if not exists birth_md text;

create table if not exists public.private_blobs (
  key        text primary key,
  payload    jsonb not null,
  updated_at timestamptz not null default now()
);

-- Like sugli aneddoti e voti "qualità" della ciurma — PUBBLICI (anon insert/select).
-- Migrati qui il 2026-07-24 dal progetto separato "nina-crewin", che non aveva
-- keep-alive e rischiava la pausa automatica dopo 7gg di inattività.
create table if not exists public.nina_likes (
  id         bigint generated always as identity primary key,
  anecdote_id text not null,
  device_id  text not null,
  created_at timestamptz not null default now()
);
alter table public.nina_likes enable row level security;
drop policy if exists nina_likes_insert on public.nina_likes;
create policy nina_likes_insert on public.nina_likes for insert to anon, authenticated
  with check (length(anecdote_id) between 1 and 80 and length(device_id) between 8 and 64);
grant select, insert on public.nina_likes to anon, authenticated;

create or replace view public.nina_likes_counts as
  select anecdote_id, count(*)::int as likes from public.nina_likes group by anecdote_id;
grant select on public.nina_likes_counts to anon, authenticated;

create table if not exists public.nina_qualities (
  id         bigint generated always as identity primary key,
  member_id  text not null,
  quality    text not null,
  device_id  text not null,
  created_at timestamptz not null default now()
);
alter table public.nina_qualities enable row level security;
drop policy if exists nina_qualities_insert on public.nina_qualities;
create policy nina_qualities_insert on public.nina_qualities for insert to anon, authenticated
  with check (
    length(member_id) between 1 and 60
    and length(device_id) between 8 and 64
    and quality = any (array[
      'Mano ferma al timone','Stratega di rotta','Nervi saldi in burrasca','Cuoco di bordo',
      'Barman di rada','Ciapinaro — risolve tutto','Pesca miracolosa','Tuffi da paura',
      'Anima della festa','Polleggio assoluto','Occhio fotografico','Jolly infaticabile'
    ])
  );
grant select, insert on public.nina_qualities to anon, authenticated;

create or replace view public.nina_qualities_counts as
  select member_id, quality, count(*)::int as votes from public.nina_qualities group by member_id, quality;
grant select on public.nina_qualities_counts to anon, authenticated;

-- updated_at automatico sull'editor profilo
create or replace function public.touch_updated_at() returns trigger
language plpgsql as $$
begin new.updated_at = now(); return new; end $$;

drop trigger if exists profiles_touch on public.profiles;
create trigger profiles_touch before update on public.profiles
  for each row execute function public.touch_updated_at();

-- ── Helper per le policy (SECURITY DEFINER: evitano la ricorsione RLS) ─────

create or replace function public.current_email() returns text
language sql stable security definer set search_path = public as
$$ select coalesce(auth.jwt()->>'email', '') $$;

create or replace function public.my_crew_id() returns text
language sql stable security definer set search_path = public as
$$ select crew_id from public.members
   where email = public.current_email() and status = 'approved' limit 1 $$;

create or replace function public.is_approved() returns boolean
language sql stable security definer set search_path = public as
$$ select exists (select 1 from public.members
   where email = public.current_email() and status = 'approved') $$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as
$$ select exists (select 1 from public.members
   where email = public.current_email() and status = 'approved' and role = 'admin') $$;

-- ── RLS ────────────────────────────────────────────────────────────────────

alter table public.members         enable row level security;
alter table public.access_requests enable row level security;
alter table public.profiles        enable row level security;
alter table public.private_blobs   enable row level security;

-- members: ognuno vede la propria riga (anche se pending: serve alla UI per
-- dire "in attesa di approvazione"); l'admin gestisce tutto.
drop policy if exists members_select_own on public.members;
create policy members_select_own on public.members
  for select to authenticated using (email = public.current_email());

drop policy if exists members_admin_all on public.members;
create policy members_admin_all on public.members
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- access_requests: il form pubblico può SOLO inserire; legge/aggiorna solo l'admin.
drop policy if exists access_requests_insert_public on public.access_requests;
create policy access_requests_insert_public on public.access_requests
  for insert to anon, authenticated with check (status = 'new');

drop policy if exists access_requests_admin_all on public.access_requests;
create policy access_requests_admin_all on public.access_requests
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- profiles: le schede sono PUBBLICHE (decisione Edo 2026-07-16 — come lo erano
-- nel vecchio crew.json); ognuno aggiorna SOLO la propria; gestione completa
-- solo admin (il seed passa dalla service key, che bypassa RLS).
drop policy if exists profiles_select_members on public.profiles;
drop policy if exists profiles_select_public on public.profiles;
create policy profiles_select_public on public.profiles
  for select to anon, authenticated using (true);

drop policy if exists profiles_update_own on public.profiles;
create policy profiles_update_own on public.profiles
  for update to authenticated
  using (crew_id = public.my_crew_id()) with check (crew_id = public.my_crew_id());

-- un membro appena approvato può non avere ancora la riga: può crearla,
-- ma SOLO la propria (l'editor usa upsert)
drop policy if exists profiles_insert_own on public.profiles;
create policy profiles_insert_own on public.profiles
  for insert to authenticated with check (crew_id = public.my_crew_id());

drop policy if exists profiles_admin_all on public.profiles;
create policy profiles_admin_all on public.profiles
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- private_blobs: sola lettura per i membri approvati; scrive solo la CI
-- (service key, bypassa RLS) o l'admin.
drop policy if exists private_blobs_select_members on public.private_blobs;
create policy private_blobs_select_members on public.private_blobs
  for select to authenticated using (public.is_approved());

drop policy if exists private_blobs_admin_all on public.private_blobs;
create policy private_blobs_admin_all on public.private_blobs
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- voyage_finance: riepilogo finanziario PERSONALE del viaggio (tab "Il tuo
-- viaggio" in membro.html). Un payload jsonb per membro, generato da
-- scripts/build_finance.py dall'Excel locale (mai in CI, mai nel repo).
-- A differenza di private_blobs ('conti', condiviso fra gli approvati),
-- qui la riga e' individuale: la legge SOLO il membro stesso (o l'admin).
create table if not exists public.voyage_finance (
  crew_id    text primary key,
  payload    jsonb not null,
  updated_at timestamptz not null default now()
);

alter table public.voyage_finance enable row level security;

drop policy if exists voyage_finance_select_own on public.voyage_finance;
create policy voyage_finance_select_own on public.voyage_finance
  for select to authenticated
  using (crew_id = public.my_crew_id() or public.is_admin());

drop policy if exists voyage_finance_admin_all on public.voyage_finance;
create policy voyage_finance_admin_all on public.voyage_finance
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- bot_state: stato del bot Telegram della Plancia (edge function
-- telegram-position) — oggi solo il throttle della live location (una riga,
-- key 'telegram_position', value {"ts": epoch_ms dell'ultimo dispatch}).
-- Scrive/legge SOLO la service role della funzione: RLS attiva senza policy,
-- nessun grant ad anon/authenticated.
create table if not exists public.bot_state (
  key        text primary key,
  value      jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.bot_state enable row level security;

-- ── Questionario Estate 2027 (2027.html, dai QR della festa del 23/12/2026) ──
-- Il pubblico puo' SOLO inserire; legge e cancella solo l'admin (admin.html).
-- Sul sito escono solo i conteggi, dalla funzione qui sotto. Codici = 2027.html.
create table if not exists public.sondaggio_2027 (
  id          uuid primary key default gen_random_uuid(),
  created_at  timestamptz not null default now(),
  nome        text not null check (char_length(btrim(nome)) between 2 and 80),
  contatto    text check (char_length(contatto) <= 120),
  quante      smallint not null check (quante between 0 and 3),        -- 0 = non lo so ancora
  settimane   text[] not null check (cardinality(settimane) between 1 and 8 and settimane <@ array[
                '2027-07-17','2027-07-24','2027-07-31','2027-08-07','2027-08-14','2027-08-21','2027-08-28','2027-09-04']),
  mari        text[] not null check (cardinality(mari) between 1 and 4 and mari <@ array[
                'eolie','sardegna','baleari','grecia']),               -- in ordine: il primo e' il preferito
  budget      text not null check (budget in ('fino_1250','1250_1500','1500_1800','1800_2300','oltre_2300')),
  con_chi     text check (con_chi in ('solo','coppia','amici','famiglia')),
  cabina      text check (cabina in ('doppia_bagno','doppia','singolo','indifferente')),
  esperienza  text check (esperienza in ('prima_volta','ospite','aiuto','patente')),
  interessi   text[] check (cardinality(interessi) <= 6 and interessi <@ array[
                'vela','bagni','serate','trekking','relax','cibo']),
  acconto     text check (acconto in ('si','dipende','no')),
  note        text check (char_length(note) <= 600)
);
alter table public.sondaggio_2027 enable row level security;

drop policy if exists sondaggio_2027_insert on public.sondaggio_2027;
create policy sondaggio_2027_insert on public.sondaggio_2027
  for insert to anon, authenticated with check (true);
drop policy if exists sondaggio_2027_admin_select on public.sondaggio_2027;
create policy sondaggio_2027_admin_select on public.sondaggio_2027
  for select to authenticated using (public.is_admin());
drop policy if exists sondaggio_2027_admin_delete on public.sondaggio_2027;
create policy sondaggio_2027_admin_delete on public.sondaggio_2027
  for delete to authenticated using (public.is_admin());

revoke all on public.sondaggio_2027 from anon, authenticated;
grant insert (nome, contatto, quante, settimane, mari, budget, con_chi, cabina, esperienza, interessi, acconto, note)
  on public.sondaggio_2027 to anon, authenticated;
grant select, delete on public.sondaggio_2027 to authenticated;       -- filtrati dalla RLS: solo admin

-- Conteggi pubblici: mai nomi ne' budget; sotto le 5 risposte solo il totale.
-- Se uno rimanda il modulo con lo stesso nome vale l'ultima risposta.
-- Punti: 4 al primo mare, 3 al secondo, 2 al terzo, 1 al quarto.
create or replace function public.sondaggio_2027_conteggi() returns jsonb
language sql stable security definer set search_path = public as $$
  with u as (
    select distinct on (lower(btrim(nome))) mari, settimane
    from sondaggio_2027 order by lower(btrim(nome)), created_at desc
  ), n as (select count(*) c from u),
  m as (
    select t.mare, sum(5 - t.pos) punti, count(*) filter (where t.pos = 1) primi
    from u, unnest(u.mari) with ordinality t(mare, pos) group by t.mare
  ), s as (
    select w, count(*) c from u, unnest(u.settimane) w group by w
  )
  select case when n.c < 5 then jsonb_build_object('risposte', n.c)
    else jsonb_build_object('risposte', n.c,
      'mari', (select jsonb_object_agg(mare, jsonb_build_object('punti', punti, 'primi', primi)) from m),
      'settimane', (select jsonb_object_agg(w, c) from s)) end
  from n $$;
revoke all on function public.sondaggio_2027_conteggi() from public;
grant execute on function public.sondaggio_2027_conteggi() to anon, authenticated;

-- ── Grants espliciti (Supabase li dà di default, qui sono documentati) ─────
grant usage on schema public to anon, authenticated;
grant select, insert, update on public.members, public.access_requests,
      public.profiles, public.private_blobs to authenticated;
grant insert on public.access_requests to anon;
grant select on public.profiles to anon;
grant select on public.voyage_finance to authenticated;   -- niente anon, niente write

-- ── Voto degli ospiti sulla location (matrimonio.html, festa del 23/12/2026) ──
-- Anonimo: un voto per telefono. Il pubblico puo' SOLO inserire; fuori escono solo i conteggi.
create table if not exists public.voto_location (
  dispositivo uuid primary key,
  created_at  timestamptz not null default now(),
  scelta      text not null check (scelta in ('tabiano','desvergers','oneto','marcosanti','monterado',
                'quattrocolonne','palo','montalfeo','capitano','mallaui'))
);
alter table public.voto_location enable row level security;
drop policy if exists voto_location_insert on public.voto_location;
create policy voto_location_insert on public.voto_location
  for insert to anon, authenticated with check (true);
revoke all on public.voto_location from anon, authenticated;
grant insert (dispositivo, scelta) on public.voto_location to anon, authenticated;
create or replace function public.voto_location_conteggi() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_object_agg(scelta, c), '{}'::jsonb)
  from (select scelta, count(*) c from voto_location group by scelta) t $$;
revoke all on function public.voto_location_conteggi() from public;
grant execute on function public.voto_location_conteggi() to anon, authenticated;
