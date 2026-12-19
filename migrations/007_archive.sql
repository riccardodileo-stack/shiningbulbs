-- ShiningBulbs Studio — Archivio condiviso: file e link per tema (Azienda o progetto) e cartelle, con cestino.
-- Da eseguire nel SQL Editor dopo 006_andrea_spese_in_revenues.sql. Si può rieseguire.
begin;

create table if not exists public.file_folders (
  id uuid primary key default gen_random_uuid(),
  project_id uuid references public.projects(id) on delete cascade,      -- null = Azienda
  name text not null check (length(btrim(name)) between 1 and 80),
  created_by uuid not null references public.members(id),
  updated_by uuid not null references public.members(id),
  version bigint not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index if not exists file_folders_unique_name on public.file_folders (coalesce(project_id, '00000000-0000-0000-0000-000000000000'::uuid), lower(btrim(name)));

create table if not exists public.files (
  id uuid primary key default gen_random_uuid(),
  project_id uuid references public.projects(id) on delete set null,     -- null = Azienda (anche se il progetto viene eliminato)
  folder_id uuid references public.file_folders(id) on delete set null,
  kind text not null check (kind in ('upload','link')),
  name text not null check (length(btrim(name)) between 1 and 200),
  storage_path text check (storage_path is null or length(storage_path) <= 400),
  url text check (url is null or (url ~ '^https?://' and length(url) <= 2000)),
  size bigint not null default 0 check (size >= 0),
  mime text not null default '' check (length(mime) <= 200),
  deleted_at timestamptz,
  deleted_by uuid references public.members(id) on delete set null,
  created_by uuid not null references public.members(id),
  updated_by uuid not null references public.members(id),
  version bigint not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((kind = 'upload' and storage_path is not null) or (kind = 'link' and url is not null))
);
create index if not exists files_project_idx on public.files(project_id);
create index if not exists files_folder_idx on public.files(folder_id);

do $$
declare t text;
begin
  foreach t in array array['file_folders','files'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('drop policy if exists workspace_access on public.%I', t);
    execute format('create policy workspace_access on public.%I for all to authenticated using ((select public.is_member())) with check ((select public.is_member()))', t);
    execute format('drop trigger if exists stamp_record on public.%I', t);
    execute format('create trigger stamp_record before insert or update on public.%I for each row execute function public.stamp_record()', t);
    execute format('alter table public.%I replica identity full', t);
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end;
$$;

-- Spazio file privato: massimo 50 MB per file (limite del piano gratuito). Solo i membri leggono e scrivono.
insert into storage.buckets (id, name, public, file_size_limit)
values ('archive', 'archive', false, 52428800)
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

drop policy if exists archive_select on storage.objects;
drop policy if exists archive_insert on storage.objects;
drop policy if exists archive_update on storage.objects;
drop policy if exists archive_delete on storage.objects;
create policy archive_select on storage.objects for select to authenticated using (bucket_id = 'archive' and (select public.is_member()));
create policy archive_insert on storage.objects for insert to authenticated with check (bucket_id = 'archive' and (select public.is_member()));
create policy archive_update on storage.objects for update to authenticated using (bucket_id = 'archive' and (select public.is_member())) with check (bucket_id = 'archive' and (select public.is_member()));
create policy archive_delete on storage.objects for delete to authenticated using (bucket_id = 'archive' and (select public.is_member()));

-- Cronologia: caricamenti, link, cestino e ripristini.
create or replace function public.log_activity() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := auth.uid();
  v text; t text; ctx text := '';
  par public.todos; who text;
begin
  -- Ignora le operazioni senza utente e quelle innescate da altri trigger.
  if actor is null or pg_trigger_depth() > 1 then return null; end if;

  if TG_TABLE_NAME = 'todos' then
    if TG_OP = 'DELETE' then
      -- Eliminata a cascata insieme al progetto o alla task principale: non serve una riga in più.
      if old.project_id is not null and not exists (select 1 from public.projects where id = old.project_id) then return null; end if;
      if old.parent_id is not null and not exists (select 1 from public.todos where id = old.parent_id) then return null; end if;
      t := old.title; v := case when old.parent_id is null then 'ha eliminato la task' else 'ha eliminato il passo' end;
      if old.parent_id is not null then select * into par from public.todos where id = old.parent_id; ctx := coalesce(par.title, ''); end if;
    else
      t := new.title;
      if new.parent_id is not null then select * into par from public.todos where id = new.parent_id; ctx := coalesce(par.title, ''); end if;
      if new.parent_id is null then select coalesce(name, '') into ctx from public.projects where id = new.project_id; ctx := coalesce(nullif(ctx, ''), 'Studio · generale'); end if;
      if TG_OP = 'INSERT' then
        -- I passi scritti insieme alla task non generano una riga ciascuno.
        if new.parent_id is not null and par.created_at > now() - interval '1 minute' then return null; end if;
        v := case when new.parent_id is null then 'ha creato la task' else 'ha aggiunto il passo' end;
      elsif old.done is distinct from new.done then
        v := case when new.done then 'ha completato' else 'ha riaperto' end;
      elsif old.owner_id is distinct from new.owner_id then
        select display_name into who from public.members where id = new.owner_id;
        v := 'ha assegnato a ' || coalesce(who, case when (select count(*) from public.members) > 2 then 'tutti' else 'entrambi' end);
      else return null; end if;
    end if;

  elsif TG_TABLE_NAME = 'tasks' then
    if TG_OP <> 'UPDATE' or old.done is not distinct from new.done then return null; end if;
    t := new.title; v := case when new.done then 'ha completato l’attività' else 'ha riaperto l’attività' end;
    select name into ctx from public.projects where id = new.project_id;

  elsif TG_TABLE_NAME = 'projects' then
    if TG_OP = 'INSERT' then t := new.name; v := 'ha creato il progetto';
    elsif TG_OP = 'DELETE' then t := old.name; v := 'ha eliminato il progetto';
    else return null; end if;

  elsif TG_TABLE_NAME = 'events' then
    if TG_OP = 'INSERT' then t := new.title; v := 'ha pianificato';
    elsif TG_OP = 'UPDATE' and old.start_at is distinct from new.start_at then t := new.title; v := 'ha spostato';
    elsif TG_OP = 'DELETE' then t := old.title; v := 'ha annullato';
    else return null; end if;
    if TG_OP <> 'DELETE' then select name into ctx from public.projects where id = new.project_id; end if;

  elsif TG_TABLE_NAME = 'ideas' then
    if TG_OP <> 'INSERT' then return null; end if;
    t := new.title; v := 'ha scritto l’idea';

  elsif TG_TABLE_NAME = 'transactions' then
    if TG_OP <> 'INSERT' then return null; end if;
    t := new.description; v := case when new.type = 'revenue' then 'ha registrato il ricavo' else 'ha registrato il costo' end;
    select name into ctx from public.projects where id = new.project_id;

  elsif TG_TABLE_NAME = 'resources' then
    if TG_OP <> 'INSERT' then return null; end if;
    t := new.title; v := 'ha aggiunto il link';
    select name into ctx from public.projects where id = new.project_id;

  elsif TG_TABLE_NAME = 'expenses' then
    if TG_OP = 'DELETE' then t := old.description; v := 'ha eliminato la spesa'; end if;
    if TG_OP = 'INSERT' then t := new.description; v := 'ha registrato la spesa';
    elsif TG_OP = 'UPDATE' and old.status is distinct from new.status then
      t := new.description;
      v := case new.status when 'paid' then 'ha segnato come pagata' when 'requested' then 'ha chiesto il rimborso di'
             when 'accepted' then 'ha accettato il rimborso di' else 'ha segnato come rimborsata' end;
    elsif TG_OP <> 'DELETE' then return null; end if;
    if TG_OP <> 'DELETE' then select name into ctx from public.projects where id = new.project_id; end if;

  elsif TG_TABLE_NAME = 'files' then
    if TG_OP = 'INSERT' then t := new.name; v := case when new.kind = 'link' then 'ha aggiunto all’archivio il link' else 'ha caricato' end;
    elsif TG_OP = 'UPDATE' and old.deleted_at is null and new.deleted_at is not null then t := new.name; v := 'ha spostato nel cestino';
    elsif TG_OP = 'UPDATE' and old.deleted_at is not null and new.deleted_at is null then t := new.name; v := 'ha ripristinato';
    else return null; end if;
    select name into ctx from public.projects where id = new.project_id;
    ctx := coalesce(ctx, 'Azienda');
    if new.folder_id is not null then ctx := ctx || ' · ' || coalesce((select f.name from public.file_folders f where f.id = new.folder_id), ''); end if;

  else return null; end if;

  insert into public.activity(actor_id, verb, title, context) values (actor, v, t, coalesce(ctx, ''));
  delete from public.activity where created_at < now() - interval '120 days';
  return null;
end;
$$;
revoke all on function public.log_activity() from public, anon, authenticated;
drop trigger if exists log_activity on public.files;
create trigger log_activity after insert or update or delete on public.files
  for each row execute function public.log_activity();
commit;
