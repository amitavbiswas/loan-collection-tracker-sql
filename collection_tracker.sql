/* =====================================================================================
   DAILY LOAN COLLECTION TRACKER  (MySQL 8)
   Author : Amitav Biswas, Senior Data & BI Analyst
   Context: Embedded lending product (retailer / supplier credit, bank-funded)

   One row = one calendar date. Each row answers six questions:

     BLOCK 1  PROJECTED   What was due today? How much came in on time? How much was missed?
     BLOCK 2  CASH        What cash actually arrived today, and how does it split
                          into principal, late fee, early payments and late recoveries?
     BLOCK 3  OVERDUE     What is in the overdue book after today's recoveries?
                          (Invoices due *today* are not overdue yet.)
     BLOCK 4  INCL TODAY  Same overdue book, plus today's newly missed invoices.
     BLOCK 5  DASHBOARD   Card-for-card copy of the operations dashboard, so finance,
                          collections and the bank partner all see one number.
     BLOCK 6  ENTRY-DAY   Cash by the day each collection entry was actually posted.

   Business rules encoded here
     - Due date        = start date + credit tenure. Start date is the bank approval date
                         for bank-funded invoices, otherwise the delivery date.
     - Collection day  = the day of each collection entry. Entries posted between
                         00:00 and 00:59 count for the previous day (field agents close
                         late; this is how the dashboard counts them).
     - Rounding        = less than 1 unit of currency outstanding counts as fully paid.
     - Write-offs      = invoices closed with 1+ unit still outstanding are excluded
                         from the overdue book.
     - Late fee        = 0.3% of the collectible amount per day overdue. Once the first
                         payment arrives on an overdue invoice, the fee accrued so far is
                         booked as collected and stops growing.
     - Only invoices approved by both the supplier and HQ are counted.

   Performance notes
     - Disbursements are aggregated once (STEP 0) instead of a correlated lookup per
       invoice (removed an O(n x n) scan).
     - `LIMIT 100000000` on heavy CTEs stops MySQL from merging them into the outer
       query, so each is built once instead of re-evaluated. It never cuts real rows.
     - `MAX_EXECUTION_TIME(60000)` hint: the database stops the query after 60 seconds,
       so a scheduled dashboard refresh can never lock up production.

   NOTE: table and column names are generalised for publication.
   ===================================================================================== */

with

-- STEP 0: principal per invoice, aggregated once
task_principal (invoice_number, principal) as (
    select d.invoice_ref, sum(d.amount)
    from disbursements d
    where d.deleted_at is null
    group by d.invoice_ref
),

-- STEP 1: one clean row per invoice: status, due date, collectible amount, principal
invoice_due (invoice_id, repayment_status, due_date, due_amount, principal, last_pay_day) as (
    select
        i.id,
        coalesce(i.repayment_status, 'null'),
        date_add(
            case when i.funding_source = 'BANK_FUNDED'
                 then coalesce(date(i.bank_approved_at),
                               case when i.last_payment_date is not null
                                      or coalesce(i.total_collected, 0) > 0
                                    then date(i.delivery_date) end)
                 else date(i.delivery_date) end,
            interval coalesce(i.credit_tenure_days, 0) day),          -- due date
        coalesce(i.collectible_amount, 0),                            -- principal + service charge
        coalesce(tp.principal, 0),
        date(i.last_payment_date)
    from invoices i
    left join task_principal tp on tp.invoice_number = i.invoice_number
    where i.deleted_at is null
      and i.is_supplier_approved = 1
      and i.is_hq_approved = 1
      -- drop invoices whose credit clock has not started yet (no start date)
      and case when i.funding_source = 'BANK_FUNDED'
               then coalesce(date(i.bank_approved_at),
                             case when i.last_payment_date is not null
                                    or coalesce(i.total_collected, 0) > 0
                                  then date(i.delivery_date) end)
               else date(i.delivery_date) end is not null
    limit 100000000
),

