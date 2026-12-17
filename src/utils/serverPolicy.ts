import type { ActiveView, UserRole } from '../types/erp.ts';

export const SUPER_ADMIN_ROLE: UserRole = 'Super Administrator' as UserRole;

export const VALID_USER_ROLES: ReadonlyArray<UserRole> = [
  'Super Administrator' as UserRole,
  'General Manager' as UserRole,
  'Sales Manager' as UserRole,
  'Salesperson' as UserRole,
  'Warehouse Manager' as UserRole,
  'Warehouse Employee' as UserRole,
  'Accountant' as UserRole,
];

export interface RolePermissions {
  canRegisterProduct: boolean;
  canEditProduct: boolean;
  canReceiveStock: boolean;
  canTransferStock: boolean;
  canAdjustStock: boolean;
  canReserveStock: boolean;
  canViewPurchaseCosts: boolean;
  canExportReports: boolean;
  canManageUsers: boolean;
  canManageCompany: boolean;
  canViewAuditLogs: boolean;
  canViewImports: boolean;
  canManageImports: boolean;
  canViewSales: boolean;
  canRegisterSales: boolean;
  canReassignSeller: boolean;
  canRecordPayments: boolean;
  canManageExpenses: boolean;
  canViewFinance: boolean;
}

export const ROLE_PERMISSION_MATRIX: Record<UserRole, RolePermissions> = {
  'Super Administrator': {
    canRegisterProduct: true,
    canEditProduct: true,
    canReceiveStock: true,
    canTransferStock: true,
    canAdjustStock: true,
    canReserveStock: true,
    canViewPurchaseCosts: true,
    canExportReports: true,
    canManageUsers: true,
    canManageCompany: true,
    canViewAuditLogs: true,
    canViewImports: true,
    canManageImports: true,
    canViewSales: true,
    canRegisterSales: true,
    canReassignSeller: true,
    canRecordPayments: true,
    canManageExpenses: true,
    canViewFinance: true,
  },
  'General Manager': {
    canRegisterProduct: true,
    canEditProduct: true,
    canReceiveStock: true,
    canTransferStock: true,
    canAdjustStock: true,
    canReserveStock: true,
    canViewPurchaseCosts: true,
    canExportReports: true,
    canManageUsers: false,
    canManageCompany: true,
    canViewAuditLogs: true,
    canViewImports: true,
    canManageImports: true,
    canViewSales: true,
    canRegisterSales: true,
    canReassignSeller: true,
    canRecordPayments: true,
    canManageExpenses: true,
    canViewFinance: true,
  },
  'Warehouse Manager': {
    canRegisterProduct: true,
    canEditProduct: true,
    canReceiveStock: true,
    canTransferStock: true,
    canAdjustStock: true,
    canReserveStock: true,
    canViewPurchaseCosts: false,
    canExportReports: true,
    canManageUsers: false,
    canManageCompany: false,
    canViewAuditLogs: false,
    canViewImports: true,
    canManageImports: true,
    canViewSales: true,
    canRegisterSales: false,
    canReassignSeller: false,
    canRecordPayments: false,
    canManageExpenses: false,
    canViewFinance: false,
  },
  'Warehouse Employee': {
    canRegisterProduct: true,
    canEditProduct: false,
    canReceiveStock: true,
    canTransferStock: true,
    canAdjustStock: false,
    canReserveStock: false,
    canViewPurchaseCosts: false,
    canExportReports: false,
    canManageUsers: false,
    canManageCompany: false,
    canViewAuditLogs: false,
    canViewImports: true,
    canManageImports: false,
    canViewSales: true,
    canRegisterSales: false,
    canReassignSeller: false,
    canRecordPayments: false,
    canManageExpenses: false,
    canViewFinance: false,
  },
  'Sales Manager': {
    canRegisterProduct: false,
    canEditProduct: false,
    canReceiveStock: false,
    canTransferStock: false,
    canAdjustStock: false,
    canReserveStock: true,
    canViewPurchaseCosts: false,
    canExportReports: true,
    canManageUsers: false,
    canManageCompany: false,
    canViewAuditLogs: false,
    canViewImports: false,
    canManageImports: false,
    canViewSales: true,
    canRegisterSales: true,
    canReassignSeller: true,
    canRecordPayments: true,
    canManageExpenses: false,
    canViewFinance: false,
  },
  Salesperson: {
    canRegisterProduct: false,
    canEditProduct: false,
    canReceiveStock: false,
    canTransferStock: false,
    canAdjustStock: false,
    canReserveStock: true,
    canViewPurchaseCosts: false,
    canExportReports: false,
    canManageUsers: false,
    canManageCompany: false,
    canViewAuditLogs: false,
    canViewImports: false,
    canManageImports: false,
    canViewSales: true,
    canRegisterSales: true,
    canReassignSeller: false,
    canRecordPayments: false,
    canManageExpenses: false,
    canViewFinance: false,
  },
  Accountant: {
    canRegisterProduct: false,
    canEditProduct: false,
    canReceiveStock: false,
    canTransferStock: false,
    canAdjustStock: false,
    canReserveStock: false,
    canViewPurchaseCosts: true,
    canExportReports: true,
    canManageUsers: false,
    canManageCompany: false,
    canViewAuditLogs: true,
    canViewImports: true,
    canManageImports: false,
    canViewSales: true,
    canRegisterSales: false,
    canReassignSeller: false,
    canRecordPayments: true,
    canManageExpenses: true,
    canViewFinance: true,
  },
};

