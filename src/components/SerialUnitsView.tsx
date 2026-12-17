import { useMemo, useState } from 'react';
import { Hash, Search, History, QrCode, X } from 'lucide-react';
import {
  CompanyProfile,
  Language,
  Product,
  SerialStatus,
  SerialTimelinePayload,
  SerialUnit,
  StockMovement,
} from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import { formatEtb, getPowerUnitLabel } from '../utils/inventoryLogic';
import { lookupSerialTimelineSupabase } from '../services/supabasePhase4';
import { QrScannerModal } from './QrScannerModal';
import { PrintableQrLabelItem, QrLabelPrintModal } from './QrLabelPrintModal';
import { useScrollToFeedback } from '../utils/scrollFeedback';

interface SerialUnitsViewProps {
  language: Language;
  company?: CompanyProfile;
  products?: Product[];
  serialUnits: SerialUnit[];
  movements: StockMovement[];
  canViewPurchaseCosts: boolean;
  supabaseMode?: boolean;
  onExpireStaleReservations?: () => Promise<number>;
}

export function SerialUnitsView({
  language,
  company,
  products = [],
  serialUnits,
  movements,
  canViewPurchaseCosts,
  supabaseMode = false,
  onExpireStaleReservations,
}: SerialUnitsViewProps) {
  const [search, setSearch] = useState('');
  const [statusFilter, setStatusFilter] = useState('all');
  const [selectedUnit, setSelectedUnit] = useState<SerialUnit | null>(null);
  const [unitTimeline, setUnitTimeline] = useState<SerialTimelinePayload | null>(null);
  const [scannerOpen, setScannerOpen] = useState(false);
  const [qrPrintItems, setQrPrintItems] = useState<PrintableQrLabelItem[]>([]);
  const [expiring, setExpiring] = useState(false);
  const [expireNotice, setExpireNotice] = useState<string | null>(null);
  const feedbackRef = useScrollToFeedback<HTMLDivElement>(expireNotice);

  const productLookup = useMemo(
    () => new Map(products.map((p) => [p.id, p])),
    [products],
  );

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    return serialUnits.filter((u) => {
      if (statusFilter !== 'all' && u.status !== statusFilter) return false;
      if (!q) return true;
      return (
        u.serialNumber.toLowerCase().includes(q) ||
        u.productName.toLowerCase().includes(q) ||
        u.modelNumber.toLowerCase().includes(q) ||
        u.warehouseLocation.toLowerCase().includes(q) ||
        (u.soldToCustomerName ?? '').toLowerCase().includes(q) ||
        (u.soldByName ?? '').toLowerCase().includes(q)
      );
    });
  }, [serialUnits, search, statusFilter]);

  const unitMovements = useMemo(() => {
    if (!selectedUnit) return [];
    return movements.filter(
      (m) =>
        m.productId === selectedUnit.productId &&
        (m.serialNumber.includes(selectedUnit.serialNumber) || !m.serialNumber),
    );
  }, [selectedUnit, movements]);

  return (
    <div className="space-y-6">
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-3">
        <div>
          <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
            {t(language, 'serialsTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'serialsSubtitle')}</p>
        </div>
        <div className="flex flex-wrap items-center gap-2 self-start sm:self-auto">
          <button
            type="button"
            onClick={() => setScannerOpen(true)}
            className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 whitespace-nowrap cursor-pointer"
          >
            <QrCode className="w-3.5 h-3.5" />
            <span>{t(language, 'scanSerialBtn')}</span>
          </button>
          {filtered.length > 0 && (
            <button
              type="button"
              onClick={() =>
                setQrPrintItems(
                  filtered.slice(0, 60).map((u) => ({
                    serialNumber: u.serialNumber,
                    productName: u.productName,
                    modelNumber: u.modelNumber,
                    powerKva: u.powerKva,
                  })),
                )
              }
              className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 whitespace-nowrap cursor-pointer"
            >
              <QrCode className="w-3.5 h-3.5" />
              <span>{t(language, 'printQrLabelsBtn')}</span>
            </button>
          )}
          {onExpireStaleReservations && (
            <button
              type="button"
              disabled={expiring}
              onClick={async () => {
                setExpiring(true);
                setExpireNotice(null);
                try {
                  const count = await onExpireStaleReservations();
                  setExpireNotice(`${t(language, 'staleReservationsExpiredNotice')} ${count}`);
                } finally {
                  setExpiring(false);
                }
              }}
              className="px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 disabled:opacity-50 whitespace-nowrap cursor-pointer"
            >
              {expiring ? '...' : t(language, 'expireStaleReservationsBtn')}
            </button>
          )}
        </div>
      </div>

      {expireNotice && (
        <div
          ref={feedbackRef}
          role="status"
          className="p-3 rounded-lg bg-emerald-50 border border-emerald-200 text-xs font-medium text-emerald-800"
        >
          {expireNotice}
        </div>
      )}

      <div className="bg-white border border-neutral-200 rounded-xl p-4 grid grid-cols-1 sm:grid-cols-12 gap-3">
        <div className="sm:col-span-8 relative">
          <Search className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
          <input
            type="search"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            placeholder={t(language, 'serialSearchPlaceholder')}
            aria-label={t(language, 'serialSearchPlaceholder')}
            className="w-full pl-9 pr-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          />
        </div>
        <div className="sm:col-span-4">
          <select
            value={statusFilter}
            onChange={(e) => setStatusFilter(e.target.value)}
            aria-label={t(language, 'colUnitStatus')}
            className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          >
            <option value="all">{t(language, 'allStatuses')}</option>
            {Object.values(SerialStatus).map((st) => (
              <option key={st} value={st}>
                {translateEnumLabel(language, st)}
              </option>
            ))}
          </select>
        </div>
      </div>

      <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
        {filtered.length === 0 ? (
          <div className="p-10 text-center space-y-2">
            <Hash className="w-8 h-8 text-neutral-400 mx-auto" />
            <p className="text-sm font-semibold text-[#0B0C0E]">{t(language, 'noSerialUnits')}</p>
          </div>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-left border-collapse">
              <thead>
                <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                  <th className="py-3 px-4">{t(language, 'colSerialNumber')}</th>
                  <th className="py-3 px-4">{t(language, 'colProduct')}</th>
                  <th className="py-3 px-4">{t(language, 'colWarehouse')}</th>
                  <th className="py-3 px-4">{t(language, 'colUnitStatus')}</th>
                  {canViewPurchaseCosts && (
                    <th className="py-3 px-4 text-right">{t(language, 'colCost')}</th>
                  )}
                  <th className="py-3 px-4">{t(language, 'colUpdated')}</th>
                  <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100 text-xs">
                {filtered.map((u) => {
                  const linkedProduct = productLookup.get(u.productId);
                  const powerUnit = linkedProduct
                    ? getPowerUnitLabel(linkedProduct)
                    : u.productName.toLowerCase().includes('pump')
                      ? 'kW'
                      : 'kVA';
                  return (
                    <tr key={u.id} className="hover:bg-neutral-50">
                      <td className="py-3 px-4 font-mono font-bold text-[#0B0C0E] whitespace-nowrap">
                        {u.serialNumber}
                      </td>
                      <td className="py-3 px-4">
                        <div className="font-semibold text-[#0B0C0E]">{u.productName}</div>
                        <div className="font-mono text-[11px] text-neutral-500">
                          {u.modelNumber} · {u.powerKva} {powerUnit}
                        </div>
                      </td>
                      <td className="py-3 px-4 text-neutral-600">{u.warehouseLocation}</td>
                      <td className="py-3 px-4 whitespace-nowrap font-semibold text-[#0B0C0E]">
                        <div>{translateEnumLabel(language, u.status)}</div>
                        {u.status === SerialStatus.RESERVED && u.reservedExpiresAt && (
                          <div className="text-[11px] font-normal text-amber-700 mt-0.5">
                            {t(language, 'reservedUntilLabel')}:{' '}
                            {new Date(u.reservedExpiresAt).toLocaleString()}
                          </div>
                        )}
                        {u.status === SerialStatus.SOLD && u.warrantyStartsAt && (
                          <div className="text-[11px] font-normal text-emerald-700 mt-0.5">
                            {t(language, 'warrantyStartedLabel')}:{' '}
                            {new Date(u.warrantyStartsAt).toLocaleDateString()}
                            {u.warrantyMonths ? ` (${u.warrantyMonths}m)` : ''}
                          </div>
                        )}
                        {u.status === SerialStatus.SOLD && (u.soldToCustomerName || u.soldByName) && (
                          <div className="text-[11px] font-normal text-neutral-500 mt-0.5">
                            {u.soldToCustomerName}
                            {u.soldByName ? ` · ${t(language, 'soldByLabel')} ${u.soldByName}` : ''}
                          </div>
                        )}
                      </td>
                    {canViewPurchaseCosts && (
                      <td className="py-3 px-4 text-right font-mono tabular-nums text-neutral-700 whitespace-nowrap">
                        {formatEtb(u.purchaseCostEtb)}
                      </td>
                    )}
                    <td className="py-3 px-4 text-neutral-500 whitespace-nowrap tabular-nums">
                      {new Date(u.updatedAt).toLocaleDateString()}
                    </td>
                    <td className="py-3 px-4 text-right whitespace-nowrap space-x-1.5">
                      <button
                        type="button"
                        onClick={() =>
                          setQrPrintItems([
                            {
                              serialNumber: u.serialNumber,
                              productName: u.productName,
                              modelNumber: u.modelNumber,
                              powerKva: u.powerKva,
                            },
                          ])
                        }
                        aria-label={`Print QR label for ${u.serialNumber}`}
                        className="inline-flex items-center gap-1 px-2 py-1.5 rounded border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                      >
                        <QrCode className="w-3.5 h-3.5" />
                      </button>
                      <button
                        type="button"
                        onClick={() => {
                          setSelectedUnit(u);
                          setUnitTimeline(null);
                          if (supabaseMode) {
                            void lookupSerialTimelineSupabase(u.serialNumber)
                              .then(setUnitTimeline)
                              .catch(() => {});
                          }
                        }}
                        aria-label={`Inspect history for ${u.serialNumber}`}
                        className="inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                      >
                        <History className="w-3.5 h-3.5" />
                        <span>{t(language, 'unitHistory')}</span>
                      </button>
                    </td>
                  </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </div>

      {/* Serial Unit History Drawer Modal */}
      {selectedUnit && (
        <div
          className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4"
          role="dialog"
          aria-modal="true"
          aria-labelledby="serial-history-title"
        >
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-xl max-h-[85vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <div>
                <h2 id="serial-history-title" className="font-mono text-base font-bold">
                  {selectedUnit.serialNumber}
                </h2>
                <p className="text-xs text-neutral-300">
                  {selectedUnit.productName} · {selectedUnit.warehouseLocation}
                </p>
              </div>
              <button
                type="button"
                onClick={() => setSelectedUnit(null)}
                aria-label={t(language, 'close')}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <div className="p-6 overflow-y-auto space-y-4">
              {selectedUnit.status === SerialStatus.SOLD &&
                (selectedUnit.soldToCustomerName || selectedUnit.soldByName || selectedUnit.saleInvoiceId) && (
                  <div className="p-3.5 rounded-lg bg-[#FEF9C3]/40 border border-[#FACC15] text-xs space-y-1">
                    {selectedUnit.saleInvoiceId && (
                      <div className="font-mono font-bold text-[#0B0C0E]">
                        {selectedUnit.saleInvoiceId}
                      </div>
                    )}
                    {selectedUnit.soldToCustomerName && (
                      <div className="text-neutral-700">
                        <span className="font-semibold">{t(language, 'soldToLabel')}:</span>{' '}
                        {selectedUnit.soldToCustomerName}
                      </div>
                    )}
                    {selectedUnit.soldByName && (
                      <div className="text-neutral-700">
                        <span className="font-semibold">{t(language, 'colSoldBy')}:</span>{' '}
                        {selectedUnit.soldByName}
                        {selectedUnit.soldByEmail ? ` (${selectedUnit.soldByEmail})` : ''}
                      </div>
                    )}
                  </div>
                )}
              {selectedUnit.notes && (
                <div className="p-3 rounded-lg bg-[#F6F7F9] border border-neutral-200 text-xs text-neutral-700">
                  {selectedUnit.notes}
                </div>
              )}
              {unitTimeline && (
                <div className="p-3.5 rounded-lg border border-neutral-200 bg-neutral-50 text-xs space-y-2">
                  <div className="font-bold text-[#0B0C0E]">{t(language, 'fullTimelineTitle')}</div>
                  {unitTimeline.warranty && (
                    <div>
                      <span className="font-semibold">{t(language, 'tabWarrantiesClaims')}:</span>{' '}
                      {translateEnumLabel(language, unitTimeline.warranty.status)} (
                      {unitTimeline.warranty.startDate ?? '—'} → {unitTimeline.warranty.expiryDate ?? '—'})
                    </div>
                  )}
                  <div className="text-neutral-600">
                    Deliveries: {unitTimeline.deliveries.length} · Services: {unitTimeline.services.length} · Claims: {unitTimeline.claims.length}
                  </div>
                </div>
              )}

              {unitMovements.length === 0 ? (
                <p className="text-xs text-neutral-500">{t(language, 'noMovementsYet')}</p>
              ) : (
                <div className="divide-y divide-neutral-100">
                  {unitMovements.map((m) => (
                    <div key={m.id} className="py-3 first:pt-0 last:pb-0 text-xs">
                      <div className="flex items-center justify-between font-semibold text-[#0B0C0E]">
                        <span>{translateEnumLabel(language, m.movementType)}</span>
                        <span className="font-mono text-neutral-500 tabular-nums">
                          {new Date(m.createdAt).toLocaleString()}
                        </span>
                      </div>
                      <p className="text-neutral-600 mt-1">{m.reason}</p>
                      <p className="text-[11px] text-neutral-500 mt-0.5">
                        {m.fromLocation} → {m.toLocation} · {m.performedByEmail}
                      </p>
                    </div>
                  ))}
                </div>
              )}
            </div>
          </div>
        </div>
      )}

      <QrScannerModal
        isOpen={scannerOpen}
        language={language}
        onDetected={(code) => setSearch(code)}
        onClose={() => setScannerOpen(false)}
      />

      <QrLabelPrintModal
        isOpen={qrPrintItems.length > 0}
        language={language}
        companyName={company?.isConfigured ? company.companyName : t(language, 'brandName')}
        items={qrPrintItems}
        onClose={() => setQrPrintItems([])}
      />
    </div>
  );
}
