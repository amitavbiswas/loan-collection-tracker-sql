# Output columns (data dictionary)

One row = one calendar date (`Date`). A date appears if any invoice was due that day, any cash was collected that day, or the dashboard counts any invoice on that day. Missing values are 0.

"Collectible amount" = principal + service charge. "Collection day" = date of the collection entry, with entries posted 00:00–00:59 counted for the previous day.

## Block 1: Projected (by due date)

| Column | Meaning | How it is calculated |
|---|---|---|
| `Proj Inv` | Invoices that were due today and still had money to collect | Count of invoices with due date = today and a balance of 1+ at the start of the day |
| `Proj Amnt` | Money expected today | Balance at start of due date (minus early payments); = On Time + Missed |
| `On Time Inv` | Invoices that paid something on the due date | Count with a payment on the due date |
| `On Time Amnt` | Money received on the due date | Paid on due date, capped at the remaining balance |
| `Missed Inv tdy` | Invoices that went overdue today | Balance still 1+ after the due date ends (write-offs excluded) |
| `Missed Amnt tdy` | Money that went overdue today | Remaining balance after on-time payment |

## Block 2: Cash (by collection day)

| Column | Meaning | How it is calculated |
|---|---|---|
| `Late Recovery Invoices` | Old overdue invoices that paid today | Distinct invoices with a payment after their due date |
| `Late Recovery Amount` | Principal recovered from them | Principal part of that cash |
| `Early Payment Invoices` | Invoices that paid before their due date | Distinct invoices with a payment before due date |
| `Early Payment Amount` | Principal paid early | Principal part of that cash |
| `Cash Invoices` | Invoices the dashboard counts on this date | Invoices whose last payment date is today OR that have any collection entry today |
| `Cash Principal` | Cash that went to the loan itself | Total Collected − Overpayment Credit (dashboard rule) |
| `Cash Late Fine` | Late fees paid | Sum of late-fee payments for those invoices |
| `Cash Total Received` | All cash, dashboard view | Dashboard "Total Collected" |

## Block 3: Overdue book (after today's recoveries, before today's new misses)

| Column | Meaning | How it is calculated |
|---|---|---|
| `Overdue Inv` | Invoices in the overdue book | Running total of (missed − fully cleared), minus today's misses. Check: today = yesterday's "Incl Today" − invoices cleared today |
| `Overdue Principal` | Their full principal | Same ledger, principal only |
| `Overdue Order Amount` | Their full collectible amount | Same ledger, principal + service charge |
| `Overdue Amount Outstanding` | What is actually still unpaid | Running total of (missed amount − recovered amount) |
| `Overdue Late Fee Outstanding` | Late fee accrued and not yet frozen | 0.3% × Σ amount × days overdue, for invoices with no late payment yet |
| `Overdue Total Outstanding` | Total exposure | Amount Outstanding + Late Fee Outstanding |

## Block 4: Overdue including today

| Column | Meaning |
|---|---|
| `Overdue Inv Incl Today` | Overdue Inv + Missed Inv tdy |
| `Overdue Principal Incl Today` | Overdue Principal + today's missed principal |
| `Overdue Outstanding Incl Today` | Overdue Amount Outstanding + Missed Amnt tdy |

## Block 5: Dashboard match (invoices counted on this date, as in Block 2's `Cash Invoices`)

| Column | Meaning |
|---|---|
| `Total Invoices` | Invoice count |
| `Total Order Amount` | Sum of collectible amount |
| `Total Service Charge` | Collectible amount − principal |
| `Realized Service Charge` | Service charge on invoices with nothing pending |
| `Unrealized Service Charge` | Service charge on invoices still pending |
| `Total Late Fee` | Late fee paid + late fee still due |
| `Total Late Fine Collected` | Late fee paid |
| `Total Late Fee Need To Be Collected` | Late fee still due |
| `Total Need To Be Collected` | Order amount + late fee still due |
| `Total Collected` | Cash collected on those invoices |
| `Gross Pending Amount` | Pending balance + late fee still due |
| `Overpayment Credit` | Cash received above the order amount |
| `Net Pending Balance` | Gross pending − overpayment credit, never below 0 |

## Block 6: Entry-day cash

| Column | Meaning |
|---|---|
| `Entry-Day Cash Principal` | Principal part of cash, by the day the entry was posted (midnight rule) |
| `Entry-Day Cash Late Fine` | Late-fee part, capped at 0.3% × days late |
| `Entry-Day Cash Total Received` | Sum of the two (duplicate entries excluded) |
