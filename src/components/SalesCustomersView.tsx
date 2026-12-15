import { useMemo, useState, FormEvent } from 'react';
import {
  Award,
  CheckCircle2,
  DollarSign,
  Download,
  FileText,
  Plus,
  Printer,
  Receipt,
  Search,
  UserCheck,
  UserPlus,
  Users,
  X,
} from 'lucide-react';
import {
  CompanyProfile,
  Customer,
  CustomerType,
  FinancialAccount,
  FinancialSettings,
  Language,
  Product,
  SaleDocType,
  SaleRecord,
  SerialStatus,
  SerialUnit,
  UserProfile,
} from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import { formatEtb, formatInteger, getAvailableQuantity } from '../utils/inventoryLogic';
import {
  calculateSaleTotals,
  roundEtb,
  salesToCsv,
  summarizeSalesBySeller,
} from '../utils/phase234Logic';
import { RolePermissions } from '../utils/rbac';

interface SalesCustomersViewProps {
  language: Language;
  company: CompanyProfile;
  currentUser: UserProfile;
  users: UserProfile[];
  products: Product[];
  serialUnits: SerialUnit[];
  customers: Customer[];
  sales: SaleRecord[];
  financialSettings: FinancialSettings;
  permissions: RolePermissions;
  onCreateCustomer: (input: {
    name: string;
    customerType: CustomerType;
    tinNumber: string;
    phone: string;
    email: string;
    address: string;
  }) => Promise<Customer | void>;
  onCreateSale: (input: {
    docType: SaleDocType;
    customerId: string;
    soldByUid?: string;
    applyTax: boolean;
    initialPaidEtb: number;
    paymentAccount: FinancialAccount;
    notes?: string;
    items: Array<{
      productId: string;
      quantity: number;
      unitPriceEtb: number;
      serialNumbers: string[];
    }>;
  }) => Promise<void>;
  onConvertQuotation: (
    quotationId: string,
    serialsByProductId: Record<string, string[]>,
  ) => Promise<void>;
  onRecordPayment: (
    saleId: string,
    amountEtb: number,
    account: FinancialAccount,
    reference?: string,
  ) => Promise<void>;
}

const CUSTOMER_TYPES: CustomerType[] = ['Corporate', 'Government', 'Individual'];

function triggerCsvDownload(filename: string, csv: string) {
  const blob = new Blob([csv], { type: 'text/csv;charset=utf-8;' });
  const url = URL.createObjectURL(blob);
  const link = document.createElement('a');
  link.href = url;
  link.setAttribute('download', filename);
  document.body.appendChild(link);
  link.click();
  document.body.removeChild(link);
  URL.revokeObjectURL(url);
}

