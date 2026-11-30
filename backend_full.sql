-- =====================================================================
-- BlackBerry Music backend (Supabase)  -  accounts, lyrics gating, playlist sync
--
-- Run this whole file once in the Supabase SQL Editor. It is idempotent
-- (safe to run again after an update). It does NOT touch your existing
-- tables (conversations, messages, songs, audio_cache, server_config) and
-- it never deletes data in public.lyrics.
--
-- The app talks to the database ONLY through RPCs (/rest/v1/rpc/...).
-- Every table below is locked: RLS on, no access for anon/authenticated.
--
-- HOW THE VERSIONS WORK
--   library version (per user)  : one counter. +1 on every change to any
--                                 playlist (create, rename, delete, add,
--                                 remove, move).
--   playlists.big_version       : the library version at which this
--                                 playlist last changed. The phone asks
--                                 "what changed since library version N?"
--                                 and gets back only the playlists whose
--                                 big_version > N (deleted ones included,
--                                 as tombstones).
--   playlists.info_version      : +1 when the name changes (starts at 1).
--   playlists.songs_version     : +1 on every change to the songs of this
--                                 playlist (one bump per RPC call).
--   playlist_songs.version      : the playlist's songs_version at the
--                                 moment this row last changed. Opening a
--                                 playlist sends (info, songs) versions and
--                                 gets back ONLY rows with version > yours.
--   playlist_songs.sort_order   : gapped numbers (1024, 2048, ...). Moving
--                                 a song only changes ONE row (midpoint
--                                 between its new neighbours). If the gap
--                                 runs out the playlist is renumbered once.
--   playlist_songs.dup_index    : 0 for the first copy of a song in a
--                                 playlist, 1 for the next copy, ...
--   playlist_songs.is_deleted   : removed songs stay as tombstones so every
--                                 device can catch up. The server returns
--                                 them WITHOUT title/artist.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 0. Small helpers + limits
-- ---------------------------------------------------------------------

-- lowercase, trim, collapse spaces (same normalizer the lyrics code uses)
create or replace function public._lyrics_norm(t text)
returns text
language sql
immutable
as $$
  select regexp_replace(lower(btrim(coalesce(t, ''))), '\s+', ' ', 'g');
$$;

-- Limits live in a table so you can change them without touching code.
--   max_library_songs : songs a user may keep in synced playlists (all playlists together)
--   max_playlists     : 0 = unlimited
create table if not exists public.sync_config (
  key   text primary key,
  value bigint not null
);
insert into public.sync_config (key, value) values
  ('max_library_songs', 500),
  ('max_playlists', 0)
on conflict (key) do nothing;

create or replace function public._cfg(p_key text, p_default bigint)
returns bigint
language sql
security definer
set search_path = public
as $$
  select coalesce((select value from public.sync_config where key = p_key), p_default);
$$;


-- ---------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------

