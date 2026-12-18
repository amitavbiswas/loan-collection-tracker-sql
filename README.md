<!-- house-style -->
<div align="center">

<a href="https://amitavbiswas.github.io/work/collection-tracker.html"><img src="screenshots/output-1.png" alt="Projected against on-time against missed, per day" width="100%"></a>

# Daily Loan Collection Tracker (SQL)

<p><b>One query that tells a lending business every morning what was due, what came in, what was missed and what is still overdue.</b></p>

<p><img src="https://img.shields.io/badge/MySQL-8-ffb547?style=flat-square&labelColor=070b1a&logo=mysql&logoColor=white" alt="MySQL 8">
<img src="https://img.shields.io/badge/SQL-CTEs%20%2B%20window%20functions-ffb547?style=flat-square&labelColor=070b1a" alt="SQL CTEs + window functions">
<img src="https://img.shields.io/badge/BI-Metabase-ffb547?style=flat-square&labelColor=070b1a&logo=metabase&logoColor=white" alt="BI Metabase">
<img src="https://img.shields.io/badge/Domain-collections-ffb547?style=flat-square&labelColor=070b1a" alt="Domain collections"></p>

<p><a href="https://amitavbiswas.github.io/work/collection-tracker.html">Case study</a> &nbsp;·&nbsp; <a href="#how-it-works">How it works</a> &nbsp;·&nbsp; <a href="#sample-output">Sample output</a> &nbsp;·&nbsp; <a href="COLUMNS.md">Columns</a></p>

</div>

---

Built by **Amitav Biswas**, Senior Data & BI Analyst, for a bank-funded embedded lending product in Bangladesh (short-term credit for retailers, suppliers and dealers).

## The problem

In an embedded lending product, every retailer invoice is a small loan: the bank funds the order, and the retailer repays it within a credit tenure. Collections, finance and the bank partner each needed one daily answer, and the existing views disagreed with each other:

- **What should we collect today, and how much actually came in on time?**
- **What slipped into overdue today, and what got recovered from older overdue invoices?**
- **How big is the overdue book right now, including late fees that keep growing every day?**
- **Why does my number not match the dashboard?**

The data was messy in the way real operations data always is:

| Real-world mess | What it broke |
|---|---|
| Field agents post collections after midnight | Cash landed on the wrong day |
| One invoice paid in several instalments, some early, some late | Simple sums double-counted recoveries |
| Duplicate collection entries | Cash looked higher than reality |
| Bank-funded invoices start their credit clock on approval, others on delivery | Wrong due dates, missing invoices |
| Late fee of 0.3% per day that freezes at the first late payment | Hard to compute per day without a loop |
| Invoices closed with a balance (write-offs) | Inflated the overdue book |
| Paisa-level rounding leftovers | Fully paid invoices still showed as overdue |

## The solution

A single, read-only SQL query (17 CTE steps) that produces **one row per calendar day** with six blocks of metrics:

| Block | Question it answers |
|---|---|
| **1. Projected** | What was due today, what was paid on time, what was missed |
| **2. Cash** | What cash came in today: principal, late fee, early payments, late recoveries |
| **3. Overdue** | What is in the overdue book after today's recoveries (invoices due today are not overdue yet) |
| **4. Overdue incl. today** | The same book plus today's new misses |
| **5. Dashboard** | Card-for-card copy of the operations dashboard (invoices, service charge realised / unrealised, late fees, pending, overpayment credit) |
| **6. Entry-day cash** | Cash by the day each entry was physically posted |

Built-in checks a reviewer can verify on any row:

- `Proj Amnt = On Time Amnt + Missed Amnt tdy`
- `Overdue Inv Incl Today = Overdue Inv + Missed Inv tdy`
- `Overdue Total Outstanding = Overdue Amount Outstanding + Overdue Late Fee Outstanding`

## Sample output

Live result in Metabase, last 11 days (233 daily rows in total). Currency amounts are masked; invoice counts are real.

<table>
<tr>
<td width="50%" valign="top"><a href="screenshots/output-1.png"><img src="screenshots/output-1.png" alt="View 1: projected vs on-time vs missed"></a><br><sub>View 1: projected vs on-time vs missed</sub></td>
<td width="50%" valign="top"><a href="screenshots/output-2.png"><img src="screenshots/output-2.png" alt="View 2: cash and overdue book"></a><br><sub>View 2: cash and overdue book</sub></td>
</tr>
<tr>
<td width="50%" valign="top"><a href="screenshots/output-3.png"><img src="screenshots/output-3.png" alt="View 3: late-fee exposure and overdue incl. today"></a><br><sub>View 3: late-fee exposure and overdue incl. today</sub></td>
<td width="50%" valign="top"><a href="screenshots/output-4.png"><img src="screenshots/output-4.png" alt="View 4: dashboard match, service charge and late fees"></a><br><sub>View 4: dashboard match, service charge and late fees</sub></td>
</tr>
<tr>
<td width="50%" valign="top"><a href="screenshots/output-5.png"><img src="screenshots/output-5.png" alt="View 5: dashboard match, collected and pending"></a><br><sub>View 5: dashboard match, collected and pending</sub></td>
<td width="50%"></td>
</tr>
</table>

### Reading one row like the collections team does

