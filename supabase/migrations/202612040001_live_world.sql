-- NEXTORIA live-world foundation
-- Apply once in Supabase SQL Editor. Does not modify existing player saves or authentication.
create extension if not exists pgcrypto;

create table if not exists public.nextoria_friend_requests (
  id uuid primary key default gen_random_uuid(),
  requester_id uuid not null references auth.users(id) on delete cascade,
  recipient_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','accepted','declined')),
  created_at timestamptz not null default now(),
  unique (requester_id, recipient_id),
  check (requester_id <> recipient_id)
);
create index if not exists nextoria_friend_requests_recipient_idx
  on public.nextoria_friend_requests(recipient_id, status, created_at desc);

create table if not exists public.nextoria_friends (
  user_id uuid not null references auth.users(id) on delete cascade,
  friend_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, friend_id),
  check (user_id <> friend_id)
);

create table if not exists public.nextoria_live_events (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  category text not null,
  description text not null default '',
  location text not null default 'NEXTORIA City',
  starts_at timestamptz not null,
  status text not null default 'scheduled' check (status in ('scheduled','live','completed','cancelled')),
  created_at timestamptz not null default now()
);
create index if not exists nextoria_live_events_start_idx
  on public.nextoria_live_events(starts_at) where status in ('scheduled','live');

create table if not exists public.nextoria_player_blocks (
  blocker_id uuid not null references auth.users(id) on delete cascade,
  blocked_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);

create table if not exists public.nextoria_player_reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid not null references auth.users(id) on delete cascade,
  reported_id uuid not null references auth.users(id) on delete cascade,
  reason text not null check (char_length(reason) between 3 and 500),
  created_at timestamptz not null default now(),
  status text not null default 'open' check (status in ('open','reviewing','closed')),
  check (reporter_id <> reported_id)
);

alter table public.nextoria_friend_requests enable row level security;
alter table public.nextoria_friends enable row level security;
alter table public.nextoria_live_events enable row level security;
alter table public.nextoria_player_blocks enable row level security;
alter table public.nextoria_player_reports enable row level security;

drop policy if exists "Players read own friend requests" on public.nextoria_friend_requests;
create policy "Players read own friend requests" on public.nextoria_friend_requests
for select to authenticated using (auth.uid() = requester_id or auth.uid() = recipient_id);
drop policy if exists "Players send friend requests" on public.nextoria_friend_requests;
create policy "Players send friend requests" on public.nextoria_friend_requests
for insert to authenticated with check (auth.uid() = requester_id);
drop policy if exists "Recipients respond to friend requests" on public.nextoria_friend_requests;
create policy "Recipients respond to friend requests" on public.nextoria_friend_requests
for update to authenticated using (auth.uid() = recipient_id) with check (auth.uid() = recipient_id);

drop policy if exists "Players read own friendships" on public.nextoria_friends;
create policy "Players read own friendships" on public.nextoria_friends
for select to authenticated using (auth.uid() = user_id);
drop policy if exists "Players add own friendship links" on public.nextoria_friends;
create policy "Players add own friendship links" on public.nextoria_friends
for insert to authenticated with check (auth.uid() = user_id);
drop policy if exists "Players remove own friendship links" on public.nextoria_friends;
create policy "Players remove own friendship links" on public.nextoria_friends
for delete to authenticated using (auth.uid() = user_id);

drop policy if exists "Authenticated players view scheduled events" on public.nextoria_live_events;
create policy "Authenticated players view scheduled events" on public.nextoria_live_events
for select to authenticated using (true);

drop policy if exists "Players view their own blocks" on public.nextoria_player_blocks;
create policy "Players view their own blocks" on public.nextoria_player_blocks
for select to authenticated using (auth.uid() = blocker_id);
drop policy if exists "Players block others" on public.nextoria_player_blocks;
create policy "Players block others" on public.nextoria_player_blocks
for insert to authenticated with check (auth.uid() = blocker_id);
drop policy if exists "Players unblock others" on public.nextoria_player_blocks;
create policy "Players unblock others" on public.nextoria_player_blocks
for delete to authenticated using (auth.uid() = blocker_id);

drop policy if exists "Players submit reports" on public.nextoria_player_reports;
create policy "Players submit reports" on public.nextoria_player_reports
for insert to authenticated with check (auth.uid() = reporter_id);
drop policy if exists "Players view own reports" on public.nextoria_player_reports;
create policy "Players view own reports" on public.nextoria_player_reports
for select to authenticated using (auth.uid() = reporter_id);

grant select, insert, update on public.nextoria_friend_requests to authenticated;
grant select, insert, delete on public.nextoria_friends to authenticated;
grant select on public.nextoria_live_events to authenticated;
grant select, insert, delete on public.nextoria_player_blocks to authenticated;
grant select, insert on public.nextoria_player_reports to authenticated;

insert into public.nextoria_live_events(title,category,description,location,starts_at)
select v.title,v.category,v.description,v.location,v.starts_at::timestamptz
from (values
 ('NEXTORIA City Football Cup','Football','Friendly community tournament. Play for achievements and VM rewards.','NEXTORIA Stadium','2026-12-06 15:00:00+01'),
 ('Downtown Basketball Jam','Basketball','A friendly basketball skills competition.','City Sports Arena','2026-12-07 16:00:00+01'),
 ('NEXTORIA Motor Expo','Car exhibition','Showcase your favourite virtual vehicle.','Ntruder Autos Plaza','2026-12-08 14:00:00+01'),
 ('NEXTORIA Fashion Walk','Fashion','Show off virtual outfits in a community runway.','Mega Mall','2026-12-09 17:00:00+01')
) as v(title,category,description,location,starts_at)
where not exists (select 1 from public.nextoria_live_events e where e.title=v.title);
