# BEU ERP — Demo Company Seed & Evaluation Guide

> **Evaluation / Development Only.**  
> Never execute these scripts against a production workspace. All entities, brands, companies, contacts, emails (`.invalid`), and TIN numbers (`0000000001`–`0000000020`) are strictly fictional.

---

## Files in `supabase/demo/`

| File | Purpose |
| :--- | :--- |
| `seed_demo_company.sql` | Provisions **SunVolt Power & Hydraulics PLC (DEMO)**, 7 role-based demo staff users with random one-time passwords, and 6 calendar months of realistic importer operations routed through real server RPCs and triggers, followed by an automated consistency & reconciliation report. |
| `reset_demo_database.sql` | Dev-only reset script. Refuses unless `settings.demo_mode = true`. Uses `SET LOCAL session_replication_role = replica` inside a single transaction to truncate all operational/config tables (preserving `chart_of_accounts`), remove `is_demo_account = true` demo auth users, reset `_demo_business_date()` / `_demo_business_ts()`, and restore default warehouses. |
| `README.md` | Setup instructions, safety/date-override documentation, and a one-page screen-by-screen walkthrough. |

These scripts live outside `supabase/migrations/` and are never invoked by the client application.

---

## Safety Guards & Idempotency

1. **Non-Demo Protection**: `seed_demo_company.sql` refuses immediately if any non-demo operational rows, non-demo staff profiles, or non-`(DEMO)` companies exist, or if `settings` exists with `demo_mode <> true`. It sets `settings.demo_mode = true` automatically only on an empty database.
2. **Row Tagging**: Seeded company name ends with `(DEMO)`, staff auth accounts carry `raw_user_meta_data.is_demo_account = true`, operational records carry `DEMO-` `legacy_id` tags, and demo journal entries are marked `is_test_data = true`.
3. **Idempotency**: Running `seed_demo_company.sql` a second time detects the existing demo dataset, skips creation cleanly, and re-runs the full validation & reporting block with zero duplicate rows.
4. **Reset Guard**: `reset_demo_database.sql` refuses to run unless `settings.demo_mode = true`.

---

## How to Run

### Prerequisites
- Migrations `001` through `023` must already be applied on the target Supabase/PostgreSQL database.
- The database must be empty (or already hold only a prior demo seed).

### 1. Seed the Demo Company

Using `psql`:
```bash
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/demo/seed_demo_company.sql
```

Or paste the full contents of `supabase/demo/seed_demo_company.sql` into the **Supabase Dashboard → SQL Editor** and run it (the script avoids `psql`-only backslash commands).

**Important — Save the One-Time Staff Passwords:**  
No passwords are stored or hardcoded. The script generates a CSPRNG one-time password for each of the 7 roles and prints them **once** in the `NOTICE` output (`=== DEMO STAFF ONE-TIME CREDENTIALS ===`):

| Role | Email | MFA Policy |
| :--- | :--- | :--- |
| `super_admin` | `owner.demo@sunvolt-demo.invalid` | TOTP MFA required on login (`requires_mfa_role`) |
| `general_manager` | `gm.demo@sunvolt-demo.invalid` | TOTP MFA required on login |
| `sales_manager` | `salesmgr.demo@sunvolt-demo.invalid` | TOTP MFA required on login |
| `salesperson` | `sales.demo@sunvolt-demo.invalid` | Password login |
| `warehouse_manager` | `whmgr.demo@sunvolt-demo.invalid` | TOTP MFA required on login |
| `warehouse_employee` | `whstaff.demo@sunvolt-demo.invalid` | Password login |
| `accountant` | `finance.demo@sunvolt-demo.invalid` | TOTP MFA required on login |

### 2. Reset the Demo Database (Dev-Only)

Using `psql`:
```bash
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/demo/reset_demo_database.sql
```

Or run `supabase/demo/reset_demo_database.sql` in the Supabase SQL Editor. Re-run `seed_demo_company.sql` anytime afterward for a fresh demo state.

---

## Historical Business Date Mechanism (`_demo_business_date` / `demo_mode`)

Production RPCs enforce `CURRENT_DATE` / `now()` on posting dates, GRNs, warranties, claims, and service records so users cannot backdate live transactions. To replay 6 months of realistic history through the **real** server RPCs:

1. `seed_demo_company.sql` defines `public._demo_business_date()` and `public._demo_business_ts()`, which read `current_setting('app.demo_business_date', true)` **only when `public.settings.demo_mode = true` AND the session setting is non-empty**. Otherwise they return `CURRENT_DATE` / `now()`.
2. Before `COMMIT`, `seed_demo_company.sql` clears `app.demo_business_date` and restores native `DEFAULT now()` on all table `created_at` columns.
3. Both `reset_demo_database.sql` and `clean_start_production_workspace(...)` set `settings.demo_mode = false`, clear `app.demo_business_date`, and redefine `_demo_business_date()` / `_demo_business_ts()` to pure `CURRENT_DATE` / `now()` before production go-live.

Stated Demo FX Header Rates used during seeding: `USD/ETB = 125.00`, `EUR/ETB = 135.00`, `CNY/ETB = 17.40`, `AED/ETB = 34.05`.

---

## One-Page Demo Walkthrough (Screen by Screen)

