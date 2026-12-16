# BEU ERP — Backup, Restore & `ERP_FIELD_ENCRYPTION_KEY` Offline Escrow Guide

Designed for the **Supabase Free Plan** pilot (no automatic backups, no PITR, 500 MB DB cap, 1 GB file storage cap, pauses after 1 week of inactivity).

---

## 1. Zero-Trust Backup Architecture

BEU ERP separates **data backups** from **decryption keys**:
- **In-app Manual Backups (`Admin > Backup`)**:
  - Calls the `SECURITY DEFINER` Postgres RPC `export_full_erp_backup_payload()` (restricted to `super_admin` with AAL2 MFA) so it reads all 32 `public` ERP tables directly on the server rather than relying on client table queries.
  - Encrypts the JSON payload in-browser using `RSA-OAEP` (2048-bit) + ephemeral `AES-256-GCM` before downloading `.enc.json`.
  - **What the in-app JSON export includes**: `companies`, `settings`, `chart_of_accounts`, `accounting_periods`, `warehouses`, `products`, `suppliers` (encrypted `phone_enc`/`bank_lc_enc`), `purchase_orders`, `purchase_order_lines`, `purchase_order_cost_lines`, `purchase_order_receipts`, `purchase_order_receipt_lines`, `letters_of_credit`, `customers` (encrypted `tin_enc`/`phone_enc`), `sales`, `sale_lines`, `payments`, `expenses`, `cash_bank_ledger`, `serial_numbers`, `stock_movements`, `credit_notes`, `credit_note_lines`, `journal_entries`, `journal_lines`, `delivery_notes`, `delivery_note_items`, `warranties`, `warranty_claims`, `service_records`, `invoice_sequences`, and `audit_log`.
  - **What the in-app JSON export excludes**: `auth.users` / `auth.mfa_factors` (logins, password hashes, TOTP secrets), `public.profiles`, `vault.secrets` (`ERP_FIELD_ENCRYPTION_KEY`), Postgres RPC/trigger/RLS definitions (re-created by migrations `001`–`017`), Storage bucket files, and `backup_history` / `migration_runs` / `auth_login_attempts`. Treat `pg_dump` as the complete disaster-recovery backup and in-app export as a fast logical snapshot.
  - Only the **RSA Public Key (SPKI PEM)** is saved in `public.settings`. Generate the RSA keypair **once**, store the Private Key PEM offline in two places immediately (it exists only in browser RAM when generated), and reuse the same Public Key for future backups.
- **Automated Daily Backups (GitHub Actions)**:
  - Runs `pg_dump --format=custom --no-owner --no-acl`, encrypts with an **`age` public key** (`BACKUP_AGE_PUBLIC_KEY`), shreds the temporary plaintext dump, and uploads `.dump.age` + `.sha256`.
  - Also pings `is_workspace_configured` every **3 days** to prevent Free-Plan auto-pause.

---

## 2. Offline Escrow of `ERP_FIELD_ENCRYPTION_KEY` (CRITICAL)

Customer TINs (`tin_enc`) and phone numbers (`phone_enc`) are encrypted in Postgres using `pgcrypto` symmetric AES-256 keyed by `erp_field_encryption_key` in Supabase Vault. **The key is never written into `.enc.json` backups or `public` schema tables** (though a full `pg_dump` that includes Supabase internal schemas could see `vault.secrets` if not excluded—our workflow dumps default schemas, and you must always keep your offline copy separate).
If you restore a backup into a new Supabase project **without** setting the exact same `ERP_FIELD_ENCRYPTION_KEY`, restored customers and suppliers will exist, **but their encrypted TIN/phone fields will remain unreadable (`NULL` on decrypt)**.

### Step-by-Step Offline Storage Procedure (Separate from Data Backups!)
1. **Generate a strong key once before pilot launch** (64 random hex characters):
   ```bash
   openssl rand -hex 32
   ```
2. **Store the key in two physical/offline locations completely separate from `.enc.json` / `.dump.age` backups**:
   - **Primary**: Company Password Manager (1Password / Bitwarden Vault shared strictly between Managing Director & IT Lead, tagged `BEU-ERP-FIELD-KEY`).
   - **Secondary (Offline Paper/Hardware Backup)**: Print or hand-write on a sealed laminated sheet stored in the company physical safe, plus an encrypted USB key kept off-site.
   - **NEVER** store `ERP_FIELD_ENCRYPTION_KEY` in the GitHub repository, Google Drive folder containing `.enc.json` backups, `.env` committed files, or chat messages.
