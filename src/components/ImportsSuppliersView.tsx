import { useMemo, useState, FormEvent } from 'react';
import {
  Building2,
  CheckCircle2,
  DollarSign,
  PackageCheck,
  Plus,
  QrCode,
  Search,
  Ship,
  Truck,
  X,
} from 'lucide-react';
import { QrScannerModal } from './QrScannerModal';
import {
  FinancialAccount,
  ImportCurrency,
  ImportOrder,
  ImportOrderStatus,
  Language,
  Product,
  Supplier,
} from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import { formatEtb, formatInteger } from '../utils/inventoryLogic';
import { allocateImportLandedCosts, roundEtb } from '../utils/phase234Logic';
import { formatPhase2Error } from '../services/supabasePhase2';
import { RolePermissions } from '../utils/rbac';

interface ImportsSuppliersViewProps {
  language: Language;
  products: Product[];
  suppliers: Supplier[];
  importOrders: ImportOrder[];
  permissions: RolePermissions;
  onCreateSupplier: (input: {
    name: string;
    country: string;
    contactPerson: string;
    phone: string;
    email: string;
    currency: ImportCurrency;
    paymentTerms: string;
  }) => Promise<void>;
  onCreateImportOrder: (input: {
    supplierId: string;
    currency: ImportCurrency;
    exchangeRateToEtb: number;
    freightCostEtb: number;
    customsDutyEtb: number;
    otherCostsEtb: number;
    warehouseLocation: string;
    notes?: string;
    items: Array<{ productId: string; quantity: number; unitForeignCost: number }>;
  }) => Promise<void>;
  onAdvanceStatus: (orderId: string, nextStatus: Exclude<ImportOrderStatus, 'Received'>) => Promise<void>;
  onReceiveOrder: (orderId: string, serialsByProductId: Record<string, string[]>) => Promise<void>;
  onRecordPayment: (
    orderId: string,
    amountEtb: number,
    account: FinancialAccount,
    reference?: string,
  ) => Promise<void>;
}

const CURRENCIES: ImportCurrency[] = ['USD', 'EUR', 'CNY', 'AED', 'ETB'];

