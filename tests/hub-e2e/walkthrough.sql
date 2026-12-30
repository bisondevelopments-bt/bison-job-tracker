-- Lot to invoice, across all three apps, signed in as each kind of person. Every step records PASS or FAIL in _results.
\set ON_ERROR_STOP 0
set role authenticated;
-- 1. Sales rep: in the Lot Pipeline, nothing in the Job Tracker or BuildTrack
select _as('a0000000-0000-0000-0000-000000000005');
select _t('1a sales rep allowed in Lot Pipeline', (lg_whoami()->>'allowed')::boolean and lg_whoami()->>'role'='sales_rep');
select _t('1b sales rep has no Job Tracker/BuildTrack sign-in', hub_me() is null or (hub_me()).id is null);
select _t('1c sales rep sees no homes or team', (select count(*) from jobs)=0 and (select count(*) from people)=0);
-- 2. Field supervisor can't get into the Lot Pipeline
select _as('a0000000-0000-0000-0000-000000000003');
select _t('2 field supervisor kept out of Lot Pipeline', not (lg_whoami()->>'allowed')::boolean);
-- 3. Allen marks the lot and puts it under contract (Lot Pipeline)
select _as('a0000000-0000-0000-0000-000000000001');
select lg_set_mark('zz-test-1-test-rd','y');
select set_config('e2e.job', lg_under_contract('zz-test-1-test-rd', current_date, current_date + 30, 'doublewide'), false);
select _t('3a lot became a job, under contract', (select stage from jobs where id=current_setting('e2e.job'))='under_contract', current_setting('e2e.job'));
select _t('3b doublewide saved as mfg', (select home_type from jobs where id=current_setting('e2e.job'))='mfg', (select home_type from jobs where id=current_setting('e2e.job')));
select _t('3c lead points at the job', (select job_id from lg_leads where id='zz-test-1-test-rd')=current_setting('e2e.job'));
select _t('3d one "new lot under contract" notice to field supervisors', (select count(*) from notifications where job_id=current_setting('e2e.job') and 'field_supervisor'=any(to_roles))=1,
          (select string_agg(detail, ' | ') from notifications where job_id=current_setting('e2e.job')));
-- 4. Job Tracker: Allen assigns the PM and supervisor
update jobs set pm_id=(select id from people where name='Lucas Manning'), supervisor_id=(select id from people where name='Jacob Guffey') where id=current_setting('e2e.job');
select _t('4 PM and supervisor set', (select pm_id is not null and supervisor_id is not null from jobs where id=current_setting('e2e.job')));
-- 5. Field supervisor sees the job and the notice, requests a PO
select _as('a0000000-0000-0000-0000-000000000003');
select _t('5a supervisor sees the job', (select count(*) from jobs where id=current_setting('e2e.job'))=1);
select _t('5b supervisor sees the new-lot notice', (select count(*) from notifications where job_id=current_setting('e2e.job'))>=1);
select set_config('e2e.po', bt_po_request(current_setting('e2e.job'), 'material', 'Test Lumber Co', 'Framing package', '[{"description":"Lumber"}]', null, null), false);
select _t('5c PO requested', current_setting('e2e.po') ~ '-M\d{3}$', current_setting('e2e.po'));
select _t('5d supervisor can''t see PO amounts', (select count(*) from bt_purchase_orders)=0);
-- 6. Lucas (PM) sets a budget and approves the PO with a price
select _as('a0000000-0000-0000-0000-000000000002');
select _t('6a PM got the "PO to approve" notice', (select count(*) from notifications where title like 'PO to approve%' and (select id from people where name='Lucas Manning')=any(to_people))=1);
insert into bt_budget_lines (job_id, cost_code_id, budgeted_amount) select current_setting('e2e.job'), id, 20000 from bt_cost_codes order by code limit 1;
select _t('6b PM set a budget line', (select count(*) from bt_budget_lines where job_id=current_setting('e2e.job'))=1);
update bt_purchase_orders set amount=5000, status='open', cost_code_id=(select id from bt_cost_codes order by code limit 1), lines='[{"description":"Lumber","amount":5000}]'
 where po_number=current_setting('e2e.po');
