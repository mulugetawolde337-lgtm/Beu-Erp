import { useState } from 'react';
import {
  Building2,
  Check,
  CheckCircle2,
  Copy,
  KeyRound,
  Shield,
  ShieldAlert,
  ShieldCheck,
  UserPlus,
  X,
} from 'lucide-react';
import {
  ALL_USER_ROLES,
  AuditLog,
  CompanyProfile,
  Language,
  UserProfile,
  UserRole,
} from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import { ROLE_PERMISSION_MATRIX, RolePermissions } from '../utils/rbac';
import { canModifyTargetUser, isInitialAdminAccount } from '../utils/authSecurity';
import { scrollToTop, useScrollToFeedback } from '../utils/scrollFeedback';
import type { AuditChainVerificationResult } from '../services/supabaseAuth';
import { mapEmployeeProvisionError } from '../utils/supabaseAuthSecurity';

export interface OneTimeCredentialHandoff {
  displayName: string;
  contact: string;
  role: UserRole;
  temporaryPassword: string;
}

interface UsersRolesViewProps {
  language: Language;
  company: CompanyProfile;
  currentUser: UserProfile;
  users: UserProfile[];
  auditLogs: AuditLog[];
  permissions: RolePermissions;
  onOpenCompanySettings: () => void;
  onOpenCreateEmployee: () => void;
  onUpdateUserRole: (
    targetUser: UserProfile,
    role: UserRole,
    department: string,
    isActive: boolean,
  ) => Promise<void>;
  onResetEmployeeAccess: (targetUser: UserProfile) => Promise<string | void>;
  onVerifyAuditChain?: () => Promise<AuditChainVerificationResult>;
  oneTimeCredentialHandoff?: OneTimeCredentialHandoff | null;
  onDismissOneTimeCredentialHandoff?: () => void;
  externalNotice?: string | null;
  onClearExternalNotice?: () => void;
}

type TabId = 'team' | 'matrix' | 'audit';

