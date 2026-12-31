-- Playo: everything the server needs, in one file.
-- Supabase > SQL Editor > New query > paste this whole file > Run. Safe to run again after updates.
-- Then run owner.sql (it holds the admin email and is not published to GitHub).
-- Also turn on: Authentication > Sign In / Providers > "Allow anonymous sign-ins"
-- (every player gets a silent account, so the admin dashboard counts everyone).

------------------------------------------------------------------ admins
create table if not exists public.admins (email text primary key);
alter table public.admins enable row level security;   -- no policies: only SQL / service role can see it

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')));
$$;
grant execute on function public.is_admin() to anon, authenticated;

------------------------------------------------------------------ questions
create table if not exists public.questions (
  id          text primary key,
  kind        text not null check (kind in ('quiz', 'deceit')),
  cat         text not null default 'عام',
  data        jsonb not null,          -- quiz: {q, a:[correct, wrong...], img, x2}; deceit: {q, a, alt:[], f:[], img}
  active      boolean not null default true,
  updated_at  timestamptz not null default now()
);
alter table public.questions enable row level security;
drop policy if exists "players read active questions" on public.questions;
create policy "players read active questions" on public.questions for select using (active = true);
drop policy if exists "owner manages questions" on public.questions;
create policy "owner manages questions" on public.questions for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

------------------------------------------------------------------ categories (premium-only ones)
create table if not exists public.categories (
  name        text primary key,
  premium     boolean not null default false,
  updated_at  timestamptz not null default now()
);
alter table public.categories enable row level security;
drop policy if exists "everyone reads categories" on public.categories;
create policy "everyone reads categories" on public.categories for select using (true);
drop policy if exists "owner manages categories" on public.categories;
create policy "owner manages categories" on public.categories for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

------------------------------------------------------------------ app settings (games on/off, free/premium)
create table if not exists public.app_config (
  key         text primary key,
  value       jsonb not null,
  updated_at  timestamptz not null default now()
);
alter table public.app_config enable row level security;
drop policy if exists "everyone reads config" on public.app_config;
create policy "everyone reads config" on public.app_config for select using (true);
drop policy if exists "owner writes config" on public.app_config;
create policy "owner writes config" on public.app_config for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

------------------------------------------------------------------ players
create table if not exists public.profiles (
  id             uuid primary key references auth.users(id) on delete cascade,
  username       text not null default '',
  avatar         text not null default '🙂',
  country        text not null default '',
  xp             integer not null default 0,
  points         integer not null default 0,
  matches        integer not null default 0,
  wins           integer not null default 0,
  created_at     timestamptz not null default now(),
  last_seen      timestamptz not null default now(),
  -- set only by the server (webhook, admin, codes):
  premium_until  timestamptz,
  premium_since  timestamptz,
  premium_plan   text,
  games          text[] not null default '{}',     -- games the admin unlocked for this player
  discount       integer not null default 0,       -- personal discount % shown on the subscription screen
  banned         boolean not null default false,
  game_counts    jsonb not null default '{}',      -- matches per game, kept by the match log
  updated_at     timestamptz not null default now()
);
alter table public.profiles add column if not exists created_at timestamptz not null default now();
alter table public.profiles add column if not exists last_seen timestamptz not null default now();
alter table public.profiles add column if not exists premium_since timestamptz;
alter table public.profiles add column if not exists games text[] not null default '{}';
alter table public.profiles add column if not exists discount integer not null default 0;
alter table public.profiles add column if not exists banned boolean not null default false;
alter table public.profiles add column if not exists game_counts jsonb not null default '{}';

alter table public.profiles enable row level security;
drop policy if exists "players read own profile" on public.profiles;
create policy "players read own profile" on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_admin());
drop policy if exists "players create own profile" on public.profiles;
create policy "players create own profile" on public.profiles for insert to authenticated with check (id = auth.uid());
drop policy if exists "players update own profile" on public.profiles;
create policy "players update own profile" on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

-- players may write their game fields only, never subscription / admin fields
revoke insert, update on public.profiles from authenticated, anon;
grant select on public.profiles to authenticated;
grant insert (id, username, avatar, country, xp, points, matches, wins, last_seen) on public.profiles to authenticated;
grant update (id, username, avatar, country, xp, points, matches, wins, last_seen) on public.profiles to authenticated;

create or replace function public.touch_row() returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end $$;
drop trigger if exists profiles_touch on public.profiles;
create trigger profiles_touch before update on public.profiles for each row execute function public.touch_row();
drop trigger if exists questions_touch on public.questions;
create trigger questions_touch before update on public.questions for each row execute function public.touch_row();

-- premium_since: when a subscription starts (or restarts after it ran out)
create or replace function public.premium_start() returns trigger language plpgsql as $$
begin
  if new.premium_until is not null and new.premium_until > now()
     and (old.premium_until is null or old.premium_until < now()) then
    new.premium_since = now();
  end if;
  return new;
end $$;
drop trigger if exists profiles_premium_start on public.profiles;
create trigger profiles_premium_start before update of premium_until on public.profiles
  for each row execute function public.premium_start();

------------------------------------------------------------------ match log
create table if not exists public.matches (
  id          bigserial primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  game        text not null,
  mode        text not null default 'solo',
  place       integer,
  players     integer not null default 1,
  pts         integer not null default 0,
  win         boolean not null default false,
  created_at  timestamptz not null default now()
);
create index if not exists matches_created on public.matches (created_at desc);
create index if not exists matches_user on public.matches (user_id, created_at desc);
alter table public.matches enable row level security;
drop policy if exists "players log own matches" on public.matches;
create policy "players log own matches" on public.matches for insert to authenticated
  with check (user_id = auth.uid() and not exists (select 1 from public.profiles p where p.id = auth.uid() and p.banned));
drop policy if exists "players read own matches" on public.matches;
create policy "players read own matches" on public.matches for select to authenticated
  using (user_id = auth.uid() or public.is_admin());

create or replace function public.count_match() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.profiles
     set game_counts = jsonb_set(game_counts, array[new.game], to_jsonb(coalesce((game_counts ->> new.game)::int, 0) + 1)),
         last_seen = now()
   where id = new.user_id;
  return new;
