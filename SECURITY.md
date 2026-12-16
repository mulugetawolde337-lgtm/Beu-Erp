# BEU ERP — Security Architecture & Data Isolation Model (Phase 1)

## 1. Core Principle: Server-Authoritative Backend
BEU ERP uses **Supabase (PostgreSQL + Auth + Edge Functions)** as the single source of truth.
- The browser client receives **only** `VITE_SUPABASE_URL` and the public `VITE_SUPABASE_ANON_KEY`.
- `SUPABASE_SERVICE_ROLE_KEY` and `ERP_FIELD_ENCRYPTION_KEY` are stored **exclusively** in Supabase Edge Function secrets / Supabase Vault and are never placed in frontend bundles, `VITE_*` variables, logs, or version control.
- All privilege checks, cost/ledger isolation, PII decryption, and tamper-evident audit logging are enforced inside PostgreSQL and server-side Edge Functions—never trusted to UI hiding alone.

## 2. Role Model (`profiles.role`)
Seven roles are stored in `public.profiles` (linked 1:1 with `auth.users`) with status `'active' | 'suspended'`:
1. `super_admin` (MFA TOTP required)
2. `general_manager` (MFA TOTP required)
3. `sales_manager`
4. `salesperson`
5. `warehouse_manager`
6. `warehouse_employee`
7. `accountant` (MFA TOTP required)

Database helper `public.current_role()` (`SECURITY DEFINER SET search_path = public`) resolves the authenticated caller's role **only** when `status = 'active'`. Suspended or unauthenticated callers resolve to `NULL` and are denied by default.

## 3. Row Level Security & Column/View Cost Isolation
`ENABLE ROW LEVEL SECURITY` and `FORCE ROW LEVEL SECURITY` are enabled on **every** table with explicit `REVOKE ALL` baseline grants:

| Table / View | `super_admin` / `general_manager` | `accountant` | `sales_manager` | `salesperson` | `warehouse_manager` | `warehouse_employee` |
|---|---|---|---|---|---|---|
| `products_public` (no cost cols) | R | R | R | R | R | R |
| `products_privileged` (with costs) | R | R | R | **DENIED (0 rows)** | R | **DENIED (0 rows)** |
| `products` base cost columns | Revoked from direct `SELECT` | Revoked | Revoked | **DENIED** | Revoked | **DENIED** |
| `serial_numbers_public` (no cost) | R | R | R | R | R | R |
| `serial_numbers_privileged` | R | R | R | **DENIED (0 rows)** | R | **DENIED (0 rows)** |
| `suppliers` / `purchase_orders` / `po_lines` | R / W | R | R | **DENIED** | R / W | **DENIED** |
| `customers` / `customers_public` | R / W | R | R / W | R / W | **DENIED** | **DENIED** |
| `sales` / `sale_lines` | R / W | R | R / W | Own R / W | Finalized R | Finalized R |
| `payments` | R / W | R / W | R / W | **DENIED** | **DENIED** | **DENIED** |
| `expenses` / `cash_bank_ledger` | R / W | R / W | **DENIED** | **DENIED** | **DENIED** | **DENIED** |
| `audit_log` | R (append-only) | R (append-only) | **DENIED** | **DENIED** | **DENIED** | **DENIED** |

**Wire-level isolation:** `purchase_cost_etb`, `landed_cost_etb`, `unit_cost_etb`, and `serial_numbers.purchase_cost_etb` are revoked from direct `SELECT` for `authenticated`. `salesperson` and `warehouse_employee` query `products_public` / `serial_numbers_public` (which contain zero cost columns), and `products_privileged` / `serial_numbers_privileged` return 0 rows for those roles.

## 4. Authentication, MFA, Rate Limiting & Client PIN Lock
- **Email or Phone Sign-In**: Staff can authenticate via work email or E.164/Ethiopian phone number (`+251...`).
- **Admin-Only Provisioning (`staff-admin` Edge Function)**: Only an active `super_admin` (verified via JWT + DB profile + AAL2 MFA when enrolled) can create staff, modify roles/status, or reset passwords. Self-modification and downgrading/suspending the founding `super_admin` are blocked server-side.
- **Forced First-Login Password Change**: Newly created and reset staff accounts default to `must_change_password = true`, forcing an immediate password update before workspace entry.
- **Mandatory TOTP MFA**: `super_admin`, `general_manager`, and `accountant` must enroll and verify an authenticator TOTP factor (`aal2`) via `MfaGateScreen`.
- **Login Rate Limiting**: Exponential client backoff + server-side `check_and_record_login_attempt()` RPC hashing identifiers with SHA-256 and locking for 5 minutes after 5 consecutive failures.
- **Session Inactivity Timeout & App PIN Lock**: 15 minutes of inactivity automatically locks the app with the user's 4–8 digit App PIN (or signs out if no PIN is configured).
- **Encrypted Role-Scrubbed Local Cache**: Offline cache snapshots are encrypted via Web Crypto (`PBKDF2` SHA-256 100,000 iterations + `AES-GCM` 256-bit) derived from the user's PIN. Before encryption, `sanitizeCachedWorkspaceForRole()` strips purchase costs, suppliers, imports, expenses, and ledgers for restricted roles. **5 consecutive failed PIN attempts permanently wipe all cached data and sign the user out.**

## 5. Field-Level PII Encryption (`pgcrypto`)
Sensitive customer/supplier/staff fields (`tin_enc`, `phone_enc`, `bank_lc_enc`, `national_id_enc`) are encrypted at rest using `pgcrypto` AES-256 (`encrypt_pii` / `decrypt_pii`), reading the key from Supabase Vault (`erp_field_encryption_key`).

## 6. Tamper-Evident Audit Hash Chain (`audit_log`)
- `UPDATE`, `DELETE`, and `TRUNCATE` are revoked for all roles and additionally blocked by trigger `trg_audit_log_no_update_delete`.
- Every `INSERT` runs inside an advisory-locked `BEFORE INSERT` trigger (`trg_audit_log_hash_chain`) that links `prev_hash` to the prior row's `row_hash` and computes `row_hash = sha256(prev_hash || canonical row fields)`.
- `verify_audit_chain()` recalculates every hash sequentially from `GENESIS` and alerts on any missing sequence, broken link, or modified payload.
- Database triggers and Edge Functions automatically log logins, logouts, MFA enrollment/verification, password updates, role/status changes, product price/cost edits, deletions, discount approvals, accounting period locks, PIN lock/wipe events, and backups.

## 7. Hosting Security Headers
`server.ts` enforces `X-Content-Type-Options: nosniff`, `Referrer-Policy: strict-origin-when-cross-origin`, `Permissions-Policy`, `Content-Security-Policy`, and in production adds `X-Frame-Options: SAMEORIGIN`, `frame-ancestors 'self'`, and HSTS.