create table if not exists public.profiles (
  user_id       uuid primary key references auth.users (id) on delete cascade,
  display_name  text not null default '',
  birth_date    date,
  lyrics_writer boolean not null default false,   -- set to true by you for people who may upload lyrics
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table if not exists public.library_state (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  version    bigint not null default 0,
  updated_at timestamptz not null default now()
);

create table if not exists public.playlists (
  id            uuid primary key,                -- created by the phone
  user_id       uuid not null references auth.users (id) on delete cascade,
  name          text not null,
  name_key      text not null,                   -- normalized name, used for the "no two playlists with the same name" rule
  info_version  bigint not null default 1,
  songs_version bigint not null default 0,
  big_version   bigint not null,
  is_deleted    boolean not null default false,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table if not exists public.playlist_songs (
  id          uuid primary key,                  -- created by the phone (one per entry, so duplicates are separate rows)
  playlist_id uuid not null references public.playlists (id) on delete cascade,
  user_id     uuid not null references auth.users (id) on delete cascade,
  track_key   text not null,                     -- e.g. "dz:12345"
  dup_index   integer not null default 0,
  sort_order  bigint not null,
  version     bigint not null,
  is_deleted  boolean not null default false,
  title       text not null default '',
  artist      text not null default '',
  album       text not null default '',
  year        integer not null default 0,
  duration    double precision not null default 0,
  cover_url   text,
  created_at  timestamptz not null default now()
);

create unique index if not exists playlists_user_name_live on public.playlists (user_id, name_key) where not is_deleted;
create index        if not exists playlists_user_big       on public.playlists (user_id, big_version);
create unique index if not exists playlist_songs_dup       on public.playlist_songs (playlist_id, track_key, dup_index);
create index        if not exists playlist_songs_version   on public.playlist_songs (playlist_id, version);
create index        if not exists playlist_songs_order     on public.playlist_songs (playlist_id, sort_order) where not is_deleted;
create index        if not exists playlist_songs_user_live on public.playlist_songs (user_id) where not is_deleted;

-- Lock everything down: only the RPCs below (security definer) can touch these.
alter table public.sync_config     enable row level security;
alter table public.profiles        enable row level security;
alter table public.library_state   enable row level security;
alter table public.playlists       enable row level security;
alter table public.playlist_songs  enable row level security;
revoke all on public.sync_config, public.profiles, public.library_state, public.playlists, public.playlist_songs
  from anon, authenticated;


-- ---------------------------------------------------------------------
-- 2. New account -> profile row  (name + birthday come from the sign-up form)
-- ---------------------------------------------------------------------

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name  text := left(btrim(coalesce(new.raw_user_meta_data ->> 'display_name', '')), 60);
  v_birth date;
begin
  begin
    v_birth := (new.raw_user_meta_data ->> 'birth_date')::date;
  exception when others then
    v_birth := null;
  end;
  if v_birth is not null and v_birth > (current_date - interval '13 years')::date then
    raise exception 'You must be at least 13 years old to create an account.';
  end if;
  insert into public.profiles (user_id, display_name, birth_date)
  values (new.id, v_name, v_birth)
  on conflict (user_id) do nothing;
  insert into public.library_state (user_id) values (new.id)
  on conflict (user_id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- accounts that already exist
insert into public.profiles (user_id)
select id from auth.users
on conflict (user_id) do nothing;


-- ---------------------------------------------------------------------
-- 3. Internal helpers (not callable from the app)
-- ---------------------------------------------------------------------

-- one writer at a time per user, so versions never collide
create or replace function public._lock_user(p_uid uuid)
returns void
language sql
security definer
set search_path = public
as $$
  select pg_advisory_xact_lock(hashtextextended('b747.sync:' || p_uid::text, 0));
$$;

-- next library version for this user
create or replace function public._bump_library(p_uid uuid)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v bigint;
begin
  insert into public.library_state (user_id, version) values (p_uid, 1)
  on conflict (user_id) do update
    set version = public.library_state.version + 1, updated_at = now()
  returning version into v;
  return v;
end;
$$;

-- how full the library is
create or replace function public._sync_status(p_uid uuid)
returns jsonb
language sql
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'used_songs', (select count(*)
                   from public.playlist_songs s
                   join public.playlists p on p.id = s.playlist_id
                   where p.user_id = p_uid and not p.is_deleted and not s.is_deleted),
    'max_songs', public._cfg('max_library_songs', 500),
    'playlists', (select count(*) from public.playlists where user_id = p_uid and not is_deleted),
    'max_playlists', public._cfg('max_playlists', 0)
  );
$$;

create or replace function public._playlist_json(p public.playlists)
returns jsonb
language sql
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'id', p.id,
    'name', p.name,
    'info_version', p.info_version,
    'songs_version', p.songs_version,
    'big_version', p.big_version,
    'is_deleted', p.is_deleted,
    'song_count', (select count(*) from public.playlist_songs s where s.playlist_id = p.id and not s.is_deleted)
  );
$$;

-- a removed song is sent WITHOUT its title/artist: the phone only needs to know "version N, deleted"
create or replace function public._song_json(s public.playlist_songs)
returns jsonb
language sql
security definer
set search_path = public
as $$
  select case
    when s.is_deleted then
      jsonb_build_object('id', s.id, 'version', s.version, 'sort_order', s.sort_order, 'is_deleted', true)
    else
      jsonb_build_object('id', s.id, 'version', s.version, 'sort_order', s.sort_order, 'is_deleted', false,
                         'dup_index', s.dup_index, 'track_key', s.track_key, 'title', s.title,
                         'artist', s.artist, 'album', s.album, 'year', s.year,
                         'duration', s.duration, 'cover_url', s.cover_url)
  end;
$$;


-- ---------------------------------------------------------------------
-- 4. Profile RPCs
-- ---------------------------------------------------------------------

create or replace function public.get_my_profile()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_p   public.profiles;
  v_email text;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  insert into public.profiles (user_id) values (v_uid) on conflict (user_id) do nothing;
  select * into v_p from public.profiles where user_id = v_uid;
  select email into v_email from auth.users where id = v_uid;
  return jsonb_build_object(
    'ok', true,
    'display_name', v_p.display_name,
    'email', v_email,
    'birth_date', v_p.birth_date,
    'lyrics_writer', v_p.lyrics_writer
  );
end;
$$;

create or replace function public.update_my_profile(p_name text, p_birth_date date default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_name text := left(btrim(coalesce(p_name, '')), 60);
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  if v_name = '' then
    return jsonb_build_object('ok', false, 'error', 'bad_name');
  end if;
  if p_birth_date is not null and p_birth_date > (current_date - interval '13 years')::date then
    return jsonb_build_object('ok', false, 'error', 'too_young');
  end if;
  insert into public.profiles (user_id) values (v_uid) on conflict (user_id) do nothing;
  update public.profiles
     set display_name = v_name,
         birth_date = coalesce(p_birth_date, birth_date),
         updated_at = now()
   where user_id = v_uid;
  return public.get_my_profile();
end;
$$;

-- deletes the account and everything that belongs to it (playlists, songs, profile)
create or replace function public.delete_my_account()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  delete from auth.users where id = v_uid;
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function public.get_sync_status()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  return jsonb_build_object(
    'ok', true,
    'library_version', coalesce((select version from public.library_state where user_id = v_uid), 0),
    'status', public._sync_status(v_uid)
  );
end;
$$;


-- ---------------------------------------------------------------------
-- 5. Playlist RPCs (write side)
--    Every one of them returns jsonb { ok: true/false, error?: '...', ... }
--    and is safe to repeat (the phone retries after a lost connection).
-- ---------------------------------------------------------------------

-- CREATE ---------------------------------------------------------------
create or replace function public.create_playlist(p_id uuid, p_name text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid      uuid := auth.uid();
  v_name     text := btrim(coalesce(p_name, ''));
  v_key      text;
  v_pl       public.playlists;
  v_existing uuid;
  v_ver      bigint;
  v_max      bigint;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  if p_id is null or v_name = '' or length(v_name) > 100 then
    return jsonb_build_object('ok', false, 'error', 'bad_name');
  end if;

  perform public._lock_user(v_uid);
  v_key := public._lyrics_norm(v_name);

  -- same id again (retry): just hand back what exists
  select * into v_pl from public.playlists where id = p_id;
  if found then
    if v_pl.user_id <> v_uid or v_pl.is_deleted then
      return jsonb_build_object('ok', false, 'error', 'not_found');
    end if;
    return jsonb_build_object(
      'ok', true,
      'playlist', public._playlist_json(v_pl),
      'library_version', coalesce((select version from public.library_state where user_id = v_uid), 0),
      'status', public._sync_status(v_uid)
    );
  end if;

  -- two playlists cannot have the same name
  select id into v_existing
    from public.playlists
   where user_id = v_uid and not is_deleted and name_key = v_key
   limit 1;
  if v_existing is not null then
    return jsonb_build_object('ok', false, 'error', 'name_taken', 'existing_id', v_existing);
  end if;

  v_max := public._cfg('max_playlists', 0);
  if v_max > 0
     and (select count(*) from public.playlists where user_id = v_uid and not is_deleted) >= v_max then
    return jsonb_build_object('ok', false, 'error', 'playlist_limit', 'limit', v_max);
  end if;

  v_ver := public._bump_library(v_uid);
  insert into public.playlists (id, user_id, name, name_key, info_version, songs_version, big_version)
  values (p_id, v_uid, v_name, v_key, 1, 0, v_ver)
  returning * into v_pl;

  return jsonb_build_object(
    'ok', true,
    'playlist', public._playlist_json(v_pl),
    'library_version', v_ver,
    'status', public._sync_status(v_uid)
  );
end;
$$;

-- RENAME ---------------------------------------------------------------
create or replace function public.rename_playlist(p_id uuid, p_name text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_name  text := btrim(coalesce(p_name, ''));
  v_key   text;
  v_pl    public.playlists;
  v_other uuid;
  v_ver   bigint;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  if p_id is null or v_name = '' or length(v_name) > 100 then
    return jsonb_build_object('ok', false, 'error', 'bad_name');
  end if;

  perform public._lock_user(v_uid);
  v_key := public._lyrics_norm(v_name);

  select * into v_pl from public.playlists where id = p_id and user_id = v_uid and not is_deleted;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  if v_pl.name = v_name then
    return jsonb_build_object(
      'ok', true,
      'playlist', public._playlist_json(v_pl),
      'library_version', coalesce((select version from public.library_state where user_id = v_uid), 0),
      'status', public._sync_status(v_uid)
    );
  end if;

  select id into v_other
    from public.playlists
   where user_id = v_uid and not is_deleted and name_key = v_key and id <> p_id
   limit 1;
  if v_other is not null then
    return jsonb_build_object('ok', false, 'error', 'name_taken', 'existing_id', v_other, 'current_name', v_pl.name);
  end if;

  v_ver := public._bump_library(v_uid);
  update public.playlists
     set name = v_name,
         name_key = v_key,
         info_version = info_version + 1,
         big_version = v_ver,
         updated_at = now()
   where id = p_id
  returning * into v_pl;

  return jsonb_build_object(
    'ok', true,
    'playlist', public._playlist_json(v_pl),
    'library_version', v_ver,
    'status', public._sync_status(v_uid)
  );
end;
$$;

-- DELETE PLAYLIST --------------------------------------------------------
-- The playlist row stays as a tombstone (so other devices learn about it);
-- its songs are removed for good.
create or replace function public.delete_playlist(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_pl  public.playlists;
  v_ver bigint;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;

  perform public._lock_user(v_uid);

  select * into v_pl from public.playlists where id = p_id and user_id = v_uid;
  if not found or v_pl.is_deleted then
    return jsonb_build_object(
      'ok', true,
      'library_version', coalesce((select version from public.library_state where user_id = v_uid), 0),
      'status', public._sync_status(v_uid)
    );
  end if;

  v_ver := public._bump_library(v_uid);
  delete from public.playlist_songs where playlist_id = p_id;
  update public.playlists
     set is_deleted = true,
         info_version = info_version + 1,
         big_version = v_ver,
         updated_at = now()
   where id = p_id
  returning * into v_pl;

  return jsonb_build_object(
    'ok', true,
    'playlist', public._playlist_json(v_pl),
    'library_version', v_ver,
    'status', public._sync_status(v_uid)
  );
end;
$$;

-- ADD SONGS (one or many; always appended at the end) --------------------
--   p_songs: [ { entry_id, track_key, title, artist, album, year, duration, cover_url }, ... ]
--   Songs over the library limit are rejected; the ids come back in "rejected".
create or replace function public.add_songs(p_playlist_id uuid, p_songs jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid      uuid := auth.uid();
  v_pl       public.playlists;
  v_item     jsonb;
  v_entry    uuid;
  v_key      text;
  v_used     bigint;
  v_limit    bigint := public._cfg('max_library_songs', 500);
  v_next     bigint;
  v_dup      integer;
  v_sort     bigint;
  v_changed  boolean := false;
  v_full     boolean := false;
  v_accepted jsonb := '[]'::jsonb;
  v_rejected jsonb := '[]'::jsonb;
  v_row      public.playlist_songs;
  v_ver      bigint;
  v_year     integer;
  v_dur      double precision;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  if p_songs is null or jsonb_typeof(p_songs) <> 'array' then
    return jsonb_build_object('ok', false, 'error', 'bad_request');
  end if;

  perform public._lock_user(v_uid);

  select * into v_pl from public.playlists where id = p_playlist_id and user_id = v_uid and not is_deleted;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  select count(*) into v_used
    from public.playlist_songs s
    join public.playlists p on p.id = s.playlist_id
   where p.user_id = v_uid and not p.is_deleted and not s.is_deleted;

  v_next := v_pl.songs_version + 1;
  select coalesce(max(sort_order), 0) into v_sort from public.playlist_songs where playlist_id = p_playlist_id;

  for v_item in select value from jsonb_array_elements(p_songs) loop
    begin
      v_entry := (v_item ->> 'entry_id')::uuid;
    exception when others then
      v_entry := null;
    end;
    v_key := btrim(coalesce(v_item ->> 'track_key', ''));
    if v_entry is null or v_key = '' or length(v_key) > 200 then
      if v_entry is not null then
        v_rejected := v_rejected || to_jsonb(v_entry::text);
      end if;
      continue;
    end if;

    -- same entry again (retry after a lost connection): hand it back as it is
    select * into v_row from public.playlist_songs where id = v_entry;
    if found then
      if v_row.playlist_id = p_playlist_id and v_row.user_id = v_uid then
        v_accepted := v_accepted || jsonb_build_array(public._song_json(v_row));
      else
        v_rejected := v_rejected || to_jsonb(v_entry::text);
      end if;
      continue;
    end if;

    if v_used >= v_limit then
      v_full := true;
      v_rejected := v_rejected || to_jsonb(v_entry::text);
      continue;
    end if;

    -- duplicate version: 0 for the first copy, 1 for the next, ...
    select coalesce(max(dup_index) + 1, 0) into v_dup
      from public.playlist_songs
     where playlist_id = p_playlist_id and track_key = v_key;

    v_year := case when (v_item ->> 'year') ~ '^\d{1,4}$' then (v_item ->> 'year')::integer else 0 end;
    v_dur  := case when (v_item ->> 'duration') ~ '^\d{1,6}(\.\d+)?$' then (v_item ->> 'duration')::double precision else 0 end;
    v_sort := v_sort + 1024;

    insert into public.playlist_songs
      (id, playlist_id, user_id, track_key, dup_index, sort_order, version,
       title, artist, album, year, duration, cover_url)
    values
      (v_entry, p_playlist_id, v_uid, v_key, v_dup, v_sort, v_next,
       left(coalesce(v_item ->> 'title', ''), 300),
       left(coalesce(v_item ->> 'artist', ''), 300),
       left(coalesce(v_item ->> 'album', ''), 300),
       v_year, v_dur,
       left(nullif(v_item ->> 'cover_url', ''), 500))
    returning * into v_row;

    v_used := v_used + 1;
    v_changed := true;
    v_accepted := v_accepted || jsonb_build_array(public._song_json(v_row));
  end loop;

  if v_changed then
    v_ver := public._bump_library(v_uid);
    update public.playlists
       set songs_version = v_next, big_version = v_ver, updated_at = now()
     where id = p_playlist_id
    returning * into v_pl;
  end if;

  return jsonb_build_object(
    'ok', true,
    'playlist', public._playlist_json(v_pl),
    'songs', v_accepted,
    'rejected', v_rejected,
    'limit_reached', v_full,
    'library_version', coalesce((select version from public.library_state where user_id = v_uid), 0),
    'status', public._sync_status(v_uid)
  );
end;
$$;

-- REMOVE SONGS -----------------------------------------------------------
-- Nothing is erased: the rows get is_deleted = true and a new version, so
-- every other device learns about it the next time it asks.
--   p_entry_ids: [ "<entry uuid>", ... ]
create or replace function public.remove_songs(p_playlist_id uuid, p_entry_ids jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_pl   public.playlists;
  v_ids  uuid[];
  v_next bigint;
  v_n    integer;
  v_ver  bigint;
  v_rows jsonb;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  if p_entry_ids is null or jsonb_typeof(p_entry_ids) <> 'array' then
    return jsonb_build_object('ok', false, 'error', 'bad_request');
  end if;

  perform public._lock_user(v_uid);

  select * into v_pl from public.playlists where id = p_playlist_id and user_id = v_uid and not is_deleted;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  select coalesce(array_agg(t.x::uuid), '{}'::uuid[]) into v_ids
    from jsonb_array_elements_text(p_entry_ids) as t(x);

  v_next := v_pl.songs_version + 1;
  update public.playlist_songs
     set is_deleted = true, version = v_next
   where playlist_id = p_playlist_id and id = any (v_ids) and not is_deleted;
  get diagnostics v_n = row_count;

  if v_n > 0 then
    v_ver := public._bump_library(v_uid);
    update public.playlists
       set songs_version = v_next, big_version = v_ver, updated_at = now()
     where id = p_playlist_id
    returning * into v_pl;
  end if;

  select coalesce(jsonb_agg(public._song_json(s)), '[]'::jsonb) into v_rows
    from public.playlist_songs s
   where s.playlist_id = p_playlist_id and s.id = any (v_ids);

  return jsonb_build_object(
    'ok', true,
    'playlist', public._playlist_json(v_pl),
    'songs', v_rows,
    'library_version', coalesce((select version from public.library_state where user_id = v_uid), 0),
    'status', public._sync_status(v_uid)
  );
end;
$$;

-- MOVE SONG --------------------------------------------------------------
--   p_after_entry_id = the entry the song now sits right after (null = now first).
--   Only the moved row changes (its sort_order). If there is no room between its
--   new neighbours the playlist is renumbered once and every renumbered row
--   comes back with the new version.
create or replace function public.move_song(p_playlist_id uuid, p_entry_id uuid, p_after_entry_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_pl   public.playlists;
  v_me   public.playlist_songs;
  v_prev public.playlist_songs;
  v_lo   bigint;
  v_hi   bigint;
  v_new  bigint;
  v_next bigint;
  v_ver  bigint;
  v_rebalance boolean := false;
  v_rows jsonb;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;

  perform public._lock_user(v_uid);

  select * into v_pl from public.playlists where id = p_playlist_id and user_id = v_uid and not is_deleted;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  select * into v_me from public.playlist_songs where id = p_entry_id and playlist_id = p_playlist_id;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;
  if v_me.is_deleted then
    return jsonb_build_object('ok', true, 'playlist', public._playlist_json(v_pl), 'songs', '[]'::jsonb,
      'library_version', coalesce((select version from public.library_state where user_id = v_uid), 0),
      'status', public._sync_status(v_uid));
  end if;

  if p_after_entry_id is not null then
    select * into v_prev from public.playlist_songs
     where id = p_after_entry_id and playlist_id = p_playlist_id and not is_deleted;
    if not found or v_prev.id = v_me.id then
      -- the song it should sit after is gone: leave things as they are
      return jsonb_build_object('ok', true, 'note', 'after_missing', 'playlist', public._playlist_json(v_pl),
        'songs', '[]'::jsonb,
        'library_version', coalesce((select version from public.library_state where user_id = v_uid), 0),
        'status', public._sync_status(v_uid));
    end if;
    v_lo := v_prev.sort_order;
    select min(sort_order) into v_hi
      from public.playlist_songs
     where playlist_id = p_playlist_id and not is_deleted
       and id <> p_entry_id and sort_order > v_prev.sort_order;
  else
    v_lo := null;
    select min(sort_order) into v_hi
      from public.playlist_songs
     where playlist_id = p_playlist_id and not is_deleted and id <> p_entry_id;
  end if;

  -- already exactly there: nothing to do (no version bump)
  if (v_lo is null or v_me.sort_order > v_lo) and (v_hi is null or v_me.sort_order < v_hi) then
    return jsonb_build_object('ok', true, 'playlist', public._playlist_json(v_pl), 'songs', '[]'::jsonb,
      'library_version', coalesce((select version from public.library_state where user_id = v_uid), 0),
      'status', public._sync_status(v_uid));
  end if;

  if v_lo is null and v_hi is null then
    v_new := 1024;
  elsif v_lo is null then
    v_new := v_hi - 1024;
  elsif v_hi is null then
    v_new := v_lo + 1024;
  elsif v_hi - v_lo >= 2 then
    v_new := v_lo + (v_hi - v_lo) / 2;
  else
    v_rebalance := true;
  end if;

  v_next := v_pl.songs_version + 1;

  if not v_rebalance then
    update public.playlist_songs set sort_order = v_new, version = v_next where id = p_entry_id;
  else
    with ranked as (
      select s.id,
             row_number() over (
               order by (case when s.id = p_entry_id then v_lo::numeric + 0.5 else s.sort_order::numeric end), s.id
             ) as rn
        from public.playlist_songs s
       where s.playlist_id = p_playlist_id and not s.is_deleted
    )
    update public.playlist_songs t
       set sort_order = r.rn * 1024, version = v_next
      from ranked r
     where t.id = r.id;
  end if;

  v_ver := public._bump_library(v_uid);
  update public.playlists
     set songs_version = v_next, big_version = v_ver, updated_at = now()
   where id = p_playlist_id
  returning * into v_pl;

  select coalesce(jsonb_agg(public._song_json(s)), '[]'::jsonb) into v_rows
    from public.playlist_songs s
   where s.playlist_id = p_playlist_id and s.version = v_next;

  return jsonb_build_object(
    'ok', true,
    'playlist', public._playlist_json(v_pl),
    'songs', v_rows,
    'library_version', v_ver,
    'status', public._sync_status(v_uid)
  );
end;
$$;


-- ---------------------------------------------------------------------
-- 6. Playlist RPCs (read side)
-- ---------------------------------------------------------------------

-- LIBRARY: "is there a change? my latest library version is N"
--   Returns only the playlists whose big_version is newer than p_since
--   (deleted ones too, so other devices can remove them).
create or replace function public.get_library_changes(p_since bigint default 0)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_ver   bigint;
  v_since bigint := greatest(coalesce(p_since, 0), 0);
  v_reset boolean := false;
  v_list  jsonb;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;

  select version into v_ver from public.library_state where user_id = v_uid;
  v_ver := coalesce(v_ver, 0);

  -- the phone is "ahead" of the server (server was restored/reset): send everything
  if v_since > v_ver then
    v_since := 0;
    v_reset := true;
  end if;

  select coalesce(jsonb_agg(public._playlist_json(p) order by p.big_version), '[]'::jsonb) into v_list
    from public.playlists p
   where p.user_id = v_uid
     and p.big_version > v_since
     and (v_since > 0 or not p.is_deleted);

  return jsonb_build_object(
    'ok', true,
    'library_version', v_ver,
    'reset', v_reset,
    'playlists', v_list,
    'status', public._sync_status(v_uid)
  );
end;
$$;

-- PLAYLIST: "I have info version X and songs version Y"  ->  only what is newer
create or replace function public.get_playlist_changes(p_playlist_id uuid, p_info_version bigint default 0, p_songs_version bigint default 0)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_pl    public.playlists;
  v_since bigint := greatest(coalesce(p_songs_version, 0), 0);
  v_reset boolean := false;
  v_songs jsonb;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;

  select * into v_pl from public.playlists where id = p_playlist_id and user_id = v_uid;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;
  if v_pl.is_deleted then
    return jsonb_build_object('ok', true, 'deleted', true, 'playlist', public._playlist_json(v_pl));
  end if;

  if v_since > v_pl.songs_version then
    v_since := 0;
    v_reset := true;
  end if;

  select coalesce(jsonb_agg(public._song_json(s) order by s.version, s.sort_order, s.id), '[]'::jsonb) into v_songs
    from public.playlist_songs s
   where s.playlist_id = p_playlist_id
     and s.version > v_since
     and (v_since > 0 or not s.is_deleted);

  return jsonb_build_object(
    'ok', true,
    'playlist', public._playlist_json(v_pl),
    'info', case when v_pl.info_version > coalesce(p_info_version, 0)
                 then jsonb_build_object('name', v_pl.name, 'info_version', v_pl.info_version)
                 else null end,
    'songs', v_songs,
    'reset', v_reset
  );
end;
$$;


-- ---------------------------------------------------------------------
-- 6b. Recently listened (newest 20 per user)
--     Always on while signed in (no "share across devices" needed).
--     Every time something is played, the user's recents version goes up by 1
--     and that item gets the new number. The phone sends the version it has and
--     gets back ONLY items with a higher version. The phone keeps just the 20
--     newest, so older ones fall off by themselves (the server trims too).
--     Songs / albums carry what another device needs to show them. Playlists
--     carry their unique id + name + "synced": a shared playlist opens on the
--     other device, otherwise the app says to listen to it on its own device.
-- ---------------------------------------------------------------------

alter table public.library_state add column if not exists recents_version bigint not null default 0;

create table if not exists public.recent_items (
  user_id     uuid not null references auth.users (id) on delete cascade,
  kind        text not null check (kind in ('song', 'album', 'playlist')),
  key         text not null,                     -- song/album: "dz:123", playlist: its uuid
  title       text not null default '',
  subtitle    text not null default '',
  artwork_url text,
  synced      boolean not null default false,    -- playlists: shared across devices?
  extra       jsonb,                             -- songs: { album, year, duration }
  version     bigint not null default 0,         -- the recents version at which this item was last played
  played_at   timestamptz not null default now(),
  primary key (user_id, kind, key)
);
alter table public.recent_items add column if not exists version bigint not null default 0;
create index if not exists recent_items_user_version on public.recent_items (user_id, version desc);
alter table public.recent_items enable row level security;
revoke all on public.recent_items from anon, authenticated;

create or replace function public.record_recent(
  p_kind        text,
  p_key         text,
  p_title       text,
  p_subtitle    text default '',
  p_artwork_url text default null,
  p_synced      boolean default false,
  p_extra       jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_key text := btrim(coalesce(p_key, ''));
  v_ver bigint;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  if p_kind is null or p_kind not in ('song', 'album', 'playlist') or v_key = '' or length(v_key) > 200 then
    return jsonb_build_object('ok', false, 'error', 'bad_request');
  end if;

  perform public._lock_user(v_uid);

  -- one version up for every play
  insert into public.library_state (user_id, version, recents_version) values (v_uid, 0, 1)
  on conflict (user_id) do update
    set recents_version = public.library_state.recents_version + 1
  returning recents_version into v_ver;

  insert into public.recent_items (user_id, kind, key, title, subtitle, artwork_url, synced, extra, version, played_at)
  values (v_uid, p_kind, v_key,
          left(coalesce(p_title, ''), 300), left(coalesce(p_subtitle, ''), 300),
          left(nullif(p_artwork_url, ''), 500), coalesce(p_synced, false),
          case when p_extra is not null and jsonb_typeof(p_extra) = 'object' then p_extra else null end,
          v_ver, now())
  on conflict (user_id, kind, key) do update
    set title = excluded.title,
        subtitle = excluded.subtitle,
        artwork_url = excluded.artwork_url,
        synced = excluded.synced,
        extra = excluded.extra,
        version = excluded.version,
        played_at = now();

  -- keep only the newest 20
  delete from public.recent_items r
   where r.user_id = v_uid
     and (r.kind, r.key) not in (
       select i.kind, i.key
         from public.recent_items i
        where i.user_id = v_uid
        order by i.version desc
        limit 20
     );

  return jsonb_build_object('ok', true, 'version', v_ver);
end;
$$;

-- p_since = the recents version the phone has. Only newer items come back.
create or replace function public.get_recents(p_since bigint default 0)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_ver   bigint;
  v_since bigint := greatest(coalesce(p_since, 0), 0);
  v_reset boolean := false;
  v_items jsonb;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;

  select recents_version into v_ver from public.library_state where user_id = v_uid;
  v_ver := coalesce(v_ver, 0);

  -- the phone is ahead of the server (server was reset): send everything
  if v_since > v_ver then
    v_since := 0;
    v_reset := true;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'kind', i.kind, 'key', i.key, 'title', i.title, 'subtitle', i.subtitle,
           'artwork_url', i.artwork_url, 'synced', i.synced, 'extra', i.extra,
           'version', i.version, 'played_at', extract(epoch from i.played_at)
         ) order by i.version desc), '[]'::jsonb)
    into v_items
    from public.recent_items i
   where i.user_id = v_uid and i.version > v_since;

  return jsonb_build_object('ok', true, 'version', v_ver, 'reset', v_reset, 'items', v_items);
end;
$$;


-- ---------------------------------------------------------------------
-- 6c. YouTube sign-in saved to the account (so it survives reinstalling /
--     a new device). Stored ENCRYPTED (pgcrypto) and only reachable through
--     these RPCs, for the signed-in user's own row.
-- ---------------------------------------------------------------------

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.server_secrets (
  name  text primary key,
  value text not null
);
insert into public.server_secrets (name, value)
values ('youtube_key', replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''))
on conflict (name) do nothing;
alter table public.server_secrets enable row level security;
revoke all on public.server_secrets from anon, authenticated;

create table if not exists public.youtube_sessions (
  user_id          uuid primary key references auth.users (id) on delete cascade,
  cookies          bytea not null,
  version          bigint not null,                -- changes every time it is saved (epoch milliseconds)
  login_expires_at timestamptz,                    -- when the YouTube login runs out (the phone tells us)
  updated_at       timestamptz not null default now()
);
alter table public.youtube_sessions enable row level security;
revoke all on public.youtube_sessions from anon, authenticated;

create or replace function public.save_youtube_session(p_cookies text, p_expires_at bigint default null)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_uid uuid := auth.uid();
  v_key text;
  v_ver bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  if p_cookies is null or length(p_cookies) < 20 or length(p_cookies) > 200000 then
    return jsonb_build_object('ok', false, 'error', 'bad_request');
  end if;
  select value into v_key from public.server_secrets where name = 'youtube_key';
  insert into public.youtube_sessions (user_id, cookies, version, login_expires_at, updated_at)
  values (v_uid, pgp_sym_encrypt(p_cookies, v_key), v_ver,
          case when p_expires_at is not null and p_expires_at > 0 then to_timestamp(p_expires_at) else null end, now())
  on conflict (user_id) do update
    set cookies = excluded.cookies,
        version = excluded.version,
        login_expires_at = excluded.login_expires_at,
        updated_at = now();
  return jsonb_build_object('ok', true, 'version', v_ver);
end;
$$;

-- p_known_version = the version the phone already has: if it matches, nothing is sent
create or replace function public.get_youtube_session(p_known_version bigint default 0)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_uid uuid := auth.uid();
  v_key text;
  v_row public.youtube_sessions;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  select * into v_row from public.youtube_sessions where user_id = v_uid;
  if not found then
    return jsonb_build_object('ok', true, 'exists', false);
  end if;
  if coalesce(p_known_version, 0) = v_row.version then
    return jsonb_build_object('ok', true, 'exists', true, 'unchanged', true, 'version', v_row.version);
  end if;
  select value into v_key from public.server_secrets where name = 'youtube_key';
  return jsonb_build_object(
    'ok', true, 'exists', true, 'version', v_row.version,
    'expires_at', case when v_row.login_expires_at is null then null else extract(epoch from v_row.login_expires_at) end,
    'cookies', pgp_sym_decrypt(v_row.cookies, v_key)
  );
end;
$$;

create or replace function public.delete_youtube_session()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  delete from public.youtube_sessions where user_id = v_uid;
  return jsonb_build_object('ok', true);
end;
$$;


-- ---------------------------------------------------------------------
-- 7. Lyrics (same as before, but uploading now needs an account that has
--    profiles.lyrics_writer = true)
-- ---------------------------------------------------------------------

alter table public.lyrics enable row level security;
revoke all on public.lyrics from anon, authenticated;

create or replace function public.get_lyrics(
  p_artist text,
  p_song   text,
  p_key    text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_key    constant text := '70859311';
  v_artist text := public._lyrics_norm(p_artist);
  v_song   text := public._lyrics_norm(p_song);
  v_lyrics text;
begin
  if p_key is distinct from v_key then
    return jsonb_build_object('ok', false);
  end if;
  if v_artist = '' or v_song = '' then
    return jsonb_build_object('ok', false);
  end if;

  select l.lyrics into v_lyrics
  from public.lyrics l
  where public._lyrics_norm(l.artist) = v_artist
    and public._lyrics_norm(l.song)   = v_song
    and l.lyrics is not null
    and btrim(l.lyrics) <> ''
  order by l.id
  limit 1;

  if v_lyrics is null then
    return jsonb_build_object('ok', false);
  end if;
  return jsonb_build_object('ok', true, 'lyrics', v_lyrics);
end;
$$;

create or replace function public.upload_lyrics(
  p_artist text,
  p_song   text,
  p_lyrics text,
  p_key    text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_key    constant text := '70859311';
  v_uid    uuid := auth.uid();
  v_artist text := btrim(coalesce(p_artist, ''));
  v_song   text := btrim(coalesce(p_song, ''));
  v_lyrics text := btrim(coalesce(p_lyrics, ''));
begin
  if p_key is distinct from v_key then
    return jsonb_build_object('ok', false);
  end if;

  -- must be signed in AND flagged as a lyrics writer
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_signed_in');
  end if;
  if not exists (select 1 from public.profiles where user_id = v_uid and lyrics_writer) then
    return jsonb_build_object('ok', false, 'error', 'not_allowed');
  end if;

  if v_artist = '' or v_song = '' or v_lyrics = '' then
    return jsonb_build_object('ok', false);
  end if;
  if length(v_artist) > 200 or length(v_song) > 200 or length(v_lyrics) > 100000 then
    return jsonb_build_object('ok', false);
  end if;
  -- must look like timed lyrics: LRC "[00:12.34]" or SRT "-->"
  if v_lyrics !~ '\[\d{2}:\d{2}' and position('-->' in v_lyrics) = 0 then
    return jsonb_build_object('ok', false);
  end if;

  -- one upload at a time, so two people can't create the same song or get the same id
  perform pg_advisory_xact_lock(hashtext('public.lyrics.upload'));

  if exists (
    select 1 from public.lyrics l
    where public._lyrics_norm(l.artist) = public._lyrics_norm(v_artist)
      and public._lyrics_norm(l.song)   = public._lyrics_norm(v_song)
      and l.lyrics is not null
      and btrim(l.lyrics) <> ''
  ) then
    return jsonb_build_object('ok', true, 'added', false);
  end if;

  -- your id column has no default, so assign the next id here
  insert into public.lyrics (id, artist, song, lyrics, created_at)
  values ((select coalesce(max(id), 0) + 1 from public.lyrics), v_artist, v_song, v_lyrics, now());

  return jsonb_build_object('ok', true, 'added', true);
end;
$$;

-- To let someone upload lyrics (run this yourself, by email):
--   update public.profiles set lyrics_writer = true
--    where user_id = (select id from auth.users where email = 'someone@example.com');


-- ---------------------------------------------------------------------
-- 8. Permissions
--    Helpers: nobody. App RPCs: signed-in users only. get_lyrics: everyone.
-- ---------------------------------------------------------------------

do $$
declare
  r record;
begin
  -- internal helpers and the signup trigger: not callable from the app at all
  for r in
    select p.oid::regprocedure as sig
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('_lock_user', '_bump_library', '_sync_status', '_playlist_json',
                         '_song_json', '_cfg', 'handle_new_user')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.sig);
  end loop;

  -- RPCs the app calls: only signed-in users
  for r in
    select p.oid::regprocedure as sig
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('get_my_profile', 'update_my_profile', 'delete_my_account', 'get_sync_status',
                         'create_playlist', 'rename_playlist', 'delete_playlist',
                         'add_songs', 'remove_songs', 'move_song',
                         'get_library_changes', 'get_playlist_changes', 'record_recent', 'get_recents',
                         'save_youtube_session', 'get_youtube_session', 'delete_youtube_session',
                         'upload_lyrics')
  loop
    execute format('revoke all on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated', r.sig);
  end loop;

  -- reading lyrics works with or without an account
  for r in
    select p.oid::regprocedure as sig
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = 'get_lyrics'
  loop
    execute format('revoke all on function %s from public', r.sig);
    execute format('grant execute on function %s to anon, authenticated', r.sig);
  end loop;
end;
$$;

-- ============================================================
-- Realtime: tell devices when the library / recents version bumps
-- (library_state.version moves on every playlist change, recents_version on every recent)
-- ============================================================
do $$
begin
  drop policy if exists library_state_select_own on public.library_state;
  create policy library_state_select_own on public.library_state
    for select to authenticated using (auth.uid() = user_id);
  grant select on public.library_state to authenticated;

  if not exists (select 1 from pg_publication_tables
                  where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'library_state') then
    alter publication supabase_realtime add table public.library_state;
  end if;
end;
$$;
