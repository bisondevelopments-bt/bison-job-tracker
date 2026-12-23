-- Bison hub database: shared core tables + Job Tracker tables, with access by role.
-- Safe to run again: every statement checks before it creates or replaces.
--
-- Shared core (every app reads these):  people, jobs, vendors, buyers, documents, activity_log
-- Job Tracker only (jt_ prefix):         jt_job_details (checklist, permits, notes per job), jt_docs (templates, library, areas, inbox)
--
-- Access roles (people.role):
--   admin             everything; manages people
--   project_manager   jobs, tasks, schedules, files (and job costs once BuildTrack joins)
--   field_supervisor  jobs, tasks, schedules, files; never financial documents or costs
--   accounting        jobs read-only here; owns the books in BuildTrack
--   crew              no sign-in; sends receipts through a personal receipt link (BuildTrack)
--   sales_rep         Lot Pipeline only; my_role() treats them as having no hub role, so they see nothing in the Job Tracker or BuildTrack

create extension if not exists pgcrypto;

-------------------------------------------------------------------------------
-- People
-------------------------------------------------------------------------------
create table if not exists public.people (
  id            uuid primary key default gen_random_uuid(),
  auth_user_id  uuid unique references auth.users (id) on delete set null,
  name          text not null,
  email         text unique,
  phone         text,
  role          text not null default 'project_manager' check (role in ('admin','project_manager','field_supervisor','accounting','crew','sales_rep')),
  work_role     text,            -- Job Tracker screens: Project manager / Field supervisor / Excavation field supervisor / Operations
  active        boolean not null default true,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  updated_by    uuid
);
create unique index if not exists people_name_active_idx on public.people (lower(name)) where active;

-- Who is signed in, and what may they do. security definer so the check itself isn't blocked by the rules it enforces.
create or replace function public.hub_me() returns public.people
language sql stable security definer set search_path = public as $$
  select p.* from public.people p where p.auth_user_id = auth.uid() and p.active and p.role <> 'sales_rep' limit 1
$$;
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  -- sales reps use only the Lot Pipeline, which checks their role itself (lg_allowed); for every other app they have no role
  select nullif(p.role, 'sales_rep') from public.people p where p.auth_user_id = auth.uid() and p.active limit 1
$$;
create or replace function public.hub_person_id() returns uuid
language sql stable security definer set search_path = public as $$
  select p.id from public.people p where p.auth_user_id = auth.uid() and p.active limit 1
$$;
create or replace function public.hub_is(roles text[]) returns boolean
language sql stable as $$ select coalesce(public.my_role() = any(roles), false) $$;
-- The shared checks every Bison app uses (agreed in the hub plan).
create or replace function public.is_admin() returns boolean language sql stable as $$ select coalesce(public.my_role() = 'admin', false) $$;
create or replace function public.can_see_costs() returns boolean language sql stable as $$ select coalesce(public.my_role() in ('admin','project_manager','accounting'), false) $$;
create or replace function public.can_edit_books() returns boolean language sql stable as $$ select coalesce(public.my_role() in ('admin','accounting'), false) $$;

-------------------------------------------------------------------------------
-- Jobs: one row and one ID per lot/home, from under contract through sale
-------------------------------------------------------------------------------
create table if not exists public.jobs (
  id              text primary key default replace(gen_random_uuid()::text, '-', ''),
  stage           text not null default 'active' check (stage in ('lead','under_contract','active','closed','archived')),
  name            text not null,
  subdivision     text,
  street          text,
  city            text,
  state           text,
  zip             text,
  county          text,
  in_city         boolean,
  home_type       text,          -- site / mfg
  build_days      integer,
  pm_id           uuid references public.people (id) on delete set null,
  supervisor_id   uuid references public.people (id) on delete set null,
  contract_date   date,
  closing_date    date,
  expected_start  date,
  created_at      timestamptz not null default now(),
  created_by      uuid,
  updated_at      timestamptz not null default now(),
  updated_by      uuid
);
create index if not exists jobs_stage_idx on public.jobs (stage);

create table if not exists public.jt_job_details (
  job_id      text primary key references public.jobs (id) on delete cascade,
  data        jsonb not null default '{}'::jsonb,
  updated_at  timestamptz not null default now(),
  updated_by  uuid
);

-------------------------------------------------------------------------------
-- Vendors & subs (also inspectors, utilities, suppliers)
-------------------------------------------------------------------------------
create table if not exists public.vendors (
  id          text primary key default replace(gen_random_uuid()::text, '-', ''),
  company     text,
  contact     text,
  email       text,
  phone       text,
  area        text,
  types       text[] not null default '{}',
  role        text,
  notes       text,
  extra       jsonb not null default '{}'::jsonb,   -- contact people, sort order and other app details
  created_at  timestamptz not null default now(),
  created_by  uuid,
  updated_at  timestamptz not null default now(),
  updated_by  uuid
);

-------------------------------------------------------------------------------
-- Buyers (filled in later by Lead Gen / sales)
-------------------------------------------------------------------------------
create table if not exists public.buyers (
  id          uuid primary key default gen_random_uuid(),
  job_id      text references public.jobs (id) on delete set null,
  name        text not null,
  email       text,
  phone       text,
  notes       text,
  created_at  timestamptz not null default now(),
  created_by  uuid,
  updated_at  timestamptz not null default now(),
  updated_by  uuid
);