**December 5, 2026**
- 28 invoices were due. 12 paid on the due date, 16 did not. So 16 invoices enter the overdue book today.
- 28 older overdue invoices paid today (late recovery), and 6 customers paid before their due date.
- The overdue book reconciles itself: yesterday's book including yesterday's misses was **247**. Today 28 cleared, so the book is **247 − 28 = 219**. Add today's 16 misses and it is **235** "incl. today".
- Every one of those steps is a column, so a finance reviewer can check the arithmetic on any day without opening the SQL.

### What the data surfaced: the Friday effect

On **Friday, December 4** there were 36 invoices due and **0** paid on time. On **Friday, December 11**, 16 were due and **0** paid on time. Friday is the weekly holiday in Bangladesh, so no field collection happens, and every invoice that falls due on a Friday turns overdue by design. The following Saturdays show the catch-up (28 and 19 late recoveries).

That is a product decision hiding in a reporting table: shift due dates that land on a Friday to Saturday, and the overdue book, the late fees charged to good customers and the collection team's Saturday workload all drop. The tracker makes the pattern visible every week instead of it disappearing into a monthly average.

## How it works

```mermaid
flowchart TD
    A[Invoices] --> S1[Due date and amount<br/>step 1]
    B[Collections] --> S2[Payments on the right day, split into parts<br/>steps 2 to 4]
    S1 --> S5[Early, on time, missed or written off<br/>steps 5 to 7]
    S2 --> S5
    S5 --> S8[By due date: enters the overdue book<br/>step 8]
    S5 --> S9[By collection date: leaves the overdue book<br/>steps 9 to 12]
    S2 --> S13[Cash by day<br/>step 13]
    S8 --> S16[Running overdue book and late fees<br/>steps 16 to 17]
    S9 --> S16
    S16 --> O[One row per day]
    S13 --> O
```

The same flow, step by step:

```
invoices ─► STEP 1  due date + collectible amount per invoice
collections ─► STEP 2  every payment, with the midnight rule (00:00–00:59 → previous day)
             STEP 3  cash per invoice per day + cash already received before that day
             STEP 4  split each day's cash: principal │ late fee (capped) │ duplicate entry
             STEP 5–7  per invoice: paid early / on due date / missed / written off
             STEP 8   roll up by DUE date        ─► Block 1 + what ENTERS the overdue book
             STEP 9–12 roll up by COLLECTION date ─► what LEAVES the overdue book + late-fee freeze
             STEP 13  cash by collection day      ─► Block 2
             STEP 13b dashboard-matching block     ─► Block 5
             STEP 14–15 calendar of days, everything joined, gaps = 0
             STEP 16  overdue book as a running ledger (window SUM)
             STEP 17  late fee outstanding in closed form
```

### Three ideas worth calling out

**1. The overdue book is a ledger, not a snapshot.**
Instead of rebuilding the overdue list for every date, each day records what *entered* (newly missed invoices, by due date) and what *left* (invoices fully cleared, by collection date). A running `SUM() OVER (ORDER BY date)` turns that into the balance for any day in history, and subtracting the day's own new misses keeps "due today" out of "overdue".

**2. Late fees without a loop.**
Outstanding late fee is `0.3% × Σ amount × (today − due_date)` over every overdue invoice. That sum splits into
`base × to_days(today) − Σ(amount × to_days(due_date))`,
and both parts are running totals. So the fee for any date is one multiplication, not a scan of every invoice. When the first late payment arrives, the invoice's amount and weight leave the base, which freezes its fee exactly as the business rule says.

**3. Every split is capped, so money never goes negative or double counts.**
Each day's cash first pays down the remaining balance (`LEAST(day_cash, due − paid_before)`), then the late fee up to its ceiling, and anything left is flagged as a duplicate entry instead of being counted as revenue.

### Performance

- Disbursement principal is aggregated once and joined, replacing a correlated lookup per invoice (an O(n × n) pattern).
- Heavy CTEs carry `LIMIT 100000000` so MySQL materialises them once instead of merging and re-running them.
- `MAX_EXECUTION_TIME(60000)` hint: the database kills the query after 60 seconds, so a scheduled dashboard refresh can never hold production hostage.

### How it was validated

The query went through nine versions. Each version was reconciled against the live operations dashboard; the dashboard-matching invoice count was checked date by date until every sampled date matched (12 of 12). Discrepancies were traced to concrete rules (midnight posting, bank-approval start dates, approval flags) and fixed in the SQL rather than patched in the report.

## Files

| File | What it is |
|---|---|
| [`collection_tracker.sql`](collection_tracker.sql) | The full query, with English comments |
| [`COLUMNS.md`](COLUMNS.md) | Data dictionary: every output column and how it is calculated |

## Note on data

Table and column names are generalised. The repository holds no raw data, customer details or currency amounts. The screenshots show daily invoice counts from the live report, with every amount masked. The query logic is the same as the production version.

---

<div align="center">

<b>Amitav Biswas</b> · Senior Data &amp; BI Analyst · Dhaka, Bangladesh

<a href="https://amitavbiswas.github.io">Portfolio</a> &nbsp;·&nbsp; <a href="https://amitavbiswas.github.io/work/collection-tracker.html">Case study</a> &nbsp;·&nbsp; <a href="https://www.linkedin.com/in/amitavbiswas/">LinkedIn</a> &nbsp;·&nbsp; <a href="https://github.com/amitavbiswas">More projects</a>

</div>