-- STEP 2: every collection entry, tagged with its invoice's due date and amount
collection_rows (collection_day, invoice_id, collected_amount, paid_amount, due_date, due_amount) as (
    select
        case when hour(c.collected_at) < 1                            -- 00:00-00:59 -> previous day
             then date(date_sub(c.collected_at, interval 1 day))
             else date(c.collected_at) end,
        c.invoice_id,
        coalesce(c.collected_amount, 0),                              -- cash only
        coalesce(c.collected_amount, 0) + coalesce(c.discount_amount, 0), -- cash + discount (both reduce the balance)
        d.due_date,
        d.due_amount
    from collections c
    join invoice_due d on d.invoice_id = c.invoice_id
    where c.deleted_at is null
    limit 100000000
),

-- STEP 3: cash per invoice per day, plus cash received BEFORE that day (running total)
collection_daily (collection_day, invoice_id, due_date, due_amount, day_cash, cash_before) as (
    select
        r.collection_day, r.invoice_id, r.due_date, r.due_amount,
        sum(r.collected_amount),
        sum(sum(r.collected_amount)) over (partition by r.invoice_id order by r.collection_day)
          - sum(r.collected_amount)
    from collection_rows r
    group by r.collection_day, r.invoice_id, r.due_date, r.due_amount
),

-- STEP 4: split each day's cash into principal / late fee / duplicate entry
--   main_cash   = cash that pays down the remaining balance        -> Cash Principal
--   late_fine   = anything above that, capped at 0.3% x days late  -> Cash Late Fine
--   extra_entry = anything left over (a double-posted entry, not real money)
collection_split (collection_day, invoice_id, due_date, main_cash, late_fine, extra_entry) as (
    select
        x.collection_day, x.invoice_id, x.due_date,
        x.main_cash,
        x.late_fine,
        x.day_cash - x.main_cash - x.late_fine
    from (
        select
            cd.*,
            greatest(least(cd.day_cash, cd.due_amount - cd.cash_before), 0) as main_cash,
            least(cd.day_cash - greatest(least(cd.day_cash, cd.due_amount - cd.cash_before), 0),
                  cd.due_amount * 0.003 * greatest(datediff(cd.collection_day, cd.due_date), 0)) as late_fine
        from collection_daily cd
    ) x
    limit 100000000
),

-- STEP 5: per invoice, how much was paid before / by / after the due date
invoice_payments (invoice_id, repayment_status, due_date, due_amount, principal,
                  paid_early, paid_by_due, paid_total) as (
    select
        d.invoice_id, d.repayment_status, d.due_date, d.due_amount, d.principal,
        coalesce(sum(case when r.collection_day <  d.due_date then r.paid_amount end), 0),
        coalesce(sum(case when r.collection_day <= d.due_date then r.paid_amount end), 0),
        coalesce(sum(r.paid_amount), 0)
    from invoice_due d
    left join collection_rows r on r.invoice_id = d.invoice_id     -- keep invoices with no payment
    group by d.invoice_id, d.repayment_status, d.due_date, d.due_amount, d.principal
),

-- STEP 6: state on the due date: balance at start of day, paid on the day, written off?
invoice_stage (invoice_id, due_date, due_amount, principal,
               remaining_at_start, paid_on_due, written_off) as (
    select
        p.invoice_id, p.due_date, p.due_amount, p.principal,
        case when p.due_amount - p.paid_early < 1 then 0 else p.due_amount - p.paid_early end,
        greatest(p.paid_by_due - p.paid_early, 0),
        case when p.repayment_status = 'closed' and p.due_amount - p.paid_total >= 1
             then 1 else 0 end
    from invoice_payments p
    limit 100000000
),

-- STEP 7: projected = on time + missed
invoice_summary (invoice_id, due_date, due_amount, principal,
                 projected_part, ontime_part, missed) as (
    select
        y.invoice_id, y.due_date, y.due_amount, y.principal,
        y.ontime_part + y.missed,
        y.ontime_part,
        y.missed
    from (
        select
            s.*,
            least(s.paid_on_due, s.remaining_at_start) as ontime_part,
            case when s.written_off = 1 then 0
                 when s.remaining_at_start - least(s.paid_on_due, s.remaining_at_start) < 1 then 0
                 else s.remaining_at_start - least(s.paid_on_due, s.remaining_at_start) end as missed
        from invoice_stage s
    ) y
    limit 100000000
),