-------------------------------------------------------------------------------
-- Documents: one row per file; the file itself is in storage bucket "documents" under asset_id
-------------------------------------------------------------------------------
create table if not exists public.documents (
  id           text primary key,                                  -- <job id>/<doc key> for job files
  job_id       text references public.jobs (id) on delete cascade,
  doc_key      text,                                               -- the app's own key for the file within its job
  asset_id     text not null,
  name         text not null,
  category     text,
  mime_type    text,
  size_bytes   bigint,
  sensitivity  text not null default 'general' check (sensitivity in ('general','financial')),
  added        date,
  sort_order   double precision,
  source       jsonb not null default '{}'::jsonb,   -- email it came from, AI summary, packet it was applied from
  app          text not null default 'job-tracker',
  created_at   timestamptz not null default now(),
  created_by   uuid,
  updated_at   timestamptz not null default now(),
  updated_by   uuid
);
alter table public.documents add column if not exists doc_key text;
create index if not exists documents_job_idx on public.documents (job_id);
create index if not exists documents_asset_idx on public.documents (asset_id);

-------------------------------------------------------------------------------
-- Job Tracker's other records (templates, packet library, areas, inbox, settings)
-------------------------------------------------------------------------------
create table if not exists public.jt_docs (
  coll text not null, id text not null, data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(), updated_by uuid, primary key (coll, id)
);
-- Records that now live in the shared tables. (Only test copies were ever stored here.)
delete from public.jt_docs where coll in ('jobs','pipeline','contacts') or (coll = 'config' and id = 'team');

-------------------------------------------------------------------------------
-- Stamps: when and by whom each row last changed
-------------------------------------------------------------------------------
create or replace function public.hub_stamp() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end $$;
create or replace function public.hub_stamp_created() returns trigger
language plpgsql as $$
begin
  new.created_by := coalesce(new.created_by, auth.uid());
  return new;
end $$;

-------------------------------------------------------------------------------
-- Activity log: who changed what, on every shared and Job Tracker table
-------------------------------------------------------------------------------
create table if not exists public.activity_log (
  id          bigint generated always as identity primary key,
  at          timestamptz not null default now(),
  actor       uuid,           -- auth user
  actor_name  text,
  app         text not null default 'job-tracker',
  tbl         text not null,
  row_id      text,
  action      text not null,  -- insert / update / delete
  changed     text[]          -- which fields changed (two levels deep inside data/extra)
);
create index if not exists activity_row_idx on public.activity_log (tbl, row_id, at desc);
-- Dec 18: one log for all three apps. app says which app the change belongs to (job-tracker / buildtrack / lot-pipeline);
-- detail holds what a named action was about (e.g. a Lot Pipeline mark, or a lot going under contract).
alter table public.activity_log add column if not exists detail jsonb;
create index if not exists activity_app_idx on public.activity_log (app, at desc);

create or replace function public.hub_changed_keys(a jsonb, b jsonb) returns text[]
language sql immutable as $$
  with k as (
    select key from jsonb_object_keys(case when jsonb_typeof(a) = 'object' then a else '{}'::jsonb end) key
    union select key from jsonb_object_keys(case when jsonb_typeof(b) = 'object' then b else '{}'::jsonb end) key
  )
  select coalesce(array_agg(r order by r), '{}') from (
    select case
      when jsonb_typeof(a->key) = 'object' and jsonb_typeof(b->key) = 'object' then key || '.' || sub
      else key end as r
    from k
    left join lateral (
      select s as sub from (
        select s from jsonb_object_keys(case when jsonb_typeof(a->key) = 'object' then a->key else '{}'::jsonb end) s
        union select s from jsonb_object_keys(case when jsonb_typeof(b->key) = 'object' then b->key else '{}'::jsonb end) s
      ) x where jsonb_typeof(a->key) = 'object' and jsonb_typeof(b->key) = 'object'
        and (a->key->s) is distinct from (b->key->s)
    ) subs on true
    where (a->key) is distinct from (b->key)
      and not coalesce(jsonb_typeof(a->key) = 'object' and jsonb_typeof(b->key) = 'object' and subs.sub is null, false)  -- coalesce: a field that's new (or removed) counts as changed
      and key not in ('updated_at','updated_by')
  ) t
$$;

-- Which app a table belongs to, by its name: bt_ BuildTrack, lg_ the Lot Pipeline, everything else the Job Tracker
-- (the shared tables are edited there).
create or replace function public.hub_app_of(t text) returns text language sql immutable as $$
  select case when t like 'bt\_%' then 'buildtrack' when t like 'lg\_%' then 'lot-pipeline' else 'job-tracker' end
$$;
update public.activity_log set app = 'buildtrack' where tbl like 'bt\_%' and app <> 'buildtrack';

create or replace function public.hub_log() returns trigger
language plpgsql security definer set search_path = public as $$
declare o jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
        n jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
        r jsonb := coalesce(n, o); rid text; ch text[];
