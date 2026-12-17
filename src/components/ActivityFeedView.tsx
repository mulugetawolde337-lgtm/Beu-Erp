import { useEffect, useState } from 'react';
import { ArrowLeft, ShieldAlert, ShieldCheck } from 'lucide-react';
import {
  ActivityCategory,
  ActivityFeedPayload,
  AuditLog,
  Language,
  UserProfile,
  UserRole,
} from '../types/erp';
import { t, TranslationKey } from '../i18n/translations';
import { canViewOwnerActivityFeed } from '../utils/dashboardFormatters';
import { formatAuditEventPlain } from '../utils/auditFormatter';
import { fetchActivityFeedSupabase } from '../services/supabaseDashboard';
import { buildLocalActivityFeed } from '../utils/localDashboardEngine';
import { useScrollToFeedback } from '../utils/scrollFeedback';

interface ActivityFeedViewProps {
  language: Language;
  currentUser: UserProfile;
  supabaseMode: boolean;
  auditLogs: AuditLog[];
  usersDir: UserProfile[];
  onBack: () => void;
}

const CATEGORY_OPTIONS: Array<{ id: ActivityCategory | 'all'; labelKey: TranslationKey }> = [
  { id: 'all', labelKey: 'activityAllTypes' },
  { id: 'sales', labelKey: 'activityTypeSales' },
  { id: 'stock', labelKey: 'activityTypeStock' },
  { id: 'money', labelKey: 'activityTypeMoney' },
  { id: 'users', labelKey: 'activityTypeUsers' },
  { id: 'settings', labelKey: 'activityTypeSettings' },
];

