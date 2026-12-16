import { UserRole } from '../types/erp';

export type DbUserRole =
  | 'super_admin'
  | 'general_manager'
  | 'sales_manager'
  | 'salesperson'
  | 'warehouse_manager'
  | 'warehouse_employee'
  | 'accountant';

const UI_TO_DB_ROLE: Record<UserRole, DbUserRole> = {
  [UserRole.SUPER_ADMIN]: 'super_admin',
  [UserRole.GENERAL_MANAGER]: 'general_manager',
  [UserRole.SALES_MANAGER]: 'sales_manager',
  [UserRole.SALESPERSON]: 'salesperson',
  [UserRole.WAREHOUSE_MANAGER]: 'warehouse_manager',
  [UserRole.WAREHOUSE_EMPLOYEE]: 'warehouse_employee',
  [UserRole.ACCOUNTANT]: 'accountant',
};

const DB_TO_UI_ROLE: Record<DbUserRole, UserRole> = {
  super_admin: UserRole.SUPER_ADMIN,
  general_manager: UserRole.GENERAL_MANAGER,
  sales_manager: UserRole.SALES_MANAGER,
  salesperson: UserRole.SALESPERSON,
  warehouse_manager: UserRole.WAREHOUSE_MANAGER,
  warehouse_employee: UserRole.WAREHOUSE_EMPLOYEE,
  accountant: UserRole.ACCOUNTANT,
};

export function mapUiRoleToDbRole(role: UserRole): DbUserRole {
  return UI_TO_DB_ROLE[role] ?? 'warehouse_employee';
}

export function mapDbRoleToUiRole(dbRole: string | null | undefined): UserRole {
  if (!dbRole) return UserRole.WAREHOUSE_EMPLOYEE;
  return DB_TO_UI_ROLE[dbRole as DbUserRole] ?? UserRole.WAREHOUSE_EMPLOYEE;
}

export function roleRequiresMfa(role: UserRole | DbUserRole | undefined): boolean {
  if (!role) return false;
  return (
    role === UserRole.SUPER_ADMIN ||
    role === UserRole.GENERAL_MANAGER ||
    role === UserRole.ACCOUNTANT ||
    role === 'super_admin' ||
    role === 'general_manager' ||
    role === 'accountant'
  );
}

export function roleCanViewCosts(role: UserRole | DbUserRole | undefined): boolean {
  if (!role) return false;
  return (
    role === UserRole.SUPER_ADMIN ||
    role === UserRole.GENERAL_MANAGER ||
    role === UserRole.ACCOUNTANT ||
    role === 'super_admin' ||
    role === 'general_manager' ||
    role === 'accountant'
  );
}