export function UsersRolesView({
  language,
  company,
  currentUser,
  users,
  auditLogs,
  permissions,
  onOpenCompanySettings,
  onOpenCreateEmployee,
  onUpdateUserRole,
  onResetEmployeeAccess,
  onVerifyAuditChain,
  oneTimeCredentialHandoff = null,
  onDismissOneTimeCredentialHandoff,
  externalNotice,
  onClearExternalNotice,
}: UsersRolesViewProps) {
  const [tab, setTab] = useState<TabId>('team');
  const [pendingChange, setPendingChange] = useState<{
    user: UserProfile;
    role: UserRole;
    isActive: boolean;
  } | null>(null);
  const [pendingResetUser, setPendingResetUser] = useState<UserProfile | null>(null);
  const [copiedPassword, setCopiedPassword] = useState(false);
  const [statusNotice, setStatusNotice] = useState<string | null>(null);
  const [errorNotice, setErrorNotice] = useState<string | null>(null);
  const feedbackRef = useScrollToFeedback<HTMLDivElement>(
    statusNotice,
    externalNotice,
    errorNotice,
  );
  const [saving, setSaving] = useState(false);
  const [verifyingChain, setVerifyingChain] = useState(false);
  const [chainResult, setChainResult] = useState<AuditChainVerificationResult | null>(null);

  const handleCopyTempPassword = async (password: string) => {
    try {
      await navigator.clipboard.writeText(password);
      setCopiedPassword(true);
      setTimeout(() => setCopiedPassword(false), 2500);
    } catch {
      // Clipboard API unavailable; admin can copy manually
    }
  };

  const handleVerifyChain = async () => {
    if (!onVerifyAuditChain) return;
    setVerifyingChain(true);
    setErrorNotice(null);
    try {
      const res = await onVerifyAuditChain();
      setChainResult(res);
    } catch (err) {
      setErrorNotice(err instanceof Error ? err.message : t(language, 'errPermissionDenied'));
    } finally {
      setVerifyingChain(false);
    }
  };

  const confirmChange = async () => {
    if (!pendingChange) return;
    setSaving(true);
    setErrorNotice(null);
    setStatusNotice(null);
    try {
      await onUpdateUserRole(
        pendingChange.user,
        pendingChange.role,
        pendingChange.user.department || 'Operations',
        pendingChange.isActive,
      );
      setPendingChange(null);
    } catch (err) {
      setErrorNotice(err instanceof Error ? err.message : t(language, 'errNoPermission'));
    } finally {
      setSaving(false);
    }
  };

  const confirmResetAccess = async () => {
    if (!pendingResetUser) return;
    setSaving(true);
    setErrorNotice(null);
    setStatusNotice(null);
    try {
      const tempPassword = await onResetEmployeeAccess(pendingResetUser);
      if (typeof tempPassword === 'string' && tempPassword) {
        setStatusNotice(
          `${t(language, 'localResetTempPasswordNotice')} ${tempPassword} (${pendingResetUser.email})`,
        );
      } else {
        setStatusNotice(`${t(language, 'resetAccessSuccess')} (${pendingResetUser.email})`);
      }
      setPendingResetUser(null);
    } catch (err) {
      setErrorNotice(t(language, mapEmployeeProvisionError(err)));
    } finally {
      setSaving(false);
    }
  };

  return (
    <div className="space-y-6">
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4">
        <div>
          <p className="text-xs font-semibold text-neutral-500 flex items-center gap-1.5 mb-1">
            <Building2 className="w-3.5 h-3.5 text-[#CA8A04]" />
            <span>{company.companyName}</span>
          </p>
          <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
            {t(language, 'usersTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'usersSubtitle')}</p>
        </div>

        <div className="flex flex-wrap items-center gap-2.5 shrink-0">
          {permissions.canManageCompany && (
            <button
              type="button"
              onClick={onOpenCompanySettings}
              className="inline-flex items-center gap-2 px-3.5 py-2.5 rounded-lg border border-neutral-300 bg-white text-[#0B0C0E] text-xs font-semibold hover:bg-neutral-50 transition-colors whitespace-nowrap shrink-0 cursor-pointer"
            >
              <Building2 className="w-4 h-4 text-[#CA8A04]" />
              <span>{t(language, 'editCompanyBtn')}</span>
            </button>
          )}
          {permissions.canManageUsers && (
            <button
              type="button"
              onClick={onOpenCreateEmployee}
              className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] transition-colors whitespace-nowrap shrink-0 cursor-pointer"
            >
              <UserPlus className="w-4 h-4" />
              <span>{t(language, 'registerEmployee')}</span>
            </button>
          )}
        </div>
      </div>

      {(statusNotice || externalNotice) && (
        <div
          ref={feedbackRef}
          role="status"
          className="p-3.5 rounded-lg border border-emerald-200 bg-emerald-50 text-xs text-emerald-900 flex items-center justify-between gap-3"
        >
          <span className="flex items-center gap-2 font-medium">
            <CheckCircle2 className="w-4 h-4 text-emerald-700 shrink-0" />
            <span>{statusNotice || externalNotice}</span>
          </span>
          <button
            type="button"
            onClick={() => {
              setStatusNotice(null);
              onClearExternalNotice?.();
            }}
            aria-label={t(language, 'close')}
            className="text-emerald-700 hover:text-emerald-950 cursor-pointer"
          >
            <X className="w-4 h-4" />
          </button>
        </div>
      )}

      {errorNotice && (
        <div
          ref={feedbackRef}
          role="alert"
          className="p-3.5 rounded-lg border border-red-200 bg-red-50 text-xs text-red-800 flex items-center justify-between gap-3"
        >
          <span className="font-medium">{errorNotice}</span>
          <button
            type="button"
            onClick={() => setErrorNotice(null)}
            aria-label={t(language, 'close')}
            className="text-red-700 hover:text-red-950 cursor-pointer"
          >
            <X className="w-4 h-4" />
          </button>
        </div>
      )}

      {/* Segmented Tabs */}
      <div className="inline-flex flex-wrap items-center gap-1 p-1 bg-neutral-200/70 rounded-lg">
        <button
          type="button"
          onClick={() => {
            setTab('team');
            scrollToTop();
          }}
          className={`px-3.5 py-1.5 text-xs font-semibold rounded-md transition-colors cursor-pointer ${
            tab === 'team' ? 'bg-white text-[#0B0C0E] shadow-sm' : 'text-neutral-600 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabTeam')}
        </button>
        <button
          type="button"
          onClick={() => {
            setTab('matrix');
            scrollToTop();
          }}
          className={`px-3.5 py-1.5 text-xs font-semibold rounded-md transition-colors cursor-pointer ${
            tab === 'matrix' ? 'bg-white text-[#0B0C0E] shadow-sm' : 'text-neutral-600 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabPermissions')}
        </button>
        {permissions.canViewAuditLogs && (
          <button
            type="button"
            onClick={() => {
              setTab('audit');
              scrollToTop();
            }}
            className={`px-3.5 py-1.5 text-xs font-semibold rounded-md transition-colors cursor-pointer ${
              tab === 'audit' ? 'bg-white text-[#0B0C0E] shadow-sm' : 'text-neutral-600 hover:text-[#0B0C0E]'
            }`}
          >
            {t(language, 'tabAudit')}
          </button>
        )}
      </div>

      {/* Team Directory */}
      {tab === 'team' && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          {!permissions.canManageUsers && (
            <div className="px-4 py-2.5 bg-[#F9FAFB] border-b border-neutral-200 text-xs text-neutral-600 flex items-center gap-2">
              <Shield className="w-3.5 h-3.5 text-neutral-500" />
              <span>{t(language, 'permissionDeniedNote')}</span>
            </div>
          )}
          <div className="overflow-x-auto">
            <table className="w-full text-left border-collapse">
              <thead>
                <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                  <th className="py-3 px-4">{t(language, 'colEmployee')}</th>
                  <th className="py-3 px-4">{t(language, 'colRole')}</th>
                  <th className="py-3 px-4">{t(language, 'colAccountStatus')}</th>
                  {permissions.canManageUsers && (
                    <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
                  )}
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100 text-xs">
                {users.map((u) => {
                  const mutCheck = canModifyTargetUser({
                    actorUid: currentUser.uid,
                    actorRole: currentUser.role,
                    actorIsActive: currentUser.isActive,
                    targetUid: u.uid,
                    targetEmail: u.email,
                    targetRole: u.role,
                    targetCreatedByUid: u.createdByUid,
                  });
                  const isBootstrapUser = isInitialAdminAccount({
                    role: u.role,
                    createdByUid: u.createdByUid,
                  });
                  const canEditRow = mutCheck.allowed;
                  const canResetRow = permissions.canManageUsers && u.uid !== currentUser.uid;

                  return (
                    <tr key={u.uid}>
                      <td className="py-3 px-4">
                        <div className="font-semibold text-[#0B0C0E]">{u.displayName}</div>
                        <div className="text-neutral-500">
                          {u.email}
                          {u.department ? ` · ${u.department}` : ''}
                        </div>
                        {u.mustChangePassword && (
                          <div className="text-[11px] font-medium text-amber-700 mt-0.5">
                            {t(language, 'empMustChangePasswordBadge')}
                          </div>
                        )}
                      </td>
                      <td className="py-3 px-4">
                        {canEditRow ? (
                          <select
                            value={u.role}
                            aria-label={`Role for ${u.email}`}
                            onChange={(e) =>
                              setPendingChange({
                                user: u,
                                role: e.target.value as UserRole,
                                isActive: u.isActive,
                              })
                            }
                            className="px-2.5 py-1.5 text-xs border border-neutral-300 rounded-md bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                          >
                            {ALL_USER_ROLES.map((r) => (
                              <option key={r} value={r}>
                                {translateEnumLabel(language, r)}
                              </option>
                            ))}
                          </select>
                        ) : (
                          <div>
                            <span className="font-semibold text-[#0B0C0E]">
                              {translateEnumLabel(language, u.role)}
                            </span>
                            {isBootstrapUser && (
                              <span className="block text-[11px] text-neutral-500">
                                {t(language, 'bootstrapProtectedLabel')}
                              </span>
                            )}
                          </div>
                        )}
                      </td>
                      <td className="py-3 px-4">
                        {canEditRow ? (
                          <button
                            type="button"
                            onClick={() =>
                              setPendingChange({
                                user: u,
                                role: u.role,
                                isActive: !u.isActive,
                              })
                            }
                            className={`px-2.5 py-1 rounded text-xs font-semibold border cursor-pointer ${
                              u.isActive
                                ? 'border-emerald-200 bg-emerald-50 text-emerald-800'
                                : !u.isActive && u.createdByUid === u.uid
                                  ? 'border-amber-200 bg-amber-50 text-amber-800'
                                  : 'border-red-200 bg-red-50 text-red-800'
                            }`}
                          >
                            {u.isActive
                              ? t(language, 'activeLabel')
                              : u.createdByUid === u.uid
                                ? t(language, 'pendingApprovalBadge')
                                : t(language, 'inactiveLabel')}
                          </button>
                        ) : (
                          <span
                            className={`font-semibold ${
                              u.isActive
                                ? 'text-emerald-700'
                                : u.createdByUid === u.uid
                                  ? 'text-amber-700'
                                  : 'text-red-700'
                            }`}
                          >
                            {u.isActive
                              ? t(language, 'activeLabel')
                              : u.createdByUid === u.uid
                                ? t(language, 'pendingApprovalBadge')
                                : t(language, 'inactiveLabel')}
                          </span>
                        )}
                      </td>
                      {permissions.canManageUsers && (
                        <td className="py-3 px-4 text-right whitespace-nowrap">
                          {canResetRow ? (
                            <button
                              type="button"
                              onClick={() => setPendingResetUser(u)}
                              aria-label={`${t(language, 'resetAccess')} ${u.email}`}
                              className="inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded-md border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                            >
                              <KeyRound className="w-3.5 h-3.5 text-neutral-600" />
                              <span>{t(language, 'resetAccess')}</span>
                            </button>
                          ) : (
                            <span className="text-neutral-400 text-[11px]">N/A</span>
                          )}
                        </td>
                      )}
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        </div>
      )}

      {/* Role Permissions Matrix */}
      {tab === 'matrix' && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          <div className="overflow-x-auto">
            <table className="w-full text-left border-collapse text-xs">
              <thead>
                <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                  <th className="py-3 px-4">{t(language, 'colRole')}</th>
                  <th className="py-3 px-3 text-center">Register</th>
                  <th className="py-3 px-3 text-center">Edit</th>
                  <th className="py-3 px-3 text-center">Receive / Transfer</th>
                  <th className="py-3 px-3 text-center">Adjust</th>
                  <th className="py-3 px-3 text-center">Reserve</th>
                  <th className="py-3 px-3 text-center">View Costs</th>
                  <th className="py-3 px-3 text-center">Export</th>
                  <th className="py-3 px-3 text-center">Manage Users</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100">
                {ALL_USER_ROLES.map((role) => {
                  const p = ROLE_PERMISSION_MATRIX[role];
                  const cells = [
                    p.canRegisterProduct,
                    p.canEditProduct,
                    p.canReceiveStock,
                    p.canAdjustStock,
                    p.canReserveStock,
                    p.canViewPurchaseCosts,
                    p.canExportReports,
                    p.canManageUsers,
                  ];
                  return (
                    <tr key={role}>
                      <td className="py-3 px-4 font-semibold text-[#0B0C0E] whitespace-nowrap">
                        {translateEnumLabel(language, role)}
                      </td>
                      {cells.map((allowed, idx) => (
                        <td key={idx} className="py-3 px-3 text-center">
                          {allowed ? (
                            <Check className="w-4 h-4 text-emerald-700 mx-auto" />
                          ) : (
                            <span className="text-neutral-300 text-[11px]">No</span>
                          )}
                        </td>
                      ))}
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        </div>
      )}

      {/* Audit Log */}
      {tab === 'audit' && permissions.canViewAuditLogs && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          {onVerifyAuditChain && (
            <div className="px-4 py-3 border-b border-neutral-200 bg-[#F9FAFB] flex flex-wrap items-center justify-between gap-3">
              <div className="flex items-center gap-2 text-xs">
                {chainResult ? (
                  chainResult.isValid ? (
                    <span className="inline-flex items-center gap-1.5 px-2.5 py-1 rounded-md border border-emerald-200 bg-emerald-50 text-emerald-900 font-semibold">
                      <ShieldCheck className="w-3.5 h-3.5 text-emerald-700" />
                      <span>
                        {t(language, 'auditChainValidBadge')} ({chainResult.totalRows})
                      </span>
                    </span>
                  ) : (
                    <span className="inline-flex items-center gap-1.5 px-2.5 py-1 rounded-md border border-red-200 bg-red-50 text-red-900 font-semibold">
                      <ShieldAlert className="w-3.5 h-3.5 text-red-700" />
                      <span>
                        {t(language, 'auditChainTamperedBadge')}: {chainResult.detail}
                      </span>
                    </span>
                  )
                ) : (
                  <span className="text-neutral-600 font-medium">{t(language, 'tabAudit')}</span>
                )}
              </div>
              <button
                type="button"
                disabled={verifyingChain}
                onClick={() => void handleVerifyChain()}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 disabled:opacity-60 cursor-pointer"
              >
                <ShieldCheck className="w-3.5 h-3.5 text-[#CA8A04]" />
                <span>{verifyingChain ? t(language, 'auditVerifying') : t(language, 'auditVerifyBtn')}</span>
              </button>
            </div>
          )}
          <div className="overflow-x-auto">
            <table className="w-full text-left border-collapse text-xs">
              <thead>
                <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                  <th className="py-3 px-4">{t(language, 'colDate')}</th>
                  <th className="py-3 px-4">{t(language, 'colUser')}</th>
                  <th className="py-3 px-4">{t(language, 'colRole')}</th>
                  <th className="py-3 px-4">{t(language, 'colType')}</th>
                  <th className="py-3 px-4">{t(language, 'colReason')}</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100">
                {auditLogs.map((log) => (
                  <tr key={log.id}>
                    <td className="py-3 px-4 font-mono text-neutral-500 whitespace-nowrap tabular-nums">
                      {new Date(log.createdAt).toLocaleString()}
                    </td>
                    <td className="py-3 px-4 text-[#0B0C0E]">{log.actorEmail}</td>
                    <td className="py-3 px-4 text-neutral-600 whitespace-nowrap">
                      {translateEnumLabel(language, log.actorRole)}
                    </td>
                    <td className="py-3 px-4 font-mono font-semibold text-[#0B0C0E] whitespace-nowrap">
                      {log.action}
                    </td>
                    <td className="py-3 px-4 text-neutral-700">{log.summary}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      )}

      {/* Role Confirmation Dialog */}
      {pendingChange && (
        <div
          className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4"
          role="dialog"
          aria-modal="true"
          aria-labelledby="confirm-role-title"
        >
          <div className="bg-white border border-neutral-200 rounded-xl max-w-md w-full p-6 space-y-4">
            <div className="flex items-center justify-between">
              <h2 id="confirm-role-title" className="font-display text-base font-bold text-[#0B0C0E]">
                {t(language, 'roleUpdateConfirm')}
              </h2>
              <button
                type="button"
                onClick={() => setPendingChange(null)}
                aria-label={t(language, 'close')}
                className="p-1 text-neutral-400 hover:text-[#0B0C0E] cursor-pointer"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <p className="text-xs text-neutral-600">{t(language, 'roleUpdateConfirmDesc')}</p>
            <div className="p-3 rounded-lg bg-[#F6F7F9] border border-neutral-200 text-xs space-y-1">
              <p className="font-semibold text-[#0B0C0E]">{pendingChange.user.email}</p>
              <p className="text-neutral-600">
                {translateEnumLabel(language, pendingChange.role)} ·{' '}
                {pendingChange.isActive ? t(language, 'activeLabel') : t(language, 'inactiveLabel')}
              </p>
            </div>
            <div className="flex items-center justify-end gap-3 pt-2">
              <button
                type="button"
                onClick={() => setPendingChange(null)}
                className="px-4 py-2 text-xs font-semibold rounded-lg border border-neutral-300 text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
              >
                {t(language, 'cancel')}
              </button>
              <button
                type="button"
                disabled={saving}
                onClick={confirmChange}
                className="px-4 py-2 text-xs font-bold rounded-lg bg-[#FACC15] text-[#0B0C0E] hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
              >
                {t(language, 'confirm')}
              </button>
            </div>
          </div>
        </div>
      )}

      {/* Reset Access Confirmation Dialog */}
      {pendingResetUser && (
        <div
          className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4"
          role="dialog"
          aria-modal="true"
          aria-labelledby="confirm-reset-title"
        >
          <div className="bg-white border border-neutral-200 rounded-xl max-w-md w-full p-6 space-y-4">
            <div className="flex items-center justify-between">
              <h2 id="confirm-reset-title" className="font-display text-base font-bold text-[#0B0C0E]">
                {t(language, 'resetAccessConfirmTitle')}
              </h2>
              <button
                type="button"
                onClick={() => setPendingResetUser(null)}
                aria-label={t(language, 'close')}
                className="p-1 text-neutral-400 hover:text-[#0B0C0E] cursor-pointer"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <p className="text-xs text-neutral-600">{t(language, 'resetAccessConfirmDesc')}</p>
            <div className="p-3 rounded-lg bg-[#F6F7F9] border border-neutral-200 text-xs space-y-1">
              <p className="font-semibold text-[#0B0C0E]">{pendingResetUser.displayName}</p>
              <p className="text-neutral-600">{pendingResetUser.email}</p>
            </div>
            <div className="flex items-center justify-end gap-3 pt-2">
              <button
                type="button"
                onClick={() => setPendingResetUser(null)}
                className="px-4 py-2 text-xs font-semibold rounded-lg border border-neutral-300 text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
              >
                {t(language, 'cancel')}
              </button>
              <button
                type="button"
                disabled={saving}
                onClick={confirmResetAccess}
                className="px-4 py-2 text-xs font-bold rounded-lg bg-[#FACC15] text-[#0B0C0E] hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
              >
                {t(language, 'confirm')}
              </button>
            </div>
          </div>
        </div>
      )}

      {/* One-Time Temporary Password Handoff Modal */}
      {oneTimeCredentialHandoff && (
        <div
          className="fixed inset-0 z-50 bg-black/70 flex items-center justify-center p-4"
          role="dialog"
          aria-modal="true"
          aria-labelledby="one-time-pw-title"
        >
          <div className="bg-white border-2 border-[#0A0A0A] rounded-xl max-w-md w-full p-6 space-y-4 shadow-2xl">
            <div className="flex items-center justify-between">
              <div className="flex items-center gap-2">
                <KeyRound className="w-5 h-5 text-[#0A0A0A]" />
                <h2 id="one-time-pw-title" className="font-display text-base font-bold text-[#0A0A0A]">
                  {t(language, 'oneTimePasswordModalTitle')}
                </h2>
              </div>
              <button
                type="button"
                onClick={() => {
                  setCopiedPassword(false);
                  onDismissOneTimeCredentialHandoff?.();
                }}
                aria-label={t(language, 'close')}
                className="p-1 text-neutral-500 hover:text-[#0A0A0A] cursor-pointer"
              >
                <X className="w-4 h-4" />
              </button>
            </div>

            <div className="p-3.5 rounded-lg bg-amber-50 border border-amber-300 text-xs font-semibold text-amber-950 leading-relaxed">
              {t(language, 'oneTimePasswordWarning')}
            </div>

            <div className="p-3.5 rounded-lg bg-[#F6F7F9] border border-neutral-200 text-xs space-y-1.5">
              <p className="font-bold text-[#0A0A0A]">{oneTimeCredentialHandoff.displayName}</p>
              <p className="text-neutral-700">
                {oneTimeCredentialHandoff.contact} · {translateEnumLabel(language, oneTimeCredentialHandoff.role)}
              </p>
              <div className="pt-2 flex items-center justify-between gap-2">
                <code className="px-2.5 py-1.5 rounded bg-[#0A0A0A] text-[#FFC800] font-mono text-sm font-bold select-all break-all">
                  {oneTimeCredentialHandoff.temporaryPassword}
                </code>
                <button
                  type="button"
                  onClick={() => void handleCopyTempPassword(oneTimeCredentialHandoff.temporaryPassword)}
                  className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-md border border-neutral-300 bg-white text-xs font-bold text-[#0A0A0A] hover:bg-neutral-100 shrink-0 cursor-pointer"
                >
                  <Copy className="w-3.5 h-3.5" />
                  <span>
                    {copiedPassword ? t(language, 'copiedPasswordBadge') : t(language, 'copyPasswordBtn')}
                  </span>
                </button>
              </div>
            </div>

            <div className="flex justify-end pt-1">
              <button
                type="button"
                onClick={() => {
                  setCopiedPassword(false);
                  onDismissOneTimeCredentialHandoff?.();
                }}
                className="px-5 py-2.5 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-xs font-extrabold hover:bg-[#e6b400] cursor-pointer"
              >
                {t(language, 'close')}
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