end $$;
drop trigger if exists matches_count on public.matches;
create trigger matches_count after insert on public.matches for each row execute function public.count_match();

------------------------------------------------------------------ players' own question sets (Premium)
create table if not exists public.user_sets (
  id          text primary key,
  owner       uuid not null references auth.users(id) on delete cascade default auth.uid(),
  name        text not null,
  kind        text not null check (kind in ('quiz', 'deceit')),
  questions   jsonb not null default '[]',
  updated_at  timestamptz not null default now()
);
alter table public.user_sets enable row level security;
drop policy if exists "owners manage their sets" on public.user_sets;
create policy "owners manage their sets" on public.user_sets for all to authenticated
  using (owner = auth.uid() or public.is_admin()) with check (owner = auth.uid());
drop trigger if exists user_sets_touch on public.user_sets;
create trigger user_sets_touch before update on public.user_sets for each row execute function public.touch_row();

------------------------------------------------------------------ gift / discount codes
create table if not exists public.promo_codes (
  code        text primary key,
  kind        text not null check (kind in ('days', 'games', 'percent')),
  days        integer not null default 0,
  games       text[] not null default '{}',
  percent     integer not null default 0,
  max_uses    integer not null default 1,
  uses        integer not null default 0,
  expires_at  timestamptz,
  note        text not null default '',
  created_at  timestamptz not null default now()
);
create table if not exists public.redemptions (
  code     text not null references public.promo_codes(code) on delete cascade,
  user_id  uuid not null references auth.users(id) on delete cascade,
  at       timestamptz not null default now(),
  primary key (code, user_id)
);
alter table public.promo_codes enable row level security;
alter table public.redemptions enable row level security;
drop policy if exists "owner manages codes" on public.promo_codes;
create policy "owner manages codes" on public.promo_codes for all to authenticated
  using (public.is_admin()) with check (public.is_admin());
drop policy if exists "owner reads redemptions" on public.redemptions;
create policy "owner reads redemptions" on public.redemptions for select to authenticated using (public.is_admin());

