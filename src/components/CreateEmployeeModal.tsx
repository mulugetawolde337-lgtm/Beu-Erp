import { useState, type FormEvent } from 'react';
import { Eye, EyeOff, KeyRound, Mail, RefreshCw, UserPlus, X } from 'lucide-react';
import { ALL_USER_ROLES, Language, UserRole } from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import {
  generateStrongTempPassword,
  mapFirebaseAuthErrorCode,
  validateEmailFormat,
  validatePasswordStrength,
} from '../utils/authSecurity';
import { mapSupabaseAuthError, normalizePhoneToE164 } from '../utils/supabaseAuthSecurity';
import type { CreateEmployeePayload } from '../services/erpFirestore';

export type ExtendedCreateEmployeePayload = CreateEmployeePayload & {
  phone?: string;
  accessRequestId?: string;
  decisionNote?: string;
};

export interface AccessRequestPrefill {
  accessRequestId: string;
  fullName: string;
  phone: string;
  email: string;
  requestedDepartment: string;
}

interface CreateEmployeeModalProps {
  language: Language;
  prefill?: AccessRequestPrefill | null;
  onClose: () => void;
  onSubmit: (payload: ExtendedCreateEmployeePayload) => Promise<void>;
}

const DEPARTMENTS = [
  'Executive Management',
  'Sales & Commercial',
  'Kaliti Logistics',
  'Warehouse Operations',
  'Finance & Accounting',
  'Regional Operations',
];

function mapRequestedDeptToRoleAndDept(requestedDepartment?: string): {
  role: UserRole;
  department: string;
} {
  const clean = (requestedDepartment ?? '').trim().toLowerCase();
  if (clean.includes('general')) {
    return { role: UserRole.GENERAL_MANAGER, department: DEPARTMENTS[0] };
  }
  if (clean.includes('sales manager')) {
    return { role: UserRole.SALES_MANAGER, department: DEPARTMENTS[1] };
  }
  if (clean.includes('sales')) {
    return { role: UserRole.SALESPERSON, department: DEPARTMENTS[1] };
  }
  if (clean.includes('warehouse manager')) {
    return { role: UserRole.WAREHOUSE_MANAGER, department: DEPARTMENTS[3] };
  }
  if (clean.includes('account') || clean.includes('finance')) {
    return { role: UserRole.ACCOUNTANT, department: DEPARTMENTS[4] };
  }
  return { role: UserRole.WAREHOUSE_EMPLOYEE, department: DEPARTMENTS[3] };
}

