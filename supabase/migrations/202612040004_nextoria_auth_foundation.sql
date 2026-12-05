-- NEXTORIA account foundation · Stage 1
-- Additive migration. Keeps existing player_profiles rows, balances and game_state.
-- Run in Supabase SQL Editor. Never place a service-role key in the browser.

create extension if not exists pgcrypto;

create table if not exists public.player_profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null,
  display_name text not null default 'Player',
  generation text not null default 'Pending',
  balance numeric(18,2) not null default 0,
  loan_balance numeric(18,2) not null default 0,
  character jsonb not null default '{}'::jsonb,
  game_state jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.player_profiles add column if not exists username text;
alter table public.player_profiles add column if not exists display_name text default 'Player';
alter table public.player_profiles add column if not exists generation text default 'Pending';
alter table public.player_profiles add column if not exists balance numeric(18,2) default 0;
alter table public.player_profiles add column if not exists loan_balance numeric(18,2) default 0;
alter table public.player_profiles add column if not exists character jsonb default '{}'::jsonb;
alter table public.player_profiles add column if not exists game_state jsonb default '{}'::jsonb;
alter table public.player_profiles add column if not exists created_at timestamptz default now();
alter table public.player_profiles add column if not exists updated_at timestamptz default now();

-- Resolve pre-existing case-insensitive duplicate usernames before enforcing uniqueness.
-- Keep the first/oldest row's username; give later duplicates a stable unique suffix.
with ranked as (
  select id, username,
         row_number() over (
           partition by lower(trim(username))
           order by created_at nulls last, id
         ) as duplicate_number
  from public.player_profiles
  where username is not null and trim(username) <> ''
)
update public.player_profiles p
set username = left(lower(trim(r.username)), 11) || '_' || substr(md5(r.id::text), 1, 8),
    updated_at = now()
from ranked r
where p.id = r.id and r.duplicate_number > 1;

create unique index if not exists player_profiles_username_lower_uidx
  on public.player_profiles (lower(username)) where username is not null;

create table if not exists public.player_directory (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null,
  display_name text not null default 'Player',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Older installations may already have this table without timestamp columns.
-- Add them safely before the duplicate-username cleanup uses created_at.
alter table public.player_directory add column if not exists created_at timestamptz default now();
alter table public.player_directory add column if not exists updated_at timestamptz default now();

with ranked as (
  select id, username,
         row_number() over (
           partition by lower(trim(username))
           order by created_at nulls last, id
         ) as duplicate_number
  from public.player_directory
  where username is not null and trim(username) <> ''
)
update public.player_directory d
set username = left(lower(trim(r.username)), 11) || '_' || substr(md5(r.id::text), 1, 8),
    updated_at = now()
from ranked r
where d.id = r.id and r.duplicate_number > 1;

create unique index if not exists player_directory_username_lower_uidx
  on public.player_directory (lower(username));

alter table public.player_profiles enable row level security;
alter table public.player_directory enable row level security;

drop policy if exists "Players read own player profile" on public.player_profiles;
create policy "Players read own player profile"
  on public.player_profiles for select to authenticated
  using (auth.uid() = id);

drop policy if exists "Players update own player profile" on public.player_profiles;
create policy "Players update own player profile"
  on public.player_profiles for update to authenticated
  using (auth.uid() = id) with check (auth.uid() = id);

drop policy if exists "Players read public username directory" on public.player_directory;
create policy "Players read public username directory"
  on public.player_directory for select to authenticated
  using (true);

drop policy if exists "Players insert own directory row" on public.player_directory;
create policy "Players insert own directory row"
  on public.player_directory for insert to authenticated
  with check (auth.uid() = id);

drop policy if exists "Players update own directory row" on public.player_directory;
create policy "Players update own directory row"
  on public.player_directory for update to authenticated
  using (auth.uid() = id) with check (auth.uid() = id);

grant select, update on public.player_profiles to authenticated;
grant select, insert, update on public.player_directory to authenticated;
revoke all on public.player_profiles, public.player_directory from anon;

create or replace function public.nextoria_handle_new_auth_user()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_username text;
  v_display_name text;
  v_character_name text;
begin
  v_username := lower(trim(coalesce(new.raw_user_meta_data->>'username','')));
  v_display_name := trim(coalesce(new.raw_user_meta_data->>'display_name',new.raw_user_meta_data->>'character_name',v_username,'Player'));
  v_character_name := trim(coalesce(new.raw_user_meta_data->>'character_name',v_display_name,'Player'));

  if v_username !~ '^[a-z0-9_.-]{3,20}$' then
    raise exception 'Choose a username with 3–20 letters, numbers, dots, dashes or underscores.';
  end if;

  insert into public.player_profiles
    (id,username,display_name,generation,balance,loan_balance,character,game_state)
  values
    (new.id,v_username,left(v_display_name,24),'Pending',0,0,
     jsonb_build_object('name',left(v_character_name,24)),
     '{}'::jsonb)
  on conflict (id) do nothing;

  insert into public.player_directory(id,username,display_name)
  values(new.id,v_username,left(v_display_name,24))
  on conflict (id) do update
    set username=excluded.username,display_name=excluded.display_name,updated_at=now();

  return new;
end;
$$;

drop trigger if exists nextoria_auth_user_created on auth.users;
create trigger nextoria_auth_user_created
  after insert on auth.users
  for each row execute procedure public.nextoria_handle_new_auth_user();

-- Backfill accounts already created by NEXTORIA's earlier signup flow.
insert into public.player_profiles(id,username,display_name,generation,balance,loan_balance,character,game_state)
select u.id,
       lower(trim(u.raw_user_meta_data->>'username')),
       left(trim(coalesce(u.raw_user_meta_data->>'display_name',u.raw_user_meta_data->>'character_name',u.raw_user_meta_data->>'username','Player')),24),
       'Pending',0,0,
       jsonb_build_object('name',left(coalesce(u.raw_user_meta_data->>'character_name',u.raw_user_meta_data->>'display_name','Player'),24)),
       '{}'::jsonb
from auth.users u
where coalesce(trim(u.raw_user_meta_data->>'username'),'') ~ '^[A-Za-z0-9_.-]{3,20}$'
on conflict (id) do nothing;

insert into public.player_directory(id,username,display_name)
select p.id,p.username,p.display_name
from public.player_profiles p
where p.username is not null
on conflict (id) do update
set username=excluded.username,display_name=excluded.display_name,updated_at=now();