export function SalesCustomersView({
  language,
  company,
  currentUser,
  users,
  products,
  serialUnits,
  customers,
  sales,
  financialSettings,
  permissions,
  onCreateCustomer,
  onCreateSale,
  onConvertQuotation,
  onRecordPayment,
}: SalesCustomersViewProps) {
  const [activeTab, setActiveTab] = useState<'sales' | 'customers' | 'sellers'>('sales');
  const [search, setSearch] = useState('');
  const [docTypeFilter, setDocTypeFilter] = useState<'all' | SaleDocType>('all');
  const [sellerFilter, setSellerFilter] = useState<string>('all');
  const [busy, setBusy] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);

  // Create Customer Modal
  const [customerModalOpen, setCustomerModalOpen] = useState(false);
  const [custName, setCustName] = useState('');
  const [custType, setCustType] = useState<CustomerType>('Corporate');
  const [custTin, setCustTin] = useState('');
  const [custPhone, setCustPhone] = useState('');
  const [custEmail, setCustEmail] = useState('');
  const [custAddress, setCustAddress] = useState('');

  // Create Sale / Quotation Modal
  const [saleModalOpen, setSaleModalOpen] = useState(false);
  const [saleDocType, setSaleDocType] = useState<SaleDocType>('Invoice');
  const [saleCustomerId, setSaleCustomerId] = useState('');
  const [saleSellerUid, setSaleSellerUid] = useState(currentUser.uid);
  const [saleApplyTax, setSaleApplyTax] = useState(true);
  const [salePaidEtb, setSalePaidEtb] = useState('0');
  const [salePaymentAccount, setSalePaymentAccount] = useState<FinancialAccount>('Bank');
  const [saleNotes, setSaleNotes] = useState('');
  const [saleLines, setSaleLines] = useState<
    Array<{ productId: string; quantity: string; unitPriceEtb: string; serialNumbers: string[] }>
  >([]);

  // Convert Quotation Modal
  const [convertTarget, setConvertTarget] = useState<SaleRecord | null>(null);
  const [convertSerials, setConvertSerials] = useState<Record<string, string[]>>({});

  // Payment Modal
  const [payTarget, setPayTarget] = useState<SaleRecord | null>(null);
  const [payAmount, setPayAmount] = useState('');
  const [payAccount, setPayAccount] = useState<FinancialAccount>('Bank');
  const [payReference, setPayReference] = useState('');

  // Printable Document Modal
  const [inspectSale, setInspectSale] = useState<SaleRecord | null>(null);

  const activeStaffUsers = useMemo(
    () => users.filter((u) => u.isActive),
    [users],
  );

  const sellerSummary = useMemo(() => summarizeSalesBySeller(sales), [sales]);

  const metrics = useMemo(() => {
    const invoices = sales.filter((s) => s.docType === 'Invoice');
    const quotations = sales.filter((s) => s.docType === 'Quotation');
    const totalInvoiced = roundEtb(invoices.reduce((acc, s) => acc + s.totalAmountEtb, 0));
    const totalCollected = roundEtb(invoices.reduce((acc, s) => acc + s.paidAmountEtb, 0));
    const totalReceivables = roundEtb(
      invoices.reduce((acc, s) => acc + Math.max(0, s.totalAmountEtb - s.paidAmountEtb), 0),
    );
    return {
      totalInvoiced,
      totalCollected,
      totalReceivables,
      quotationCount: quotations.length,
    };
  }, [sales]);

  const filteredSales = useMemo(() => {
    const q = search.trim().toLowerCase();
    return sales.filter((s) => {
      if (docTypeFilter !== 'all' && s.docType !== docTypeFilter) return false;
      if (sellerFilter !== 'all' && s.soldByUid !== sellerFilter) return false;
      if (!q) return true;
      return (
        s.documentNumber.toLowerCase().includes(q) ||
        s.customerName.toLowerCase().includes(q) ||
        s.soldByName.toLowerCase().includes(q) ||
        s.soldByEmail.toLowerCase().includes(q) ||
        s.items.some(
          (it) =>
            it.productName.toLowerCase().includes(q) ||
            it.modelNumber.toLowerCase().includes(q) ||
            it.serialNumbers.some((sn) => sn.toLowerCase().includes(q)),
        )
      );
    });
  }, [sales, search, docTypeFilter, sellerFilter]);

  const filteredCustomers = useMemo(() => {
    const q = search.trim().toLowerCase();
    return customers.filter((c) => {
      if (!q) return true;
      return (
        c.name.toLowerCase().includes(q) ||
        c.tinNumber.toLowerCase().includes(q) ||
        c.phone.toLowerCase().includes(q) ||
        c.email.toLowerCase().includes(q)
      );
    });
  }, [customers, search]);

  const liveTotals = useMemo(() => {
    const resolved = saleLines
      .map((row) => {
        const prod = products.find((p) => p.id === row.productId);
        if (!prod) return null;
        return {
          productId: prod.id,
          productName: prod.name,
          modelNumber: prod.modelNumber,
          quantity: Math.max(1, Math.trunc(Number(row.quantity) || 0)),
          unitPriceEtb: Math.max(0, Number(row.unitPriceEtb) || 0),
          unitCostEtb: prod.purchaseCostEtb,
          serialNumbers: row.serialNumbers,
        };
      })
      .filter((x): x is NonNullable<typeof x> => x !== null);
    if (resolved.length === 0) {
      return { subtotalEtb: 0, taxRatePercent: 0, taxAmountEtb: 0, totalAmountEtb: 0 };
    }
    return calculateSaleTotals({
      items: resolved,
      taxRatePercent: financialSettings.vatRatePercent,
      applyTax: saleApplyTax,
    });
  }, [saleLines, products, financialSettings.vatRatePercent, saleApplyTax]);

  if (!permissions.canViewSales) {
    return (
      <div className="bg-white border border-neutral-200 rounded-xl p-8">
        <h1 className="font-display text-xl font-bold text-[#0B0C0E]">
          {t(language, 'salesTitle')}
        </h1>
        <p className="text-sm text-neutral-600 mt-2">{t(language, 'permissionDeniedNote')}</p>
      </div>
    );
  }

  const openSaleModal = (docType: SaleDocType = 'Invoice') => {
    setErrorMsg(null);
    const firstProd = products.find((p) => p.quantityOnHand > 0) ?? products[0];
    setSaleDocType(docType);
    setSaleCustomerId(customers[0]?.id ?? '');
    setSaleSellerUid(currentUser.uid);
    setSaleApplyTax(true);
    setSalePaidEtb('0');
    setSalePaymentAccount('Bank');
    setSaleNotes('');
    setSaleLines(
      firstProd
        ? [
            {
              productId: firstProd.id,
              quantity: '1',
              unitPriceEtb: String(firstProd.sellingPriceEtb),
              serialNumbers: [],
            },
          ]
        : [],
    );
    setSaleModalOpen(true);
  };

  const handleCustomerSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    setBusy(true);
    try {
      const created = await onCreateCustomer({
        name: custName,
        customerType: custType,
        tinNumber: custTin,
        phone: custPhone,
        email: custEmail,
        address: custAddress,
      });
      if (created && created.id) {
        setSaleCustomerId(created.id);
      }
      setCustName('');
      setCustTin('');
      setCustPhone('');
      setCustEmail('');
      setCustAddress('');
      setCustomerModalOpen(false);
    } catch (err) {
      setErrorMsg(err instanceof Error ? err.message : t(language, 'errRequiredFields'));
    } finally {
      setBusy(false);
    }
  };

  const handleCreateSaleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    if (!saleCustomerId || saleLines.length === 0) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    const items = saleLines.map((row) => ({
      productId: row.productId,
      quantity: Math.max(1, Math.trunc(Number(row.quantity) || 0)),
      unitPriceEtb: Math.max(0, Number(row.unitPriceEtb) || 0),
      serialNumbers: row.serialNumbers,
    }));

    setBusy(true);
    try {
      await onCreateSale({
        docType: saleDocType,
        customerId: saleCustomerId,
        soldByUid: saleSellerUid,
        applyTax: saleApplyTax,
        initialPaidEtb: saleDocType === 'Invoice' ? Math.max(0, Number(salePaidEtb) || 0) : 0,
        paymentAccount: salePaymentAccount,
        notes: saleNotes,
        items,
      });
      setSaleModalOpen(false);
    } catch (err) {
      const code = err instanceof Error ? err.message : '';
      if (code === 'COUNT_MISMATCH') {
        setErrorMsg(t(language, 'errSerialCountMismatch'));
      } else if (code === 'INSUFFICIENT_AVAILABLE_STOCK' || code === 'SERIAL_NOT_AVAILABLE') {
        setErrorMsg(t(language, 'errInsufficientStock'));
      } else {
        setErrorMsg(code || t(language, 'errRequiredFields'));
      }
    } finally {
      setBusy(false);
    }
  };

  const handleConvertSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!convertTarget) return;
    setErrorMsg(null);
    setBusy(true);
    try {
      await onConvertQuotation(convertTarget.id, convertSerials);
      setConvertTarget(null);
      setConvertSerials({});
    } catch (err) {
      const code = err instanceof Error ? err.message : '';
      if (code === 'COUNT_MISMATCH') {
        setErrorMsg(t(language, 'errSerialCountMismatch'));
      } else if (code === 'INSUFFICIENT_AVAILABLE_STOCK' || code === 'SERIAL_NOT_AVAILABLE') {
        setErrorMsg(t(language, 'errInsufficientStock'));
      } else {
        setErrorMsg(code || t(language, 'errRequiredFields'));
      }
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
      setErrorMsg(err instanceof Error ? err.message : t(language, 'errRequiredFields'));
    } finally {
      setBusy(false);
    }
  };

  const toggleLineSerial = (lineIdx: number, serialNumber: string, maxQty: number) => {
    setSaleLines((prev) =>
      prev.map((row, i) => {
        if (i !== lineIdx) return row;
        const exists = row.serialNumbers.includes(serialNumber);
        if (exists) {
          return { ...row, serialNumbers: row.serialNumbers.filter((s) => s !== serialNumber) };
        }
        const nextSerials = [...row.serialNumbers, serialNumber];
        const nextQty = nextSerials.length > maxQty ? String(nextSerials.length) : row.quantity;
        return { ...row, quantity: nextQty, serialNumbers: nextSerials };
      }),
    );
  };

  return (
    <div className="space-y-6">
      {/* Header */}
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4 no-print">
        <div>
          <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
            {t(language, 'salesTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'salesSubtitle')}</p>
        </div>

        <div className="flex flex-wrap items-center gap-2.5 shrink-0">
          <button
            type="button"
            onClick={() =>
              triggerCsvDownload(
                'beu_erp_sales.csv',
                salesToCsv(filteredSales, company.companyName || 'BEU ERP'),
              )
            }
            disabled={filteredSales.length === 0}
            className="inline-flex items-center gap-2 px-3 py-2.5 rounded-lg border border-neutral-300 bg-white text-[#0B0C0E] text-xs font-semibold hover:bg-neutral-50 disabled:opacity-50 whitespace-nowrap cursor-pointer"
          >
            <Download className="w-4 h-4" />
            <span>{t(language, 'exportSalesCsvBtn')}</span>
          </button>
          {permissions.canRegisterSales && (
            <>
              <button
                type="button"
                onClick={() => {
                  setErrorMsg(null);
                  setCustomerModalOpen(true);
                }}
                className="inline-flex items-center gap-2 px-3.5 py-2.5 rounded-lg border border-neutral-300 bg-white text-[#0B0C0E] text-xs font-semibold hover:bg-neutral-50 whitespace-nowrap cursor-pointer"
              >
                <UserPlus className="w-4 h-4" />
                <span>{t(language, 'addCustomerBtn')}</span>
              </button>
              <button
                type="button"
                onClick={() => openSaleModal('Invoice')}
                disabled={customers.length === 0 || products.length === 0}
                className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 whitespace-nowrap cursor-pointer"
              >
                <Plus className="w-4 h-4" />
                <span>{t(language, 'newSaleBtn')}</span>
              </button>
            </>
          )}
        </div>
      </div>

      {/* KPI Row */}
      <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-4 gap-4 no-print">
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiInvoicedRevenue')}</p>
          <p className="font-mono text-xl font-bold text-[#0B0C0E] mt-2.5 tabular-nums whitespace-nowrap">
            {formatEtb(metrics.totalInvoiced)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiCollectedPayments')}</p>
          <p className="font-mono text-xl font-bold text-emerald-700 mt-2.5 tabular-nums whitespace-nowrap">
            {formatEtb(metrics.totalCollected)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiCustomerReceivables')}</p>
          <p className="font-mono text-xl font-bold text-amber-700 mt-2.5 tabular-nums whitespace-nowrap">
            {formatEtb(metrics.totalReceivables)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiOpenQuotations')}</p>
          <p className="font-mono text-3xl font-bold text-[#0B0C0E] mt-2 tabular-nums">
            {formatInteger(metrics.quotationCount)}
          </p>
        </div>
      </div>

      {/* Tabs */}
      <div className="flex flex-wrap items-center gap-6 border-b border-neutral-200 no-print">
        <button
          type="button"
          onClick={() => setActiveTab('sales')}
          className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
            activeTab === 'sales'
              ? 'border-[#0B0C0E] text-[#0B0C0E]'
              : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabSalesInvoices')} ({sales.length})
        </button>
        <button
          type="button"
          onClick={() => setActiveTab('sellers')}
          className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
            activeTab === 'sellers'
              ? 'border-[#0B0C0E] text-[#0B0C0E]'
              : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabSalesBySeller')} ({sellerSummary.length})
        </button>
        <button
          type="button"
          onClick={() => setActiveTab('customers')}
          className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
            activeTab === 'customers'
              ? 'border-[#0B0C0E] text-[#0B0C0E]'
              : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabCustomers')} ({customers.length})
        </button>
      </div>

      {/* Filter Bar */}
      {activeTab !== 'sellers' && (
        <div className="bg-white border border-neutral-200 rounded-xl p-4 grid grid-cols-1 sm:grid-cols-12 gap-3 no-print">
          <div className={activeTab === 'sales' ? 'sm:col-span-6 relative' : 'sm:col-span-12 relative'}>
            <Search className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
            <input
              type="search"
              value={search}
              onChange={(e) => setSearch(e.target.value)}
              placeholder={
                activeTab === 'sales'
                  ? t(language, 'salesSearchPlaceholder')
                  : t(language, 'customerSearchPlaceholder')
              }
              className="w-full pl-9 pr-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            />
          </div>
          {activeTab === 'sales' && (
            <>
              <div className="sm:col-span-3">
                <select
                  value={docTypeFilter}
                  onChange={(e) => setDocTypeFilter(e.target.value as 'all' | SaleDocType)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                >
                  <option value="all">{t(language, 'allDocTypes')}</option>
                  <option value="Invoice">{translateEnumLabel(language, 'Invoice')}</option>
                  <option value="Quotation">{translateEnumLabel(language, 'Quotation')}</option>
                </select>
              </div>
              <div className="sm:col-span-3">
                <select
                  value={sellerFilter}
                  onChange={(e) => setSellerFilter(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                >
                  <option value="all">{t(language, 'allSellersFilter')}</option>
                  {sellerSummary.map((sel) => (
                    <option key={sel.soldByUid} value={sel.soldByUid}>
                      {sel.soldByName}
                    </option>
                  ))}
                </select>
              </div>
            </>
          )}
        </div>
      )}

      {/* Tab Views */}
      {activeTab === 'sales' && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden no-print">
          {filteredSales.length === 0 ? (
            <div className="p-10 text-center space-y-2">
              <Receipt className="w-8 h-8 text-neutral-400 mx-auto" />
              <p className="text-sm font-semibold text-[#0B0C0E]">{t(language, 'noSalesYet')}</p>
            </div>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full text-left border-collapse">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-3 px-4">{t(language, 'colDocNumber')}</th>
                    <th className="py-3 px-4">{t(language, 'colCustomer')}</th>
                    <th className="py-3 px-4">{t(language, 'colEquipmentItems')}</th>
                    <th className="py-3 px-4">{t(language, 'colSoldBy')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'colTotalEtb')}</th>
                    <th className="py-3 px-4">{t(language, 'colStatus')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100 text-xs">
                  {filteredSales.map((s) => {
                    const remaining =
                      s.docType === 'Invoice'
                        ? Math.max(0, roundEtb(s.totalAmountEtb - s.paidAmountEtb))
                        : 0;
                    const statusColor =
                      s.paymentStatus === 'Paid'
                        ? 'text-emerald-700'
                        : s.paymentStatus === 'Partial'
                          ? 'text-amber-700'
                          : s.paymentStatus === 'Unpaid'
                            ? 'text-red-700'
                            : 'text-neutral-600';
                    return (
                      <tr key={s.id} className="hover:bg-neutral-50">
                        <td className="py-3 px-4 whitespace-nowrap">
                          <div className="font-mono font-bold text-[#0B0C0E]">{s.documentNumber}</div>
                          <div className="text-[11px] text-neutral-500">
                            {translateEnumLabel(language, s.docType)} · {new Date(s.createdAt).toLocaleDateString()}
                          </div>
                        </td>
                        <td className="py-3 px-4">
                          <div className="font-semibold text-[#0B0C0E]">{s.customerName}</div>
                          {s.customerTin && (
                            <div className="font-mono text-[11px] text-neutral-500">TIN: {s.customerTin}</div>
                          )}
                        </td>
                        <td className="py-3 px-4 text-neutral-700">
                          {s.items.map((it) => (
                            <div key={`${s.id}-${it.productId}`} className="mb-1 last:mb-0">
                              <span className="font-mono font-semibold">{it.quantity}x</span> {it.productName}
                              {it.serialNumbers.length > 0 && (
                                <div className="font-mono text-[11px] text-neutral-500">
                                  SN: {it.serialNumbers.join(', ')}
                                </div>
                              )}
                            </div>
                          ))}
                        </td>
                        <td className="py-3 px-4">
                          <div className="font-semibold text-[#0B0C0E] flex items-center gap-1.5">
                            <UserCheck className="w-3.5 h-3.5 text-[#CA8A04] shrink-0" />
                            <span>{s.soldByName}</span>
                          </div>
                          <div className="text-[11px] text-neutral-500">{s.soldByEmail}</div>
                          <div className="text-[11px] text-neutral-500">
                            {translateEnumLabel(language, s.soldByRole)}
                          </div>
                        </td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums whitespace-nowrap">
                          <div className="font-bold text-[#0B0C0E]">{formatEtb(s.totalAmountEtb)}</div>
                          {s.docType === 'Invoice' && (
                            <div className="text-[11px] text-neutral-500">
                              Paid: {formatEtb(s.paidAmountEtb)}
                            </div>
                          )}
                        </td>
                        <td className={`py-3 px-4 font-semibold whitespace-nowrap ${statusColor}`}>
                          {translateEnumLabel(language, s.paymentStatus)}
                        </td>
                        <td className="py-3 px-4 text-right whitespace-nowrap space-x-1.5">
                          <button
                            type="button"
                            onClick={() => setInspectSale(s)}
                            className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                          >
                            <FileText className="w-3.5 h-3.5" />
                            <span>{t(language, 'viewInvoiceBtn')}</span>
                          </button>
                          {s.docType === 'Quotation' && permissions.canRegisterSales && (
                            <button
                              type="button"
                              onClick={() => {
                                setErrorMsg(null);
                                const initMap: Record<string, string[]> = {};
                                s.items.forEach((it) => {
                                  initMap[it.productId] = it.serialNumbers ?? [];
                                });
                                setConvertSerials(initMap);
                                setConvertTarget(s);
                              }}
                              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
                            >
                              <CheckCircle2 className="w-3.5 h-3.5" />
                              <span>{t(language, 'convertInvoiceBtn')}</span>
                            </button>
                          )}
                          {s.docType === 'Invoice' && permissions.canRecordPayments && remaining > 0.01 && (
                            <button
                              type="button"
                              onClick={() => {
                                setErrorMsg(null);
                                setPayAmount(String(remaining));
                                setPayAccount(s.paymentAccount);
                                setPayReference(s.documentNumber);
                                setPayTarget(s);
                              }}
                              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
                            >
                              <DollarSign className="w-3.5 h-3.5" />
                              <span>{t(language, 'recordPaymentBtn')}</span>
                            </button>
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
      )}

      {activeTab === 'sellers' && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden no-print">
          {sellerSummary.length === 0 ? (
            <div className="p-10 text-center space-y-2">
              <Award className="w-8 h-8 text-neutral-400 mx-auto" />
              <p className="text-sm font-semibold text-[#0B0C0E]">{t(language, 'noSalesYet')}</p>
            </div>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full text-left border-collapse">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-3 px-4">{t(language, 'colSoldBy')}</th>
                    <th className="py-3 px-4">{t(language, 'colRole')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'colInvoicesCount')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'colQuotationsCount')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'colUnitsSold')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'kpiInvoicedRevenue')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'kpiCollectedPayments')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'kpiCustomerReceivables')}</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100 text-xs">
                  {sellerSummary.map((row) => (
                    <tr key={row.soldByUid} className="hover:bg-neutral-50">
                      <td className="py-3 px-4">
                        <div className="font-semibold text-[#0B0C0E]">{row.soldByName}</div>
                        <div className="text-[11px] text-neutral-500">{row.soldByEmail}</div>
                      </td>
                      <td className="py-3 px-4 text-neutral-700">
                        {translateEnumLabel(language, row.soldByRole)}
                      </td>
                      <td className="py-3 px-4 text-right font-mono font-semibold tabular-nums">
                        {formatInteger(row.invoiceCount)}
                      </td>
                      <td className="py-3 px-4 text-right font-mono tabular-nums text-neutral-600">
                        {formatInteger(row.quotationCount)}
                      </td>
                      <td className="py-3 px-4 text-right font-mono font-semibold tabular-nums">
                        {formatInteger(row.unitsSold)}
                      </td>
                      <td className="py-3 px-4 text-right font-mono font-bold text-[#0B0C0E] tabular-nums whitespace-nowrap">
                        {formatEtb(row.totalSalesEtb)}
                      </td>
                      <td className="py-3 px-4 text-right font-mono text-emerald-700 tabular-nums whitespace-nowrap">
                        {formatEtb(row.collectedEtb)}
                      </td>
                      <td className="py-3 px-4 text-right font-mono text-amber-700 tabular-nums whitespace-nowrap">
                        {formatEtb(row.outstandingEtb)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </div>
      )}

      {activeTab === 'customers' && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden no-print">
          {filteredCustomers.length === 0 ? (
            <div className="p-10 text-center space-y-2">
              <Users className="w-8 h-8 text-neutral-400 mx-auto" />
              <p className="text-sm font-semibold text-[#0B0C0E]">{t(language, 'noCustomersYet')}</p>
            </div>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full text-left border-collapse">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-3 px-4">{t(language, 'colCustomer')}</th>
                    <th className="py-3 px-4">{t(language, 'fieldCustomerType')}</th>
                    <th className="py-3 px-4">{t(language, 'fieldTinNumber')}</th>
                    <th className="py-3 px-4">{t(language, 'fieldContactInfo')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'colTotalPurchased')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'kpiCustomerReceivables')}</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100 text-xs">
                  {filteredCustomers.map((c) => (
                    <tr key={c.id} className="hover:bg-neutral-50">
                      <td className="py-3 px-4">
                        <div className="font-semibold text-[#0B0C0E]">{c.name}</div>
                        <div className="text-[11px] text-neutral-500">{c.address || '—'}</div>
                      </td>
                      <td className="py-3 px-4 text-neutral-700">
                        {translateEnumLabel(language, c.customerType)}
                      </td>
                      <td className="py-3 px-4 font-mono text-neutral-600">{c.tinNumber || '—'}</td>
                      <td className="py-3 px-4 text-neutral-600">
                        <div>{c.phone || '—'}</div>
                        <div className="text-[11px] text-neutral-500">{c.email}</div>
                      </td>
                      <td className="py-3 px-4 text-right font-mono font-semibold tabular-nums whitespace-nowrap">
                        {formatEtb(c.totalPurchasedEtb)}
                      </td>
                      <td className="py-3 px-4 text-right font-mono font-semibold text-amber-700 tabular-nums whitespace-nowrap">
                        {formatEtb(c.outstandingBalanceEtb)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </div>
      )}

      {/* Create Customer Modal */}
      {customerModalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-lg overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">{t(language, 'addCustomerBtn')}</h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setCustomerModalOpen(false)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleCustomerSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                <div className="sm:col-span-2">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'colCustomer')}
                  </label>
                  <input
                    type="text"
                    required
                    value={custName}
                    onChange={(e) => setCustName(e.target.value)}
                    placeholder="e.g. Nile Construction PLC"
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldCustomerType')}
                  </label>
                  <select
                    value={custType}
                    onChange={(e) => setCustType(e.target.value as CustomerType)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                  >
                    {CUSTOMER_TYPES.map((ct) => (
                      <option key={ct} value={ct}>{translateEnumLabel(language, ct)}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldTinNumber')}
                  </label>
                  <input
                    type="text"
                    value={custTin}
                    onChange={(e) => setCustTin(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'companyPhoneLabel')}
                  </label>
                  <input
                    type="text"
                    value={custPhone}
                    onChange={(e) => setCustPhone(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'emailLabel')}
                  </label>
                  <input
                    type="email"
                    value={custEmail}
                    onChange={(e) => setCustEmail(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>
                <div className="sm:col-span-2">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'companyAddressLabel')}
                  </label>
                  <input
                    type="text"
                    value={custAddress}
                    onChange={(e) => setCustAddress(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>
              </div>
              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={() => setCustomerModalOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'saveCustomerBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* New Sale / Quotation Modal */}
      {saleModalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-3xl max-h-[90vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between shrink-0">
              <h2 className="font-display text-base font-bold">{t(language, 'newSaleBtn')}</h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setSaleModalOpen(false)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleCreateSaleSubmit} className="p-6 overflow-y-auto space-y-5">
              {errorMsg && (
                <div className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}

              <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldDocType')}
                  </label>
                  <select
                    value={saleDocType}
                    onChange={(e) => setSaleDocType(e.target.value as SaleDocType)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                  >
                    <option value="Invoice">{translateEnumLabel(language, 'Invoice')}</option>
                    <option value="Quotation">{translateEnumLabel(language, 'Quotation')}</option>
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'colCustomer')}
                  </label>
                  <select
                    value={saleCustomerId}
                    onChange={(e) => setSaleCustomerId(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                  >
                    {customers.map((c) => (
                      <option key={c.id} value={c.id}>{c.name}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'colSoldBy')}
                  </label>
                  {permissions.canReassignSeller ? (
                    <select
                      value={saleSellerUid}
                      onChange={(e) => setSaleSellerUid(e.target.value)}
                      className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                    >
                      {activeStaffUsers.map((u) => (
                        <option key={u.uid} value={u.uid}>
                          {u.displayName} ({translateEnumLabel(language, u.role)})
                        </option>
                      ))}
                    </select>
                  ) : (
                    <div className="px-3 py-2 text-sm bg-neutral-100 border border-neutral-200 rounded-lg text-[#0B0C0E] truncate">
                      {currentUser.displayName} ({currentUser.email})
                    </div>
                  )}
                </div>
              </div>

              {/* Line items + Serial unit picker */}
              <div className="space-y-3">
                <div className="flex items-center justify-between">
                  <h3 className="text-xs font-bold text-[#0B0C0E]">{t(language, 'colEquipmentItems')}</h3>
                  <button
                    type="button"
                    onClick={() => {
                      const p = products[0];
                      if (!p) return;
                      setSaleLines((prev) => [
                        ...prev,
                        {
                          productId: p.id,
                          quantity: '1',
                          unitPriceEtb: String(p.sellingPriceEtb),
                          serialNumbers: [],
                        },
                      ]);
                    }}
                    className="text-xs font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                  >
                    + {t(language, 'addLineItemBtn')}
                  </button>
                </div>

                {saleLines.map((line, idx) => {
                  const selectedProduct = products.find((p) => p.id === line.productId);
                  const qtyNum = Math.max(1, Math.trunc(Number(line.quantity) || 1));
                  const eligibleSerials = selectedProduct
                    ? serialUnits.filter(
                        (u) =>
                          u.productId === selectedProduct.id &&
                          (u.status === SerialStatus.IN_STOCK || u.status === SerialStatus.RESERVED),
                      )
                    : [];

                  return (
                    <div key={idx} className="p-4 rounded-lg border border-neutral-200 space-y-3">
                      <div className="grid grid-cols-1 sm:grid-cols-12 gap-2 items-center">
                        <div className="sm:col-span-6">
                          <select
                            value={line.productId}
                            onChange={(e) => {
                              const nextProd = products.find((p) => p.id === e.target.value);
                              setSaleLines((prev) =>
                                prev.map((row, i) =>
                                  i === idx
                                    ? {
                                        ...row,
                                        productId: e.target.value,
                                        unitPriceEtb: nextProd ? String(nextProd.sellingPriceEtb) : row.unitPriceEtb,
                                        serialNumbers: [],
                                      }
                                    : row,
                                ),
                              );
                            }}
                            className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg bg-white"
                          >
                            {products.map((p) => {
                              const avail = getAvailableQuantity(p.quantityOnHand, p.quantityReserved);
                              return (
                                <option key={p.id} value={p.id}>
                                  {p.name} ({p.modelNumber}) · Avail: {avail}
                                </option>
                              );
                            })}
                          </select>
                        </div>
                        <div className="sm:col-span-2">
                          <input
                            type="number"
                            min="1"
                            required
                            value={line.quantity}
                            onChange={(e) =>
                              setSaleLines((prev) =>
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
                            value={line.unitPriceEtb}
                            onChange={(e) =>
                              setSaleLines((prev) =>
                                prev.map((row, i) =>
                                  i === idx ? { ...row, unitPriceEtb: e.target.value } : row,
                                ),
                              )
                            }
                            placeholder="Price ETB"
                            className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg"
                          />
                        </div>
                        <div className="sm:col-span-1 text-right">
                          {saleLines.length > 1 && (
                            <button
                              type="button"
                              onClick={() => setSaleLines((prev) => prev.filter((_, i) => i !== idx))}
                              className="p-1.5 text-neutral-500 hover:text-red-700 cursor-pointer"
                            >
                              <X className="w-4 h-4" />
                            </button>
                          )}
                        </div>
                      </div>

                      {selectedProduct?.isSerialized && saleDocType === 'Invoice' && (
                        <div className="space-y-1.5">
                          <p className="text-[11px] font-semibold text-neutral-600">
                            {t(language, 'selectSerialsForSale')} ({line.serialNumbers.length} / {qtyNum})
                          </p>
                          {eligibleSerials.length === 0 ? (
                            <p className="text-[11px] text-red-700">{t(language, 'noAvailableSerials')}</p>
                          ) : (
                            <div className="flex flex-wrap gap-1.5 max-h-28 overflow-y-auto">
                              {eligibleSerials.map((unit) => {
                                const checked = line.serialNumbers.includes(unit.serialNumber);
                                return (
                                  <button
                                    key={unit.id}
                                    type="button"
                                    onClick={() => toggleLineSerial(idx, unit.serialNumber, qtyNum)}
                                    className={`px-2 py-1 rounded text-[11px] font-mono border cursor-pointer ${
                                      checked
                                        ? 'bg-[#0B0C0E] text-[#FACC15] border-[#0B0C0E] font-bold'
                                        : 'bg-white text-[#0B0C0E] border-neutral-300 hover:bg-neutral-100'
                                    }`}
                                  >
                                    {unit.serialNumber}
                                    {unit.status === SerialStatus.RESERVED ? ' (Res)' : ''}
                                  </button>
                                );
                              })}
                            </div>
                          )}
                        </div>
                      )}
                    </div>
                  );
                })}
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-3 gap-4 items-end">
                <label className="flex items-center gap-2 text-xs font-semibold text-[#0B0C0E] cursor-pointer pb-2">
                  <input
                    type="checkbox"
                    checked={saleApplyTax}
                    onChange={(e) => setSaleApplyTax(e.target.checked)}
                    className="w-4 h-4 accent-[#0B0C0E]"
                  />
                  <span>
                    {t(language, 'applyVatLabel')} ({financialSettings.vatRatePercent}%)
                  </span>
                </label>

                {saleDocType === 'Invoice' && (
                  <>
                    <div>
                      <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                        {t(language, 'fieldInitialPaidEtb')}
                      </label>
                      <input
                        type="number"
                        min="0"
                        step="0.01"
                        value={salePaidEtb}
                        onChange={(e) => setSalePaidEtb(e.target.value)}
                        className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                      />
                    </div>
                    <div>
                      <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                        {t(language, 'fieldAccountLabel')}
                      </label>
                      <select
                        value={salePaymentAccount}
                        onChange={(e) => setSalePaymentAccount(e.target.value as FinancialAccount)}
                        className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                      >
                        <option value="Bank">{t(language, 'accountBank')}</option>
                        <option value="Cash">{t(language, 'accountCash')}</option>
                      </select>
                    </div>
                  </>
                )}
              </div>

              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldReason')}
                </label>
                <input
                  type="text"
                  value={saleNotes}
                  onChange={(e) => setSaleNotes(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>

              <div className="p-4 rounded-lg bg-[#F6F7F9] border border-neutral-200 flex flex-wrap items-center justify-between gap-4 text-xs">
                <div>
                  <span className="text-neutral-500">{t(language, 'subtotalLabel')}:</span>{' '}
                  <span className="font-mono font-semibold tabular-nums">
                    {formatEtb(liveTotals.subtotalEtb)}
                  </span>
                </div>
                <div>
                  <span className="text-neutral-500">{t(language, 'vatAmountLabel')}:</span>{' '}
                  <span className="font-mono font-semibold tabular-nums">
                    {formatEtb(liveTotals.taxAmountEtb)}
                  </span>
                </div>
                <div>
                  <span className="text-neutral-500">{t(language, 'colTotalEtb')}:</span>{' '}
                  <span className="font-mono font-bold text-[#0B0C0E] text-sm tabular-nums">
                    {formatEtb(liveTotals.totalAmountEtb)}
                  </span>
                </div>
              </div>

              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setSaleModalOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {saleDocType === 'Invoice' ? t(language, 'issueInvoiceBtn') : t(language, 'saveQuotationBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Convert Quotation to Invoice Modal */}
      {convertTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-xl max-h-[88vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'convertInvoiceBtn')} · {convertTarget.documentNumber}
              </h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setConvertTarget(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleConvertSubmit} className="p-6 overflow-y-auto space-y-4">
              {errorMsg && (
                <div className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              {convertTarget.items.map((item) => {
                const prod = products.find((p) => p.id === item.productId);
                const eligible = serialUnits.filter(
                  (u) =>
                    u.productId === item.productId &&
                    (u.status === SerialStatus.IN_STOCK || u.status === SerialStatus.RESERVED),
                );
                const chosen = convertSerials[item.productId] ?? [];
                return (
                  <div key={item.productId} className="p-4 rounded-lg border border-neutral-200 space-y-2">
                    <div className="flex items-center justify-between text-xs">
                      <span className="font-semibold text-[#0B0C0E]">
                        {item.productName} ({item.modelNumber})
                      </span>
                      <span className="font-mono font-bold tabular-nums">Qty: {item.quantity}</span>
                    </div>
                    {prod?.isSerialized && (
                      <div className="space-y-1.5">
                        <p className="text-[11px] text-neutral-600">
                          {t(language, 'selectSerialsForSale')} ({chosen.length} / {item.quantity})
                        </p>
                        <div className="flex flex-wrap gap-1.5">
                          {eligible.map((unit) => {
                            const active = chosen.includes(unit.serialNumber);
                            return (
                              <button
                                key={unit.id}
                                type="button"
                                onClick={() => {
                                  const next = active
                                    ? chosen.filter((s) => s !== unit.serialNumber)
                                    : [...chosen, unit.serialNumber];
                                  setConvertSerials((prev) => ({
                                    ...prev,
                                    [item.productId]: next,
                                  }));
                                }}
                                className={`px-2 py-1 rounded text-[11px] font-mono border cursor-pointer ${
                                  active
                                    ? 'bg-[#0B0C0E] text-[#FACC15] border-[#0B0C0E] font-bold'
                                    : 'bg-white text-[#0B0C0E] border-neutral-300'
                                }`}
                              >
                                {unit.serialNumber}
                              </button>
                            );
                          })}
                        </div>
                      </div>
                    )}
                  </div>
                );
              })}
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setConvertTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'issueInvoiceBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Record Sale Payment Modal */}
      {payTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'recordPaymentBtn')} · {payTarget.documentNumber}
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
                  className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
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
              <div className="flex justify-end gap-2">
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

      {/* Printable Invoice / Quotation Modal */}
      {inspectSale && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-2xl max-h-[92vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between no-print">
              <h2 className="font-mono text-base font-bold">{inspectSale.documentNumber}</h2>
              <div className="flex items-center gap-2">
                <button
                  type="button"
                  onClick={() => window.print()}
                  className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
                >
                  <Printer className="w-3.5 h-3.5" />
                  <span>{t(language, 'printReport')}</span>
                </button>
                <button
                  type="button"
                  aria-label={t(language, 'close')}
                  onClick={() => setInspectSale(null)}
                  className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
                >
                  <X className="w-5 h-5" />
                </button>
              </div>
            </div>

            <div className="p-8 overflow-y-auto space-y-6 text-xs">
              {/* Seller Company Header */}
              <div className="flex flex-wrap items-start justify-between gap-4 border-b border-neutral-200 pb-5">
                <div>
                  <h3 className="font-display text-xl font-bold text-[#0B0C0E]">
                    {company.isConfigured ? company.companyName : t(language, 'brandName')}
                  </h3>
                  {company.address && <p className="text-neutral-600 mt-1">{company.address}</p>}
                  {(company.phone || company.companyEmail) && (
                    <p className="text-neutral-600">
                      {[company.phone, company.companyEmail].filter(Boolean).join(' · ')}
                    </p>
                  )}
                  {company.registrationNumber && (
                    <p className="font-mono text-neutral-500 mt-0.5">TIN: {company.registrationNumber}</p>
                  )}
                </div>
                <div className="text-right">
                  <p className="text-sm font-bold text-[#0B0C0E] uppercase tracking-wide">
                    {translateEnumLabel(language, inspectSale.docType)}
                  </p>
                  <p className="font-mono text-base font-bold text-[#0B0C0E] mt-1">
                    {inspectSale.documentNumber}
                  </p>
                  <p className="text-neutral-500 mt-0.5">
                    {new Date(inspectSale.createdAt).toLocaleString()}
                  </p>
                </div>
              </div>

              {/* Customer & Seller Attribution */}
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-4 bg-[#F6F7F9] border border-neutral-200 rounded-lg p-4">
                <div>
                  <p className="text-[11px] font-semibold text-neutral-500">{t(language, 'colCustomer')}</p>
                  <p className="font-bold text-[#0B0C0E] text-sm mt-0.5">{inspectSale.customerName}</p>
                  {inspectSale.customerTin && (
                    <p className="font-mono text-neutral-600 mt-0.5">TIN: {inspectSale.customerTin}</p>
                  )}
                </div>
                <div>
                  <p className="text-[11px] font-semibold text-neutral-500">{t(language, 'colSoldBy')}</p>
                  <p className="font-bold text-[#0B0C0E] text-sm mt-0.5">{inspectSale.soldByName}</p>
                  <p className="text-neutral-600">
                    {inspectSale.soldByEmail} · {translateEnumLabel(language, inspectSale.soldByRole)}
                  </p>
                </div>
              </div>

              {/* Items Table */}
              <table className="w-full text-left border-collapse">
                <thead>
                  <tr className="border-b border-neutral-300 text-[11px] font-semibold text-neutral-500">
                    <th className="py-2">{t(language, 'colProduct')}</th>
                    <th className="py-2 text-right">{t(language, 'fieldOpQty')}</th>
                    <th className="py-2 text-right">{t(language, 'colPrice')}</th>
                    <th className="py-2 text-right">{t(language, 'colTotalEtb')}</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-200">
                  {inspectSale.items.map((it) => (
                    <tr key={it.productId}>
                      <td className="py-2.5">
                        <div className="font-semibold text-[#0B0C0E]">
                          {it.productName} ({it.modelNumber})
                        </div>
                        {it.serialNumbers.length > 0 && (
                          <div className="font-mono text-[11px] text-neutral-600 mt-0.5">
                            SN: {it.serialNumbers.join(', ')}
                          </div>
                        )}
                      </td>
                      <td className="py-2.5 text-right font-mono tabular-nums">{it.quantity}</td>
                      <td className="py-2.5 text-right font-mono tabular-nums">
                        {formatEtb(it.unitPriceEtb)}
                      </td>
                      <td className="py-2.5 text-right font-mono font-semibold tabular-nums">
                        {formatEtb(it.lineTotalEtb)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>

              {/* Totals */}
              <div className="border-t border-neutral-300 pt-4 flex flex-col items-end space-y-1.5 font-mono tabular-nums">
                <div className="flex justify-between w-64">
                  <span className="text-neutral-600">{t(language, 'subtotalLabel')}:</span>
                  <span>{formatEtb(inspectSale.subtotalEtb)}</span>
                </div>
                <div className="flex justify-between w-64">
                  <span className="text-neutral-600">
                    {t(language, 'vatAmountLabel')} ({inspectSale.taxRatePercent}%):
                  </span>
                  <span>{formatEtb(inspectSale.taxAmountEtb)}</span>
                </div>
                <div className="flex justify-between w-64 text-sm font-bold text-[#0B0C0E] border-t border-neutral-200 pt-1.5">
                  <span>{t(language, 'colTotalEtb')}:</span>
                  <span>{formatEtb(inspectSale.totalAmountEtb)}</span>
                </div>
                {inspectSale.docType === 'Invoice' && (
                  <>
                    <div className="flex justify-between w-64 text-emerald-700">
                      <span>{t(language, 'paidLabel')}:</span>
                      <span>{formatEtb(inspectSale.paidAmountEtb)}</span>
                    </div>
                    <div className="flex justify-between w-64 font-semibold text-amber-700">
                      <span>{t(language, 'balanceDueLabel')}:</span>
                      <span>
                        {formatEtb(Math.max(0, roundEtb(inspectSale.totalAmountEtb - inspectSale.paidAmountEtb)))}
                      </span>
                    </div>
                  </>
                )}
              </div>

              <div className="border-t border-neutral-200 pt-4 flex items-center justify-between text-[11px] text-neutral-500">
                <span>
                  {t(language, 'registeredByLabel')}: {inspectSale.registeredByName}
                </span>
                <span>{t(language, 'developedBy')}</span>
              </div>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