begin
  rid := case tg_table_name when 'jt_docs' then (r->>'coll') || '/' || (r->>'id')
                            when 'jt_job_details' then r->>'job_id'
                            else r->>'id' end;
  if tg_op = 'UPDATE' then
    ch := public.hub_changed_keys(o - 'data' - 'extra', n - 'data' - 'extra')
       || public.hub_changed_keys(o->'data', n->'data')
       || public.hub_changed_keys(o->'extra', n->'extra');
    if ch = '{}' then return null; end if;
  end if;
  insert into public.activity_log (actor, actor_name, app, tbl, row_id, action, changed)
    values (auth.uid(), (select name from public.people where auth_user_id = auth.uid() limit 1),
            public.hub_app_of(tg_table_name), tg_table_name, rid, lower(tg_op), ch);
  return null;
end $$;

-- Named actions an app wants on the record (not a plain row change), e.g. "marked a lot ★" in the Lot Pipeline.
-- Apps call it from their own security-definer functions; the person is whoever is signed in.
create or replace function public.hub_log_action(p_tbl text, p_row_id text, p_action text, p_detail jsonb default null)
returns void language sql security definer set search_path = public as $$
  insert into public.activity_log (actor, actor_name, app, tbl, row_id, action, detail)
  values (auth.uid(), (select name from public.people where auth_user_id = auth.uid() limit 1),
          public.hub_app_of(p_tbl), p_tbl, p_row_id, p_action, p_detail)
$$;
revoke all on function public.hub_log_action(text, text, text, jsonb) from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['people','jobs','jt_job_details','vendors','buyers','documents','jt_docs'] loop
    execute format('drop trigger if exists %I_stamp on public.%I', t, t);
    execute format('create trigger %I_stamp before insert or update on public.%I for each row execute function public.hub_stamp()', t, t);
    execute format('drop trigger if exists %I_created on public.%I', t, t);
    if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = t and column_name = 'created_by') then
      execute format('create trigger %I_created before insert on public.%I for each row execute function public.hub_stamp_created()', t, t);
    end if;
    execute format('drop trigger if exists %I_log on public.%I', t, t);
    execute format('create trigger %I_log after insert or update or delete on public.%I for each row execute function public.hub_log()', t, t);
  end loop;
end $$;

-------------------------------------------------------------------------------
-- Merge helpers (two people editing different parts of one job never overwrite each other)
-------------------------------------------------------------------------------
create or replace function public.jt_deep_merge(a jsonb, b jsonb) returns jsonb
language plpgsql immutable as $$
declare k text; v jsonb; r jsonb;
begin
  if a is null or jsonb_typeof(a) <> 'object' or b is null or jsonb_typeof(b) <> 'object' then return b; end if;
  r := a;
  for k, v in select * from jsonb_each(b) loop
    if jsonb_typeof(v) = 'object' and jsonb_typeof(r -> k) = 'object' then
      r := jsonb_set(r, array[k], public.jt_deep_merge(r -> k, v));
    else
      r := jsonb_set(r, array[k], v, true);
    end if;
  end loop;
  return r;
end $$;

-- Rules still apply to these (security invoker): a role that can't edit gets an error.
create or replace function public.jt_patch(p_coll text, p_id text, p_patch jsonb) returns jsonb
language plpgsql security invoker as $$
declare out jsonb;
begin
  insert into public.jt_docs as d (coll, id, data) values (p_coll, p_id, public.jt_deep_merge('{}'::jsonb, p_patch))
  on conflict (coll, id) do update set data = public.jt_deep_merge(d.data, excluded.data)
  returning data into out;
  return out;
end $$;

create or replace function public.jt_patch_details(p_job text, p_patch jsonb) returns jsonb
language plpgsql security invoker as $$
declare out jsonb;
begin
  insert into public.jt_job_details as d (job_id, data) values (p_job, public.jt_deep_merge('{}'::jsonb, p_patch))
  on conflict (job_id) do update set data = public.jt_deep_merge(d.data, excluded.data)
  returning data into out;
  return out;
end $$;

create or replace function public.vendor_patch_extra(p_id text, p_patch jsonb) returns jsonb
language plpgsql security invoker as $$
declare out jsonb;
begin
  update public.vendors set extra = public.jt_deep_merge(extra, p_patch) where id = p_id returning extra into out;
  return out;
end $$;

-------------------------------------------------------------------------------
-- Access rules
-------------------------------------------------------------------------------
do $$
declare t text; p record;
begin
  foreach t in array array['people','jobs','jt_job_details','vendors','buyers','documents','jt_docs','activity_log'] loop
    execute format('alter table public.%I enable row level security', t);
    for p in select policyname from pg_policies where schemaname = 'public' and tablename = t loop
      execute format('drop policy %I on public.%I', p.policyname, t);
    end loop;
  end loop;
end $$;

-- people: everyone on staff sees the team list; only admins add, change or remove people
create policy people_read  on public.people for select to authenticated using (public.my_role() is not null);
create policy people_write on public.people for all    to authenticated using (public.is_admin()) with check (public.is_admin());

