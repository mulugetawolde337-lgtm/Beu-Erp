import { useMemo, useState } from 'react';
import { Search } from 'lucide-react';
import { Language, MovementType, StockMovement } from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';

interface MovementsViewProps {
  language: Language;
  movements: StockMovement[];
}

export function MovementsView({ language, movements }: MovementsViewProps) {
  const [search, setSearch] = useState('');
  const [typeFilter, setTypeFilter] = useState('all');

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    return movements.filter((m) => {
      if (typeFilter !== 'all' && m.movementType !== typeFilter) return false;
      if (!q) return true;
      return (
        m.productName.toLowerCase().includes(q) ||
        m.serialNumber.toLowerCase().includes(q) ||
        m.reason.toLowerCase().includes(q) ||
        m.fromLocation.toLowerCase().includes(q) ||
        m.toLocation.toLowerCase().includes(q) ||
        m.referenceCode.toLowerCase().includes(q) ||
        m.performedByEmail.toLowerCase().includes(q)
      );
    });
  }, [movements, search, typeFilter]);

  return (
    <div className="space-y-6">
      <div>
        <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
          {t(language, 'movementsTitle')}
        </h1>
        <p className="text-sm text-neutral-600 mt-1">{t(language, 'movementsSubtitle')}</p>
      </div>

      <div className="bg-white border border-neutral-200 rounded-xl p-4 grid grid-cols-1 sm:grid-cols-12 gap-3">
        <div className="sm:col-span-8 relative">
          <Search className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
          <input
            type="search"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            placeholder={t(language, 'searchPlaceholder')}
            aria-label={t(language, 'searchPlaceholder')}
            className="w-full pl-9 pr-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          />
        </div>
        <div className="sm:col-span-4">
          <select
            value={typeFilter}
            onChange={(e) => setTypeFilter(e.target.value)}
            aria-label={t(language, 'colType')}
            className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          >
            <option value="all">{t(language, 'allStatuses')}</option>
            {Object.values(MovementType).map((mt) => (
              <option key={mt} value={mt}>
                {translateEnumLabel(language, mt)}
              </option>
            ))}
          </select>
        </div>
      </div>

      <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
        {filtered.length === 0 ? (
          <div className="p-8 text-center text-sm text-neutral-500">
            {t(language, 'noMovementsYet')}
          </div>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-left border-collapse">
              <thead>
                <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                  <th className="py-3 px-4">{t(language, 'colDate')}</th>
                  <th className="py-3 px-4">{t(language, 'colType')}</th>
                  <th className="py-3 px-4">{t(language, 'colProduct')}</th>
                  <th className="py-3 px-4">{t(language, 'colRoute')}</th>
                  <th className="py-3 px-4 text-right">{t(language, 'colDelta')}</th>
                  <th className="py-3 px-4 text-right">{t(language, 'colAfter')}</th>
                  <th className="py-3 px-4">{t(language, 'colReason')}</th>
                  <th className="py-3 px-4">{t(language, 'colUser')}</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100 text-xs">
                {filtered.map((m) => (
                  <tr key={m.id} className="hover:bg-neutral-50">
                    <td className="py-3 px-4 font-mono text-neutral-500 whitespace-nowrap tabular-nums">
                      {new Date(m.createdAt).toLocaleString()}
                    </td>
                    <td className="py-3 px-4 font-semibold text-[#0B0C0E] whitespace-nowrap">
                      {translateEnumLabel(language, m.movementType)}
                    </td>
                    <td className="py-3 px-4">
                      <div className="font-semibold text-[#0B0C0E]">{m.productName}</div>
                      {m.serialNumber && (
                        <div className="font-mono text-[11px] text-neutral-500">
                          {m.serialNumber}
                        </div>
                      )}
                    </td>
                    <td className="py-3 px-4 text-neutral-600 whitespace-nowrap">
                      {m.fromLocation} → {m.toLocation}
                    </td>
                    <td
                      className={`py-3 px-4 text-right font-mono font-bold tabular-nums ${
                        m.quantityDelta > 0
                          ? 'text-emerald-700'
                          : m.quantityDelta < 0
                            ? 'text-red-700'
                            : 'text-neutral-700'
                      }`}
                    >
                      {m.quantityDelta > 0 ? `+${m.quantityDelta}` : m.quantityDelta}
                    </td>
                    <td className="py-3 px-4 text-right font-mono text-[#0B0C0E] tabular-nums">
                      {m.quantityAfter}
                    </td>
                    <td className="py-3 px-4 text-neutral-600 max-w-xs">
                      <div>{m.reason}</div>
                      {m.referenceCode && (
                        <div className="font-mono text-[11px] text-neutral-400">
                          {m.referenceCode}
                        </div>
                      )}
                    </td>
                    <td className="py-3 px-4 text-neutral-500 whitespace-nowrap">
                      {m.performedByEmail}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>
    </div>
  );
}
