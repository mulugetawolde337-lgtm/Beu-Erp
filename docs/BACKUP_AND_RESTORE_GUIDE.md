# BEU ERP — Backup, Restore & `ERP_FIELD_ENCRYPTION_KEY` Offline Escrow Guide

Designed for the **Supabase Free Plan** pilot (no automatic backups, no PITR, 500 MB DB cap, 1 GB file storage cap, pauses after 1 week of inactivity).

---

## 1. Zero-Trust Backup Architecture

BEU ERP separates **data backups** from **decryption keys**:
- **In-app Manual Backups (`Admin > Backup`)**:
  - Uses hybrid public-key encryption (`RSA-OAEP` 2048-bit + ephemeral `AES-256-GCM`) inside the browser before downloading `.enc.json`.
  - Only the **RSA Public Key (SPKI PEM)** is saved in `public.settings`.
  - The **RSA Private Key (PKCS8 PEM)** is **never** stored in the database, browser `localStorage`, IndexedDB, or server logs.
- **Automated Daily Backups (GitHub Actions)**:
  - Runs `pg_dump --format=custom --no-owner --no-acl`, encrypts with an **`age` public key** (`BACKUP_AGE_PUBLIC_KEY`), shreds the temporary plaintext dump, and uploads `.dump.age` + `.sha256`.
  - Also pings `is_workspace_configured` every **3 days** to prevent Free-Plan auto-pause.

---

## 2. Offline Escrow of `ERP_FIELD_ENCRYPTION_KEY` (CRITICAL)

Customer TINs (`tin_enc`) and phone numbers (`phone_enc`) are encrypted in Postgres using `pgcrypto` symmetric AES-256 keyed by `erp_field_encryption_key` in Supabase Vault.
If you restore a database backup into a new Supabase project **without** setting the exact same `ERP_FIELD_ENCRYPTION_KEY`, restored customers and suppliers will exist, **but their encrypted TIN/phone fields will remain unreadable (`NULL` on decrypt)**.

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

1. Generate an `age` keypair offline on a trusted admin workstation:
   ```bash
   age-keygen -o beu-backup-age-identity.txt
   ```
   - Store `beu-backup-age-identity.txt` (starts with `AGE-SECRET-KEY-1...`) offline alongside your RSA Private Key (not in the repo).
   - Copy the **public key** (`age1...`).
2. Add these **GitHub Repository Secrets** (`Settings > Secrets and variables > Actions`):
   - `SUPABASE_URL`: `https://<project-ref>.supabase.co`
   - `SUPABASE_ANON_KEY`: your project `anon` key (used only for the read-only keep-alive RPC ping)
   - `SUPABASE_DB_URL`: Postgres connection string from Supabase `Project Settings > Database > Connection string` (URI with pooler or direct IPv6/IPv4 DB password)
   - `BACKUP_AGE_PUBLIC_KEY`: the `age1...` public key
3. Manually run **Workflow dispatch** once in GitHub Actions to verify both jobs succeed.

---

## 4. Restoring Into a Clean / Test Supabase Project

### Option A: In-App Restore (`Admin > Backup > Restore Backup`)
1. Provision a clean/test Supabase project and run migrations `001` through `009` in the SQL Editor.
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
1. Download the `.dump.age` and `.sha256` artifacts from GitHub Actions and verify checksum:
   ```bash
   sha256sum -c beu-erp-2026-12-16T020000Z.dump.age.sha256
   ```
2. Decrypt offline using your escrowed `age` private key:
   ```bash
   age -d -i beu-backup-age-identity.txt -o restore.dump beu-erp-2026-12-16T020000Z.dump.age
   ```
3. Restore into a **clean/test** Supabase Postgres URI (`pg_restore` into `public` schema):
   ```bash
   pg_restore --no-owner --no-acl --clean --if-exists -d "$TEST_SUPABASE_DB_URL" restore.dump
   ```
4. Configure Vault on the restored project (`erp_field_encryption_key`), then verify PII decryption:
   ```sql
   SELECT id, name, public.decrypt_pii(tin_enc) AS decrypted_tin
   FROM public.customers
   WHERE tin_enc IS NOT NULL
   LIMIT 5;
   ```
   All rows with `tin_enc` must return non-null plaintext TIN values, and `SELECT * FROM public.verify_audit_chain();` must return `is_valid = true`.