-- jobs and the Job Tracker's per-job details: staff read; admins, PMs and field supervisors edit; only admins and PMs delete
create policy jobs_read   on public.jobs for select to authenticated using (public.my_role() is not null);
create policy jobs_insert on public.jobs for insert to authenticated with check (public.hub_is('{admin,project_manager,field_supervisor}'));
create policy jobs_update on public.jobs for update to authenticated using (public.hub_is('{admin,project_manager,field_supervisor}')) with check (public.hub_is('{admin,project_manager,field_supervisor}'));
create policy jobs_delete on public.jobs for delete to authenticated using (public.hub_is('{admin,project_manager}'));

create policy jtd_read  on public.jt_job_details for select to authenticated using (public.my_role() is not null);
create policy jtd_write on public.jt_job_details for all    to authenticated using (public.hub_is('{admin,project_manager,field_supervisor}')) with check (public.hub_is('{admin,project_manager,field_supervisor}'));

-- vendors: staff read; all staff edit (accounting keeps vendor details for bills)
create policy vendors_read  on public.vendors for select to authenticated using (public.my_role() is not null);
create policy vendors_write on public.vendors for all    to authenticated using (public.hub_is('{admin,project_manager,field_supervisor,accounting}')) with check (public.hub_is('{admin,project_manager,field_supervisor,accounting}'));

-- buyers: staff read; admins, PMs and accounting edit
create policy buyers_read  on public.buyers for select to authenticated using (public.my_role() is not null);
create policy buyers_write on public.buyers for all    to authenticated using (public.can_see_costs()) with check (public.can_see_costs());

-- documents: field supervisors never see financial ones; only admins, PMs and accounting add or change financial ones
create policy docs_read on public.documents for select to authenticated
  using (public.my_role() is not null and (sensitivity = 'general' or public.can_see_costs()));
-- adding and changing documents as before; REMOVING one is Operations only (admin, which includes Master), so nothing gets removed by accident (Dec 18)
create policy docs_insert on public.documents for insert to authenticated
  with check (case when sensitivity = 'financial' then public.can_see_costs() else public.hub_is('{admin,project_manager,field_supervisor}') end);
create policy docs_update on public.documents for update to authenticated
  using      (case when sensitivity = 'financial' then public.can_see_costs() else public.hub_is('{admin,project_manager,field_supervisor}') end)
  with check (case when sensitivity = 'financial' then public.can_see_costs() else public.hub_is('{admin,project_manager,field_supervisor}') end);
create policy docs_delete on public.documents for delete to authenticated using (public.is_admin());

-- Job Tracker records: staff read; admins, PMs and field supervisors edit
create policy jtdocs_read  on public.jt_docs for select to authenticated using (public.my_role() is not null);
create policy jtdocs_write on public.jt_docs for all    to authenticated using (public.hub_is('{admin,project_manager,field_supervisor}')) with check (public.hub_is('{admin,project_manager,field_supervisor}'));

-- activity log: admins read; written only by the database itself
create policy activity_read on public.activity_log for select to authenticated using (public.is_admin());

-- The old shared-login check is no longer used.
drop function if exists public.jt_allowed() cascade;

-------------------------------------------------------------------------------
-- Notifications: notices for people, posted by people or by Claude skills.
-- A notice goes to specific people and/or roles ('everyone', 'admin' = operations, 'project_manager',
-- 'field_supervisor', 'accounting'). Cost notices are never visible to field supervisors (only to
-- roles that can see costs), even if someone addresses one to them. Each person clears ("Got it")
-- a notice for themselves only (notification_reads).
-------------------------------------------------------------------------------
create table if not exists public.notifications (
  id             uuid primary key default gen_random_uuid(),
  title          text not null check (length(title) between 1 and 200),
  detail         text,
  job_id         text references public.jobs (id) on delete set null,
  attachment     jsonb,                                  -- {document_id, asset_id, name, type}
  to_people      uuid[] not null default '{}',
  to_roles       text[] not null default '{}' check (to_roles <@ array['everyone','admin','project_manager','field_supervisor','accounting']::text[]),
  urgent         boolean not null default false,
  cost           boolean not null default false,
  source         text,                                   -- the skill that posted it, e.g. 'Under-contract handoff'
  posted_by      uuid references public.people (id) on delete set null default public.hub_person_id(),
  posted_by_name text,
  created_at     timestamptz not null default now(),
  check (cardinality(to_people) > 0 or cardinality(to_roles) > 0)
);
create index if not exists notifications_created_idx on public.notifications (created_at desc);
create table if not exists public.notification_reads (
  notification_id uuid not null references public.notifications (id) on delete cascade,
  person_id       uuid not null references public.people (id) on delete cascade default public.hub_person_id(),
  cleared_at      timestamptz not null default now(),
  primary key (notification_id, person_id)
);
alter table public.notifications enable row level security;
alter table public.notification_reads enable row level security;
grant select, insert, delete on public.notifications to authenticated;
grant select, insert, delete on public.notification_reads to authenticated;

-- is this notice addressed to me? (used by the rules below and by the app)
create or replace function public.notif_for_me(n public.notifications) returns boolean
language sql stable as $$
  select (not n.cost or public.can_see_costs())
     and ('everyone' = any(n.to_roles) or public.my_role() = any(n.to_roles) or public.hub_person_id() = any(n.to_people))
$$;

drop policy if exists notif_read on public.notifications;
create policy notif_read on public.notifications for select to authenticated
  using ((not cost or public.can_see_costs()) and (public.notif_for_me(notifications) or posted_by = public.hub_person_id() or public.is_admin()));
