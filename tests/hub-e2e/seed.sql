-- Test people (one per role) and one lot from the daily sync. Scratch database only.
grant all on all tables in schema public to authenticated; grant usage, select on all sequences in schema public to authenticated;
create table if not exists public._results (n serial, step text, ok boolean, info text);
grant all on public._results to authenticated; grant usage on sequence public._results_n_seq to authenticated;
create or replace function public._t(step text, ok boolean, info text default null) returns void language sql as $$ insert into public._results (step, ok, info) values (step, coalesce(ok,false), info) $$;
-- act as someone: their sign-in id
create or replace function public._as(uid text) returns void language sql as $$ select set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, false) $$;
insert into auth.users (id,email) values
 ('a0000000-0000-0000-0000-000000000001','allen@x.com'),('a0000000-0000-0000-0000-000000000002','lucas@x.com'),
 ('a0000000-0000-0000-0000-000000000003','jacob@x.com'),('a0000000-0000-0000-0000-000000000004','july@x.com'),
 ('a0000000-0000-0000-0000-000000000005','rep@x.com');
insert into public.people (auth_user_id,name,email,role,work_role) values
 ('a0000000-0000-0000-0000-000000000001','Allen Dixon','allen@x.com','admin','Operations'),
 ('a0000000-0000-0000-0000-000000000002','Lucas Manning','lucas@x.com','project_manager','Project manager'),
 ('a0000000-0000-0000-0000-000000000003','Jacob Guffey','jacob@x.com','field_supervisor','Field supervisor'),
 ('a0000000-0000-0000-0000-000000000004','July Vongprachanh','july@x.com','accounting',null),
 ('a0000000-0000-0000-0000-000000000005','Test Rep','rep@x.com','sales_rep',null);
insert into public.people (name, phone, role) values ('Danial Malik','6155550100','crew');
-- the daily sync brings in a lot (service role, as the real sync does)
insert into public.lg_leads (id, address, county, price, acres, status) values ('zz-test-1-test-rd','1 Test Rd, Lafayette, TN 37083','Macon',30000,1.2,'active');