3. **Load into the Production Supabase Project (SQL Editor)**:
   ```sql
   SELECT vault.create_secret('<PASTE_64_HEX_KEY_HERE>', 'erp_field_encryption_key', 'BEU ERP PII encryption key');
   ```

---

## 3. Setting Up GitHub Actions Daily Backups & Keep-Alive

1. Ensure the GitHub repository is **Private** and never paste `SUPABASE_DB_URL` or private keys into chat.
2. Generate an `age` keypair offline on a trusted admin workstation:
   ```bash
   age-keygen -o beu-backup-age-identity.txt
   ```
   - Store `beu-backup-age-identity.txt` (starts with `AGE-SECRET-KEY-1...`) offline alongside your RSA Private Key in two separate places (not in the repo).
   - Copy the **public key** (`age1...`).
3. Add these **GitHub Repository Secrets** (`Settings > Secrets and variables > Actions`):
   - `SUPABASE_URL`: `https://<project-ref>.supabase.co`
   - `SUPABASE_ANON_KEY`: your project `anon` key (used only for the read-only keep-alive RPC ping)
   - `SUPABASE_DB_URL`: Use the **Session Pooler** URI (`postgres://postgres.<ref>:<password>@aws-0-<region>.pooler.supabase.com:5432/postgres?sslmode=require`) from Supabase `Connect > Session pooler` (port **`5432`**, IPv4-compatible—do **not** use Transaction Pooler port `6543`, and avoid the IPv6-only direct `db.<ref>.supabase.co` URI because GitHub-hosted runners typically lack IPv6 routing).
   - `BACKUP_AGE_PUBLIC_KEY`: the `age1...` public key
4. Manually run **Workflow dispatch** once in GitHub Actions and inspect the run logs (do not assume it passed). Copy downloaded `.dump.age` artifacts to a second location (external drive or secondary storage) before the 30-day artifact retention expires, and check the Actions tab monthly (GitHub disables scheduled workflows after 60 days of repo inactivity).

---

## 4. Restoring Into a Clean / Test Supabase Project

### Option A: In-App Restore (`Admin > Backup > Restore Backup`)
1. Provision a clean/test Supabase project and run migrations `001` through `017` in the SQL Editor.
2. Provision the same `ERP_FIELD_ENCRYPTION_KEY` in the clean/test project's Supabase Vault **first**:
   ```sql
   SELECT vault.create_secret('<SAME_64_HEX_KEY>', 'erp_field_encryption_key', 'BEU ERP PII encryption key');
   ```
3. Bootstrap the first `super_admin` and log into the clean/test instance.
4. Open **Admin > Backup > Restore Backup**:
   - Select your `.enc.json` backup file and your offline **RSA Private Key PEM** (held in memory only during decryption, never persisted).
   - Click **Run Dry-Run Validation**. Inspect the validation report (`counts_before`, `counts_after`, `totals_after`, and `pii_records_decryptable`). Nothing is committed during dry-run.
   - Once validated, click **Commit Restore into Project** and inspect the final counts and ETB totals report.

### Option B: Restoring an `age`-Encrypted `pg_dump` Backup
1. Download the `.tar.gz.age` and `.sha256` artifacts from GitHub Actions and verify checksum:
   ```bash
   sha256sum -c beu-erp-2026-12-16T020000Z.tar.gz.age.sha256
   ```
2. Decrypt offline and extract using your escrowed `age` private key:
   ```bash
   age -d -i beu-backup-age-identity.txt -o restore.tar.gz beu-erp-2026-12-16T020000Z.tar.gz.age
   tar -xzf restore.tar.gz
   ```
3. On the clean/test Supabase project, ensure `pgcrypto` exists in `extensions`, restore `auth-data.dump` first (without `--clean`, so Supabase's managed `auth` schema DDL stays intact), then restore `public.dump`:
   ```bash
   pg_restore --data-only --no-owner --no-acl -d "$TEST_SUPABASE_DB_URL" beu-erp-*-auth-data.dump
   pg_restore --no-owner --no-acl --clean --if-exists --schema=public -d "$TEST_SUPABASE_DB_URL" beu-erp-*-public.dump
   ```
4. Configure Vault on the restored project (`erp_field_encryption_key` — never stored inside `.tar.gz.age` or `.enc.json`), then verify PII decryption and audit chain integrity:
   ```sql
   SELECT id, name, public.decrypt_pii(tin_enc) AS decrypted_tin
   FROM public.customers
   WHERE tin_enc IS NOT NULL
   LIMIT 5;

   SELECT * FROM public.verify_audit_chain();
   ```
   All rows with `tin_enc` must return non-null plaintext TIN values, and `verify_audit_chain()` must return `is_valid = true`.