-- STEP 8: roll up by DUE DATE -> Block 1, and what ENTERS the overdue book each day
due_side (report_day, proj_invoice, proj_amount, ontime_invoice, ontime_amount,
          missed_invoice, missed_amount, missed_principal, missed_order_amount, missed_fee_days) as (
    select
        s.due_date,
        count(case when s.projected_part > 0 then 1 end),
        sum(s.projected_part),
        count(case when s.ontime_part > 0 then 1 end),
        sum(s.ontime_part),
        count(case when s.missed > 0 then 1 end),
        sum(s.missed),
        sum(case when s.missed > 0 then s.principal  else 0 end),
        sum(case when s.missed > 0 then s.due_amount else 0 end),
        sum(case when s.missed > 0 then s.due_amount * to_days(s.due_date) else 0 end)  -- weight for late fee
    from invoice_summary s
    where s.due_date <= curdate()
    group by s.due_date
),

-- STEP 9: every payment made AFTER the due date, with late cash already paid before that day
late_payments (invoice_id, due_date, collection_day, missed, due_amount, principal,
               day_paid, paid_before) as (
    select
        r.invoice_id, r.due_date, r.collection_day,
        s.missed, s.due_amount, s.principal,
        sum(r.paid_amount),
        sum(sum(r.paid_amount)) over (partition by r.invoice_id order by r.collection_day)
          - sum(r.paid_amount)
    from collection_rows r
    join invoice_summary s on s.invoice_id = r.invoice_id
    where r.collection_day > r.due_date
    group by r.invoice_id, r.due_date, r.collection_day, s.missed, s.due_amount, s.principal
),

-- STEP 10: first payment after going overdue -> late fee accrued so far is locked in
invoice_first_late_pay (invoice_id, due_date, due_amount, first_pay_day, accrued_fee) as (
    select
        lp.invoice_id, lp.due_date, lp.due_amount,
        min(lp.collection_day),
        lp.due_amount * 0.003 * datediff(min(lp.collection_day), lp.due_date)
    from late_payments lp
    where lp.missed > 0
    group by lp.invoice_id, lp.due_date, lp.due_amount
),

-- STEP 11: on that day the invoice LEAVES the late-fee base
fee_drop_side (report_day, fee_drop_amount, fee_drop_days, fee_collected_added) as (
    select
        f.first_pay_day,
        sum(f.due_amount),
        sum(f.due_amount * to_days(f.due_date)),
        sum(f.accrued_fee)
    from invoice_first_late_pay f
    group by f.first_pay_day
),

-- STEP 12: roll up by COLLECTION DATE -> what LEAVES the overdue book each day
recovery_side (report_day, recovered_amount, cleared_invoice, cleared_principal,
               cleared_order_amount, cleared_fee_collected) as (
    select
        lp.collection_day,
        sum(least(lp.day_paid, greatest(lp.missed - lp.paid_before, 0))),       -- capped: overdue never goes negative
        count(case when lp.missed - lp.paid_before >= 1
                    and lp.missed - lp.paid_before - lp.day_paid < 1 then 1 end), -- fully cleared today
        sum(case when lp.missed - lp.paid_before >= 1
                  and lp.missed - lp.paid_before - lp.day_paid < 1 then lp.principal  else 0 end),
        sum(case when lp.missed - lp.paid_before >= 1
                  and lp.missed - lp.paid_before - lp.day_paid < 1 then lp.due_amount else 0 end),
        sum(case when lp.missed - lp.paid_before >= 1
                  and lp.missed - lp.paid_before - lp.day_paid < 1
                 then coalesce(f.accrued_fee, 0) else 0 end)
    from late_payments lp
    left join invoice_first_late_pay f on f.invoice_id = lp.invoice_id
    group by lp.collection_day
),

