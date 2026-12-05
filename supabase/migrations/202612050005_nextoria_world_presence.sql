-- NEXTORIA world presence for authenticated multiplayer avatars.
-- Additive only: does not alter accounts, balances, or existing game saves.
create table if not exists public.nextoria_world_presence (
  user_id uuid primary key references auth.users(id) on delete cascade,
  username text not null default 'Player',
  display_name text not null default 'Player',
  world text not null default 'city',
  x double precision not null default 0,
  z double precision not null default 0,
  rotation double precision not null default 0,
  updated_at timestamptz not null default now(),
  constraint nextoria_presence_username_length check (char_length(username) between 1 and 20),
  constraint nextoria_presence_display_name_length check (char_length(display_name) between 1 and 24),
  constraint nextoria_presence_world_length check (char_length(world) between 1 and 80)
);

create index if not exists nextoria_world_presence_updated_idx
  on public.nextoria_world_presence(updated_at desc);
create index if not exists nextoria_world_presence_world_idx
  on public.nextoria_world_presence(world, updated_at desc);

alter table public.nextoria_world_presence enable row level security;

drop policy if exists "Authenticated players can see live world presence" on public.nextoria_world_presence;
create policy "Authenticated players can see live world presence"
  on public.nextoria_world_presence for select to authenticated using (true);

drop policy if exists "Players publish their own world presence" on public.nextoria_world_presence;
create policy "Players publish their own world presence"
  on public.nextoria_world_presence for insert to authenticated
  with check (auth.uid() = user_id);

drop policy if exists "Players update their own world presence" on public.nextoria_world_presence;
create policy "Players update their own world presence"
  on public.nextoria_world_presence for update to authenticated
  using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "Players clear their own world presence" on public.nextoria_world_presence;
create policy "Players clear their own world presence"
  on public.nextoria_world_presence for delete to authenticated
  using (auth.uid() = user_id);

grant select, insert, update, delete on public.nextoria_world_presence to authenticated;

-- Enable change notifications when the Supabase Realtime publication exists.
do $$
begin
  alter publication supabase_realtime add table public.nextoria_world_presence;
exception
  when duplicate_object then null;
  when undefined_object then null;
end
$$;
