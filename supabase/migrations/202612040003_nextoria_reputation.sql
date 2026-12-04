-- NEXTORIA Status & Reputation · Stage 1: identity, profile and public rankings
-- Safe additive migration: does not alter player_profiles, balances or game_state.
create extension if not exists pgcrypto;

create table if not exists public.nextoria_reputation_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  public_player_id text generated always as (upper(substr(replace(user_id::text,'-',''),1,10))) stored unique,
  username text not null,
  display_name text not null default 'Player',
  avatar_url text not null default '',
  bio text not null default '',
  profile_theme text not null default 'midnight'
    check (profile_theme in ('midnight','royal','emerald','sunset','aurora')),
  visibility text not null default 'public'
    check (visibility in ('public','friends','private')),
  favourite_vehicle text not null default '',
  favourite_outfit text not null default '',
  favourite_activity text not null default '',
  total_nxp bigint not null default 0 check (total_nxp >= 0),
  season_nxp bigint not null default 0 check (season_nxp >= 0),
  season_key text not null default to_char(now() at time zone 'UTC','YYYY-MM'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (char_length(username) between 3 and 20),
  check (char_length(display_name) between 1 and 24),
  check (char_length(bio) <= 280),
  check (char_length(avatar_url) <= 500),
  check (char_length(favourite_vehicle) <= 60),
  check (char_length(favourite_outfit) <= 60),
  check (char_length(favourite_activity) <= 60)
);
create index if not exists nextoria_reputation_total_idx on public.nextoria_reputation_profiles(total_nxp desc);
create index if not exists nextoria_reputation_season_idx on public.nextoria_reputation_profiles(season_key,season_nxp desc);

alter table public.nextoria_reputation_profiles enable row level security;
drop policy if exists "Players read visible NEXTORIA profiles" on public.nextoria_reputation_profiles;
create policy "Players read visible NEXTORIA profiles"
on public.nextoria_reputation_profiles for select to authenticated
using (user_id=auth.uid() or visibility='public');

create or replace function public.nextoria_reputation_sync_profile()
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid(); v_username text; v_display text;
begin
 if v_uid is null then raise exception 'Sign in first.'; end if;
 select username,coalesce(display_name,username,'Player') into v_username,v_display
 from public.player_profiles where id=v_uid;
 if v_username is null then raise exception 'NEXTORIA player account was not found.'; end if;
 insert into public.nextoria_reputation_profiles(user_id,username,display_name)
 values(v_uid,v_username,v_display)
 on conflict(user_id) do update set username=excluded.username,display_name=excluded.display_name,updated_at=now();
 return (select to_jsonb(p) from public.nextoria_reputation_profiles p where p.user_id=v_uid);
end $$;

create or replace function public.nextoria_reputation_update_profile(
 p_display_name text default null,
 p_avatar_url text default null,
 p_bio text default null,
 p_profile_theme text default null,
 p_visibility text default null,
 p_favourite_vehicle text default null,
 p_favourite_outfit text default null,
 p_favourite_activity text default null
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid(); v_row public.nextoria_reputation_profiles%rowtype;
begin
 if v_uid is null then raise exception 'Sign in first.'; end if;
 if p_display_name is not null and char_length(trim(p_display_name)) not between 1 and 24 then raise exception 'Display name must be 1–24 characters.'; end if;
 if p_avatar_url is not null and char_length(p_avatar_url)>500 then raise exception 'Avatar URL is too long.'; end if;
 if p_bio is not null and char_length(p_bio)>280 then raise exception 'Biography must be 280 characters or less.'; end if;
 if p_profile_theme is not null and p_profile_theme not in ('midnight','royal','emerald','sunset','aurora') then raise exception 'Choose a valid profile theme.'; end if;
 if p_visibility is not null and p_visibility not in ('public','friends','private') then raise exception 'Choose a valid privacy setting.'; end if;
 perform public.nextoria_reputation_sync_profile();
 update public.nextoria_reputation_profiles set
  display_name=coalesce(nullif(trim(p_display_name),''),display_name),
  avatar_url=coalesce(p_avatar_url,avatar_url),
  bio=coalesce(p_bio,bio),
  profile_theme=coalesce(p_profile_theme,profile_theme),
  visibility=coalesce(p_visibility,visibility),
  favourite_vehicle=coalesce(p_favourite_vehicle,favourite_vehicle),
  favourite_outfit=coalesce(p_favourite_outfit,favourite_outfit),
  favourite_activity=coalesce(p_favourite_activity,favourite_activity),
  updated_at=now()
 where user_id=v_uid returning * into v_row;
 return to_jsonb(v_row);
end $$;

create or replace function public.nextoria_reputation_leaderboard(p_period text default 'all')
returns table(player_id text,username text,display_name text,avatar_url text,total_nxp bigint,season_nxp bigint,rank_name text)
language sql stable security definer set search_path=public,pg_temp as $$
 select p.public_player_id,p.username,p.display_name,p.avatar_url,p.total_nxp,p.season_nxp,
 case when p.total_nxp>=50000 then 'NEXTORIA ICON'
      when p.total_nxp>=25000 then 'Legend'
      when p.total_nxp>=10000 then 'Superstar'
      when p.total_nxp>=4000 then 'Elite'
      when p.total_nxp>=1500 then 'VIP'
      when p.total_nxp>=500 then 'Trendsetter'
      when p.total_nxp>=100 then 'Rising Star'
      else 'Newcomer' end
 from public.nextoria_reputation_profiles p
 where p.visibility='public'
   and (p_period='all' or (p_period='season' and p.season_key=to_char(now() at time zone 'UTC','YYYY-MM')))
 order by case when p_period='season' then p.season_nxp else p.total_nxp end desc,p.updated_at asc
 limit 100
$$;

revoke all on function public.nextoria_reputation_sync_profile() from public,anon;
revoke all on function public.nextoria_reputation_update_profile(text,text,text,text,text,text,text,text) from public,anon;
revoke all on function public.nextoria_reputation_leaderboard(text) from public,anon;
grant execute on function public.nextoria_reputation_sync_profile() to authenticated;
grant execute on function public.nextoria_reputation_update_profile(text,text,text,text,text,text,text,text) to authenticated;
grant execute on function public.nextoria_reputation_leaderboard(text) to authenticated;

-- NXP has deliberately no client-writable column policy and no public award RPC.
-- Verified award sources will be added in a later stage; virtual currency cannot buy NXP.