-- STEP 13: Block 2 cash by collection day
collection_side (report_day, late_recovery_invoice, late_recovery_amount,
                 early_invoice, early_amount, cash_principal, cash_late_fine, cash_duplicate) as (
    select
        cs.collection_day,
        count(distinct case when cs.collection_day > cs.due_date then cs.invoice_id end),
        sum(case when cs.collection_day > cs.due_date then cs.main_cash else 0 end),
        count(distinct case when cs.collection_day < cs.due_date then cs.invoice_id end),
        sum(case when cs.collection_day < cs.due_date then cs.main_cash else 0 end),
        sum(cs.main_cash),
        sum(cs.late_fine),
        sum(cs.extra_entry)
    from collection_split cs
    group by cs.collection_day
),

-- STEP 13b: dashboard-matching block. An invoice belongs to day D if its last payment
-- date is D OR it has any live collection entry dated D (no midnight shift here).
late_fine_paid (invoice_id, fee_paid) as (
    select lf.invoice_id, sum(lf.amount)
    from late_fee_payments lf
    where lf.deleted_at is null
    group by lf.invoice_id
),

dash_invoice (invoice_id, order_amount, service_charge, collected, pending, fee_paid, fee_due) as (
    select
        i.id,
        coalesce(i.collectible_amount, 0),
        coalesce(i.collectible_amount, 0) - coalesce(i.principal_amount, 0),
        coalesce(i.total_collected, 0),
        coalesce(i.total_pending, 0),
        coalesce(lfp.fee_paid, 0),
        coalesce(i.late_fee_due, 0)
    from invoices i
    left join late_fine_paid lfp on lfp.invoice_id = i.id
    where i.deleted_at is null
      and i.is_supplier_approved = 1
      and i.is_hq_approved = 1
    limit 100000000
),

member_days (member_day, invoice_id) as (
    select date(c.collected_at), c.invoice_id
    from collections c
    join dash_invoice di on di.invoice_id = c.invoice_id
    where c.deleted_at is null
    union                                                           -- union removes duplicate (day, invoice)
    select date(i.last_payment_date), i.id
    from invoices i
    where i.deleted_at is null
      and i.is_supplier_approved = 1
      and i.is_hq_approved = 1
      and i.last_payment_date is not null
),

member_side (report_day, member_invoice, dash_order, dash_service_charge, dash_late_fee,
             dash_collected, dash_pending, dash_overpay, dash_fee_paid, dash_fee_due,
             dash_sc_realized, dash_sc_unrealized) as (
    select
        m.member_day,
        count(*),
        sum(di.order_amount),
        sum(di.service_charge),
        sum(di.fee_paid + di.fee_due),
        sum(di.collected),
        sum(di.pending + di.fee_due),
        sum(greatest(di.collected - di.order_amount, 0)),             -- overpayment credit
        sum(di.fee_paid),
        sum(di.fee_due),
        sum(case when di.pending = 0 then di.service_charge else 0 end),  -- realised
        sum(case when di.pending > 0 then di.service_charge else 0 end)   -- unrealised
    from member_days m
    join dash_invoice di on di.invoice_id = m.invoice_id
    group by m.member_day
),

-- STEP 14: calendar of report days (any day with a due date, a collection or a dashboard hit)
report_days (report_day) as (
    select report_day from due_side
    union select report_day from collection_side
    union select report_day from member_side
),