export function getPermissionsForRole(role: UserRole | undefined, isActive = true): RolePermissions {
  if (!role || !isActive) {
    return {
      canRegisterProduct: false,
      canEditProduct: false,
      canReceiveStock: false,
      canTransferStock: false,
      canAdjustStock: false,
      canReserveStock: false,
      canViewPurchaseCosts: false,
      canExportReports: false,
      canManageUsers: false,
      canManageCompany: false,
      canViewAuditLogs: false,
      canViewImports: false,
      canManageImports: false,
      canViewSales: false,
      canRegisterSales: false,
      canReassignSeller: false,
      canRecordPayments: false,
      canManageExpenses: false,
      canViewFinance: false,
    };
  }
  return ROLE_PERMISSION_MATRIX[role] ?? ROLE_PERMISSION_MATRIX['Warehouse Employee'];
}

export function validateEmailFormat(email: string): boolean {
  const trimmed = email.trim();
  if (trimmed.length < 5 || trimmed.length > 200) return false;
  return /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(trimmed);
}

export function isInitialAdminAccount(params: {
  role: UserRole;
  createdByUid?: string;
}): boolean {
  return params.role === SUPER_ADMIN_ROLE && !params.createdByUid;
}

export type UserMutationCheckResult =
  | { allowed: true }
  | {
      allowed: false;
      code:
        | 'UNAUTHORIZED_ROLE'
        | 'CANNOT_MODIFY_SELF'
        | 'CANNOT_MODIFY_BOOTSTRAP_ADMIN';
    };

export function canCreateEmployeeAccount(
  actorRole: UserRole | undefined,
  actorIsActive: boolean,
): boolean {
  const perms = getPermissionsForRole(actorRole, actorIsActive);
  return perms.canManageUsers;
}

export function canModifyTargetUser(params: {
  actorUid: string;
  actorRole: UserRole | undefined;
  actorIsActive: boolean;
  targetUid: string;
  targetEmail?: string;
  targetRole?: UserRole;
  targetCreatedByUid?: string;
}): UserMutationCheckResult {
  const perms = getPermissionsForRole(params.actorRole, params.actorIsActive);
  if (!perms.canManageUsers) {
    return { allowed: false, code: 'UNAUTHORIZED_ROLE' };
  }
  if (params.actorUid === params.targetUid) {
    return { allowed: false, code: 'CANNOT_MODIFY_SELF' };
  }
  if (params.targetRole === SUPER_ADMIN_ROLE && !params.targetCreatedByUid) {
    return { allowed: false, code: 'CANNOT_MODIFY_BOOTSTRAP_ADMIN' };
  }
  return { allowed: true };
}

export function sanitizeCompanyLogoUrl(raw: string): string {
  const trimmed = raw.trim().slice(0, 500);
  if (!trimmed) return '';
  if (trimmed.startsWith('/') && !trimmed.startsWith('//')) {
    return trimmed;
  }
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol === 'https:') {
      return trimmed;
    }
    if (
      parsed.protocol === 'http:' &&
      (parsed.hostname === 'localhost' || parsed.hostname === '127.0.0.1')
    ) {
      return trimmed;
    }
    return '';
  } catch {
    return '';
  }
}

export function validateCompanyLogoUrl(raw: string): boolean {
  const trimmed = raw.trim();
  if (!trimmed) return true;
  return sanitizeCompanyLogoUrl(trimmed).length > 0;
}

export function isValidOptionalCompanyEmail(raw: string): boolean {
  const trimmed = raw.trim();
  if (!trimmed) return true;
  return validateEmailFormat(trimmed);
}

export function resolveEntryRoute(params: {
  orgConfigured: boolean;
  isAuthenticated: boolean;
  pathname: string;
}): 'landing' | 'signin' | 'setup' | 'app' {
  const normalizedPath = params.pathname.replace(/\/+$/, '') || '/';
  if (params.isAuthenticated) {
    if (!params.orgConfigured && normalizedPath === '/setup') {
      return 'setup';
    }
    return 'app';
  }
  if (normalizedPath === '/setup') {
    return !params.orgConfigured ? 'setup' : 'landing';
  }
  if (normalizedPath === '/signin' || normalizedPath === '/login') {
    return 'signin';
  }
  return 'landing';
}

export function canViewUsersDirectory(role: UserRole | undefined): boolean {
  return (
    role === 'Super Administrator' ||
    role === 'General Manager' ||
    role === 'Sales Manager' ||
    role === 'Warehouse Manager' ||
    role === 'Accountant'
  );
}

export function canAccessView(
  view: ActiveView,
  role: UserRole | undefined,
  permissions: RolePermissions,
  isLocalMode = false,
): boolean {
  if (!role) return false;
  switch (view) {
    case 'dashboard':
    case 'stock_overview':
    case 'inventory':
    case 'serials':
    case 'warranty_service':
      return true;
    case 'movements':
      return (
        permissions.canReceiveStock ||
        permissions.canTransferStock ||
        permissions.canAdjustStock ||
        permissions.canViewFinance
      );
    case 'reports':
      return permissions.canExportReports;
    case 'phase2_imports':
      return permissions.canManageImports || permissions.canViewFinance;
    case 'phase3_sales':
      return permissions.canRegisterSales || permissions.canViewFinance;
    case 'phase4_finance':
      return permissions.canViewFinance;
    case 'dashboard_drilldown':
      return (
        role === 'Super Administrator' ||
        role === 'General Manager' ||
        role === 'Accountant'
      );
    case 'activity':
      return role === 'Super Administrator' || role === 'General Manager';
    case 'users':
      return role === 'Super Administrator' || role === 'General Manager';
    case 'admin_backup':
      return role === 'Super Administrator' && !isLocalMode;
    default:
      return false;
  }
}
