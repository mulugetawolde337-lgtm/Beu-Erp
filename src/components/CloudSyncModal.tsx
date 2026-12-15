import { useState, type FormEvent } from 'react';
import {
  CheckCircle2,
  Cloud,
  CloudUpload,
  Eye,
  EyeOff,
  Lock,
  Mail,
  RefreshCw,
  WifiOff,
  X,
} from 'lucide-react';
import { Language, UserProfile } from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import { useOnlineStatus } from '../hooks/useOnlineStatus';
import { mapFirebaseAuthErrorCode, validateEmailFormat } from '../utils/authSecurity';
import { countWorkspaceSyncItems } from '../utils/syncEngine';
import type { LocalWorkspaceData } from '../utils/localStateEngine';
import type { PushWorkspaceToCloudResult } from '../services/erpFirestore';

interface CloudSyncModalProps {
  language: Language;
  isLocalMode: boolean;
  hasPendingCloudWrites: boolean;
  currentUser: UserProfile;
  localWorkspace: LocalWorkspaceData | null;
  lastCloudSyncAt?: string;
  onClose: () => void;
  onPushOfflineToCloud: (params: {
    adminEmail: string;
    adminPassword: string;
    adminDisplayName: string;
  }) => Promise<PushWorkspaceToCloudResult>;
  onSwitchToCloudSignIn: () => Promise<void>;
  onRefreshCloudNow: () => Promise<void>;
}