-- STEP 15: one row per day, every side joined, gaps filled with 0
daily_report as (
    select
        rd.report_day                                as report_date,
        coalesce(ds.proj_invoice, 0)                 as proj_invoice,
        coalesce(ds.proj_amount, 0)                  as proj_amount,
        coalesce(ds.ontime_invoice, 0)               as ontime_invoice,
        coalesce(ds.ontime_amount, 0)                as ontime_amount,
        coalesce(ds.missed_invoice, 0)               as missed_invoice,
        coalesce(ds.missed_amount, 0)                as missed_amount,
        coalesce(ds.missed_principal, 0)             as missed_principal,
        coalesce(ds.missed_order_amount, 0)          as missed_order_amount,
        coalesce(ds.missed_fee_days, 0)              as missed_fee_days,
        coalesce(cs.late_recovery_invoice, 0)        as late_recovery_invoice,
        coalesce(cs.late_recovery_amount, 0)         as late_recovery_amount,
        coalesce(cs.early_invoice, 0)                as early_invoice,
        coalesce(cs.early_amount, 0)                 as early_amount,
        coalesce(ms.member_invoice, 0)               as cash_invoice,
        coalesce(cs.cash_principal, 0)               as cash_principal,
        coalesce(cs.cash_late_fine, 0)               as cash_late_fine,
        coalesce(cs.cash_duplicate, 0)               as cash_duplicate,
        coalesce(rs.recovered_amount, 0)             as recovered_amount,
        coalesce(rs.cleared_invoice, 0)              as cleared_invoice,
        coalesce(rs.cleared_principal, 0)            as cleared_principal,
        coalesce(rs.cleared_order_amount, 0)         as cleared_order_amount,
        coalesce(rs.cleared_fee_collected, 0)        as cleared_fee_collected,
        coalesce(fd.fee_drop_amount, 0)              as fee_drop_amount,
        coalesce(fd.fee_drop_days, 0)                as fee_drop_days,
        coalesce(fd.fee_collected_added, 0)          as fee_collected_added
    from report_days rd
    left join due_side        ds on ds.report_day = rd.report_day
    left join collection_side cs on cs.report_day = rd.report_day
    left join member_side     ms on ms.report_day = rd.report_day
    left join recovery_side   rs on rs.report_day = rd.report_day
    left join fee_drop_side   fd on fd.report_day = rd.report_day
    limit 100000000
),

-- STEP 16: overdue book as a running ledger: (everything that entered - everything that left)
-- up to today, minus today's own new misses (due today is not overdue yet)
running_report as (
    select
        dr.*,
        sum(dr.missed_invoice      - dr.cleared_invoice)      over w - dr.missed_invoice      as overdue_invoice,
        sum(dr.missed_principal    - dr.cleared_principal)    over w - dr.missed_principal    as overdue_principal,
        sum(dr.missed_order_amount - dr.cleared_order_amount) over w - dr.missed_order_amount as overdue_order_amount,
        sum(dr.missed_amount       - dr.recovered_amount)     over w - dr.missed_amount       as overdue_outstanding,
        sum(dr.missed_order_amount - dr.fee_drop_amount)      over w - dr.missed_order_amount as overdue_fee_base,
        sum(dr.missed_fee_days     - dr.fee_drop_days)        over w - dr.missed_fee_days     as overdue_fee_days,
        sum(dr.fee_collected_added - dr.cleared_fee_collected) over w                         as overdue_fee_collected,
        sum(dr.missed_invoice      - dr.cleared_invoice)      over w                          as incl_today_invoice,
        sum(dr.missed_principal    - dr.cleared_principal)    over w                          as incl_today_principal,
        sum(dr.missed_amount       - dr.recovered_amount)     over w                          as incl_today_outstanding
    from daily_report dr
    window w as (order by dr.report_date)
    limit 100000000
),

-- STEP 17: late fee outstanding without looping over invoices
--   sum(amount x (today - due_date)) = base x to_days(today) - sum(amount x to_days(due_date))
overdue_report as (
    select
        rr.*,
        round(0.003 * (rr.overdue_fee_base * to_days(rr.report_date) - rr.overdue_fee_days), 2) as overdue_late_fee
    from running_report rr
    limit 100000000
)

