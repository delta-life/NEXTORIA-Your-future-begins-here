-- NEXTORIA CONVOY: persistent convoy groups, invitations and leader permissions.
-- Apply once in the Supabase SQL Editor. Vehicle motion is shared over the existing
-- NEXTORIA LIVE Realtime Presence channel; this migration does not alter player saves.

create extension if not exists pgcrypto;

create table if not exists public.nextoria_convoys (
  id uuid primary key default gen_random_uuid(),
  leader_id uuid not null references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 3 and 40),
  description text not null default '' check (char_length(description) <= 300),
  destination text not null default 'Metro City' check (char_length(destination) <= 80),
  vehicle_category text not null default 'Any vehicle' check (vehicle_category in ('Any vehicle','Supercars','Sports cars','SUVs','Luxury vehicles','Motorcycles','Utility vehicles')),
  max_members integer not null default 8 check (max_members between 2 and 20),
  visibility text not null default 'public' check (visibility in ('public','private')),
  formation text not null default 'single' check (formation in ('single','double','vip','sports','suv','flexible')),
  status text not null default 'recruiting' check (status in ('recruiting','active','paused','ended')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists nextoria_convoys_public_idx on public.nextoria_convoys(status,created_at desc) where visibility='public';
create index if not exists nextoria_convoys_leader_idx on public.nextoria_convoys(leader_id,status);

create table if not exists public.nextoria_convoy_members (
  convoy_id uuid not null references public.nextoria_convoys(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null default 'member' check (role in ('leader','member')),
  username text not null default 'Player',
  display_name text not null default 'Player',
  ready boolean not null default false,
  joined_at timestamptz not null default now(),
  primary key(convoy_id,user_id)
);
create unique index if not exists nextoria_one_active_convoy_per_player
  on public.nextoria_convoy_members(user_id);

create table if not exists public.nextoria_convoy_invitations (
  id uuid primary key default gen_random_uuid(),
  convoy_id uuid not null references public.nextoria_convoys(id) on delete cascade,
  inviter_id uuid not null references auth.users(id) on delete cascade,
  invitee_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','accepted','declined','cancelled')),
  created_at timestamptz not null default now(),
  responded_at timestamptz,
  check(inviter_id <> invitee_id)
);
create unique index if not exists nextoria_convoy_one_pending_invite
  on public.nextoria_convoy_invitations(convoy_id,invitee_id) where status='pending';
create index if not exists nextoria_convoy_invites_inbox
  on public.nextoria_convoy_invitations(invitee_id,status,created_at desc);

create table if not exists public.nextoria_convoy_reports (
  id uuid primary key default gen_random_uuid(),
  convoy_id uuid references public.nextoria_convoys(id) on delete set null,
  reporter_id uuid not null references auth.users(id) on delete cascade,
  reported_id uuid references auth.users(id) on delete set null,
  reason text not null check(char_length(reason) between 3 and 500),
  created_at timestamptz not null default now(),
  status text not null default 'open' check(status in ('open','reviewing','closed'))
);

create or replace function public.nextoria_convoy_is_member(p_convoy uuid,p_user uuid default auth.uid())
returns boolean language sql stable security definer set search_path=public,pg_temp as $$
  select exists(select 1 from public.nextoria_convoy_members m where m.convoy_id=p_convoy and m.user_id=p_user);
$$;

alter table public.nextoria_convoys enable row level security;
alter table public.nextoria_convoy_members enable row level security;
alter table public.nextoria_convoy_invitations enable row level security;
alter table public.nextoria_convoy_reports enable row level security;

drop policy if exists "Read public or joined convoys" on public.nextoria_convoys;
create policy "Read public or joined convoys" on public.nextoria_convoys for select to authenticated
using (visibility='public' or leader_id=auth.uid() or public.nextoria_convoy_is_member(id) or exists(select 1 from public.nextoria_convoy_invitations i where i.convoy_id=id and i.invitee_id=auth.uid() and i.status='pending'));
drop policy if exists "Read convoy members" on public.nextoria_convoy_members;
create policy "Read convoy members" on public.nextoria_convoy_members for select to authenticated
using (user_id=auth.uid() or public.nextoria_convoy_is_member(convoy_id) or exists(select 1 from public.nextoria_convoys c where c.id=convoy_id and c.visibility='public'));
drop policy if exists "Read own convoy invitations" on public.nextoria_convoy_invitations;
create policy "Read own convoy invitations" on public.nextoria_convoy_invitations for select to authenticated
using (invitee_id=auth.uid() or inviter_id=auth.uid());
drop policy if exists "Submit convoy reports" on public.nextoria_convoy_reports;
create policy "Submit convoy reports" on public.nextoria_convoy_reports for insert to authenticated
with check(reporter_id=auth.uid());
drop policy if exists "Read own convoy reports" on public.nextoria_convoy_reports;
create policy "Read own convoy reports" on public.nextoria_convoy_reports for select to authenticated
using(reporter_id=auth.uid());

revoke insert,update,delete on public.nextoria_convoys,public.nextoria_convoy_members,public.nextoria_convoy_invitations,public.nextoria_convoy_reports from anon,authenticated;
grant select on public.nextoria_convoys,public.nextoria_convoy_members,public.nextoria_convoy_invitations,public.nextoria_convoy_reports to authenticated;
grant insert,select on public.nextoria_convoy_reports to authenticated;

create or replace function public.nextoria_convoy_create(
 p_name text,p_description text,p_destination text,p_category text,p_max_members integer,p_visibility text,p_formation text
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid(); v_id uuid;
begin
 if v_uid is null then raise exception 'Sign in to create a convoy.'; end if;
 if exists(select 1 from public.nextoria_convoy_members where user_id=v_uid) then raise exception 'Leave your current convoy before creating another.'; end if;
 if char_length(trim(coalesce(p_name,''))) not between 3 and 40 then raise exception 'Convoy name must be 3–40 characters.'; end if;
 if coalesce(p_max_members,0) not between 2 and 20 then raise exception 'Choose 2–20 convoy places.'; end if;
 if p_category not in ('Any vehicle','Supercars','Sports cars','SUVs','Luxury vehicles','Motorcycles','Utility vehicles') then raise exception 'Choose a valid vehicle category.'; end if;
 if p_visibility not in ('public','private') or p_formation not in ('single','double','vip','sports','suv','flexible') then raise exception 'Choose valid convoy settings.'; end if;
 insert into public.nextoria_convoys(leader_id,name,description,destination,vehicle_category,max_members,visibility,formation)
 values(v_uid,trim(p_name),left(coalesce(p_description,''),300),left(coalesce(p_destination,'Metro City'),80),p_category,p_max_members,p_visibility,p_formation)
 returning id into v_id;
 insert into public.nextoria_convoy_members(convoy_id,user_id,role,username,display_name,ready) select v_id,v_uid,'leader',coalesce(p.username,'Player'),coalesce(p.display_name,p.username,'Player'),true from public.player_profiles p where p.id=v_uid;
 return jsonb_build_object('id',v_id,'status','created');
end; $$;

create or replace function public.nextoria_convoy_join(p_convoy uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid(); v_c public.nextoria_convoys%rowtype; v_count integer;
begin
 if v_uid is null then raise exception 'Sign in to join a convoy.'; end if;
 select * into v_c from public.nextoria_convoys where id=p_convoy for update;
 if not found or v_c.visibility<>'public' then raise exception 'This public convoy is unavailable.'; end if;
 if v_c.status not in ('recruiting','active') then raise exception 'This convoy is not accepting members.'; end if;
 if exists(select 1 from public.nextoria_convoy_members where user_id=v_uid) then raise exception 'Leave your current convoy first.'; end if;
 select count(*) into v_count from public.nextoria_convoy_members where convoy_id=p_convoy;
 if v_count>=v_c.max_members then raise exception 'This convoy is full.'; end if;
 insert into public.nextoria_convoy_members(convoy_id,user_id,username,display_name) select p_convoy,v_uid,coalesce(p.username,'Player'),coalesce(p.display_name,p.username,'Player') from public.player_profiles p where p.id=v_uid;
 return jsonb_build_object('status','joined','convoy_id',p_convoy);
end; $$;

create or replace function public.nextoria_convoy_leave(p_convoy uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid(); v_leader uuid;
begin
 if v_uid is null then raise exception 'Sign in first.'; end if;
 select leader_id into v_leader from public.nextoria_convoys where id=p_convoy for update;
 if not found or not exists(select 1 from public.nextoria_convoy_members where convoy_id=p_convoy and user_id=v_uid) then raise exception 'You are not in this convoy.'; end if;
 if v_leader=v_uid then
   update public.nextoria_convoys set status='ended',updated_at=now() where id=p_convoy;
   delete from public.nextoria_convoy_members where convoy_id=p_convoy;
   update public.nextoria_convoy_invitations set status='cancelled',responded_at=now() where convoy_id=p_convoy and status='pending';
 else
   delete from public.nextoria_convoy_members where convoy_id=p_convoy and user_id=v_uid;
 end if;
 return jsonb_build_object('status','left');
end; $$;

create or replace function public.nextoria_convoy_invite(p_convoy uuid,p_username text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid(); v_target uuid; v_inv uuid;
begin
 if v_uid is null then raise exception 'Sign in first.'; end if;
 if not exists(select 1 from public.nextoria_convoys where id=p_convoy and leader_id=v_uid and status in ('recruiting','active')) then raise exception 'Only the convoy leader can invite players.'; end if;
 select id into v_target from public.player_profiles where lower(username)=lower(trim(p_username));
 if v_target is null then raise exception 'NEXTORIA username not found.'; end if;
 if v_target=v_uid then raise exception 'You are already the convoy leader.'; end if;
 if exists(select 1 from public.nextoria_convoy_members where user_id=v_target) then raise exception 'That player is already in a convoy.'; end if;
 insert into public.nextoria_convoy_invitations(convoy_id,inviter_id,invitee_id)
 values(p_convoy,v_uid,v_target) returning id into v_inv;
 return jsonb_build_object('status','invited','invitation_id',v_inv);
end; $$;

create or replace function public.nextoria_convoy_respond(p_invitation uuid,p_accept boolean)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid(); v_inv public.nextoria_convoy_invitations%rowtype; v_c public.nextoria_convoys%rowtype; v_count integer;
begin
 if v_uid is null then raise exception 'Sign in first.'; end if;
 select * into v_inv from public.nextoria_convoy_invitations where id=p_invitation and invitee_id=v_uid and status='pending' for update;
 if not found then raise exception 'This invitation is no longer available.'; end if;
 if not p_accept then update public.nextoria_convoy_invitations set status='declined',responded_at=now() where id=p_invitation; return jsonb_build_object('status','declined'); end if;
 if exists(select 1 from public.nextoria_convoy_members where user_id=v_uid) then raise exception 'Leave your current convoy first.'; end if;
 select * into v_c from public.nextoria_convoys where id=v_inv.convoy_id for update;
 if not found or v_c.status not in ('recruiting','active') then raise exception 'This convoy has ended.'; end if;
 select count(*) into v_count from public.nextoria_convoy_members where convoy_id=v_c.id;
 if v_count>=v_c.max_members then raise exception 'This convoy is full.'; end if;
 insert into public.nextoria_convoy_members(convoy_id,user_id,username,display_name) select v_c.id,v_uid,coalesce(p.username,'Player'),coalesce(p.display_name,p.username,'Player') from public.player_profiles p where p.id=v_uid;
 update public.nextoria_convoy_invitations set status='accepted',responded_at=now() where id=p_invitation;
 return jsonb_build_object('status','joined','convoy_id',v_c.id);
end; $$;

create or replace function public.nextoria_convoy_manage(
 p_convoy uuid,p_action text,p_value text default null,p_target uuid default null
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid(); v_c public.nextoria_convoys%rowtype;
begin
 if v_uid is null then raise exception 'Sign in first.'; end if;
 select * into v_c from public.nextoria_convoys where id=p_convoy and leader_id=v_uid for update;
 if not found then raise exception 'Only the convoy leader can manage it.'; end if;
 if p_action='start' then update public.nextoria_convoys set status='active',updated_at=now() where id=p_convoy;
 elsif p_action='pause' then update public.nextoria_convoys set status='paused',updated_at=now() where id=p_convoy;
 elsif p_action='end' then
   update public.nextoria_convoys set status='ended',updated_at=now() where id=p_convoy;
   delete from public.nextoria_convoy_members where convoy_id=p_convoy;
   update public.nextoria_convoy_invitations set status='cancelled',responded_at=now() where convoy_id=p_convoy and status='pending';
 elsif p_action='destination' then
   if char_length(trim(coalesce(p_value,'')))<2 or char_length(p_value)>80 then raise exception 'Enter a valid destination.'; end if;
   update public.nextoria_convoys set destination=trim(p_value),updated_at=now() where id=p_convoy;
 elsif p_action='formation' then
   if p_value not in ('single','double','vip','sports','suv','flexible') then raise exception 'Choose a valid formation.'; end if;
   update public.nextoria_convoys set formation=p_value,updated_at=now() where id=p_convoy;
 elsif p_action='remove' then
   if p_target is null or p_target=v_uid then raise exception 'Choose a convoy member to remove.'; end if;
   delete from public.nextoria_convoy_members where convoy_id=p_convoy and user_id=p_target;
   if not found then raise exception 'That player is not in your convoy.'; end if;
 else raise exception 'Unknown convoy action.'; end if;
 return jsonb_build_object('status',p_action);
end; $$;

create or replace function public.nextoria_convoy_ready(p_convoy uuid,p_ready boolean)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid();
begin
 if v_uid is null then raise exception 'Sign in first.'; end if;
 update public.nextoria_convoy_members set ready=coalesce(p_ready,false) where convoy_id=p_convoy and user_id=v_uid;
 if not found then raise exception 'Join a convoy first.'; end if;
 return jsonb_build_object('ready',coalesce(p_ready,false));
end; $$;


create or replace function public.nextoria_convoy_report(p_convoy uuid,p_username text,p_reason text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid(); v_target uuid;
begin
 if v_uid is null then raise exception 'Sign in first.'; end if;
 if char_length(trim(coalesce(p_reason,''))) not between 3 and 500 then raise exception 'Report reason must be 3–500 characters.'; end if;
 select id into v_target from public.player_profiles where lower(username)=lower(trim(p_username));
 if v_target is null then raise exception 'NEXTORIA username not found.'; end if;
 if v_target=v_uid then raise exception 'You cannot report yourself.'; end if;
 if p_convoy is not null and not public.nextoria_convoy_is_member(p_convoy,v_uid) then raise exception 'You must be in that convoy to report a member.'; end if;
 insert into public.nextoria_convoy_reports(convoy_id,reporter_id,reported_id,reason) values(p_convoy,v_uid,v_target,left(trim(p_reason),500));
 return jsonb_build_object('status','submitted');
end; $$;


-- Private Realtime broadcasts: only authenticated members of the matching convoy
-- can publish or receive its chat and convoy signals.
drop policy if exists "NEXTORIA convoy members receive private broadcasts" on realtime.messages;
create policy "NEXTORIA convoy members receive private broadcasts"
on realtime.messages for select to authenticated
using (
  extension in ('broadcast','presence')
  and exists (
    select 1 from public.nextoria_convoy_members m
    where m.user_id=auth.uid()
      and realtime.topic() = 'nextoria-convoy:' || m.convoy_id::text
  )
);
drop policy if exists "NEXTORIA convoy members send private broadcasts" on realtime.messages;
create policy "NEXTORIA convoy members send private broadcasts"
on realtime.messages for insert to authenticated
with check (
  extension in ('broadcast','presence')
  and exists (
    select 1 from public.nextoria_convoy_members m
    where m.user_id=auth.uid()
      and realtime.topic() = 'nextoria-convoy:' || m.convoy_id::text
  )
);

do $$
declare f text;
begin
 foreach f in array array[
 'nextoria_convoy_is_member(uuid,uuid)',
 'nextoria_convoy_create(text,text,text,text,integer,text,text)',
 'nextoria_convoy_join(uuid)',
 'nextoria_convoy_leave(uuid)',
 'nextoria_convoy_invite(uuid,text)',
 'nextoria_convoy_respond(uuid,boolean)',
 'nextoria_convoy_manage(uuid,text,text,uuid)',
 'nextoria_convoy_ready(uuid,boolean)',
 'nextoria_convoy_report(uuid,text,text)'
 ] loop
   execute format('revoke all on function public.%s from public,anon',f);
   execute format('grant execute on function public.%s to authenticated',f);
 end loop;
end $$;