drop policy if exists notif_post on public.notifications;
create policy notif_post on public.notifications for insert to authenticated
  with check (public.my_role() is not null and posted_by = public.hub_person_id() and (not cost or public.can_see_costs()));
drop policy if exists notif_remove on public.notifications;
create policy notif_remove on public.notifications for delete to authenticated
  using (public.is_admin() or posted_by = public.hub_person_id());

drop policy if exists notif_reads_own on public.notification_reads;
create policy notif_reads_own on public.notification_reads for all to authenticated
  using (person_id = public.hub_person_id()) with check (person_id = public.hub_person_id());

-- the poster's name is filled in by the database, not trusted from the caller
create or replace function public.notif_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.posted_by := public.hub_person_id();
  new.posted_by_name := coalesce((select name from public.people where id = new.posted_by), new.posted_by_name);
  new.created_at := now();
  return new;
end $$;
drop trigger if exists notifications_stamp on public.notifications;
create trigger notifications_stamp before insert on public.notifications for each row execute function public.notif_stamp();

-- Automatic notice: a new lot under contract tells the field supervisors (address, closing, home type,
-- expected start, PM). Fires when a pipeline deal is added (in the app, by a skill or an import) or a lead
-- moves to under contract; at most one per deal. Plans added to the deal later are attached to it.
create or replace function public.notif_new_deal(p_job text) returns void
language plpgsql security definer set search_path = public as $$
declare j public.jobs; d text; plans record; lines text[] := '{}';
begin
  select * into j from public.jobs where id = p_job;
  if j.id is null or j.stage <> 'under_contract' then return; end if;
  if exists (select 1 from public.notifications where job_id = j.id and source = 'New deal') then return; end if;
  if j.street is not null and j.street <> j.name then lines := lines || ('Address: ' || j.street || coalesce(', ' || j.city, '')); end if;
  lines := lines || concat_ws(' · ',
    'Closing ' || coalesce(to_char(j.closing_date, 'Mon FMDD'), 'not set'),
    case j.home_type when 'mfg' then 'Doublewide' when 'site' then 'Site-built' else 'Home type not set' end);
  lines := lines || concat_ws(' · ',
    'Expected start ' || coalesce(to_char(j.expected_start, 'Mon FMDD'), 'not set'),
    'PM ' || (select name from public.people where id = j.pm_id),
    'Supervisor ' || (select name from public.people where id = j.supervisor_id));
  select id, asset_id, name, mime_type into plans from public.documents
    where job_id = j.id and category = 'Plans' and sensitivity = 'general' order by added nulls last limit 1;
  insert into public.notifications (title, detail, job_id, attachment, to_roles, source, posted_by_name)
  values ('New lot under contract: ' || j.name, array_to_string(lines, E'\n'), j.id,
    case when plans.id is null then null else jsonb_build_object('document_id', plans.id, 'asset_id', plans.asset_id, 'name', plans.name, 'type', plans.mime_type) end,
    array['field_supervisor'], 'New deal', 'Job Tracker');
end $$;
create or replace function public.notif_deal_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.stage = 'under_contract' and (tg_op = 'INSERT' or old.stage is distinct from new.stage) then perform public.notif_new_deal(new.id); end if;
  return new;
end $$;
drop trigger if exists jobs_new_deal_notice on public.jobs;
create trigger jobs_new_deal_notice after insert or update of stage on public.jobs for each row execute function public.notif_deal_trg();
create or replace function public.notif_plans_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.category = 'Plans' and new.sensitivity = 'general' then
    update public.notifications set attachment = jsonb_build_object('document_id', new.id, 'asset_id', new.asset_id, 'name', new.name, 'type', new.mime_type)
     where job_id = new.job_id and source = 'New deal' and attachment is null;
  end if;
  return new;
end $$;
drop trigger if exists documents_plans_notice on public.documents;
create trigger documents_plans_notice after insert on public.documents for each row execute function public.notif_plans_trg();

-- keep it tidy: notices go away after 120 days
delete from public.notifications where created_at < now() - interval '120 days';

-------------------------------------------------------------------------------
-- Live updates
-------------------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['people','jobs','jt_job_details','vendors','documents','jt_docs','notifications','notification_reads'] loop
    execute format('alter table public.%I replica identity full', t);
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-------------------------------------------------------------------------------
-- File storage: bucket "documents" (shared). Financial files are hidden from field supervisors.
-------------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit) values ('documents', 'documents', false, 26214400)
  on conflict (id) do nothing;

do $$
declare p record;
begin
  for p in select policyname from pg_policies where schemaname = 'storage' and tablename = 'objects' and (policyname like 'jt_files_%' or policyname like 'hub_files_%') loop
    execute format('drop policy %I on storage.objects', p.policyname);
  end loop;
end $$;
-- Looks past the reader's own rules on purpose: a field supervisor can't see financial rows,
-- so without this they'd look like "not financial" and the file would open.
create or replace function public.hub_asset_financial(p_asset text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.documents d where d.asset_id = p_asset and d.sensitivity = 'financial')
$$;
create policy hub_files_read on storage.objects for select to authenticated using (
  bucket_id = 'documents' and public.my_role() is not null
  and (public.can_see_costs() or not public.hub_asset_financial(storage.objects.name)));