select _t('6c PM approved the PO at $5,000', (select status='open' and amount=5000 from bt_purchase_orders where po_number=current_setting('e2e.po')));
-- 7. Supervisor sends in the invoice from the field
select _as('a0000000-0000-0000-0000-000000000003');
insert into bt_inbox_queue (status, channel, submitted_by, vendor, amount, job_id, po_ref)
 values ('queued','field',hub_person_id(),'Test Lumber Co',4800,current_setting('e2e.job'),current_setting('e2e.po'));
select _t('7 supervisor sent in the invoice', (select count(*) from bt_inbox_queue where po_ref=current_setting('e2e.po'))=1);
-- 8. Lucas approves it onto the home and PO
select _as('a0000000-0000-0000-0000-000000000002');
insert into bt_invoices (job_id, cost_code_id, po_id, vendor, amount, source, queue_id)
 select current_setting('e2e.job'), (select id from bt_cost_codes order by code limit 1), (select id from bt_purchase_orders where po_number=current_setting('e2e.po')), 'Test Lumber Co', 4800, 'field',
        (select id from bt_inbox_queue where po_ref=current_setting('e2e.po'));
update bt_inbox_queue set status='approved', invoice_id=(select id from bt_invoices where job_id=current_setting('e2e.job')), decided_by=hub_person_id(), decided_at=now() where po_ref=current_setting('e2e.po');
select _t('8a invoice approved', (select count(*) from bt_invoices where job_id=current_setting('e2e.job'))=1);
select _t('8b queue item marked approved', (select status from bt_inbox_queue where po_ref=current_setting('e2e.po'))='approved');
select _t('8c budget vs actual: $20,000 budget, $4,800 spent, $200 still committed on the PO, $15,200 left', (select sum(budgeted)=20000 and sum(actual)=4800 and sum(committed)=200 and sum(remaining)=15200 from bt_budget_vs_actual where job_id=current_setting('e2e.job')),
          (select json_agg(b)::text from bt_budget_vs_actual b where job_id=current_setting('e2e.job')));
-- 9. Accounting marks it paid; can't edit the home
select _as('a0000000-0000-0000-0000-000000000004');
update bt_invoices set payment_status='paid', paid_date=current_date where job_id=current_setting('e2e.job');
select _t('9a accounting marked it paid', (select payment_status from bt_invoices where job_id=current_setting('e2e.job'))='paid');
update jobs set name='hacked' where id=current_setting('e2e.job');
select _t('9b accounting can''t edit the home', (select name from jobs where id=current_setting('e2e.job'))<>'hacked');
select _t('9c accounting not in Lot Pipeline', not (lg_whoami()->>'allowed')::boolean);
-- 10. Supervisor still sees no costs
select _as('a0000000-0000-0000-0000-000000000003');
select _t('10 supervisor sees no invoices, budgets or POs', (select count(*) from bt_invoices)+(select count(*) from bt_budget_lines)+(select count(*) from bt_purchase_orders)=0);
-- 11. Build starts: Lucas moves the job to active; the Lot Pipeline closes the lead (daily close-out)
select _as('a0000000-0000-0000-0000-000000000002');
update jobs set stage='active' where id=current_setting('e2e.job');
select _t('11a job active, same ID', (select stage from jobs where id=current_setting('e2e.job'))='active');
reset role; select lg_close_finished(); set role authenticated;
select _as('a0000000-0000-0000-0000-000000000001');
select _t('11b lead closed in the Lot Pipeline', (select status from lg_leads where id='zz-test-1-test-rd')='closed');
-- 12. One activity log covers all three apps
select _t('12 activity log has all three apps', (select count(distinct app) from activity_log where row_id in (current_setting('e2e.job'),'zz-test-1-test-rd') or tbl like 'bt\_%')=3,
          (select string_agg(distinct app||':'||tbl||':'||action, ', ') from activity_log where row_id='zz-test-1-test-rd' or row_id=current_setting('e2e.job')));
