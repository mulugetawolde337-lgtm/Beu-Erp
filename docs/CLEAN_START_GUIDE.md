# BEU ERP — Clean Production Start (No Demo Warehouses / Demo Users / Starter Catalog)

When launching a **real production Supabase project** (rather than a demo/throwaway pilot):

1. **Migrations `001`–`012`**: Migration `001` seeds three convenience warehouses (`KALITI`, `BOLE`, `ADAMA`) only. Zero demo users, zero starter products, zero sample customers, and zero sample invoices exist in Supabase Postgres.
2. **One-line Clean Start (removes `KALITI` / `BOLE` / `ADAMA` and sets your real primary warehouse)** in Supabase SQL Editor:
   ```sql
   SELECT public.clean_start_production_workspace('CLEAN-START-BEU-ERP', 'HQ-WH', 'Company Central Warehouse', 'Addis Ababa');
   ```
   Or if you want zero pre-seeded warehouses altogether (before creating products):
   ```sql
   DELETE FROM public.warehouses WHERE code IN ('KALITI', 'BOLE', 'ADAMA') AND NOT EXISTS (SELECT 1 FROM public.stock_movements);
   ```
3. **Never seed starter catalog in Supabase mode**: The built-in starter catalog (`src/data/starterCatalog.ts`) and default `.local` demo accounts exist strictly in browser Local Offline Mode and are excluded from production Supabase builds (`FirstTimeSetupWizard` creates only your real company profile and first `super_admin` user).
4. **Before removing Local/Firebase completely after cutover**: Verify your Legacy Migration validation report matches counts & ETB totals, then delete `firebase-applet-config.json`, `src/lib/firebase.ts`, and `src/services/erpFirestore.ts`.