select /*+ MAX_EXECUTION_TIME(60000) */
    o.report_date                                                         as `Date`,

    -- BLOCK 1  PROJECTED   (Proj Amnt = On Time Amnt + Missed Amnt tdy)
    o.proj_invoice                                                        as `Proj Inv`,
    o.proj_amount                                                         as `Proj Amnt`,
    o.ontime_invoice                                                      as `On Time Inv`,
    o.ontime_amount                                                       as `On Time Amnt`,
    o.missed_invoice                                                      as `Missed Inv tdy`,
    o.missed_amount                                                       as `Missed Amnt tdy`,

    -- BLOCK 2  CASH
    o.late_recovery_invoice                                               as `Late Recovery Invoices`,
    o.late_recovery_amount                                                as `Late Recovery Amount`,
    o.early_invoice                                                       as `Early Payment Invoices`,
    o.early_amount                                                        as `Early Payment Amount`,
    o.cash_invoice                                                        as `Cash Invoices`,
    round(coalesce(ms.dash_collected, 0) - coalesce(ms.dash_overpay, 0), 2) as `Cash Principal`,
    round(coalesce(ms.dash_fee_paid, 0), 2)                               as `Cash Late Fine`,
    round(coalesce(ms.dash_collected, 0), 2)                              as `Cash Total Received`,

    -- BLOCK 3  OVERDUE     (Total Outstanding = Amount Outstanding + Late Fee Outstanding)
    o.overdue_invoice                                                     as `Overdue Inv`,
    o.overdue_principal                                                   as `Overdue Principal`,
    o.overdue_order_amount                                                as `Overdue Order Amount`,
    o.overdue_outstanding                                                 as `Overdue Amount Outstanding`,
    o.overdue_late_fee                                                    as `Overdue Late Fee Outstanding`,
    round(o.overdue_outstanding + o.overdue_late_fee, 2)                  as `Overdue Total Outstanding`,

    -- BLOCK 4  INCL TODAY  (Overdue Inv Incl Today = Overdue Inv + Missed Inv tdy)
    o.incl_today_invoice                                                  as `Overdue Inv Incl Today`,
    o.incl_today_principal                                                as `Overdue Principal Incl Today`,
    o.incl_today_outstanding                                              as `Overdue Outstanding Incl Today`,

    -- BLOCK 5  DASHBOARD   (card-for-card match with the operations dashboard)
    coalesce(ms.member_invoice, 0)                                        as `Total Invoices`,
    round(coalesce(ms.dash_order, 0), 2)                                  as `Total Order Amount`,
    round(coalesce(ms.dash_service_charge, 0), 2)                         as `Total Service Charge`,
    round(coalesce(ms.dash_sc_realized, 0), 2)                            as `Realized Service Charge`,
    round(coalesce(ms.dash_sc_unrealized, 0), 2)                          as `Unrealized Service Charge`,
    round(coalesce(ms.dash_late_fee, 0), 2)                               as `Total Late Fee`,
    round(coalesce(ms.dash_fee_paid, 0), 2)                               as `Total Late Fine Collected`,
    round(coalesce(ms.dash_fee_due, 0), 2)                                as `Total Late Fee Need To Be Collected`,
    round(coalesce(ms.dash_order, 0) + coalesce(ms.dash_fee_due, 0), 2)  as `Total Need To Be Collected`,
    round(coalesce(ms.dash_collected, 0), 2)                              as `Total Collected`,
    round(coalesce(ms.dash_pending, 0), 2)                                as `Gross Pending Amount`,
    round(coalesce(ms.dash_overpay, 0), 2)                                as `Overpayment Credit`,
    round(greatest(coalesce(ms.dash_pending, 0) - coalesce(ms.dash_overpay, 0), 0), 2) as `Net Pending Balance`,

    -- BLOCK 6  ENTRY-DAY   (cash by the day each entry was posted, midnight rule applied)
    o.cash_principal                                                      as `Entry-Day Cash Principal`,
    o.cash_late_fine                                                      as `Entry-Day Cash Late Fine`,
    o.cash_principal + o.cash_late_fine                                   as `Entry-Day Cash Total Received`
from overdue_report o
left join member_side ms on ms.report_day = o.report_date
order by o.report_date;