| Screen | What to Inspect in the Demo |
| :--- | :--- |
| **Dashboard (`DashboardView`)** | Switch period selector to **This Month (MTD)** and **This Year (YTD)**: Revenue, COGS, Operating Expenses, Net Profit, and Cash & Bank match the Journal P&L & GL exactly. Inspect the 6-month trend: **2 months ago (`Month -2`) deliberately shows a red Loss** (~780k ETB OpEx vs light seasonal sales). Verify **Low Stock** (3+ items: `KLT-DG500C`, `HYD-CP40`, `ABP-ATS400`), **Out of Stock** (`SNV-SH15`), **Overdue AR**, and **Expiring Warranties** widgets. |
| **Inventory (`InventoryView`)** | ~30 fictional products across Diesel/Petrol/Dual-Fuel/Solar-Hybrid generators (2.5–500 kVA), Centrifugal/Submersible/Booster pumps, and Non-Serialized parts (ATS panels, filters, engine oil, cables, AVR). Check kVA/kW ratings, fuel types, weights, warranty months, realistic 15–30% margins, and low/zero-stock badges. |
| **Stock Overview (`StockOverviewView`)** | Filter across all 3 warehouses (**Kaliti Main Hub**, **Bole Showroom**, **Adama Depot**). Verify non-negative warehouse balances, reserved vs available counts, and low/out-of-stock highlights (`SNV-SH15` at `0`, `KLT-DG500C` at `1`, `HYD-CP40` & `ABP-ATS400` at `2`). |
| **Serial Units (`SerialUnitsView`)** | Inspect unit lifecycles across statuses: `in_stock`, `sold` (all linked to finalized invoices), `reserved` (3 units held by active quotations), `damaged` (`1` centrifugal pump `HYD-CP20` damaged in Kaliti with inventory write-off), and `returned` (`1` `VMX-DG20S` restocked via Credit Note #1). |
| **Movements (`MovementsView`)** | Trace PO receipts (`Purchase In`), inter-warehouse `Transfer` legs between Kaliti, Bole Showroom, and Adama Depot, `Sale Out` deductions, `Credit Note Return`, `Damaged Write-Off`, and `Service Parts Out`. |
| **Imports & Suppliers (`ImportsSuppliersView`)** | **5 foreign/local suppliers** (`CN_USD`, `CN_CNY`, `UAE_AED`, `EU_EUR`, `ET_ETB`) and **8 POs across every state**: `Received` (PO-1..4 incl. **PO-1 split into 2 partial GRNs** and **PO-3 weight-allocated landed cost**), `Partially Received` (**PO-5**), `Customs Clearance` (**PO-6**), `In Transit` (**PO-7**), and `Ordered` (**PO-8**). Check **PO-1 partial USD settlement (`160,000 USD` @ `127.80`)** showing a realized **FX Loss (`6400`)**, **PO-2 CNY partial payment** showing an **FX Gain**, landed-cost lines (`freight`, `duty`, `clearing`, `port`), and **2 Letters of Credit** (`LC-DEMO-001` utilized w/ bank margin; `LC-DEMO-002` opened expiring in ~22 days). |
| **Sales & Customers (`SalesCustomersView`)** | **20 customers** (Corporate, Government, Individual) with credit limits; **C01 & C07** hold **overdue invoices** (>30 days past due). Review **72 finalized invoices** across 6 months attributed to 3 sellers (`owner`/GM, Sales Manager, Salesperson), partial & full **Cash/Bank/Mobile Money/Cheque** payments, **2 manager-approved discounts** (8% & 10% in Month `-3` & `-1`), **1 rejected 12% discount draft** (cancelled), **10 open quotations** (1 pending 7.5% discount approval, 3 holding reserved serials), and **2 Credit Notes with restock** (1 serialized `VMX-DG20S`, 1 non-serialized `ABP-ATS160`). |
| **Warranty, Service & Delivery (`WarrantyServiceDeliveryView`)** | **12 Delivery Notes** across `prepared`, `dispatched`, and `delivered` states (including partial delivery + remaining balance). **Warranties** expiring in **~30 days** (`VMX-PG25`) and **~60 days** (`VMX-PG35`), **2 Warranty Claims** (1 resolved **`replaced`** with replacement unit `VMX-DG40S` + `5100`/`1400` JE; 1 **`under_review`**), and **3 Service Records** consuming spare parts (`ABP-FLTK`, `ABP-OIL20`, `ABP-AVR10`) plus **3 maintenance-due** scheduled reminders. |
| **Finance & Accounting (`FinanceAccountingView`)** | Inspect the **Opening Capital** (`45M ETB`: Bank `42M`, Cash `3M`), **Journal Entries** (`Sales`, `COGS`, `Receipts`, `Purchase VAT`, `FX Variance`, `Credit Notes`, `Expenses`, `Warranty/Service`, `Damaged Write-Off`), **Expenses** across all 8 categories every month (Month `-2` loss visibility), and **Cash & Bank Ledger** movements. |
| **Reports (`ReportsView`)** | Verify **Trial Balance** (`Debits = Credits`), **Balance Sheet** (`Assets = Liabilities + Equity`), **P&L** (switch to Month `-2` to inspect Net Loss vs rebounding Month `-1`/Current Month), **Inventory Valuation** (`Subledger = GL 1400`, zero variance), and run **10-Point Accounting Reconciliation** (`RECONCILED`, `0.00` variance across every subledger). |
| **Users & Roles / Activity Feed / Backup (`UsersRolesView`, `ActivityFeedView`, `AdminBackupRestoreView`)** | Inspect all 7 staff accounts (`super_admin` through `accountant`), verify the cryptographic **Audit Hash Chain** (`verify_audit_chain()` valid across all events), and test encrypted backup/export inspection without touching production. |
