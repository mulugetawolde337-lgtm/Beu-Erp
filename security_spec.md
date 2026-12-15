# BEU ERP Phase 1 — Firestore Security Specification

## 1. Data Invariants
1. **Authenticated Identity**: Unauthenticated requests must be denied across all ERP collections (`users`, `admins`, `products`, `serial_units`, `stock_movements`, `audit_logs`).
2. **RBAC Anti-Privilege-Escalation & Controlled Registration**:
   - Public users who sign up can only create a strictly inactive pending record (`isActive: false`, `role: 'Warehouse Employee'`) and CANNOT access ERP data (`products`, `serial_units`, `stock_movements`, `audit_logs`) until activated and assigned a role by a `Super Administrator`.
   - Only an existing active `Super Administrator` can activate accounts, assign roles, or register active employee accounts, or the server-verified initial bootstrap administrator (`siketjobs1@gmail.com` with `email_verified == true`) can create only their initial `Super Administrator` record.
   - Users can never change their own `role` or `isActive` status, and no user may downgrade or deactivate `siketjobs1@gmail.com`.
3. **Inventory & Warehouse Integrity**:
   - Only authorized roles (`Super Administrator`, `General Manager`, `Warehouse Manager`, `Warehouse Employee`) can write to `products`, `serial_units`, and `stock_movements`.
   - `Salesperson`, `Sales Manager`, and `Accountant` have read access to inventory/serial units, and can only reserve/release or view reports as permitted.
   - `stock_movements` and `audit_logs` are strictly **append-only** (no updates, no deletes — permanent deletion of financial or inventory movements is forbidden).
4. **Serial Number Uniqueness & Path Hardening**:
   - All document IDs (`productId`, `serialId`, `movementId`, `logId`, `userId`) must match `^[a-zA-Z0-9_\\-]+$` and length `<= 128`.
   - Every string field has explicit `.size()` bounds; numeric quantities (`quantityOnHand`, `quantityReserved`) must be `>= 0` and `quantityReserved <= quantityOnHand`.
5. **PII Isolation**:
   - User profiles (`/users/{userId}`) containing `email` can only be `get`/`list` by the profile owner or `Super Administrator` / `General Manager`.

## 2. The "Dirty Dozen" Payloads (Expected: PERMISSION_DENIED)
1. Unauthenticated read on `/products` -> DENIED.
2. Public self-registration on `/users/{uid}` claiming `isActive: true` or `role: 'Super Administrator'` -> DENIED.
3. Self-escalation on `/users/{uid}` update changing `role` from `"Warehouse Employee"` to `"Super Administrator"` -> DENIED.
4. Attempting to downgrade or deactivate `siketjobs1@gmail.com` on `/users/{uid}` -> DENIED.
4. Non-owner reading another employee's `/users/{otherUid}` PII document as a `Salesperson` -> DENIED.
5. `Salesperson` attempting to create or delete a `/products/{id}` record -> DENIED.
6. Writing a `/products/{id}` document with shadow field `isVerifiedAdmin: true` -> DENIED (`hasOnly` check).
7. Writing a `/products/{id}` with `quantityOnHand: -5` or `quantityReserved > quantityOnHand` -> DENIED.
8. Writing a `/products/{id}` with oversized `name` (`> 160` chars) or oversized ID (`> 128` chars) -> DENIED.
9. Attempting to `update` or `delete` an immutable `/stock_movements/{id}` ledger entry -> DENIED.
10. Attempting to `update` or `delete` an immutable `/audit_logs/{id}` record -> DENIED.
11. Creating a `/stock_movements/{id}` where `performedByUid != request.auth.uid` (identity spoofing) -> DENIED.
12. Creating a `/products/{id}` with client-forged `createdAt` timestamp != `request.time` -> DENIED.
