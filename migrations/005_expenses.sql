-- ShiningBulbs Studio — sezione Spese: chi ha anticipato cosa e a che punto è il rimborso.
-- Da eseguire nel SQL Editor dopo 004_resources_activity.sql. Si può rieseguire.
begin;

create table if not exists public.expenses (
  id uuid primary key default gen_random_uuid(),
  description text not null check (length(btrim(description)) between 1 and 160),
  amount numeric(12,2) not null check (amount > 0),
  date date not null default current_date,
  project_id uuid references public.projects(id) on delete set null,
  category text not null default 'other' check (category in ('ai','developer','hosting','marketing','other')),
  -- Chi ha anticipato: uno o più membri; l'importo si divide in parti uguali.
  payer_ids uuid[] not null check (cardinality(payer_ids) between 1 and 20),
  status text not null default 'paid' check (status in ('paid','requested','accepted','reimbursed')),
  notes text not null default '' check (length(notes) <= 2000),
  created_by uuid not null references public.members(id),
  updated_by uuid not null references public.members(id),
  version bigint not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists expenses_date_idx on public.expenses(date);
create index if not exists expenses_project_idx on public.expenses(project_id);

-- Ogni persona indicata deve essere un membro dello studio, senza ripetizioni.
create or replace function public.check_expense_payers() returns trigger
language plpgsql set search_path = '' as $$
begin
  if exists (select 1 from unnest(new.payer_ids) p where p not in (select id from public.members)) then
    raise exception 'Chi ha anticipato deve essere un membro dello studio';
  end if;
  if cardinality(new.payer_ids) <> (select count(distinct p) from unnest(new.payer_ids) p) then
    raise exception 'Ogni persona può comparire una sola volta';
  end if;
  return new;
end;
$$;
revoke all on function public.check_expense_payers() from public, anon, authenticated;

alter table public.expenses enable row level security;
revoke all on public.expenses from anon, authenticated;
grant select, insert, update, delete on public.expenses to authenticated;
drop policy if exists workspace_access on public.expenses;
create policy workspace_access on public.expenses for all to authenticated
  using ((select public.is_member())) with check ((select public.is_member()));
drop trigger if exists stamp_record on public.expenses;
create trigger stamp_record before insert or update on public.expenses
  for each row execute function public.stamp_record();
drop trigger if exists check_payers on public.expenses;
create trigger check_payers before insert or update on public.expenses
  for each row execute function public.check_expense_payers();
alter table public.expenses replica identity full;

-- Cronologia: aggiunge le spese (nuove, cambi di stato, eliminate).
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
drop trigger if exists log_activity on public.expenses;
create trigger log_activity after insert or update or delete on public.expenses
  for each row execute function public.log_activity();

do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'expenses') then
    alter publication supabase_realtime add table public.expenses;
  end if;
end;
$$;
commit;