reset role;
select n, case when ok then 'PASS' else 'FAIL' end r, step, left(coalesce(info,''),160) info from _results order by n;
-- 13. A deal added straight to the Lot Pipeline (no lot button) lands in the Job Tracker's Pipeline by itself, once
reset role;
insert into jobs(stage,name) values('under_contract','Zed Loop (1)');
set role authenticated;
select _as('a0000000-0000-0000-0000-000000000001');
insert into lg_docs(coll,id,data) values('deals','0-zz-falls-rd-baxter-tn-38544','{"address":"0 ZZ Falls Rd, Baxter, TN 38544","status":"offer","close":"2027-01-19"}');
select _t('13a an offer is not a home yet', (select count(*) from jobs where street='0 ZZ Falls Rd')=0);
update lg_docs set data=data||'{"status":"contract","price":30000,"since":"2026-12-30","contract":{"parcel":"Putnam County; Lot 1"}}' where coll='deals' and id='0-zz-falls-rd-baxter-tn-38544';
select _t('13b under contract makes the home', (select count(*) from jobs where street='0 ZZ Falls Rd' and stage='under_contract' and city='Baxter' and county='Putnam' and contract_date='2026-12-30' and closing_date='2027-01-19')=1);
select _t('13c with the starting to-dos and no price', (select (select count(*) from jsonb_object_keys(data->'todos'))=4 and data::text !~ '30000' from jt_job_details where job_id=(select id from jobs where street='0 ZZ Falls Rd')));
update lg_docs set data=data||'{"close":"2027-02-02"}' where coll='deals' and id='0-zz-falls-rd-baxter-tn-38544';
select _t('13d saving again moves the closing and makes no second home', (select count(*) from jobs where street='0 ZZ Falls Rd' and closing_date='2027-02-02')=1 and (select count(*) from jobs where street='0 ZZ Falls Rd')=1);
insert into lg_docs(coll,id,data) values('deals','zed-loop-lots-9-10','{"address":"Zed Loop Lots 9, 10","status":"contract"}');
select _t('13e a home typed in by hand is matched, not doubled', (select count(*) from jobs where name ilike 'zed loop%')=1);
-- 14. Removing the deal takes the home off the Job Tracker; bringing it back returns the same home; a bought one stays
update lg_docs set data=data||'{"removed":true}' where coll='deals' and id='0-zz-falls-rd-baxter-tn-38544';
select _t('14a removed deal takes its home off the Pipeline', (select stage from jobs where street='0 ZZ Falls Rd')='archived' and (select count(*) from notifications where source='New deal' and job_id=(select id from jobs where street='0 ZZ Falls Rd'))=0);
update lg_docs set data=(data-'removed') where coll='deals' and id='0-zz-falls-rd-baxter-tn-38544';
select _t('14b deal back on, same home back', (select string_agg(stage,',') from jobs where street='0 ZZ Falls Rd')='under_contract' and (select count(*) from jsonb_object_keys((select data->'todos' from jt_job_details where job_id=(select id from jobs where street='0 ZZ Falls Rd'))))=4);
update lg_docs set data=data||'{"status":"closed"}' where coll='deals' and id='0-zz-falls-rd-baxter-tn-38544';
update lg_docs set data=data||'{"removed":true}' where coll='deals' and id='0-zz-falls-rd-baxter-tn-38544';
select _t('14c a bought lot stays', (select stage from jobs where street='0 ZZ Falls Rd')='under_contract');
update jobs set stage='active' where name='Zed Loop (1)';
delete from lg_docs where coll='deals' and id='zed-loop-lots-9-10';
select _t('14d a home already being built stays', (select stage from jobs where name='Zed Loop (1)')='active');
insert into lg_docs(coll,id,data) values('deals','0-yy-ln-baxter-tn-38544','{"address":"0 YY Ln, Baxter, TN 38544","status":"contract"}');
delete from jobs where street='0 YY Ln';
update lg_docs set data=data||'{"price":1}' where coll='deals' and id='0-yy-ln-baxter-tn-38544';
select _t('14e removed in the Job Tracker, it stays gone', (select count(*) from jobs where street='0 YY Ln')=0);
insert into lg_docs(coll,id,data) values('deals','0-xx-ln-baxter-tn-38544','{"address":"0 XX Ln, Baxter, TN 38544","status":"contract"}');
delete from lg_docs where coll='deals' and id='0-xx-ln-baxter-tn-38544';
select _t('14f deleted deal takes its home off', (select stage from jobs where street='0 XX Ln')='archived');
