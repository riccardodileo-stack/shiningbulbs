-- ShiningBulbs Studio — nuovi membri (es. Andrea) e spese collegate ai costi di Revenues.
-- Da eseguire nel SQL Editor dopo 005_expenses.sql. Si può rieseguire.
begin;

-- 1) Membri: toglie la vecchia lista fissa (solo Riccardo e Stefano), se c'è ancora, e la sostituisce
--    con una regola che accetta qualsiasi nome (1-50 caratteri). Se la regola sui nomi è già stata cambiata, la lascia com'è.
do $$
declare c text;
begin
  for c in select conname from pg_constraint
           where conrelid = 'public.members'::regclass and contype = 'c'
             and pg_get_constraintdef(oid) like '%display_name%' and pg_get_constraintdef(oid) like '%Stefano%' loop
    execute format('alter table public.members drop constraint %I', c);
  end loop;
  if not exists (select 1 from pg_constraint where conrelid = 'public.members'::regclass and contype = 'c' and pg_get_constraintdef(oid) like '%display_name%') then
    alter table public.members add constraint members_display_name_check check (char_length(btrim(display_name)) between 1 and 50);
  end if;
end;
$$;

-- 2) Ogni spesa compare tra i costi di Revenues: una riga per ogni persona che l'ha anticipata,
--    con la sua quota (gli eventuali centesimi in più vanno ai primi, come nel gestionale).
alter table public.transactions add column if not exists expense_id uuid references public.expenses(id) on delete cascade;
create index if not exists transactions_expense_idx on public.transactions(expense_id);

create or replace function public.write_expense_costs(e public.expenses) returns void
language plpgsql security definer set search_path = '' as $$
declare n int; total bigint; base bigint; rest bigint; i int := 0; pid uuid; share bigint;
begin
  delete from public.transactions where expense_id = e.id;
  n := cardinality(e.payer_ids); if n is null or n = 0 then return; end if;
  total := round(e.amount * 100); base := total / n; rest := total - base * n;
  foreach pid in array e.payer_ids loop
    i := i + 1; share := base + case when i <= rest then 1 else 0 end;
    if share > 0 then
      insert into public.transactions(type, description, amount, date, project_id, member_id, category, expense_id, created_by, updated_by)
      values ('cost', e.description, share / 100.0, e.date, e.project_id, pid, e.category, e.id, coalesce(auth.uid(), e.created_by), coalesce(auth.uid(), e.created_by));
    end if;
  end loop;
end;
$$;
revoke all on function public.write_expense_costs(public.expenses) from public, anon, authenticated;

create or replace function public.sync_expense_costs() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform public.write_expense_costs(new);
  return null;
end;
$$;
revoke all on function public.sync_expense_costs() from public, anon, authenticated;
drop trigger if exists sync_costs on public.expenses;
create trigger sync_costs after insert or update of amount, date, description, project_id, category, payer_ids on public.expenses
  for each row execute function public.sync_expense_costs();

-- Spese già inserite prima di questa versione: crea ora i loro costi.
-- (Dal SQL Editor non c'è un utente collegato: il controllo dell'autore viene sospeso solo per questo passaggio.)
alter table public.transactions disable trigger stamp_record;
do $$
declare e public.expenses;
begin
  for e in select * from public.expenses x where not exists (select 1 from public.transactions t where t.expense_id = x.id) loop
    perform public.write_expense_costs(e);
  end loop;
end;
$$;
alter table public.transactions enable trigger stamp_record;

-- 3) Cronologia: "assegnata a tutti" quando i membri sono più di due.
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
commit;

-- PASSO SUCCESSIVO (dopo aver creato l'account di Andrea in Authentication → Users):
-- insert into public.members(id, display_name) values ('UUID_REALE_ACCOUNT_ANDREA', 'Andrea');