create policy hub_files_insert on storage.objects for insert to authenticated with check (bucket_id = 'documents' and public.hub_is('{admin,project_manager,field_supervisor,accounting}'));
create policy hub_files_update on storage.objects for update to authenticated using (bucket_id = 'documents' and public.hub_is('{admin,project_manager,field_supervisor,accounting}'));
create policy hub_files_delete on storage.objects for delete to authenticated using (bucket_id = 'documents' and public.hub_is('{admin,project_manager}'));

-------------------------------------------------------------------------------
-- First admin: the existing shared office login becomes an admin until real admins are set up.
-------------------------------------------------------------------------------
create or replace function public.hub_bootstrap(p_email text) returns text
language plpgsql security definer set search_path = public as $$
declare u uuid;
begin
  if exists (select 1 from public.people where role = 'admin' and active and auth_user_id is not null) then return 'admins exist'; end if;
  select id into u from auth.users where lower(email) = lower(p_email);
  if u is null then return 'no such login'; end if;
  insert into public.people (auth_user_id, name, email, role, work_role)
    values (u, 'Bison Office (shared)', lower(p_email), 'admin', 'Operations')
    on conflict (email) do update set auth_user_id = excluded.auth_user_id, role = 'admin', active = true;
  return 'bootstrap admin set';
end $$;
revoke execute on function public.hub_bootstrap(text) from public, anon, authenticated;

-------------------------------------------------------------------------------
-- Connector links (Claude / Grok). One private link per person; only a scrambled copy (SHA-256) is stored.
-- Nobody reads this table directly: the connector server checks links with full access, then works as that person.
create table if not exists public.connector_keys (
  id           uuid primary key default gen_random_uuid(),
  person_id    uuid not null references public.people (id) on delete cascade,
  token_hash   text not null unique,
  created_at   timestamptz not null default now(),
  last_used_at timestamptz,
  revoked_at   timestamptz
);
create index if not exists connector_keys_person_idx on public.connector_keys (person_id) where revoked_at is null;
alter table public.connector_keys enable row level security;
revoke all on public.connector_keys from anon, authenticated;

-- Connector request log for troubleshooting (no links, no content). Kept 14 days.
create table if not exists public.connector_requests (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  method text, path text, status int, rpc text, ua text, accept text, auth_header boolean
);
alter table public.connector_requests enable row level security;
revoke all on public.connector_requests from anon, authenticated;
delete from public.connector_requests where at < now() - interval '14 days';

-- Upgrade from the first version, which called project managers 'pm'.
alter table public.people drop constraint if exists people_role_check;
update public.people set role = 'project_manager' where role = 'pm';
alter table public.people alter column role set default 'project_manager';
alter table public.people add constraint people_role_check check (role in ('admin','project_manager','field_supervisor','accounting','crew','sales_rep'));

-- Renamed to my_role(); nothing uses the old name any more.
drop function if exists public.hub_role();