export function CreateEmployeeModal({
  language,
  prefill = null,
  onClose,
  onSubmit,
}: CreateEmployeeModalProps) {
  const initialMapping = mapRequestedDeptToRoleAndDept(prefill?.requestedDepartment);
  const [displayName, setDisplayName] = useState(prefill?.fullName ?? '');
  const [email, setEmail] = useState(prefill?.email ?? '');
  const [phone, setPhone] = useState(prefill?.phone ?? '');
  const [role, setRole] = useState<UserRole>(initialMapping.role);
  const [department, setDepartment] = useState(initialMapping.department);
  const [decisionNote, setDecisionNote] = useState('');
  const [setupMode, setSetupMode] = useState<'initial_password' | 'email_setup'>('initial_password');
  const [initialPassword, setInitialPassword] = useState(() => generateStrongTempPassword(14));
  const [showPassword, setShowPassword] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [submitting, setSubmitting] = useState(false);

  const handleGenerate = () => {
    setInitialPassword(generateStrongTempPassword(14));
    setShowPassword(true);
    setError(null);
  };

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setError(null);

    if (displayName.trim().length < 2) {
      setError(t(language, 'errRequiredFields'));
      return;
    }
    const cleanEmail = email.trim().toLowerCase();
    const normalizedPhone = phone.trim() ? normalizePhoneToE164(phone) : null;
    if (!cleanEmail && !normalizedPhone) {
      setError(t(language, 'errInvalidIdentifier'));
      return;
    }
    if (cleanEmail && !validateEmailFormat(cleanEmail)) {
      setError(t(language, 'errInvalidEmail'));
      return;
    }
    if (phone.trim() && !normalizedPhone) {
      setError(t(language, 'errInvalidIdentifier'));
      return;
    }
    if (setupMode === 'initial_password') {
      const check = validatePasswordStrength(initialPassword);
      if (!check.valid) {
        setError(t(language, 'errWeakPassword'));
        return;
      }
    }

    setSubmitting(true);
    try {
      await onSubmit({
        displayName: displayName.trim(),
        email: cleanEmail,
        phone: normalizedPhone ?? undefined,
        role,
        department,
        setupMode,
        initialPassword: setupMode === 'initial_password' ? initialPassword : undefined,
        accessRequestId: prefill?.accessRequestId,
        decisionNote: prefill ? decisionNote.trim() : undefined,
      });
      onClose();
    } catch (err) {
      if (err instanceof Error && err.message === 'WEAK_PASSWORD') {
        setError(t(language, 'errWeakPassword'));
      } else if (err instanceof Error && err.message === 'UNAUTHORIZED_ROLE') {
        setError(t(language, 'errNoPermission'));
      } else {
        const fbKey = mapFirebaseAuthErrorCode(err);
        setError(t(language, fbKey !== 'errAuthGeneric' ? fbKey : mapSupabaseAuthError(err)));
      }
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <div
      className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4 overflow-y-auto"
      role="dialog"
      aria-modal="true"
      aria-labelledby="create-emp-title"
    >
      <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-lg max-h-[92vh] flex flex-col overflow-hidden">
        <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between bg-[#0B0C0E] text-white">
          <div className="flex items-center gap-2.5">
            <UserPlus className="w-5 h-5 text-[#FACC15]" />
            <div>
              <h2 id="create-emp-title" className="font-display text-base font-bold">
                {t(language, 'createEmployeeTitle')}
              </h2>
              <p className="text-[11px] text-neutral-300">{t(language, 'createEmployeeDesc')}</p>
            </div>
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

        <form onSubmit={handleSubmit} noValidate className="p-6 overflow-y-auto space-y-4">
          {error && (
            <div role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-medium">
              {error}
            </div>
          )}

          <div>
            <label htmlFor="emp-full-name" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
              {t(language, 'empFullName')} *
            </label>
            <input
              id="emp-full-name"
              type="text"
              required
              value={displayName}
              onChange={(e) => setDisplayName(e.target.value)}
              placeholder="e.g. Dawit Bekele"
              className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            />
          </div>

          <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
            <div>
              <label htmlFor="emp-email" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'empEmail')}
              </label>
              <input
                id="emp-email"
                type="email"
                value={email}
                onChange={(e) => setEmail(e.target.value)}
                placeholder={t(language, 'emailPlaceholder')}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="emp-phone" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'empPhoneOptional')}
              </label>
              <input
                id="emp-phone"
                type="tel"
                value={phone}
                onChange={(e) => setPhone(e.target.value)}
                placeholder={t(language, 'empPhonePlaceholder')}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>
          </div>

          <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
            <div>
              <label htmlFor="emp-role" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'empRole')} *
              </label>
              <select
                id="emp-role"
                value={role}
                onChange={(e) => setRole(e.target.value as UserRole)}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              >
                {ALL_USER_ROLES.map((r) => (
                  <option key={r} value={r}>
                    {translateEnumLabel(language, r)}
                  </option>
                ))}
              </select>
            </div>

            <div>
              <label htmlFor="emp-department" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'empDepartment')}
              </label>
              <select
                id="emp-department"
                value={department}
                onChange={(e) => setDepartment(e.target.value)}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              >
                {DEPARTMENTS.map((d) => (
                  <option key={d} value={d}>
                    {d}
                  </option>
                ))}
              </select>
            </div>
          </div>

          {prefill && (
            <div>
              <label htmlFor="emp-decision-note" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'decisionNoteLabel')}
              </label>
              <input
                id="emp-decision-note"
                type="text"
                maxLength={300}
                value={decisionNote}
                onChange={(e) => setDecisionNote(e.target.value)}
                placeholder={t(language, 'decisionNotePlaceholder')}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>
          )}

          <div className="pt-2 border-t border-neutral-200 space-y-3">
            <p className="text-xs font-semibold text-[#0B0C0E]">{t(language, 'empSetupMode')}</p>
            <div className="grid grid-cols-1 sm:grid-cols-2 gap-2.5">
              <button
                type="button"
                onClick={() => setSetupMode('initial_password')}
                className={`flex items-center gap-2 px-3 py-2.5 rounded-lg border text-xs font-semibold text-left cursor-pointer ${
                  setupMode === 'initial_password'
                    ? 'border-[#0B0C0E] bg-[#0B0C0E] text-white'
                    : 'border-neutral-300 bg-white text-neutral-700 hover:bg-neutral-50'
                }`}
              >
                <KeyRound className={`w-4 h-4 shrink-0 ${setupMode === 'initial_password' ? 'text-[#FACC15]' : 'text-neutral-500'}`} />
                <span>{t(language, 'empSetupInitialPassword')}</span>
              </button>

              <button
                type="button"
                onClick={() => setSetupMode('email_setup')}
                className={`flex items-center gap-2 px-3 py-2.5 rounded-lg border text-xs font-semibold text-left cursor-pointer ${
                  setupMode === 'email_setup'
                    ? 'border-[#0B0C0E] bg-[#0B0C0E] text-white'
                    : 'border-neutral-300 bg-white text-neutral-700 hover:bg-neutral-50'
                }`}
              >
                <Mail className={`w-4 h-4 shrink-0 ${setupMode === 'email_setup' ? 'text-[#FACC15]' : 'text-neutral-500'}`} />
                <span>{t(language, 'empSetupSendEmail')}</span>
              </button>
            </div>

            {setupMode === 'initial_password' && (
              <div>
                <div className="flex items-center justify-between mb-1">
                  <label htmlFor="emp-init-pw" className="block text-xs font-semibold text-[#0B0C0E]">
                    {t(language, 'empInitialPasswordLabel')} *
                  </label>
                  <button
                    type="button"
                    onClick={handleGenerate}
                    className="inline-flex items-center gap-1 text-[11px] font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                  >
                    <RefreshCw className="w-3 h-3" />
                    <span>{t(language, 'empGeneratePassword')}</span>
                  </button>
                </div>
                <div className="relative">
                  <input
                    id="emp-init-pw"
                    type={showPassword ? 'text' : 'password'}
                    required
                    value={initialPassword}
                    onChange={(e) => setInitialPassword(e.target.value)}
                    className="w-full pl-3 pr-10 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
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
                <p className="text-[11px] text-neutral-500 mt-1">{t(language, 'empPasswordPolicyHint')}</p>
              </div>
            )}
          </div>

          <div className="pt-4 border-t border-neutral-200 flex items-center justify-end gap-3">
            <button
              type="button"
              onClick={onClose}
              className="px-4 py-2 text-sm font-semibold rounded-lg border border-neutral-300 text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
            >
              {t(language, 'cancel')}
            </button>
            <button
              type="submit"
              disabled={submitting}
              className="px-5 py-2 text-sm font-bold rounded-lg bg-[#FACC15] text-[#0B0C0E] hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
            >
              {submitting ? '...' : t(language, 'empCreateSubmit')}
            </button>
          </div>
        </form>
      </div>
    </div>
  );
}