-- a player types a code in the app
create or replace function public.redeem_code(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.promo_codes; uid uuid := auth.uid();
begin
  if uid is null then return jsonb_build_object('ok', false, 'err', 'login'); end if;
  select * into c from public.promo_codes where code = upper(trim(p_code)) for update;
  if not found then return jsonb_build_object('ok', false, 'err', 'bad'); end if;
  if c.expires_at is not null and c.expires_at < now() then return jsonb_build_object('ok', false, 'err', 'expired'); end if;
  if c.uses >= c.max_uses then return jsonb_build_object('ok', false, 'err', 'used'); end if;
  if exists (select 1 from public.redemptions where code = c.code and user_id = uid) then return jsonb_build_object('ok', false, 'err', 'again'); end if;
  insert into public.redemptions (code, user_id) values (c.code, uid);
  update public.promo_codes set uses = uses + 1 where code = c.code;
  if c.kind = 'days' then
    update public.profiles set premium_until = greatest(coalesce(premium_until, now()), now()) + make_interval(days => c.days),
           premium_plan = coalesce(nullif(premium_plan, ''), 'gift') where id = uid;
  elsif c.kind = 'games' then
    update public.profiles set games = (select array(select distinct unnest(games || c.games))) where id = uid;
  else
    update public.profiles set discount = greatest(discount, c.percent) where id = uid;
  end if;
  return jsonb_build_object('ok', true, 'kind', c.kind, 'days', c.days, 'games', to_jsonb(c.games), 'percent', c.percent);
end $$;
grant execute on function public.redeem_code(text) to authenticated;

------------------------------------------------------------------ admin actions on one player
create or replace function public.admin_player(p_id uuid, p_days integer default null, p_clear boolean default false,
  p_games text[] default null, p_discount integer default null, p_banned boolean default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  if p_clear then update public.profiles set premium_until = null, premium_plan = null where id = p_id; end if;
  if p_days is not null and p_days > 0 then
    update public.profiles set premium_until = greatest(coalesce(premium_until, now()), now()) + make_interval(days => p_days),
           premium_plan = coalesce(nullif(premium_plan, ''), 'gift') where id = p_id;
  end if;
  if p_games is not null then update public.profiles set games = p_games where id = p_id; end if;
  if p_discount is not null then update public.profiles set discount = greatest(0, least(100, p_discount)) where id = p_id; end if;
  if p_banned is not null then update public.profiles set banned = p_banned where id = p_id; end if;
end $$;
grant execute on function public.admin_player(uuid, integer, boolean, text[], integer, boolean) to authenticated;

------------------------------------------------------------------ dashboard numbers
create or replace function public.admin_stats() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  select jsonb_build_object(
    'players',      (select count(*) from profiles),
    'new7',         (select count(*) from profiles where created_at > now() - interval '7 days'),
    'active1',      (select count(*) from profiles where last_seen > now() - interval '1 day'),
    'active7',      (select count(*) from profiles where last_seen > now() - interval '7 days'),
    'premium',      (select count(*) from profiles where premium_until > now()),
    'plans',        (select coalesce(jsonb_object_agg(pl, n), '{}') from (select coalesce(premium_plan, '?') pl, count(*) n from profiles where premium_until > now() group by 1) x),
    'matches1',     (select count(*) from matches where created_at > now() - interval '1 day'),
    'matches7',     (select count(*) from matches where created_at > now() - interval '7 days'),
    'games30',      (select coalesce(jsonb_object_agg(game, n), '{}') from (select game, count(*) n from matches where created_at > now() - interval '30 days' group by game) x),
    'days14',       (select coalesce(jsonb_agg(jsonb_build_object('d', d, 'n', n) order by d), '[]') from
                      (select date_trunc('day', created_at)::date d, count(*) n from matches where created_at > now() - interval '14 days' group by 1) x)
  ) into r;
  return r;
end $$;
grant execute on function public.admin_stats() to authenticated;

------------------------------------------------------------------ pictures
insert into storage.buckets (id, name, public) values ('qimg', 'qimg', true) on conflict (id) do update set public = true;
drop policy if exists "owner uploads question images" on storage.objects;
create policy "owner uploads question images" on storage.objects for insert to authenticated
  with check (bucket_id = 'qimg' and (public.is_admin() or (storage.foldername(name))[1] = 'u' and (storage.foldername(name))[2] = auth.uid()::text));
drop policy if exists "owner updates question images" on storage.objects;
create policy "owner updates question images" on storage.objects for update to authenticated
  using (bucket_id = 'qimg' and (public.is_admin() or (storage.foldername(name))[1] = 'u' and (storage.foldername(name))[2] = auth.uid()::text));

------------------------------------------------------------------ admin email needs no confirmation link
create or replace function public.autoconfirm_admin() returns trigger
language plpgsql security definer set search_path = public, auth as $$
begin
  if new.email is not null and exists (select 1 from public.admins a where lower(a.email) = lower(new.email)) then
    new.email_confirmed_at = coalesce(new.email_confirmed_at, now());
  end if;
  return new;
end $$;
revoke execute on function public.autoconfirm_admin() from public, anon, authenticated;
drop trigger if exists playo_autoconfirm_admin on auth.users;
create trigger playo_autoconfirm_admin before insert or update of email on auth.users
  for each row execute function public.autoconfirm_admin();

-- signed-out visitors cannot call these at all
revoke execute on function public.admin_player(uuid, integer, boolean, text[], integer, boolean) from public, anon;
revoke execute on function public.admin_stats() from public, anon;
revoke execute on function public.redeem_code(text) from public, anon;
revoke execute on function public.is_admin() from public, anon;
revoke execute on function public.count_match() from public, anon, authenticated;

------------------------------------------------------------------ plans (plus / premium), 24h passes, revenue, direct ads
-- (same as the migration "playo_tiers_ads_revenue" applied on the server)
alter table public.profiles add column if not exists tier text;
alter table public.profiles add column if not exists passes jsonb not null default '{}';
alter table public.categories add column if not exists free boolean not null default false;
alter table public.promo_codes add column if not exists tier text not null default 'plus';
create table if not exists public.payments (
  id bigserial primary key, user_id uuid references auth.users(id) on delete set null, product text not null, tier text,
  kind text not null default 'sub', amount numeric(10,2) not null default 0, currency text not null default 'USD',
  store text, event_id text unique, created_at timestamptz not null default now());
create index if not exists payments_created on public.payments (created_at desc);
alter table public.payments enable row level security;
drop policy if exists "owner reads payments" on public.payments;
create policy "owner reads payments" on public.payments for select to authenticated using (public.is_admin());
create table if not exists public.ads (
  id bigserial primary key, title text not null default '', img text not null, url text not null default '',
  active boolean not null default true, starts timestamptz, ends timestamptz, weight integer not null default 1,
  impressions bigint not null default 0, clicks bigint not null default 0, created_at timestamptz not null default now());
alter table public.ads enable row level security;
drop policy if exists "everyone sees live ads" on public.ads;
create policy "everyone sees live ads" on public.ads for select using (active = true or public.is_admin());
drop policy if exists "owner manages ads" on public.ads;
create policy "owner manages ads" on public.ads for all to authenticated using (public.is_admin()) with check (public.is_admin());
-- advertiser name, target countries (null = everywhere) and a paid view package (null = unlimited)
alter table public.ads add column if not exists advertiser text not null default '';
alter table public.ads add column if not exists countries text[];
alter table public.ads add column if not exists max_impressions bigint;
create or replace function public.ad_event(p_id bigint, p_click boolean default false) returns void
language sql security definer set search_path = public as $$
  update public.ads set impressions = impressions + case when p_click then 0 else 1 end, clicks = clicks + case when p_click then 1 else 0 end
   where id = p_id and active and (p_click or max_impressions is null or impressions < max_impressions); $$;
grant execute on function public.ad_event(bigint, boolean) to anon, authenticated;

create or replace function public.redeem_code(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.promo_codes; uid uuid := auth.uid();
begin
  if uid is null then return jsonb_build_object('ok', false, 'err', 'login'); end if;
  select * into c from public.promo_codes where code = upper(trim(p_code)) for update;
  if not found then return jsonb_build_object('ok', false, 'err', 'bad'); end if;
  if c.expires_at is not null and c.expires_at < now() then return jsonb_build_object('ok', false, 'err', 'expired'); end if;
  if c.uses >= c.max_uses then return jsonb_build_object('ok', false, 'err', 'used'); end if;
  if exists (select 1 from public.redemptions where code = c.code and user_id = uid) then return jsonb_build_object('ok', false, 'err', 'again'); end if;
  insert into public.redemptions (code, user_id) values (c.code, uid);
  update public.promo_codes set uses = uses + 1 where code = c.code;
  if c.kind = 'days' then
    update public.profiles set
      tier = case when premium_until > now() and coalesce(tier, 'premium') = 'premium' then 'premium' else coalesce(c.tier, 'plus') end,
      premium_until = greatest(coalesce(premium_until, now()), now()) + make_interval(days => c.days),
      premium_plan = coalesce(nullif(premium_plan, ''), 'gift') where id = uid;
  elsif c.kind = 'games' then
    update public.profiles set games = (select array(select distinct unnest(games || c.games))) where id = uid;
  else
    update public.profiles set discount = greatest(discount, c.percent) where id = uid;
  end if;
  return jsonb_build_object('ok', true, 'kind', c.kind, 'tier', c.tier, 'days', c.days, 'games', to_jsonb(c.games), 'percent', c.percent);
end $$;
revoke execute on function public.redeem_code(text) from public, anon;
grant execute on function public.redeem_code(text) to authenticated;

create or replace function public.admin_player2(p_id uuid, p_days integer default null, p_tier text default null, p_clear boolean default false,
  p_games text[] default null, p_discount integer default null, p_banned boolean default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  if p_clear then update public.profiles set premium_until = null, premium_plan = null, tier = null where id = p_id; end if;
  if p_days is not null and p_days > 0 then
    update public.profiles set premium_until = greatest(coalesce(premium_until, now()), now()) + make_interval(days => p_days),
           premium_plan = coalesce(nullif(premium_plan, ''), 'gift'),
           tier = case when p_tier in ('plus', 'premium') then p_tier else coalesce(tier, 'plus') end where id = p_id;
  end if;
  if p_games is not null then update public.profiles set games = p_games where id = p_id; end if;
  if p_discount is not null then update public.profiles set discount = greatest(0, least(100, p_discount)) where id = p_id; end if;
  if p_banned is not null then update public.profiles set banned = p_banned where id = p_id; end if;
end $$;
revoke execute on function public.admin_player2(uuid, integer, text, boolean, text[], integer, boolean) from public, anon;
grant execute on function public.admin_player2(uuid, integer, text, boolean, text[], integer, boolean) to authenticated;

create or replace function public.admin_stats() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  select jsonb_build_object(
    'players',      (select count(*) from profiles),
    'new7',         (select count(*) from profiles where created_at > now() - interval '7 days'),
    'active1',      (select count(*) from profiles where last_seen > now() - interval '1 day'),
    'active7',      (select count(*) from profiles where last_seen > now() - interval '7 days'),
    'premium',      (select count(*) from profiles where premium_until > now()),
    'tiers',        jsonb_build_object(
                      'plus',    (select count(*) from profiles where premium_until > now() and tier = 'plus'),
                      'premium', (select count(*) from profiles where premium_until > now() and coalesce(tier, 'premium') = 'premium')),
    'passes_active',(select count(*) from profiles p where exists (select 1 from jsonb_each_text(p.passes) e where e.value::timestamptz > now())),
    'plans',        (select coalesce(jsonb_object_agg(pl, n), '{}') from (select coalesce(premium_plan, '?') pl, count(*) n from profiles where premium_until > now() group by 1) x),
    'matches1',     (select count(*) from matches where created_at > now() - interval '1 day'),
    'matches7',     (select count(*) from matches where created_at > now() - interval '7 days'),
    'games30',      (select coalesce(jsonb_object_agg(game, n), '{}') from (select game, count(*) n from matches where created_at > now() - interval '30 days' group by game) x),
    'days14',       (select coalesce(jsonb_agg(jsonb_build_object('d', d, 'n', n) order by d), '[]') from
                      (select date_trunc('day', created_at)::date d, count(*) n from matches where created_at > now() - interval '14 days' group by 1) x),
    'rev_today',    (select coalesce(sum(amount), 0) from payments where created_at >= date_trunc('day', now())),
    'rev_month',    (select coalesce(sum(amount), 0) from payments where created_at >= date_trunc('month', now())),
    'rev_days30',   (select coalesce(jsonb_agg(jsonb_build_object('d', d, 'v', v) order by d), '[]') from
                      (select date_trunc('day', created_at)::date d, sum(amount) v from payments where created_at > now() - interval '30 days' group by 1) x),
    'rev_months12', (select coalesce(jsonb_agg(jsonb_build_object('m', m, 'v', v) order by m), '[]') from
                      (select to_char(date_trunc('month', created_at), 'YYYY-MM') m, sum(amount) v from payments where created_at > now() - interval '12 months' group by 1) x),
    'products30',   (select coalesce(jsonb_object_agg(product, jsonb_build_object('n', n, 'v', v)), '{}') from
                      (select product, count(*) n, sum(amount) v from payments where created_at > now() - interval '30 days' group by product) x)
  ) into r;
  return r;
end $$;
revoke execute on function public.admin_stats() from public, anon;
grant execute on function public.admin_stats() to authenticated;


------------------------------------------------------------------ category pictures, player contacts, shared player games (2026-11-30)
alter table public.categories add column if not exists img text not null default '';

create table if not exists public.player_contacts (
  pid text primary key, user_id uuid references auth.users(id) on delete set null,
  name text not null default '', email text not null default '', phone text not null default '', country text not null default '',
  created_at timestamptz not null default now(), updated_at timestamptz not null default now());
alter table public.player_contacts enable row level security;
drop policy if exists "owner reads contacts" on public.player_contacts;
create policy "owner reads contacts" on public.player_contacts for select to authenticated using (public.is_admin());
create or replace function public.save_contact(p_pid text, p_name text, p_email text, p_phone text, p_country text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if length(coalesce(p_pid,'')) < 6 or length(p_pid) > 64 then return; end if;
  insert into public.player_contacts(pid, user_id, name, email, phone, country)
  values (p_pid, auth.uid(), left(coalesce(p_name,''),40), left(lower(coalesce(p_email,'')),120), left(coalesce(p_phone,''),24), left(coalesce(p_country,''),2))
  on conflict (pid) do update set user_id = coalesce(auth.uid(), player_contacts.user_id), name = excluded.name,
    email = excluded.email, phone = excluded.phone, country = excluded.country, updated_at = now();
end $$;
grant execute on function public.save_contact(text,text,text,text,text) to anon, authenticated;

alter table public.user_sets add column if not exists vis text not null default 'me' check (vis in ('me','public','code'));
alter table public.user_sets add column if not exists code text;
alter table public.user_sets add column if not exists owner_name text not null default '';
alter table public.user_sets add column if not exists plays integer not null default 0;
create unique index if not exists user_sets_code_key on public.user_sets(code) where code is not null;
drop policy if exists "everyone reads public sets" on public.user_sets;
create policy "everyone reads public sets" on public.user_sets for select using (vis = 'public');
create or replace function public.get_set(p_code text) returns table(id text, name text, kind text, questions jsonb, owner_name text, vis text, code text)
language sql security definer set search_path = public stable as $$
  select s.id, s.name, s.kind, s.questions, s.owner_name, s.vis, s.code from public.user_sets s
   where s.code = upper(trim(p_code)) and s.vis in ('public','code') limit 1; $$;
grant execute on function public.get_set(text) to anon, authenticated;
create or replace function public.set_played(p_id text) returns void language sql security definer set search_path = public as $$
  update public.user_sets set plays = plays + 1 where id = p_id and vis in ('public','code'); $$;
grant execute on function public.set_played(text) to anon, authenticated;
create or replace function public.user_sets_limit() returns trigger language plpgsql security definer set search_path = public as $$
declare t text; n int; lim int;
begin
  if public.is_admin() then return new; end if;
  select case when premium_until > now() then coalesce(nullif(tier,''),'premium') else 'free' end into t from public.profiles where id = new.owner;
  lim := case coalesce(t,'free') when 'premium' then 1000000 when 'plus' then 20 else 5 end;
  select count(*) into n from public.user_sets where owner = new.owner;
  if n >= lim then raise exception 'set_limit:%', lim; end if;
  return new;
end $$;
drop trigger if exists user_sets_limit on public.user_sets;
create trigger user_sets_limit before insert on public.user_sets for each row execute function public.user_sets_limit();

-- questions each account has already played (no repeats across devices)
create table if not exists public.user_seen(
  user_id uuid not null references auth.users(id) on delete cascade,
  qid text not null,
  seen_at timestamptz not null default now(),
  primary key(user_id,qid));
alter table public.user_seen enable row level security;
drop policy if exists "own seen read" on public.user_seen;
drop policy if exists "own seen add" on public.user_seen;
create policy "own seen read" on public.user_seen for select using (auth.uid()=user_id);
create policy "own seen add" on public.user_seen for insert with check (auth.uid()=user_id);
grant select,insert on public.user_seen to authenticated;

-- question images: admins anywhere, players under u/<their id>/ (select is needed by the storage API)
drop policy if exists "owner uploads question images" on storage.objects;
drop policy if exists "owner updates question images" on storage.objects;
drop policy if exists "owner reads question images" on storage.objects;
create policy "owner uploads question images" on storage.objects for insert to authenticated
  with check (bucket_id='qimg' and (public.is_admin() or ((storage.foldername(name))[1]='u' and (storage.foldername(name))[2]=auth.uid()::text)));
create policy "owner updates question images" on storage.objects for update to authenticated
  using (bucket_id='qimg' and (public.is_admin() or ((storage.foldername(name))[1]='u' and (storage.foldername(name))[2]=auth.uid()::text)));
create policy "owner reads question images" on storage.objects for select to authenticated
  using (bucket_id='qimg' and (public.is_admin() or ((storage.foldername(name))[1]='u' and (storage.foldername(name))[2]=auth.uid()::text)));
update storage.buckets set file_size_limit=5242880, allowed_mime_types=array['image/jpeg','image/png','image/webp','image/gif'] where id='qimg';

-- category display names, plan and on/off switch (set from the admin page)
alter table public.categories add column if not exists label text;
alter table public.categories add column if not exists label_en text;
alter table public.categories add column if not exists tier text check (tier in ('free','plus','premium'));
alter table public.categories add column if not exists off boolean not null default false;

------------------------------------------------------------------ tournaments (knockout; organised by Plus / Premium players)
-- Everyone signed in can read a tournament (its code is the id). Every change goes through the functions below,
-- so the bracket and who goes through are always worked out here on the server, never trusted from a phone.
-- rounds: [[{p:[uid…], w:[uid…]|null, ready:bool}, …], …]  round 0 is the draw; later rounds are rebuilt from the winners.
create table if not exists public.tournaments (
  id          text primary key,
  owner       uuid not null references auth.users(id) on delete cascade,
  name        text not null,
  game        text not null,
  diff        integer not null default 0,
  size        integer not null default 2 check (size between 2 and 4),      -- players in each match; the winner goes through
  max_players integer not null check (max_players between 3 and 64),
  status      text not null default 'open' check (status in ('open', 'running', 'done')),
  players     jsonb not null default '[]',                                  -- [{uid, nm, av, cc}]
  rounds      jsonb,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists tournaments_owner on public.tournaments (owner, created_at desc);
create index if not exists tournaments_players on public.tournaments using gin (players jsonb_path_ops);
alter table public.tournaments enable row level security;
drop policy if exists "signed in players read tournaments" on public.tournaments;
create policy "signed in players read tournaments" on public.tournaments for select to authenticated using (true);
revoke insert, update, delete on public.tournaments from authenticated, anon;
grant select on public.tournaments to authenticated;
drop trigger if exists tournaments_touch on public.tournaments;
create trigger tournaments_touch before update on public.tournaments for each row execute function public.touch_row();

-- how many players the caller may put in a tournament: Plus 16, Premium 64, free 0
create or replace function public.tour_cap() returns integer
language sql stable security definer set search_path = public as $$
  select case when public.is_admin() then 64 else coalesce((
    select case when premium_until > now() and not banned then case when tier = 'plus' then 16 else 64 end else 0 end
      from public.profiles where id = auth.uid()), 0) end;
$$;

create or replace function public.tour_me(p_me jsonb) returns jsonb
language sql stable as $$
  select jsonb_build_object('uid', auth.uid(), 'nm', left(coalesce(p_me ->> 'nm', '?'), 16),
                            'av', left(coalesce(p_me ->> 'av', '🙂'), 8), 'cc', left(coalesce(p_me ->> 'cc', ''), 3));
$$;

-- rebuild every round after the draw from the results so far: winners move up, a match left with one player is a bye
create or replace function public.tour_rebuild(p_id text) returns void
language plpgsql security definer set search_path = public as $$
declare
  tr public.tournaments; f int; lvl int := 0; n int; j int; k int;
  r0 jsonb := '[]'; out_r jsonb; prev jsonb; nxt jsonb; mt jsonb; old jsonb; ps jsonb; w jsonb; ready boolean;
begin
  select * into tr from public.tournaments where id = p_id for update;
  if tr.rounds is null or jsonb_array_length(tr.rounds) = 0 then return; end if;
  f := tr.size;
  for k in 0 .. jsonb_array_length(tr.rounds -> 0) - 1 loop
    mt := tr.rounds -> 0 -> k; ps := coalesce(mt -> 'p', '[]');
    w := case when jsonb_array_length(ps) <= 1 then ps else coalesce(mt -> 'w', 'null') end;
    r0 := r0 || jsonb_build_array(jsonb_build_object('p', ps, 'w', w, 'ready', true));
  end loop;
  out_r := jsonb_build_array(r0); prev := r0;
  while jsonb_array_length(prev) > 1 loop
    lvl := lvl + 1; nxt := '[]'; n := jsonb_array_length(prev);
    for j in 0 .. ((n + f - 1) / f) - 1 loop
      ps := '[]'; ready := true;
      for k in j * f .. least(j * f + f, n) - 1 loop
        mt := prev -> k;
        if coalesce(mt -> 'w', 'null') = 'null' then ready := false; else ps := ps || (mt -> 'w'); end if;
      end loop;
      old := tr.rounds -> lvl -> j; w := 'null';
      if ready and jsonb_array_length(ps) <= 1 then w := ps;
      elsif ready and old is not null and old -> 'p' = ps and coalesce(old -> 'w', 'null') <> 'null' then w := old -> 'w';
      end if;
      nxt := nxt || jsonb_build_array(jsonb_build_object('p', ps, 'w', w, 'ready', ready));
    end loop;
    out_r := out_r || jsonb_build_array(nxt); prev := nxt;
  end loop;
  update public.tournaments set rounds = out_r,
         status = case when coalesce(prev -> 0 -> 'w', 'null') <> 'null' then 'done' else 'running' end
   where id = p_id;
end $$;
revoke execute on function public.tour_rebuild(text) from public, anon, authenticated;

create or replace function public.tour_create(p_name text, p_game text, p_diff int, p_size int, p_max int, p_play boolean, p_me jsonb)
returns text language plpgsql security definer set search_path = public as $$
declare cap int := public.tour_cap(); nid text; i int;
begin
  if auth.uid() is null or cap = 0 then raise exception 'need_plan'; end if;
  if p_max < 3 or p_max > cap then raise exception 'cap'; end if;
  if p_size not between 2 and 4 then raise exception 'bad'; end if;
  if (select count(*) from public.tournaments where owner = auth.uid() and status <> 'done') >= 10 then raise exception 'too_many'; end if;
  loop
    nid := 'T';
    for i in 1 .. 6 loop nid := nid || substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1); end loop;
    exit when not exists (select 1 from public.tournaments where id = nid);
  end loop;
  insert into public.tournaments (id, owner, name, game, diff, size, max_players, players)
  values (nid, auth.uid(), left(coalesce(nullif(trim(p_name), ''), '🏆'), 40), left(p_game, 20), coalesce(p_diff, 0), p_size, p_max,
          case when p_play then jsonb_build_array(public.tour_me(p_me)) else '[]' end);
  return nid;
end $$;

create or replace function public.tour_join(p_id text, p_me jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare tr public.tournaments;
begin
  select * into tr from public.tournaments where id = upper(p_id) for update;
  if not found then raise exception 'not_found'; end if;
  if tr.players @> jsonb_build_array(jsonb_build_object('uid', auth.uid())) then return; end if;
  if tr.status <> 'open' then raise exception 'started'; end if;
  if jsonb_array_length(tr.players) >= tr.max_players then raise exception 'full'; end if;
  if exists (select 1 from public.profiles where id = auth.uid() and banned) then raise exception 'banned'; end if;
  update public.tournaments set players = players || jsonb_build_array(public.tour_me(p_me)) where id = tr.id;
end $$;

-- leave (yourself) or remove a player (the organiser), only before the start
create or replace function public.tour_remove(p_id text, p_uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare tr public.tournaments;
begin
  select * into tr from public.tournaments where id = p_id for update;
  if not found or tr.status <> 'open' then raise exception 'started'; end if;
  if p_uid <> auth.uid() and tr.owner <> auth.uid() then raise exception 'not_owner'; end if;
  update public.tournaments set players = coalesce((select jsonb_agg(x) from jsonb_array_elements(tr.players) x where x ->> 'uid' <> p_uid::text), '[]')
   where id = tr.id;
end $$;

-- the organiser starts with a draw (automatic, redrawn or arranged by hand): every player exactly once
create or replace function public.tour_start(p_id text, p_r0 jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare tr public.tournaments; mt jsonb; all_u text[] := '{}'; pl text[]; n_m int;
begin
  select * into tr from public.tournaments where id = p_id for update;
  if not found or tr.owner <> auth.uid() then raise exception 'not_owner'; end if;
  if tr.status <> 'open' then raise exception 'started'; end if;
  if jsonb_array_length(tr.players) < 3 then raise exception 'few'; end if;
  n_m := jsonb_array_length(p_r0);
  if n_m < 1 or n_m > 64 then raise exception 'bad'; end if;
  for mt in select * from jsonb_array_elements(p_r0) loop
    if jsonb_array_length(coalesce(mt -> 'p', '[]')) > tr.size then raise exception 'bad'; end if;
    all_u := all_u || array(select jsonb_array_elements_text(mt -> 'p'));
  end loop;
  pl := array(select x ->> 'uid' from jsonb_array_elements(tr.players) x);
  if cardinality(all_u) <> cardinality(pl) or cardinality(array(select distinct unnest(all_u))) <> cardinality(all_u)
     or not (all_u <@ pl and pl <@ all_u) then raise exception 'bad'; end if;
  update public.tournaments
     set rounds = jsonb_build_array((select jsonb_agg(jsonb_build_object('p', x -> 'p', 'w', null)) from jsonb_array_elements(p_r0) x)),
         status = 'running'
   where id = tr.id;
  perform public.tour_rebuild(tr.id);
end $$;

-- a player of the match reports its winner as soon as it ends (every phone in the match sends the same result)
create or replace function public.tour_report(p_id text, p_r int, p_m int, p_win uuid) returns void
language plpgsql security definer set search_path = public as $$
declare tr public.tournaments; mt jsonb;
begin
  select * into tr from public.tournaments where id = p_id for update;
  if not found or tr.status <> 'running' then return; end if;
  mt := tr.rounds -> p_r -> p_m;
  if mt is null or not coalesce((mt ->> 'ready')::boolean, false) or coalesce(mt -> 'w', 'null') <> 'null' then return; end if;
  if not (mt -> 'p' ? auth.uid()::text) or not (mt -> 'p' ? p_win::text) then raise exception 'not_in_match'; end if;
  update public.tournaments set rounds = jsonb_set(rounds, array[p_r::text, p_m::text, 'w'], jsonb_build_array(p_win::text)) where id = tr.id;
  perform public.tour_rebuild(tr.id);
end $$;

-- the organiser decides a match (a player did not show up, or to correct a result); later rounds follow
create or replace function public.tour_winner(p_id text, p_r int, p_m int, p_win uuid) returns void
language plpgsql security definer set search_path = public as $$
declare tr public.tournaments; mt jsonb;
begin
  select * into tr from public.tournaments where id = p_id for update;
  if not found or (tr.owner <> auth.uid() and not public.is_admin()) then raise exception 'not_owner'; end if;
  if tr.status = 'open' then raise exception 'not_started'; end if;
  mt := tr.rounds -> p_r -> p_m;
  if mt is null or not coalesce((mt ->> 'ready')::boolean, false) or not (mt -> 'p' ? p_win::text) then raise exception 'bad'; end if;
  update public.tournaments set rounds = jsonb_set(rounds, array[p_r::text, p_m::text, 'w'], jsonb_build_array(p_win::text)) where id = tr.id;
  perform public.tour_rebuild(tr.id);
end $$;

create or replace function public.tour_delete(p_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.tournaments where id = p_id and (owner = auth.uid() or public.is_admin());
end $$;

grant execute on function public.tour_cap(), public.tour_create(text, text, int, int, int, boolean, jsonb), public.tour_join(text, jsonb),
  public.tour_remove(text, uuid), public.tour_start(text, jsonb), public.tour_report(text, int, int, uuid),
  public.tour_winner(text, int, int, uuid), public.tour_delete(text) to authenticated;

------------------------------------------------------------------ ratings: points per player, per game, per month (the leaderboard and the monthly prizes)
-- A win adds the game's points (harder games are worth more) × the difficulty chosen; a loss takes off a fifth of them;
-- against the computer both count half; the same game again and again on one day is worth less each time;
-- a game's rating never goes below 0. game '_bonus' = the monthly subscription points (Plus 1000, full plan 2000).
create table if not exists public.scores (
  user_id  uuid not null references auth.users(id) on delete cascade,
  game     text not null,
  month    text not null,                 -- 'YYYY-MM', Riyadh time
  pts      integer not null default 0,
  wins     integer not null default 0,
  matches  integer not null default 0,
  primary key (user_id, game, month)
);
create index if not exists scores_month on public.scores (month, game, pts desc);
alter table public.scores enable row level security;
drop policy if exists "players read own scores" on public.scores;
create policy "players read own scores" on public.scores for select to authenticated using (user_id = auth.uid() or public.is_admin());
revoke insert, update, delete on public.scores from authenticated, anon;
grant select on public.scores to authenticated;
alter table public.profiles add column if not exists last_score timestamptz;

create or replace function public.score_month(p_back int default 0) returns text language sql stable as $$
  select to_char((now() at time zone 'Asia/Riyadh') - make_interval(months => p_back), 'YYYY-MM');
$$;
-- points for a win in each game (the admin can override any of them in app_config "scoring": {"chess": 70, …})
create or replace function public.score_base(p_game text) returns integer language sql stable security definer set search_path = public as $$
  select coalesce((select (value ->> p_game)::int from public.app_config where key = 'scoring'),
    case p_game when 'chess' then 60 when 'c400' then 50 when 'dama' then 45 when 'backgammon' then 45 when 'checkers' then 40
      when 'wall' then 40 when 'sudoku' then 40 when 'huroof' then 35 when 'blocks' then 35 when 'domino' then 35
      when 'quiz' then 30 when 'survive' then 30 when 'deceit' then 30 when 'map' then 30 when 'hhj' then 30 when 'ludo' then 30
      when 'uno' then 30 when 'unom' then 30 when 'unof' then 30 when 'numbers' then 25 when 'drawing' then 25 when 'pic' then 25
      when 'clock' then 25 when 'spy' then 25 when 'c4' then 25 when 'snakes' then 10
      else case when p_game like 'rx\_%' then 15 else 20 end end);
$$;

-- the subscription points for this month (once a month while subscribed; moving up to the full plan tops it up)
create or replace function public.score_bonus() returns integer
language plpgsql security definer set search_path = public as $$
declare tr text; amt int; had int;
begin
  if auth.uid() is null then return 0; end if;
  select case when premium_until > now() and not banned then coalesce(tier, 'premium') end into tr from public.profiles where id = auth.uid();
  if tr is null then return 0; end if;
  amt := case when tr = 'plus' then 1000 else 2000 end;
  select pts into had from public.scores where user_id = auth.uid() and game = '_bonus' and month = public.score_month();
  if had is not null and had >= amt then return 0; end if;
  insert into public.scores (user_id, game, month, pts) values (auth.uid(), '_bonus', public.score_month(), amt)
  on conflict (user_id, game, month) do update set pts = excluded.pts;
  return amt - coalesce(had, 0);
end $$;

-- after a match: p_vs 'people' (live room / online), 'cpu' (vs the computer) or 'solo' (single-player game, p_perf 0..1)
create or replace function public.score_add(p_game text, p_vs text, p_win boolean, p_players int, p_mult numeric, p_perf numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); base int; m numeric; f numeric; cnt int; delta int; total int; last timestamptz;
begin
  if uid is null or p_vs not in ('people', 'cpu', 'solo') or p_game is null or p_game like '\_%' or length(p_game) > 20 then return null; end if;
  select last_score into last from public.profiles where id = uid and not banned;
  if not found then return null; end if;
  if last is not null and now() - last < interval '8 seconds' then return jsonb_build_object('pts', 0, 'skip', true); end if;
  update public.profiles set last_score = now() where id = uid;
  base := public.score_base(p_game); m := least(greatest(coalesce(p_mult, 1), 0.8), 2);
  select count(*) into cnt from public.matches where user_id = uid and game = p_game
     and created_at > (date_trunc('day', now() at time zone 'Asia/Riyadh') at time zone 'Asia/Riyadh');
  f := greatest(0.3, power(0.82, greatest(cnt - 1, 0)));
  if p_vs = 'solo' then delta := round(base * 0.5 * least(greatest(coalesce(p_perf, 0), 0), 1) * m * f);
  elsif p_win then delta := round(base * m * f * (1 + 0.15 * greatest(least(coalesce(p_players, 2), 10) - 2, 0)) * case when p_vs = 'cpu' then 0.5 else 1 end);
  else delta := -round(base * 0.2 * case when p_vs = 'cpu' then 0.5 else 1 end);
  end if;
  select coalesce(sum(pts), 0) into total from public.scores where user_id = uid and game = p_game;
  if total + delta < 0 then delta := -total; end if;
  insert into public.scores (user_id, game, month, pts, wins, matches) values (uid, p_game, public.score_month(), delta, case when p_win then 1 else 0 end, 1)
  on conflict (user_id, game, month) do update set pts = scores.pts + excluded.pts, wins = scores.wins + excluded.wins, matches = scores.matches + 1;
  perform public.score_bonus();
  return jsonb_build_object('pts', delta, 'rating', total + delta);
end $$;

-- leaderboard: p_game null = all games together; p_period 'month' (this month), 'prev' (last month) or 'all'; p_country = one country
create or replace function public.lb(p_game text default null, p_period text default 'month', p_country text default null, p_limit int default 50)
returns jsonb language sql stable security definer set search_path = public as $$
  with bonus as (select coalesce((select (value ->> 'bonusMonth')::boolean from public.app_config where key = 'prizes'), true) v),
  agg as (
    select s.user_id, sum(s.pts)::int pts, sum(s.wins)::int wins, sum(s.matches)::int matches
      from public.scores s, bonus
     where ((p_game is null and (s.game <> '_bonus' or p_period = 'all' or bonus.v)) or s.game = p_game)
       and (p_period = 'all' or s.month = public.score_month(case when p_period = 'prev' then 1 else 0 end))
     group by s.user_id),
  ranked as (
    select a.*, p.username, p.avatar, p.country, rank() over (order by a.pts desc, a.wins desc) rk
      from agg a join public.profiles p on p.id = a.user_id
     where not p.banned and a.pts > 0 and (p_country is null or p.country = p_country))
  select jsonb_build_object(
    'top', (select coalesce(jsonb_agg(jsonb_build_object('r', rk, 'u', username, 'a', avatar, 'c', country, 'p', pts, 'w', wins, 'm', matches, 'me', user_id = auth.uid()) order by rk), '[]')
              from (select * from ranked order by rk limit least(greatest(p_limit, 1), 100)) x),
    'me', (select jsonb_build_object('r', rk, 'p', pts, 'w', wins, 'm', matches) from ranked where user_id = auth.uid()),
    'n', (select count(*) from ranked));
$$;

-- this player's rating in every game (all time and this month) and the overall totals
create or replace function public.my_scores() returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'games', (select coalesce(jsonb_object_agg(game, jsonb_build_object('p', p, 'w', w, 'm', mm, 'mo', mo)), '{}') from (
       select game, sum(pts)::int p, sum(wins)::int w, sum(matches)::int mm, sum(pts) filter (where month = public.score_month())::int mo
         from public.scores where user_id = auth.uid() and game <> '_bonus' group by game) g),
    'total', (select coalesce(sum(pts), 0)::int from public.scores where user_id = auth.uid()),
    'month', (select coalesce(sum(pts), 0)::int from public.scores where user_id = auth.uid() and month = public.score_month()),
    'bonus', (select coalesce(sum(pts), 0)::int from public.scores where user_id = auth.uid() and game = '_bonus' and month = public.score_month()));
$$;
grant execute on function public.score_bonus(), public.score_add(text, text, boolean, int, numeric, numeric), public.lb(text, text, text, int), public.my_scores() to authenticated;
revoke execute on function public.score_base(text) from anon;

-- ===== live move log: every move of a live card game is stored here, first one in wins, so a match never
-- depends on one player's phone. Only reachable through the two functions; old matches are cleaned up. =====
create table if not exists public.live_moves (
  gid text not null, n int not null, m jsonb not null, at timestamptz not null default now(), primary key (gid, n));
create index if not exists live_moves_at on public.live_moves (at);
alter table public.live_moves enable row level security;
revoke all on public.live_moves from anon, authenticated;
create or replace function public.live_get(p_gid text, p_from int default 0) returns table(n int, m jsonb)
language sql stable security definer set search_path = public as $$
  select l.n, l.m from public.live_moves l where l.gid = p_gid and l.n >= p_from order by l.n limit 400 $$;
create or replace function public.live_put(p_gid text, p_n int, p_m jsonb) returns table(n int, m jsonb)
language plpgsql volatile security definer set search_path = public as $$
#variable_conflict use_column
begin
  if p_gid is null or p_gid !~ '^[a-z0-9]{6,24}$' or p_n is null or p_n < 0 or p_n > 3000
     or p_m is null or jsonb_typeof(p_m) <> 'object' or length(p_m::text) > 200 then raise exception 'bad move'; end if;
  if p_n = 0 then delete from public.live_moves l where l.at < now() - interval '12 hours'; end if;
  if p_n = 0 or exists (select 1 from public.live_moves l where l.gid = p_gid and l.n = p_n - 1) then
    insert into public.live_moves (gid, n, m) values (p_gid, p_n, p_m) on conflict do nothing; end if;
  return query select l.n, l.m from public.live_moves l where l.gid = p_gid and l.n >= p_n order by l.n limit 400;
end $$;
revoke all on function public.live_get(text, int), public.live_put(text, int, jsonb) from public;
grant execute on function public.live_get(text, int), public.live_put(text, int, jsonb) to anon, authenticated;