export function ActivityFeedView({
  language,
  currentUser,
  supabaseMode,
  auditLogs,
  usersDir,
  onBack,
}: ActivityFeedViewProps) {
  const allowed = canViewOwnerActivityFeed(currentUser.role);
  const [actorUid, setActorUid] = useState<string>('');
  const [category, setCategory] = useState<ActivityCategory | 'all'>('all');
  const [startDate, setStartDate] = useState('');
  const [endDate, setEndDate] = useState('');
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const errorRef = useScrollToFeedback<HTMLDivElement>(error);
  const [payload, setPayload] = useState<ActivityFeedPayload | null>(null);

  const loadFeed = async () => {
    if (!allowed) return;
    setError(null);

    if (!supabaseMode) {
      try {
        setPayload(
          buildLocalActivityFeed({
            role: currentUser.role,
            auditLogs,
            usersDir,
            actorUid: actorUid || null,
            category,
            startDate: startDate || null,
            endDate: endDate || null,
          }),
        );
      } catch (err) {
        setError(err instanceof Error ? err.message : 'Unauthorized');
      }
      return;
    }

    setLoading(true);
    try {
      const res = await fetchActivityFeedSupabase({
        actorUid: actorUid || null,
        category,
        startDate: startDate || null,
        endDate: endDate || null,
        limit: 150,
      });
      setPayload(res);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load activity');
    } finally {
      setLoading(false);
    }
  };

  useEffect(() => {
    void loadFeed();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [actorUid, category, startDate, endDate, supabaseMode, currentUser.role]);

  if (!allowed) {
    return (
      <div className="bg-white border border-neutral-200 rounded-xl p-8 space-y-2">
        <h1 className="font-display text-xl font-bold text-[#0A0A0A]">
          {t(language, 'activityTitle')}
        </h1>
        <p className="text-sm text-neutral-600">{t(language, 'permissionDeniedNote')}</p>
      </div>
    );
  }

  return (
    <div className="space-y-6">
      {/* Header */}
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4">
        <div className="space-y-1">
          <button
            type="button"
            onClick={onBack}
            className="inline-flex items-center gap-1.5 text-xs font-bold text-[#0A0A0A] hover:underline cursor-pointer"
          >
            <ArrowLeft className="w-4 h-4" />
            <span>{t(language, 'backToDashboard')}</span>
          </button>
          <h1 className="font-display text-2xl font-bold text-[#0A0A0A]">
            {t(language, 'activityTitle')}
          </h1>
          <p className="text-sm text-neutral-600">{t(language, 'activitySubtitle')}</p>
        </div>

        {payload && (
          <div
            className={`inline-flex items-center gap-2 px-3.5 py-2 rounded-lg border text-xs font-bold self-start sm:self-auto ${
              payload.chain_valid
                ? 'bg-emerald-50 border-emerald-200 text-emerald-900'
                : 'bg-red-50 border-red-300 text-red-900'
            }`}
          >
            {payload.chain_valid ? (
              <ShieldCheck className="w-4 h-4 text-emerald-700 shrink-0" />
            ) : (
              <ShieldAlert className="w-4 h-4 text-red-700 shrink-0" />
            )}
            <span>
              {payload.chain_valid
                ? t(language, 'activityHashVerified')
                : t(language, 'activityHashWarning')}
            </span>
            <span className="font-mono text-[11px] opacity-80">
              ({payload.chain_total_rows})
            </span>
          </div>
        )}
      </div>

      {/* Filters */}
      <div className="bg-white border border-neutral-200 rounded-xl p-4 space-y-4">
        <div className="flex flex-wrap gap-2">
          {CATEGORY_OPTIONS.map((opt) => {
            const active = category === opt.id;
            return (
              <button
                key={opt.id}
                type="button"
                onClick={() => setCategory(opt.id)}
                className={`min-h-[38px] px-3.5 py-1.5 rounded-lg text-xs font-bold transition-colors cursor-pointer ${
                  active
                    ? 'bg-[#FFC800] text-[#0A0A0A]'
                    : 'bg-neutral-100 text-neutral-700 hover:bg-neutral-200'
                }`}
              >
                {t(language, opt.labelKey)}
              </button>
            );
          })}
        </div>

        <div className="grid grid-cols-1 sm:grid-cols-3 gap-3 pt-3 border-t border-neutral-200">
          <div>
            <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
              {t(language, 'colUser')}
            </label>
            <select
              value={actorUid}
              onChange={(e) => setActorUid(e.target.value)}
              className="w-full min-h-[40px] px-3 py-1.5 border border-neutral-300 rounded-lg text-xs bg-white text-[#0A0A0A]"
            >
              <option value="">{t(language, 'activityAllPeople')}</option>
              {(payload?.actors ?? []).map((actor) => (
                <option key={actor.uid} value={actor.uid}>
                  {actor.display_name}
                </option>
              ))}
            </select>
          </div>
          <div>
            <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
              {t(language, 'startDateLabel')}
            </label>
            <input
              type="date"
              value={startDate}
              onChange={(e) => setStartDate(e.target.value)}
              className="w-full min-h-[40px] px-3 py-1.5 border border-neutral-300 rounded-lg text-xs bg-white text-[#0A0A0A]"
            />
          </div>
          <div>
            <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
              {t(language, 'endDateLabel')}
            </label>
            <input
              type="date"
              value={endDate}
              onChange={(e) => setEndDate(e.target.value)}
              className="w-full min-h-[40px] px-3 py-1.5 border border-neutral-300 rounded-lg text-xs bg-white text-[#0A0A0A]"
            />
          </div>
        </div>
      </div>

      {error && (
        <div ref={errorRef} role="alert" className="p-4 rounded-xl border border-red-300 bg-red-50 text-sm text-red-900">
          {error}
        </div>
      )}

      {/* Event List */}
      <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
        {loading && !payload ? (
          <div className="p-6 space-y-3">
            {[1, 2, 3, 4].map((i) => (
              <div key={i} className="h-10 bg-neutral-100 rounded animate-pulse" />
            ))}
          </div>
        ) : !payload || payload.events.length === 0 ? (
          <div className="p-8 text-sm text-neutral-500">{t(language, 'activityNoEvents')}</div>
        ) : (
          <ul className="divide-y divide-neutral-100">
            {payload.events.map((ev) => (
              <li key={ev.id} className="px-5 py-3.5 text-sm text-[#0A0A0A] leading-relaxed">
                {formatAuditEventPlain(ev, language)}
              </li>
            ))}
          </ul>
        )}
      </div>

      {currentUser.role === UserRole.SUPER_ADMIN && payload && (
        <p className="text-xs text-neutral-500 tabular-nums">
          {payload.events.length} {t(language, 'activityRowsLabel')}
        </p>
      )}
    </div>
  );
}