-- One time (Dec 2026): Gas Rough in now shows only on homes with "Gas" picked under Extras.
-- Homes that already started gas work get Gas added so nothing disappears. Runs once per home.
update public.jt_job_details d set data = jsonb_set(
    jsonb_set(d.data, '{opts,extras}', coalesce(d.data#>'{opts,extras}','[]'::jsonb) || '["gas"]'::jsonb, true),
    '{gasBackfill}', 'true'::jsonb, true)
where d.data ? 'opts' and jsonb_typeof(d.data#>'{opts,extras}') = 'array'
  and not (d.data#>'{opts,extras}') ? 'gas' and not coalesce((d.data->>'gasBackfill')::boolean,false)
  and ( (d.data#>'{state,p3-gas-rough-in}' is not null and d.data#>'{state,p3-gas-rough-in}' <> '{}'::jsonb
         and not coalesce((d.data#>>'{state,p3-gas-rough-in,na}')::boolean,false))
     or coalesce((d.data#>>'{state,p3-gas-rough-in--gas-rough-in-photos,done}'),'') <> '' );

-- Master access (Dec 2026). A master has admin access everywhere (every page in every app, switch to anyone's view,
-- nothing read-only) and is protected: only a person allowed to grant master (James Monroe) can give or take it away,
-- change a master's access, or turn a master's sign-in off. A master is always an admin.
alter table public.people add column if not exists master boolean not null default false;
alter table public.people add column if not exists can_grant_master boolean not null default false;
do $$ begin
  if not exists (select 1 from public.people where can_grant_master) then
    update public.people set can_grant_master = true where lower(name) = 'james monroe' and active;
  end if;
end $$;
create or replace function public.is_master() returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select master from public.people where auth_user_id = auth.uid() and active limit 1), false) $$;
create or replace function public.can_grant_master() returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select can_grant_master from public.people where auth_user_id = auth.uid() and active limit 1), false) $$;
create or replace function public.people_master_guard() returns trigger language plpgsql as $$
begin
  if new.master then new.role := 'admin'; end if;
  -- signed-in people writing directly (not the People & sign-ins server, which checks the same rules itself)
  if current_user = 'authenticated' and not public.can_grant_master() then
    if tg_op = 'INSERT' and (new.master or new.can_grant_master) then raise exception 'Only James can give master access.'; end if;
    if tg_op = 'UPDATE' then
      if new.master is distinct from old.master or new.can_grant_master is distinct from old.can_grant_master then raise exception 'Only James can give or remove master access.'; end if;
      if old.master and (new.role is distinct from old.role or new.active is distinct from old.active or new.email is distinct from old.email) then raise exception 'Only James can change a master account.'; end if;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists people_master_guard on public.people;
create trigger people_master_guard before insert or update on public.people for each row execute function public.people_master_guard();

-- Permanent master (Dec 2026): Allen Dixon owns the company, so his master access can't be removed, lowered or turned
-- off from any app or by anyone signed in (James included). Only a direct database change by the owner of the
-- database (the deploy) could undo it.
alter table public.people add column if not exists master_permanent boolean not null default false;
update public.people set master = true, master_permanent = true, role = 'admin', work_role = coalesce(work_role, 'Operations')
 where lower(name) = 'allen dixon' and active and not master_permanent;
create or replace function public.people_master_permanent() returns trigger language plpgsql as $$
begin
  if old.master_permanent and current_user in ('authenticated', 'anon', 'service_role') then
    if not new.master or not new.master_permanent or new.role <> 'admin' or not new.active then
      raise exception 'Allen''s master access is permanent and can''t be removed, lowered or turned off.';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists people_master_permanent on public.people;
create trigger people_master_permanent before update on public.people for each row execute function public.people_master_permanent();


-- Crew (Dec 2026): field crew who send in receipts and get POs through their personal no-login link.
-- They are not field supervisors: they never sign in, and they don't appear where the apps list field supervisors.
-- People who were added for receipt links (field supervisor access, no sign-in, no work role) become crew.
alter table public.people add column if not exists goes_by text;   -- nickname; the receipt page says "Hey <goes_by>" (first name when empty)
update public.people set role = 'crew'
 where role = 'field_supervisor' and auth_user_id is null and coalesce(work_role, '') = '' and not coalesce(master, false);

-- Dec 18: the Lot Pipeline used to save doublewides as 'manufactured'; the apps use 'mfg'.
update public.jobs set home_type = 'mfg' where home_type = 'manufactured';

-- Dec 23: Permits & Utilities box on each home (permits, electric, water tap, sewer tap, gas, others): what's paid, and how much is still owed.
-- Amounts are costs: only Operations, PMs and accounting can read this table. Everyone else gets paid / not paid through jt_job_utils.
create table if not exists public.jt_utility_fees (
  job_id      text not null references public.jobs (id) on delete cascade,
  kind        text not null,                              -- electric, water, sewer, gas, p-<permit id>, or o-<id> for one added by hand
  label       text,
  status      text not null default 'due' check (status in ('due','paid')),
  amount      numeric(12,2) check (amount >= 0),          -- null = not known yet
  paid_on     date,
  vendor      text,
  updated_at  timestamptz not null default now(),
  updated_by  uuid,
  primary key (job_id, kind)
);
-- what the total is made of: [{"for": "Temp pole", "amount": 150}, ...]; amount is always their sum
alter table public.jt_utility_fees add column if not exists lines jsonb not null default '[]'::jsonb;
alter table public.jt_utility_fees enable row level security;
drop policy if exists jt_uf_costs on public.jt_utility_fees;
create policy jt_uf_costs on public.jt_utility_fees for all to authenticated using (public.can_see_costs()) with check (public.can_see_costs());
revoke all on public.jt_utility_fees from anon;
grant select, insert, update, delete on public.jt_utility_fees to authenticated;
create or replace function public.jt_uf_stamp() returns trigger language plpgsql as $$
begin
  new.updated_at := now(); new.updated_by := public.hub_person_id();
  if jsonb_typeof(new.lines) <> 'array' then raise exception 'lines must be a list'; end if;
  if jsonb_array_length(new.lines) > 0 then select sum((x->>'amount')::numeric) into new.amount from jsonb_array_elements(new.lines) x; end if;
  return new;
end $$;
drop trigger if exists jt_uf_stamp on public.jt_utility_fees;
create trigger jt_uf_stamp before insert or update on public.jt_utility_fees for each row execute function public.jt_uf_stamp();

-- One home's utilities: rows set by hand, plus the best match per utility from BuildTrack (approved bills) and QuickBooks (payments and bills).
-- A bill still on the open-bills list is owed; a check, card charge or cleared bill is paid. Monthly power and water bills are left out:
-- a match needs the utility's cost code, words like "tap" or "hook up" and $150 or more, or to be $300 or more.
create or replace function public.jt_job_utils(p_job text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_cost boolean := public.can_see_costs(); v_hand jsonb; v_found jsonb := '[]'::jsonb;
begin
  if public.my_role() is null then return null; end if;
  select coalesce(jsonb_agg(jsonb_build_object('kind', kind, 'label', label, 'status', status, 'on', paid_on, 'vendor', vendor, 'amount', case when v_cost then amount end, 'lines', case when v_cost then lines end,
         'set_on', (updated_at at time zone 'America/Chicago')::date) order by kind), '[]'::jsonb) into v_hand from public.jt_utility_fees where job_id = p_job;
  if to_regclass('public.bt_qb_txn') is not null and to_regclass('public.bt_invoices') is not null and to_regclass('public.bt_ap_bills') is not null and to_regclass('public.bt_bill_costs') is not null then
    with raw as (
      select 'bill' src, i.vendor who, i.invoice_date d, i.amount, i.invoice_number num, i.cost_code_id code, coalesce(i.notes, '') memo,
             i.payment_status = 'paid' paid, i.qb_id is not null posted, i.cost_code_id <> 'cc-1001' util, i.cost_code_id = 'cc-1001' perm
        from public.bt_invoices i where i.job_id = p_job and i.status = 'approved' and i.cost_code_id in ('cc-2301','cc-2302','cc-2306','cc-2308','cc-2309','cc-1001')
      union all
      select 'quickbooks', t.name, t.txn_date, t.amount, t.doc_num, null, coalesce(t.memo, ''), t.txn_type <> 'Bill', true, t.account ilike '%utilit%', t.account ilike 'Job Permits%'
        from public.bt_qb_txn t where t.job_id = p_job and t.txn_type in ('Bill','Check','Expense','Credit Card Expense')
      union all
      select 'quickbooks', c.name, c.txn_date, c.amount, c.doc_num, c.cost_code_id, coalesce(c.memo, ''), c.txn_type <> 'Bill', true,
             coalesce(c.account, '') ilike '%utilit%' or c.cost_code_id in ('cc-2301','cc-2302','cc-2306','cc-2308','cc-2309'),
             coalesce(c.account, '') ilike '%Job Permits%' or c.cost_code_id = 'cc-1001' or coalesce(c.item, '') ilike '%permit%'
        from public.bt_bill_costs c where c.job_id = p_job and c.kind = 'cost' and not c.gone and c.txn_type <> 'Vendor credit'
    ), r as (
      select raw.*, lower(coalesce(who, '') || ' ' || memo) t,
             paid or (posted and not exists (select 1 from public.bt_ap_bills b where b.status = 'open' and b.open_balance > 0 and lower(btrim(b.vendor)) = lower(btrim(raw.who))
                      and (b.num = raw.num or (b.num is null and b.open_balance = raw.amount)))) is_paid
        from raw where (util or perm) and amount > 0 and coalesce(btrim(who), '') <> ''
    ), k as (
      select r.*, case
          -- permits: 'p-' + the permit's id in the app; p-mp = one payment for HVAC and plumbing together
          when perm and t ~ '911|apprais|warranty|inspection fee' then null
          when perm and t ~ 'septic' or perm and t ~ 'tdec' and amount >= 300 then 'p-sewer'
          when perm and t ~ 'mechanical|hvac' and t ~ 'plumbing' then 'p-mp'
          when perm and t ~ 'mechanical|hvac' then 'p-hvac'
          when perm and t ~ 'plumbing' then 'p-plumbing'
          when perm and t ~ 'elec_res_permit|elet_res_permit|electrical permit' then 'p-electrical'
          when perm and t ~ '\mgas\M' then 'p-gas'
          when perm and (t ~ 'building permit' or (t ~ 'county|city of' and amount >= 600)) then 'p-building'
          when perm then null
          when code in ('cc-2301','cc-2308') then 'electric' when code = 'cc-2302' then 'water' when code = 'cc-2306' then 'sewer' when code = 'cc-2309' then 'gas'
          when t ~ 'electric|\m(emc|tcemc|nes)\M|upper cumberland' then 'electric'
          when t ~ '\mgas\M|propane' then 'gas'
          when t ~ 'sewer' and t ~ 'water' then 'both'
          when t ~ 'sewer' then 'sewer'
          when t ~ 'water|utility d|jcud' then 'water'
          when t ~ 'city of' then 'both' end kind,
        (code is not null or t ~ '\m(tap|hook|pole|connection|service fee|meter)') sure
        from r
    ), best as (
      select distinct on (kind) k.*,
             -- the state bills electrical permits and inspections $35 at a time, so those add up
             case when kind = 'p-electrical' then sum(amount) filter (where is_paid) over (partition by kind) end summed, max(d) over (partition by kind) last_d
        from k where kind is not null and (perm or code is not null or amount >= case when sure then 150 else 300 end) order by kind, sure desc, is_paid desc, amount desc, d desc
    )
    select coalesce(jsonb_agg(jsonb_build_object('kind', kind, 'status', case when is_paid then 'paid' else 'due' end, 'on', case when is_paid then case when kind = 'p-electrical' then last_d else d end end, 'vendor', who,
           'amount', case when v_cost then coalesce(summed, amount) end, 'src', src)), '[]'::jsonb) into v_found from best;
  end if;
  return jsonb_build_object('can_edit', v_cost, 'hand', v_hand, 'found', v_found);
end $$;
revoke all on function public.jt_job_utils(text) from public, anon;
grant execute on function public.jt_job_utils(text) to authenticated;

-- Hub version: BuildTrack and the Lot Pipeline say which version their database script needs
-- ("-- needs-hub-version: N" at the top), and their deploys wait for it. Raise it (date + 2 digits) whenever
-- this file adds something an app's script relies on.
create or replace function public.hub_version() returns bigint language sql immutable as $$ select 2026121801::bigint $$;