export function CloudSyncModal({
  language,
  isLocalMode,
  hasPendingCloudWrites,
  currentUser,
  localWorkspace,
  lastCloudSyncAt,
  onClose,
  onPushOfflineToCloud,
  onSwitchToCloudSignIn,
  onRefreshCloudNow,
}: CloudSyncModalProps) {
  const isOnline = useOnlineStatus();
  const [adminEmail, setAdminEmail] = useState(() =>
    currentUser.email.endsWith('@beu-erp.local') ? '' : currentUser.email,
  );
  const [adminDisplayName, setAdminDisplayName] = useState(currentUser.displayName || '');
  const [adminPassword, setAdminPassword] = useState('');
  const [showPassword, setShowPassword] = useState(false);
  const [pushing, setPushing] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [pushResult, setPushResult] = useState<PushWorkspaceToCloudResult | null>(null);

  const summary = countWorkspaceSyncItems(localWorkspace, adminEmail);

  const handlePushSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setError(null);

    if (!isOnline) {
      setError(t(language, 'syncOfflineDisabledHint'));
      return;
    }
    if (!validateEmailFormat(adminEmail)) {
      setError(t(language, 'errInvalidEmail'));
      return;
    }
    if (!adminPassword) {
      setError(t(language, 'errPasswordRequired'));
      return;
    }

    setPushing(true);
    try {
      const res = await onPushOfflineToCloud({
        adminEmail: adminEmail.trim().toLowerCase(),
        adminPassword,
        adminDisplayName: adminDisplayName.trim() || currentUser.displayName,
      });
      setPushResult(res);
    } catch (err) {
      setError(t(language, mapFirebaseAuthErrorCode(err)));
    } finally {
      setPushing(false);
    }
  };

  const handleRefreshNow = async () => {
    setError(null);
    setRefreshing(true);
    try {
      await onRefreshCloudNow();
    } catch (err) {
      setError(t(language, mapFirebaseAuthErrorCode(err)));
    } finally {
      setRefreshing(false);
    }
  };

  return (
    <div
      className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4 overflow-y-auto"
      role="dialog"
      aria-modal="true"
      aria-labelledby="cloud-sync-title"
    >
      <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-lg max-h-[92vh] flex flex-col overflow-hidden shadow-2xl">
        <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between bg-[#0B0C0E] text-white">
          <div className="flex items-center gap-2.5">
            {isOnline ? (
              <Cloud className="w-5 h-5 text-[#FACC15]" />
            ) : (
              <WifiOff className="w-5 h-5 text-[#FACC15]" />
            )}
            <h2 id="cloud-sync-title" className="font-display text-base font-bold">
              {t(language, 'syncModalTitle')}
            </h2>
          </div>
          <button
            type="button"
            onClick={onClose}
            aria-label={t(language, 'close')}
            className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
          >
            <X className="w-5 h-5" />
          </button>
        </div>

        <div className="p-6 overflow-y-auto space-y-5">
          {error && (
            <div
              role="alert"
              className="p-3.5 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-medium"
            >
              {error}
            </div>
          )}

          {pushResult ? (
            <div className="space-y-4">
              <div className="p-4 rounded-xl border border-emerald-200 bg-emerald-50 space-y-2">
                <div className="flex items-center gap-2 text-emerald-900 font-bold text-sm">
                  <CheckCircle2 className="w-5 h-5 text-emerald-700 shrink-0" />
                  <span>{t(language, 'syncPushSuccessTitle')}</span>
                </div>
                <p className="text-xs text-emerald-900 leading-relaxed">
                  {t(language, 'syncPushSuccessDesc')}
                </p>
                <p className="text-xs font-mono text-emerald-800 tabular-nums pt-1">
                  {pushResult.company.companyName} · {pushResult.pushedCounts.products} models ·{' '}
                  {pushResult.pushedCounts.serialUnits} serials · {pushResult.pushedCounts.sales} sales
                </p>
              </div>

              {pushResult.provisionedEmployees.length > 0 && (
                <div className="border border-neutral-200 rounded-xl p-4 bg-[#F9FAFB] space-y-2.5">
                  <p className="text-xs font-bold text-[#0B0C0E]">
                    {t(language, 'syncProvisionedStaffTitle')}
                  </p>
                  <p className="text-[11px] text-neutral-600">
                    {t(language, 'syncProvisionedStaffHint')}
                  </p>
                  <div className="space-y-2 max-h-40 overflow-y-auto">
                    {pushResult.provisionedEmployees.map((emp) => (
                      <div
                        key={emp.email}
                        className="p-2.5 rounded-lg bg-white border border-neutral-200 text-xs flex flex-col gap-1"
                      >
                        <div className="flex items-center justify-between gap-2">
                          <span className="font-semibold text-[#0B0C0E]">{emp.displayName}</span>
                          <span className="text-neutral-600">{translateEnumLabel(language, emp.role)}</span>
                        </div>
                        <div className="text-neutral-600 font-mono text-[11px]">{emp.email}</div>
                        {emp.temporaryPassword && (
                          <div className="text-[11px] font-mono font-bold text-amber-800 bg-amber-50 px-2 py-1 rounded border border-amber-200">
                            Temp Password: {emp.temporaryPassword}
                          </div>
                        )}
                      </div>
                    ))}
                  </div>
                </div>
              )}

              <div className="flex justify-end pt-2">
                <button
                  type="button"
                  onClick={onClose}
                  className="px-5 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
                >
                  {t(language, 'syncContinueToCloudBtn')}
                </button>
              </div>
            </div>
          ) : isLocalMode ? (
            <>
              <p className="text-xs text-neutral-600 leading-relaxed">
                {t(language, 'syncModalLocalDesc')}
              </p>

              <div className="grid grid-cols-2 sm:grid-cols-3 gap-2.5 bg-[#F6F7F9] border border-neutral-200 rounded-xl p-3.5 text-xs">
                <div>
                  <span className="text-neutral-500 block">{t(language, 'syncSummaryCompany')}</span>
                  <span className="font-bold text-[#0B0C0E] truncate block">{summary.companyName}</span>
                </div>
                <div>
                  <span className="text-neutral-500 block">{t(language, 'syncSummaryProducts')}</span>
                  <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                    {summary.productsCount}
                  </span>
                </div>
                <div>
                  <span className="text-neutral-500 block">{t(language, 'syncSummarySerials')}</span>
                  <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                    {summary.serialUnitsCount}
                  </span>
                </div>
                <div>
                  <span className="text-neutral-500 block">{t(language, 'syncSummarySales')}</span>
                  <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                    {summary.salesCount}
                  </span>
                </div>
                <div>
                  <span className="text-neutral-500 block">{t(language, 'syncSummaryStaff')}</span>
                  <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                    {summary.employeesCount}
                  </span>
                </div>
              </div>

              {!isOnline && (
                <div className="p-3 rounded-lg bg-amber-50 border border-amber-200 text-xs text-amber-900 font-medium flex items-center gap-2">
                  <WifiOff className="w-4 h-4 shrink-0 text-amber-700" />
                  <span>{t(language, 'syncOfflineDisabledHint')}</span>
                </div>
              )}

              <form onSubmit={handlePushSubmit} noValidate className="space-y-4">
                <div>
                  <label
                    htmlFor="sync-admin-email"
                    className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                  >
                    {t(language, 'syncPushAdminEmail')} *
                  </label>
                  <div className="relative">
                    <Mail className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="sync-admin-email"
                      type="email"
                      required
                      value={adminEmail}
                      onChange={(e) => setAdminEmail(e.target.value)}
                      placeholder="admin@company.com"
                      className="w-full pl-9 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                    />
                  </div>
                </div>

                <div>
                  <label
                    htmlFor="sync-admin-name"
                    className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                  >
                    {t(language, 'fullNameLabel')}
                  </label>
                  <input
                    id="sync-admin-name"
                    type="text"
                    value={adminDisplayName}
                    onChange={(e) => setAdminDisplayName(e.target.value)}
                    placeholder="Administrator"
                    className="w-full px-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>

                <div>
                  <label
                    htmlFor="sync-admin-password"
                    className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                  >
                    {t(language, 'syncPushAdminPassword')} *
                  </label>
                  <div className="relative">
                    <Lock className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="sync-admin-password"
                      type={showPassword ? 'text' : 'password'}
                      required
                      value={adminPassword}
                      onChange={(e) => setAdminPassword(e.target.value)}
                      placeholder={t(language, 'passwordPlaceholder')}
                      className="w-full pl-9 pr-11 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                    />
                    <button
                      type="button"
                      onClick={() => setShowPassword((prev) => !prev)}
                      aria-label={showPassword ? t(language, 'hidePassword') : t(language, 'showPassword')}
                      className="absolute right-2.5 top-1/2 -translate-y-1/2 p-1 text-neutral-500 hover:text-[#0B0C0E] cursor-pointer"
                    >
                      {showPassword ? <EyeOff className="w-4 h-4" /> : <Eye className="w-4 h-4" />}
                    </button>
                  </div>
                  <p className="text-[11px] text-neutral-500 mt-1.5 leading-relaxed">
                    {t(language, 'syncPushPasswordHint')}
                  </p>
                </div>

                <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-3 pt-2 border-t border-neutral-200">
                  <button
                    type="button"
                    disabled={pushing || !isOnline}
                    onClick={onSwitchToCloudSignIn}
                    className="px-3.5 py-2.5 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 disabled:opacity-50 whitespace-nowrap cursor-pointer"
                  >
                    {t(language, 'syncSwitchToCloudBtn')}
                  </button>

                  <button
                    type="submit"
                    disabled={pushing || !isOnline}
                    className="inline-flex items-center justify-center gap-2 px-5 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 whitespace-nowrap cursor-pointer"
                  >
                    <CloudUpload className="w-4 h-4" />
                    <span>{pushing ? t(language, 'syncPushingButton') : t(language, 'syncPushButton')}</span>
                  </button>
                </div>
              </form>
            </>
          ) : (
            <div className="space-y-4">
              <p className="text-xs text-neutral-600 leading-relaxed">
                {t(language, 'syncModalCloudDesc')}
              </p>

              <div className="rounded-xl border border-neutral-200 bg-[#F9FAFB] p-4 space-y-2 text-xs">
                <div className="flex items-center justify-between">
                  <span className="text-neutral-600">{t(language, 'colAccountStatus')}</span>
                  <span className="font-semibold text-[#0B0C0E]">
                    {!isOnline
                      ? t(language, 'syncStatusOfflineQueued')
                      : hasPendingCloudWrites
                        ? t(language, 'syncStatusSyncing')
                        : t(language, 'syncStatusCloud')}
                  </span>
                </div>
                {lastCloudSyncAt && (
                  <div className="flex items-center justify-between">
                    <span className="text-neutral-600">{t(language, 'colUpdated')}</span>
                    <span className="font-mono text-neutral-700 tabular-nums">
                      {new Date(lastCloudSyncAt).toLocaleString()}
                    </span>
                  </div>
                )}
              </div>

              <div className="flex items-center justify-end gap-3 pt-2 border-t border-neutral-200">
                <button
                  type="button"
                  onClick={onClose}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
                >
                  {t(language, 'close')}
                </button>
                <button
                  type="button"
                  disabled={refreshing || !isOnline}
                  onClick={handleRefreshNow}
                  className="inline-flex items-center gap-2 px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 cursor-pointer"
                >
                  <RefreshCw className={`w-3.5 h-3.5 ${refreshing ? 'animate-spin' : ''}`} />
                  <span>{refreshing ? t(language, 'syncSyncingNow') : t(language, 'syncNowButton')}</span>
                </button>
              </div>
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