export function ImportsSuppliersView({
  language,
  products,
  suppliers,
  importOrders,
  permissions,
  onCreateSupplier,
  onCreateImportOrder,
  onAdvanceStatus,
  onReceiveOrder,
  onRecordPayment,
}: ImportsSuppliersViewProps) {
  const [activeTab, setActiveTab] = useState<'orders' | 'suppliers'>('orders');
  const [search, setSearch] = useState('');
  const [statusFilter, setStatusFilter] = useState<'all' | ImportOrderStatus>('all');
  const [busy, setBusy] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);

  // Create Supplier Modal
  const [supplierModalOpen, setSupplierModalOpen] = useState(false);
  const [supName, setSupName] = useState('');
  const [supCountry, setSupCountry] = useState('');
  const [supContact, setSupContact] = useState('');
  const [supPhone, setSupPhone] = useState('');
  const [supEmail, setSupEmail] = useState('');
  const [supCurrency, setSupCurrency] = useState<ImportCurrency>('USD');
  const [supTerms, setSupTerms] = useState('LC / Wire Transfer');

  // Create Import PO Modal
  const [poModalOpen, setPoModalOpen] = useState(false);
  const [poSupplierId, setPoSupplierId] = useState('');
  const [poCurrency, setPoCurrency] = useState<ImportCurrency>('USD');
  const [poRate, setPoRate] = useState('125');
  const [poWarehouse, setPoWarehouse] = useState('Addis Ababa Main Hub (Kaliti)');
  const [poFreight, setPoFreight] = useState('0');
  const [poCustoms, setPoCustoms] = useState('0');
  const [poOther, setPoOther] = useState('0');
  const [poNotes, setPoNotes] = useState('');
  const [poLines, setPoLines] = useState<
    Array<{ productId: string; quantity: string; unitForeignCost: string }>
  >([{ productId: '', quantity: '1', unitForeignCost: '0' }]);

  // Receive Order Modal
  const [receiveTarget, setReceiveTarget] = useState<ImportOrder | null>(null);
  const [receiveSerialInputs, setReceiveSerialInputs] = useState<Record<string, string>>({});
  const [scanProductId, setScanProductId] = useState<string | null>(null);

  // Payment Modal
  const [payTarget, setPayTarget] = useState<ImportOrder | null>(null);
  const [payAmount, setPayAmount] = useState('');
  const [payAccount, setPayAccount] = useState<FinancialAccount>('Bank');
  const [payReference, setPayReference] = useState('');

  const warehouseOptions = useMemo(() => {
    const base = ['Addis Ababa Main Hub (Kaliti)', 'Bole Lemi Warehouse', 'Dire Dawa Depot'];
    const fromProducts = products.map((p) => p.warehouseLocation).filter(Boolean);
    return Array.from(new Set([...base, ...fromProducts]));
  }, [products]);

  const metrics = useMemo(() => {
    const activeShipments = importOrders.filter((o) => o.status !== 'Received').length;
    const totalImportEtb = roundEtb(
      importOrders.reduce((acc, o) => acc + o.totalLandedCostEtb, 0),
    );
    const totalPayablesEtb = roundEtb(
      importOrders.reduce((acc, o) => acc + Math.max(0, o.totalLandedCostEtb - o.paidAmountEtb), 0),
    );
    return {
      activeShipments,
      totalSuppliers: suppliers.length,
      totalImportEtb,
      totalPayablesEtb,
    };
  }, [importOrders, suppliers]);

  const filteredOrders = useMemo(() => {
    const q = search.trim().toLowerCase();
    return importOrders.filter((o) => {
      if (statusFilter !== 'all' && o.status !== statusFilter) return false;
      if (!q) return true;
      return (
        o.poNumber.toLowerCase().includes(q) ||
        o.supplierName.toLowerCase().includes(q) ||
        o.warehouseLocation.toLowerCase().includes(q) ||
        o.items.some(
          (i) =>
            i.productName.toLowerCase().includes(q) || i.modelNumber.toLowerCase().includes(q),
        )
      );
    });
  }, [importOrders, search, statusFilter]);

  const filteredSuppliers = useMemo(() => {
    const q = search.trim().toLowerCase();
    return suppliers.filter((s) => {
      if (!q) return true;
      return (
        s.name.toLowerCase().includes(q) ||
        s.country.toLowerCase().includes(q) ||
        s.contactPerson.toLowerCase().includes(q) ||
        s.email.toLowerCase().includes(q)
      );
    });
  }, [suppliers, search]);

  const livePoAllocation = useMemo(() => {
    const validLines = poLines
      .map((l) => {
        const prod = products.find((p) => p.id === l.productId);
        if (!prod) return null;
        return {
          productId: prod.id,
          productName: prod.name,
          modelNumber: prod.modelNumber,
          isSerialized: prod.isSerialized,
          quantity: Math.max(1, Math.trunc(Number(l.quantity) || 0)),
          unitForeignCost: Math.max(0, Number(l.unitForeignCost) || 0),
        };
      })
      .filter((x): x is NonNullable<typeof x> => x !== null);

    if (validLines.length === 0) {
      return { subtotalEtb: 0, totalLandedCostEtb: 0, items: [] };
    }
    return allocateImportLandedCosts({
      items: validLines,
      exchangeRateToEtb: Math.max(0.0001, Number(poRate) || 1),
      freightCostEtb: Math.max(0, Number(poFreight) || 0),
      customsDutyEtb: Math.max(0, Number(poCustoms) || 0),
      otherCostsEtb: Math.max(0, Number(poOther) || 0),
    });
  }, [poLines, products, poRate, poFreight, poCustoms, poOther]);

  if (!permissions.canViewImports) {
    return (
      <div className="bg-white border border-neutral-200 rounded-xl p-8">
        <h1 className="font-display text-xl font-bold text-[#0B0C0E]">
          {t(language, 'importsTitle')}
        </h1>
        <p className="text-sm text-neutral-600 mt-2">{t(language, 'permissionDeniedNote')}</p>
      </div>
    );
  }

  const openPoModal = () => {
    setErrorMsg(null);
    const defaultSupplier = suppliers[0];
    setPoSupplierId(defaultSupplier?.id ?? '');
    setPoCurrency(defaultSupplier?.currency ?? 'USD');
    setPoRate(defaultSupplier?.currency === 'ETB' ? '1' : '125');
    setPoWarehouse(warehouseOptions[0] ?? 'Addis Ababa Main Hub (Kaliti)');
    setPoFreight('0');
    setPoCustoms('0');
    setPoOther('0');
    setPoNotes('');
    setPoLines([
      {
        productId: products[0]?.id ?? '',
        quantity: '1',
        unitForeignCost: '1000',
      },
    ]);
    setPoModalOpen(true);
  };

  const handleCreateSupplierSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    setBusy(true);
    try {
      await onCreateSupplier({
        name: supName,
        country: supCountry,
        contactPerson: supContact,
        phone: supPhone,
        email: supEmail,
        currency: supCurrency,
        paymentTerms: supTerms,
      });
      setSupName('');
      setSupCountry('');
      setSupContact('');
      setSupPhone('');
      setSupEmail('');
      setSupTerms('LC / Wire Transfer');
      setSupplierModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleCreatePoSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    const items = poLines
      .filter((l) => l.productId && Number(l.quantity) > 0)
      .map((l) => ({
        productId: l.productId,
        quantity: Math.trunc(Number(l.quantity)),
        unitForeignCost: Math.max(0, Number(l.unitForeignCost) || 0),
      }));
    if (!poSupplierId || items.length === 0) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    setBusy(true);
    try {
      await onCreateImportOrder({
        supplierId: poSupplierId,
        currency: poCurrency,
        exchangeRateToEtb: Math.max(0.0001, Number(poRate) || 1),
        freightCostEtb: Math.max(0, Number(poFreight) || 0),
        customsDutyEtb: Math.max(0, Number(poCustoms) || 0),
        otherCostsEtb: Math.max(0, Number(poOther) || 0),
        warehouseLocation: poWarehouse,
        notes: poNotes,
        items,
      });
      setPoModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleReceiveSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!receiveTarget) return;
    setErrorMsg(null);
    const serialMap: Record<string, string[]> = {};
    for (const item of receiveTarget.items) {
      const raw = receiveSerialInputs[item.productId] ?? '';
      serialMap[item.productId] = raw
        .split(/[\n,;]+/)
        .map((s) => s.trim())
        .filter(Boolean);
    }
    setBusy(true);
    try {
      await onReceiveOrder(receiveTarget.id, serialMap);
      setReceiveTarget(null);
      setReceiveSerialInputs({});
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handlePaymentSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!payTarget) return;
    setErrorMsg(null);
    const amt = Number(payAmount);
    if (!Number.isFinite(amt) || amt <= 0) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    setBusy(true);
    try {
      await onRecordPayment(payTarget.id, amt, payAccount, payReference);
      setPayTarget(null);
      setPayAmount('');
      setPayReference('');
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="space-y-6">
      {/* Header */}
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4">
        <div>
          <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
            {t(language, 'importsTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'importsSubtitle')}</p>
        </div>

        {permissions.canManageImports && (
          <div className="flex flex-wrap items-center gap-2.5 shrink-0">
            <button
              type="button"
              onClick={() => {
                setErrorMsg(null);
                setSupplierModalOpen(true);
              }}
              className="inline-flex items-center gap-2 px-3.5 py-2.5 rounded-lg border border-neutral-300 bg-white text-[#0B0C0E] text-xs font-semibold hover:bg-neutral-50 whitespace-nowrap cursor-pointer"
            >
              <Building2 className="w-4 h-4" />
              <span>{t(language, 'addSupplierBtn')}</span>
            </button>
            <button
              type="button"
              onClick={openPoModal}
              disabled={suppliers.length === 0 || products.length === 0}
              className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 whitespace-nowrap cursor-pointer"
            >
              <Plus className="w-4 h-4" />
              <span>{t(language, 'newImportPoBtn')}</span>
            </button>
          </div>
        )}
      </div>

      {/* KPI Row */}
      <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-4 gap-4">
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiActiveShipments')}</p>
          <p className="font-mono text-3xl font-bold text-[#0B0C0E] mt-2 tabular-nums">
            {formatInteger(metrics.activeShipments)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiTotalSuppliers')}</p>
          <p className="font-mono text-3xl font-bold text-[#0B0C0E] mt-2 tabular-nums">
            {formatInteger(metrics.totalSuppliers)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiTotalImportsValue')}</p>
          <p className="font-mono text-xl font-bold text-[#0B0C0E] mt-2.5 tabular-nums whitespace-nowrap">
            {permissions.canViewPurchaseCosts ? formatEtb(metrics.totalImportEtb) : '—'}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiSupplierPayables')}</p>
          <p className="font-mono text-xl font-bold text-amber-700 mt-2.5 tabular-nums whitespace-nowrap">
            {permissions.canViewPurchaseCosts ? formatEtb(metrics.totalPayablesEtb) : '—'}
          </p>
        </div>
      </div>

      {/* Sub-navigation Tabs */}
      <div className="flex flex-wrap items-center justify-between gap-4 border-b border-neutral-200">
        <div className="flex items-center gap-6">
          <button
            type="button"
            onClick={() => setActiveTab('orders')}
            className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
              activeTab === 'orders'
                ? 'border-[#0B0C0E] text-[#0B0C0E]'
                : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
            }`}
          >
            {t(language, 'tabImportOrders')} ({importOrders.length})
          </button>
          <button
            type="button"
            onClick={() => setActiveTab('suppliers')}
            className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
              activeTab === 'suppliers'
                ? 'border-[#0B0C0E] text-[#0B0C0E]'
                : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
            }`}
          >
            {t(language, 'tabSuppliers')} ({suppliers.length})
          </button>
        </div>
      </div>

      {/* Filter Bar */}
      <div className="bg-white border border-neutral-200 rounded-xl p-4 grid grid-cols-1 sm:grid-cols-12 gap-3">
        <div className={activeTab === 'orders' ? 'sm:col-span-8 relative' : 'sm:col-span-12 relative'}>
          <Search className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
          <input
            type="search"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            placeholder={
              activeTab === 'orders'
                ? t(language, 'importSearchPlaceholder')
                : t(language, 'supplierSearchPlaceholder')
            }
            className="w-full pl-9 pr-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          />
        </div>
        {activeTab === 'orders' && (
          <div className="sm:col-span-4">
            <select
              value={statusFilter}
              onChange={(e) => setStatusFilter(e.target.value as 'all' | ImportOrderStatus)}
              className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            >
              <option value="all">{t(language, 'allStatuses')}</option>
              <option value="Ordered">{translateEnumLabel(language, 'Ordered')}</option>
              <option value="In Transit">{translateEnumLabel(language, 'In Transit')}</option>
              <option value="Customs Clearance">{translateEnumLabel(language, 'Customs Clearance')}</option>
              <option value="Received">{translateEnumLabel(language, 'Received')}</option>
            </select>
          </div>
        )}
      </div>

      {/* Tab Content */}
      {activeTab === 'orders' ? (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          {filteredOrders.length === 0 ? (
            <div className="p-10 text-center space-y-2">
              <Ship className="w-8 h-8 text-neutral-400 mx-auto" />
              <p className="text-sm font-semibold text-[#0B0C0E]">{t(language, 'noImportOrders')}</p>
            </div>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full text-left border-collapse">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-3 px-4">{t(language, 'colPoNumber')}</th>
                    <th className="py-3 px-4">{t(language, 'colSupplier')}</th>
                    <th className="py-3 px-4">{t(language, 'colEquipmentItems')}</th>
                    <th className="py-3 px-4">{t(language, 'colWarehouse')}</th>
                    {permissions.canViewPurchaseCosts && (
                      <>
                        <th className="py-3 px-4 text-right">{t(language, 'colLandedTotal')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'colPaidDue')}</th>
                      </>
                    )}
                    <th className="py-3 px-4">{t(language, 'colStatus')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100 text-xs">
                  {filteredOrders.map((o) => {
                    const remaining = Math.max(0, roundEtb(o.totalLandedCostEtb - o.paidAmountEtb));
                    const statusColor =
                      o.status === 'Received'
                        ? 'text-emerald-700'
                        : o.status === 'Customs Clearance'
                          ? 'text-amber-700'
                          : 'text-[#0B0C0E]';
                    return (
                      <tr key={o.id} className="hover:bg-neutral-50">
                        <td className="py-3 px-4 font-mono font-bold text-[#0B0C0E] whitespace-nowrap">
                          <div>{o.poNumber}</div>
                          <div className="text-[11px] font-normal text-neutral-500">
                            {o.currency} · {new Date(o.createdAt).toLocaleDateString()}
                          </div>
                        </td>
                        <td className="py-3 px-4 font-semibold text-[#0B0C0E]">{o.supplierName}</td>
                        <td className="py-3 px-4 text-neutral-700">
                          {o.items.map((it) => (
                            <div key={`${o.id}-${it.productId}`} className="truncate max-w-xs">
                              <span className="font-mono font-semibold">{it.quantity}x</span>{' '}
                              {it.productName}
                            </div>
                          ))}
                        </td>
                        <td className="py-3 px-4 text-neutral-600">{o.warehouseLocation}</td>
                        {permissions.canViewPurchaseCosts && (
                          <>
                            <td className="py-3 px-4 text-right font-mono font-semibold tabular-nums whitespace-nowrap">
                              {formatEtb(o.totalLandedCostEtb)}
                            </td>
                            <td className="py-3 px-4 text-right font-mono tabular-nums whitespace-nowrap">
                              <div className="text-neutral-700">{formatEtb(o.paidAmountEtb)}</div>
                              {remaining > 0 && (
                                <div className="text-[11px] text-amber-700">
                                  Due: {formatEtb(remaining)}
                                </div>
                              )}
                            </td>
                          </>
                        )}
                        <td className={`py-3 px-4 font-semibold whitespace-nowrap ${statusColor}`}>
                          {translateEnumLabel(language, o.status)}
                        </td>
                        <td className="py-3 px-4 text-right whitespace-nowrap space-x-1.5">
                          {permissions.canManageImports && o.status === 'Ordered' && (
                            <button
                              type="button"
                              onClick={() => onAdvanceStatus(o.id, 'In Transit')}
                              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                            >
                              <Truck className="w-3.5 h-3.5" />
                              <span>{translateEnumLabel(language, 'In Transit')}</span>
                            </button>
                          )}
                          {permissions.canManageImports && o.status === 'In Transit' && (
                            <button
                              type="button"
                              onClick={() => onAdvanceStatus(o.id, 'Customs Clearance')}
                              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                            >
                              <span>{translateEnumLabel(language, 'Customs Clearance')}</span>
                            </button>
                          )}
                          {permissions.canManageImports && o.status !== 'Received' && (
                            <button
                              type="button"
                              onClick={() => {
                                setErrorMsg(null);
                                setReceiveSerialInputs({});
                                setReceiveTarget(o);
                              }}
                              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
                            >
                              <PackageCheck className="w-3.5 h-3.5" />
                              <span>{t(language, 'receiveShipmentBtn')}</span>
                            </button>
                          )}
                          {permissions.canRecordPayments && remaining > 0.01 && (
                            <button
                              type="button"
                              onClick={() => {
                                setErrorMsg(null);
                                setPayAmount(String(remaining));
                                setPayAccount('Bank');
                                setPayReference(o.poNumber);
                                setPayTarget(o);
                              }}
                              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                            >
                              <DollarSign className="w-3.5 h-3.5" />
                              <span>{t(language, 'recordPaymentBtn')}</span>
                            </button>
                          )}
                          {o.status === 'Received' && remaining <= 0.01 && (
                            <span className="inline-flex items-center gap-1 text-emerald-700 font-semibold">
                              <CheckCircle2 className="w-3.5 h-3.5" />
                              <span>{t(language, 'settledLabel')}</span>
                            </span>
                          )}
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          )}
        </div>
      ) : (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          {filteredSuppliers.length === 0 ? (
            <div className="p-10 text-center space-y-2">
              <Building2 className="w-8 h-8 text-neutral-400 mx-auto" />
              <p className="text-sm font-semibold text-[#0B0C0E]">{t(language, 'noSuppliersYet')}</p>
            </div>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full text-left border-collapse">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-3 px-4">{t(language, 'colSupplier')}</th>
                    <th className="py-3 px-4">{t(language, 'fieldCountry')}</th>
                    <th className="py-3 px-4">{t(language, 'fieldContactPerson')}</th>
                    <th className="py-3 px-4">{t(language, 'fieldCurrency')}</th>
                    <th className="py-3 px-4">{t(language, 'fieldPaymentTerms')}</th>
                    {permissions.canViewPurchaseCosts && (
                      <th className="py-3 px-4 text-right">{t(language, 'kpiSupplierPayables')}</th>
                    )}
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100 text-xs">
                  {filteredSuppliers.map((s) => (
                    <tr key={s.id} className="hover:bg-neutral-50">
                      <td className="py-3 px-4">
                        <div className="font-semibold text-[#0B0C0E]">{s.name}</div>
                        <div className="text-[11px] text-neutral-500">{s.email || s.phone}</div>
                      </td>
                      <td className="py-3 px-4 text-neutral-700">{s.country}</td>
                      <td className="py-3 px-4 text-neutral-700">
                        <div>{s.contactPerson || '—'}</div>
                        <div className="text-[11px] text-neutral-500">{s.phone}</div>
                      </td>
                      <td className="py-3 px-4 font-mono font-semibold text-[#0B0C0E]">{s.currency}</td>
                      <td className="py-3 px-4 text-neutral-600">{s.paymentTerms}</td>
                      {permissions.canViewPurchaseCosts && (
                        <td className="py-3 px-4 text-right font-mono font-semibold tabular-nums whitespace-nowrap">
                          {formatEtb(s.totalPayableEtb)}
                        </td>
                      )}
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </div>
      )}

      {/* Create Supplier Modal */}
      {supplierModalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-lg overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">{t(language, 'addSupplierBtn')}</h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setSupplierModalOpen(false)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleCreateSupplierSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                <div className="sm:col-span-2">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'colSupplier')}
                  </label>
                  <input
                    type="text"
                    required
                    value={supName}
                    onChange={(e) => setSupName(e.target.value)}
                    placeholder="e.g. Perkins Power Global"
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldCountry')}
                  </label>
                  <input
                    type="text"
                    required
                    value={supCountry}
                    onChange={(e) => setSupCountry(e.target.value)}
                    placeholder="United Kingdom"
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldCurrency')}
                  </label>
                  <select
                    value={supCurrency}
                    onChange={(e) => setSupCurrency(e.target.value as ImportCurrency)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  >
                    {CURRENCIES.map((c) => (
                      <option key={c} value={c}>{c}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldContactPerson')}
                  </label>
                  <input
                    type="text"
                    value={supContact}
                    onChange={(e) => setSupContact(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'companyPhoneLabel')}
                  </label>
                  <input
                    type="text"
                    value={supPhone}
                    onChange={(e) => setSupPhone(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'emailLabel')}
                  </label>
                  <input
                    type="email"
                    value={supEmail}
                    onChange={(e) => setSupEmail(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldPaymentTerms')}
                  </label>
                  <input
                    type="text"
                    value={supTerms}
                    onChange={(e) => setSupTerms(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
              </div>
              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={() => setSupplierModalOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'saveSupplierBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* New Import PO Modal */}
      {poModalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-3xl max-h-[90vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between shrink-0">
              <h2 className="font-display text-base font-bold">{t(language, 'newImportPoBtn')}</h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setPoModalOpen(false)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleCreatePoSubmit} className="p-6 overflow-y-auto space-y-5">
              {errorMsg && (
                <div className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'colSupplier')}
                  </label>
                  <select
                    value={poSupplierId}
                    onChange={(e) => {
                      const nextSup = suppliers.find((s) => s.id === e.target.value);
                      setPoSupplierId(e.target.value);
                      if (nextSup) {
                        setPoCurrency(nextSup.currency);
                        setPoRate(nextSup.currency === 'ETB' ? '1' : '125');
                      }
                    }}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  >
                    {suppliers.map((s) => (
                      <option key={s.id} value={s.id}>{s.name}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldCurrency')}
                  </label>
                  <select
                    value={poCurrency}
                    onChange={(e) => {
                      const cur = e.target.value as ImportCurrency;
                      setPoCurrency(cur);
                      if (cur === 'ETB') setPoRate('1');
                    }}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  >
                    {CURRENCIES.map((c) => (
                      <option key={c} value={c}>{c}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldExchangeRate')}
                  </label>
                  <input
                    type="number"
                    step="0.01"
                    min="0.01"
                    required
                    value={poRate}
                    onChange={(e) => setPoRate(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldFreightEtb')}
                  </label>
                  <input
                    type="number"
                    min="0"
                    step="0.01"
                    value={poFreight}
                    onChange={(e) => setPoFreight(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldCustomsEtb')}
                  </label>
                  <input
                    type="number"
                    min="0"
                    step="0.01"
                    value={poCustoms}
                    onChange={(e) => setPoCustoms(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldOtherImportCostEtb')}
                  </label>
                  <input
                    type="number"
                    min="0"
                    step="0.01"
                    value={poOther}
                    onChange={(e) => setPoOther(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
                <div className="sm:col-span-2">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldToWarehouse')}
                  </label>
                  <select
                    value={poWarehouse}
                    onChange={(e) => setPoWarehouse(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  >
                    {warehouseOptions.map((w) => (
                      <option key={w} value={w}>{w}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldReason')}
                  </label>
                  <input
                    type="text"
                    value={poNotes}
                    onChange={(e) => setPoNotes(e.target.value)}
                    placeholder="Djibouti corridor shipment"
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
              </div>

              <div className="space-y-3">
                <div className="flex items-center justify-between">
                  <h3 className="text-xs font-bold text-[#0B0C0E]">{t(language, 'colEquipmentItems')}</h3>
                  <button
                    type="button"
                    onClick={() =>
                      setPoLines((prev) => [
                        ...prev,
                        { productId: products[0]?.id ?? '', quantity: '1', unitForeignCost: '1000' },
                      ])
                    }
                    className="text-xs font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                  >
                    + {t(language, 'addLineItemBtn')}
                  </button>
                </div>
                {poLines.map((line, idx) => (
                  <div key={idx} className="grid grid-cols-1 sm:grid-cols-12 gap-2 items-center">
                    <div className="sm:col-span-6">
                      <select
                        value={line.productId}
                        onChange={(e) =>
                          setPoLines((prev) =>
                            prev.map((row, i) => (i === idx ? { ...row, productId: e.target.value } : row)),
                          )
                        }
                        className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg bg-white"
                      >
                        {products.map((p) => (
                          <option key={p.id} value={p.id}>
                            {p.name} ({p.modelNumber})
                          </option>
                        ))}
                      </select>
                    </div>
                    <div className="sm:col-span-2">
                      <input
                        type="number"
                        min="1"
                        required
                        value={line.quantity}
                        onChange={(e) =>
                          setPoLines((prev) =>
                            prev.map((row, i) => (i === idx ? { ...row, quantity: e.target.value } : row)),
                          )
                        }
                        placeholder="Qty"
                        className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg"
                      />
                    </div>
                    <div className="sm:col-span-3">
                      <input
                        type="number"
                        min="0"
                        step="0.01"
                        required
                        value={line.unitForeignCost}
                        onChange={(e) =>
                          setPoLines((prev) =>
                            prev.map((row, i) =>
                              i === idx ? { ...row, unitForeignCost: e.target.value } : row,
                            ),
                          )
                        }
                        placeholder={`Unit (${poCurrency})`}
                        className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg"
                      />
                    </div>
                    <div className="sm:col-span-1 text-right">
                      {poLines.length > 1 && (
                        <button
                          type="button"
                          onClick={() => setPoLines((prev) => prev.filter((_, i) => i !== idx))}
                          className="p-1.5 text-neutral-500 hover:text-red-700 cursor-pointer"
                        >
                          <X className="w-4 h-4" />
                        </button>
                      )}
                    </div>
                  </div>
                ))}
              </div>

              <div className="p-4 rounded-lg bg-[#F6F7F9] border border-neutral-200 flex flex-wrap items-center justify-between gap-4 text-xs">
                <div>
                  <span className="text-neutral-500">{t(language, 'goodsSubtotalLabel')}:</span>{' '}
                  <span className="font-mono font-semibold text-[#0B0C0E] tabular-nums">
                    {formatEtb(livePoAllocation.subtotalEtb)}
                  </span>
                </div>
                <div>
                  <span className="text-neutral-500">{t(language, 'colLandedTotal')}:</span>{' '}
                  <span className="font-mono font-bold text-[#0B0C0E] text-sm tabular-nums">
                    {formatEtb(livePoAllocation.totalLandedCostEtb)}
                  </span>
                </div>
              </div>

              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setPoModalOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'createPoBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Receive Shipment Modal */}
      {receiveTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-xl max-h-[88vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <div>
                <h2 className="font-display text-base font-bold">
                  {t(language, 'receiveShipmentBtn')} · {receiveTarget.poNumber}
                </h2>
                <p className="text-xs text-neutral-300">{receiveTarget.warehouseLocation}</p>
              </div>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setReceiveTarget(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleReceiveSubmit} className="p-6 overflow-y-auto space-y-4">
              {errorMsg && (
                <div className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              {receiveTarget.items.map((item) => (
                <div key={item.productId} className="p-4 rounded-lg border border-neutral-200 space-y-2">
                  <div className="flex items-center justify-between text-xs">
                    <span className="font-semibold text-[#0B0C0E]">
                      {item.productName} ({item.modelNumber})
                    </span>
                    <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                      {item.quantity} units · {formatEtb(item.unitLandedCostEtb)}/unit
                    </span>
                  </div>
                  {item.isSerialized && (
                    <div>
                      <div className="flex items-center justify-between mb-1">
                        <label className="block text-[11px] font-medium text-neutral-600">
                          {t(language, 'fieldSerialNumbers')} ({item.quantity})
                        </label>
                        <button
                          type="button"
                          onClick={() => setScanProductId(item.productId)}
                          className="inline-flex items-center gap-1 text-[11px] font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                        >
                          <QrCode className="w-3.5 h-3.5" />
                          <span>{t(language, 'scanSerialBtn')}</span>
                        </button>
                      </div>
                      <textarea
                        rows={3}
                        required
                        value={receiveSerialInputs[item.productId] ?? ''}
                        onChange={(e) =>
                          setReceiveSerialInputs((prev) => ({
                            ...prev,
                            [item.productId]: e.target.value,
                          }))
                        }
                        placeholder={`Enter ${item.quantity} serial numbers (one per line or comma-separated)`}
                        className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                      />
                    </div>
                  )}
                </div>
              ))}
              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={() => setReceiveTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'confirmReceiveBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Supplier Payment Modal */}
      {payTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'recordPaymentBtn')} · {payTarget.poNumber}
              </h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setPayTarget(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handlePaymentSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldPaymentAmountEtb')}
                </label>
                <input
                  type="number"
                  step="0.01"
                  min="0.01"
                  required
                  value={payAmount}
                  onChange={(e) => setPayAmount(e.target.value)}
                  className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                />
              </div>
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldAccountLabel')}
                </label>
                <select
                  value={payAccount}
                  onChange={(e) => setPayAccount(e.target.value as FinancialAccount)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                >
                  <option value="Bank">{t(language, 'accountBank')}</option>
                  <option value="Cash">{t(language, 'accountCash')}</option>
                </select>
              </div>
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldRefCode')}
                </label>
                <input
                  type="text"
                  value={payReference}
                  onChange={(e) => setPayReference(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>
              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={() => setPayTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'recordPaymentBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}
      <QrScannerModal
        isOpen={scanProductId !== null}
        language={language}
        onDetected={(code) => {
          if (!scanProductId) return;
          setReceiveSerialInputs((prev) => {
            const cur = prev[scanProductId] ?? '';
            return {
              ...prev,
              [scanProductId]: cur.trim() ? `${cur.trim()}\n${code}` : code,
            };
          });
        }}
        onClose={() => setScanProductId(null)}
      />
    </div>
  );
}
