import { useMemo, useState, FormEvent } from 'react';
import {
  AlertTriangle,
  Award,
  CheckCircle2,
  Clock,
  DollarSign,
  Download,
  FileText,
  Lock,
  Plus,
  Printer,
  QrCode,
  Receipt,
  RotateCcw,
  Search,
  Trash2,
  UploadCloud,
  UserCheck,
  UserPlus,
  Users,
  X,
} from 'lucide-react';
import { QrScannerModal } from './QrScannerModal';
import {
  CompanyProfile,
  Customer,
  CustomerStatementReport,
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
  UserRole,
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
import { OfflineSaleDraft } from '../utils/offlineDraftQueue';
import { formatPhase2Error } from '../services/supabasePhase2';
import { scrollToTop, useScrollToFeedback } from '../utils/scrollFeedback';
import {
  getCustomerStatementSupabase,
  updateCustomerCreditLimitSupabase,
} from '../services/supabasePhase5';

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
  supabaseMode?: boolean;
  isOnline?: boolean;
  offlineDrafts?: OfflineSaleDraft[];
  onCreateCustomer: (input: {
    name: string;
    customerType: CustomerType;
    tinNumber: string;
    phone: string;
    email: string;
    address: string;
    creditLimitEtb?: number;
  }) => Promise<Customer | void>;
  onCreateSale: (input: {
    docType: SaleDocType;
    customerId: string;
    soldByUid?: string;
    applyTax: boolean;
    discountPercent?: number;
    initialPaidEtb: number;
    paymentAccount: FinancialAccount;
    notes?: string;
    items: Array<{
      productId: string;
      quantity: number;
      unitPriceEtb: number;
      serialNumbers: string[];
      warrantyMonths?: number;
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
    paymentDate?: string,
  ) => Promise<void>;
  onSaveServerDraft?: (input: {
    docType: SaleDocType;
    customerId: string;
    soldByUid?: string;
    applyTax: boolean;
    discountPercent?: number;
    notes?: string;
    reserveSerials?: boolean;
    items: Array<{
      productId: string;
      quantity: number;
      unitPriceEtb: number;
      serialNumbers: string[];
      warrantyMonths?: number;
    }>;
  }) => Promise<void>;
  onFinalizeDraft?: (
    draftId: string,
    initialPaidEtb: number,
    account: FinancialAccount,
    reference?: string,
  ) => Promise<void>;
  onApproveDiscount?: (saleId: string) => Promise<void>;
  onIssueCreditNote?: (
    saleId: string,
    reason: string,
    refundAccount: FinancialAccount,
    restock: boolean,
  ) => Promise<void>;
  onSaveOfflineDraft?: (
    draft: Omit<OfflineSaleDraft, 'id' | 'createdAt' | 'updatedAt'>,
  ) => Promise<void>;
  onUploadOfflineDrafts?: () => Promise<void>;
  onDiscardOfflineDraft?: (draftId: string) => Promise<void>;
  onRefreshData?: () => Promise<void>;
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
  supabaseMode = false,
  isOnline = true,
  offlineDrafts = [],
  onCreateCustomer,
  onCreateSale,
  onConvertQuotation,
  onRecordPayment,
  onSaveServerDraft,
  onFinalizeDraft,
  onApproveDiscount,
  onIssueCreditNote,
  onSaveOfflineDraft,
  onUploadOfflineDrafts,
  onDiscardOfflineDraft,
  onRefreshData,
}: SalesCustomersViewProps) {
  const [activeTab, setActiveTab] = useState<'sales' | 'customers' | 'sellers'>('sales');
  const [search, setSearch] = useState('');
  const [docTypeFilter, setDocTypeFilter] = useState<'all' | SaleDocType>('all');
  const [sellerFilter, setSellerFilter] = useState<string>('all');
  const [busy, setBusy] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const feedbackRef = useScrollToFeedback<HTMLDivElement>(errorMsg);
  const modalFeedbackRef = useScrollToFeedback<HTMLDivElement>(errorMsg);

  // Create Customer Modal
  const [customerModalOpen, setCustomerModalOpen] = useState(false);
  const [custName, setCustName] = useState('');
  const [custType, setCustType] = useState<CustomerType>('Corporate');
  const [custTin, setCustTin] = useState('');
  const [custPhone, setCustPhone] = useState('');
  const [custEmail, setCustEmail] = useState('');
  const [custAddress, setCustAddress] = useState('');
  const [custCreditLimit, setCustCreditLimit] = useState('0');

  // Create Sale / Quotation Modal
  const [saleModalOpen, setSaleModalOpen] = useState(false);
  const [saleDocType, setSaleDocType] = useState<SaleDocType>('Invoice');
  const [saleCustomerId, setSaleCustomerId] = useState('');
  const [saleSellerUid, setSaleSellerUid] = useState(currentUser.uid);
  const [saleApplyTax, setSaleApplyTax] = useState(true);
  const [saleDiscountPercent, setSaleDiscountPercent] = useState('0');
  const [salePaidEtb, setSalePaidEtb] = useState('0');
  const [salePaymentAccount, setSalePaymentAccount] = useState<FinancialAccount>('Bank');
  const [saleNotes, setSaleNotes] = useState('');
  const [saleLines, setSaleLines] = useState<
    Array<{
      productId: string;
      quantity: string;
      unitPriceEtb: string;
      warrantyMonths: string;
      serialNumbers: string[];
    }>
  >([]);
  const [scanSaleLineIdx, setScanSaleLineIdx] = useState<number | null>(null);

  // Convert Quotation Modal
  const [convertTarget, setConvertTarget] = useState<SaleRecord | null>(null);
  const [convertSerials, setConvertSerials] = useState<Record<string, string[]>>({});

  // Payment Modal
  const [payTarget, setPayTarget] = useState<SaleRecord | null>(null);
  const [payAmount, setPayAmount] = useState('');
  const [payAccount, setPayAccount] = useState<FinancialAccount>('Bank');
  const [payReference, setPayReference] = useState('');
  const [payDate, setPayDate] = useState(() => new Date().toISOString().slice(0, 10));

  // Finalize Server Draft Modal
  const [finalizeTarget, setFinalizeTarget] = useState<SaleRecord | null>(null);
  const [finalizePaid, setFinalizePaid] = useState('0');
  const [finalizeAccount, setFinalizeAccount] = useState<FinancialAccount>('Bank');
  const [finalizeRef, setFinalizeRef] = useState('');

  // Issue Credit Note Modal
  const [creditNoteTarget, setCreditNoteTarget] = useState<SaleRecord | null>(null);
  const [cnReason, setCnReason] = useState('');
  const [cnAccount, setCnAccount] = useState<FinancialAccount>('Bank');
  const [cnRestock, setCnRestock] = useState(true);

  // Printable Document Modal
  const [inspectSale, setInspectSale] = useState<SaleRecord | null>(null);

  // Phase 5: Customer Credit Limit & Statement
  const [creditLimitTarget, setCreditLimitTarget] = useState<Customer | null>(null);
  const [creditLimitInput, setCreditLimitInput] = useState('0');
  const [creditLimitReason, setCreditLimitReason] = useState('');
  const [customerStatement, setCustomerStatement] = useState<CustomerStatementReport | null>(null);

  const isSalesperson = currentUser.role === UserRole.SALESPERSON;
  const canSeeSellerRanking = permissions.canReassignSeller || permissions.canViewFinance;
  const resolvedTab: 'sales' | 'customers' | 'sellers' =
    activeTab === 'sellers' && !canSeeSellerRanking ? 'sales' : activeTab;

  const visibleSales = useMemo(
    () =>
      isSalesperson
        ? sales.filter(
            (s) => s.soldByUid === currentUser.uid || s.registeredByUid === currentUser.uid,
          )
        : sales,
    [sales, isSalesperson, currentUser.uid],
  );

  const canManageCustomerCreditAndStatement =
    supabaseMode && (permissions.canRecordPayments || permissions.canViewFinance);

  const activeStaffUsers = useMemo(
    () => users.filter((u) => u.isActive),
    [users],
  );

  const sellerSummary = useMemo(
    () =>
      canSeeSellerRanking
        ? summarizeSalesBySeller(
            visibleSales.filter(
              (s) => s.status !== 'draft' && s.status !== 'credited' && s.status !== 'cancelled',
            ),
          )
        : [],
    [visibleSales, canSeeSellerRanking],
  );

  const metrics = useMemo(() => {
    const invoices = visibleSales.filter(
      (s) =>
        s.docType === 'Invoice' &&
        s.status !== 'draft' &&
        s.status !== 'credited' &&
        s.status !== 'cancelled',
    );
    const quotations = visibleSales.filter(
      (s) => s.docType === 'Quotation' && s.status !== 'cancelled',
    );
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
  }, [visibleSales]);

  const filteredSales = useMemo(() => {
    const q = search.trim().toLowerCase();
    return visibleSales.filter((s) => {
      if (docTypeFilter !== 'all' && s.docType !== docTypeFilter) return false;
      if (canSeeSellerRanking && sellerFilter !== 'all' && s.soldByUid !== sellerFilter) return false;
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
  }, [visibleSales, search, docTypeFilter, sellerFilter, canSeeSellerRanking]);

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
    const base = calculateSaleTotals({
      items: resolved,
      taxRatePercent: financialSettings.vatRatePercent,
      applyTax: saleApplyTax,
    });
    const discountPct = Math.min(100, Math.max(0, Number(saleDiscountPercent) || 0));
    const discountedSub = roundEtb(base.subtotalEtb * (1 - discountPct / 100));
    const vatAmt = saleApplyTax
      ? roundEtb(discountedSub * ((Number(financialSettings.vatRatePercent) || 0) / 100))
      : 0;
    return {
      subtotalEtb: discountedSub,
      taxRatePercent: base.taxRatePercent,
      taxAmountEtb: vatAmt,
      totalAmountEtb: roundEtb(discountedSub + vatAmt),
    };
  }, [saleLines, products, financialSettings.vatRatePercent, saleApplyTax, saleDiscountPercent]);

  if (!(permissions.canRegisterSales || permissions.canViewFinance)) {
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
    setSaleDiscountPercent('0');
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
              warrantyMonths: String(firstProd.defaultWarrantyMonths ?? 12),
              serialNumbers: [],
            },
          ]
        : [],
    );
    setSaleModalOpen(true);
  };

  const buildSaleItemsPayload = () =>
    saleLines.map((row) => ({
      productId: row.productId,
      quantity: Math.max(1, Math.trunc(Number(row.quantity) || 0)),
      unitPriceEtb: Math.max(0, Number(row.unitPriceEtb) || 0),
      serialNumbers: row.serialNumbers,
      warrantyMonths: Math.max(0, Math.trunc(Number(row.warrantyMonths) || 0)),
    }));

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
        creditLimitEtb: Math.max(0, Number(custCreditLimit) || 0),
      });
      if (created && created.id) {
        setSaleCustomerId(created.id);
      }
      setCustName('');
      setCustTin('');
      setCustPhone('');
      setCustEmail('');
      setCustAddress('');
      setCustCreditLimit('0');
      setCustomerModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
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
    const items = buildSaleItemsPayload();
    const discountPercent = Math.min(100, Math.max(0, Number(saleDiscountPercent) || 0));

    setBusy(true);
    try {
      await onCreateSale({
        docType: saleDocType,
        customerId: saleCustomerId,
        soldByUid: saleSellerUid,
        applyTax: saleApplyTax,
        discountPercent,
        initialPaidEtb: saleDocType === 'Invoice' ? Math.max(0, Number(salePaidEtb) || 0) : 0,
        paymentAccount: salePaymentAccount,
        notes: saleNotes,
        items,
      });
      setSaleModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleSaveServerDraftClick = async () => {
    if (!onSaveServerDraft) return;
    setErrorMsg(null);
    if (!saleCustomerId || saleLines.length === 0) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    setBusy(true);
    try {
      await onSaveServerDraft({
        docType: saleDocType,
        customerId: saleCustomerId,
        soldByUid: saleSellerUid,
        applyTax: saleApplyTax,
        discountPercent: Math.min(100, Math.max(0, Number(saleDiscountPercent) || 0)),
        notes: saleNotes,
        reserveSerials: true,
        items: buildSaleItemsPayload(),
      });
      setSaleModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleSaveOfflineDraftClick = async () => {
    if (!onSaveOfflineDraft) return;
    setErrorMsg(null);
    if (!saleCustomerId || saleLines.length === 0) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    const customer = customers.find((c) => c.id === saleCustomerId);
    setBusy(true);
    try {
      await onSaveOfflineDraft({
        docType: saleDocType,
        customerId: saleCustomerId,
        customerName: customer?.name ?? '',
        soldByUid: saleSellerUid,
        applyTax: saleApplyTax,
        discountPercent: Math.min(100, Math.max(0, Number(saleDiscountPercent) || 0)),
        initialPaidEtb: saleDocType === 'Invoice' ? Math.max(0, Number(salePaidEtb) || 0) : 0,
        paymentAccount: salePaymentAccount,
        notes: saleNotes,
        items: saleLines.map((row) => {
          const prod = products.find((p) => p.id === row.productId);
          return {
            productId: row.productId,
            productName: prod?.name ?? '',
            modelNumber: prod?.modelNumber ?? '',
            quantity: Math.max(1, Math.trunc(Number(row.quantity) || 0)),
            unitPriceEtb: Math.max(0, Number(row.unitPriceEtb) || 0),
            serialNumbers: row.serialNumbers,
          };
        }),
      });
      setSaleModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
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
      await onRecordPayment(
        payTarget.id,
        amt,
        payAccount,
        payReference,
        supabaseMode ? payDate : undefined,
      );
      setPayTarget(null);
      setPayAmount('');
      setPayReference('');
      setPayDate(new Date().toISOString().slice(0, 10));
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleFinalizeSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!finalizeTarget || !onFinalizeDraft) return;
    setErrorMsg(null);
    setBusy(true);
    try {
      await onFinalizeDraft(
        finalizeTarget.id,
        Math.max(0, Number(finalizePaid) || 0),
        finalizeAccount,
        finalizeRef,
      );
      setFinalizeTarget(null);
      setFinalizePaid('0');
      setFinalizeRef('');
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleCreditNoteSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!creditNoteTarget || !onIssueCreditNote) return;
    setErrorMsg(null);
    if (cnReason.trim().length < 2) {
      setErrorMsg(t(language, 'errReasonRequired'));
      return;
    }
    setBusy(true);
    try {
      await onIssueCreditNote(creditNoteTarget.id, cnReason.trim(), cnAccount, cnRestock);
      setCreditNoteTarget(null);
      setCnReason('');
      setCnRestock(true);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleUpdateCreditLimitSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!creditLimitTarget) return;
    setErrorMsg(null);
    setBusy(true);
    try {
      await updateCustomerCreditLimitSupabase({
        customerId: creditLimitTarget.id,
        creditLimitEtb: Math.max(0, Number(creditLimitInput) || 0),
        reason: creditLimitReason.trim(),
      });
      setCreditLimitTarget(null);
      setCreditLimitReason('');
      if (onRefreshData) await onRefreshData();
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleOpenCustomerStatement = async (customerId: string) => {
    setErrorMsg(null);
    setBusy(true);
    try {
      const report = await getCustomerStatementSupabase({ customerId });
      setCustomerStatement(report);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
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

      {errorMsg &&
        !customerModalOpen &&
        !saleModalOpen &&
        !convertTarget &&
        !payTarget &&
        !finalizeTarget &&
        !creditNoteTarget &&
        !creditLimitTarget && (
          <div
            ref={feedbackRef}
            role="alert"
            className="p-3.5 rounded-xl bg-red-50 border border-red-200 text-xs text-red-800 font-medium flex items-center justify-between gap-3 no-print"
          >
            <span>{errorMsg}</span>
            <button
              type="button"
              onClick={() => setErrorMsg(null)}
              aria-label={t(language, 'close')}
              className="text-red-700 hover:text-red-950 cursor-pointer shrink-0"
            >
              <X className="w-4 h-4" />
            </button>
          </div>
        )}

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

      {/* Encrypted Offline Drafts Queue */}
      {supabaseMode && offlineDrafts.length > 0 && (
        <div className="bg-amber-50 border border-amber-200 rounded-xl p-4 space-y-3 no-print">
          <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-3">
            <div className="flex items-start gap-2.5">
              <Lock className="w-4 h-4 text-amber-800 shrink-0 mt-0.5" />
              <div>
                <h2 className="text-xs font-bold text-amber-950">
                  {t(language, 'offlineDraftQueueTitle')} ({offlineDrafts.length})
                </h2>
                <p className="text-[11px] text-amber-900 mt-0.5">
                  {t(language, 'offlineDraftQueueDesc')}
                </p>
              </div>
            </div>
            {onUploadOfflineDrafts && (
              <button
                type="button"
                disabled={!isOnline || busy}
                onClick={async () => {
                  setBusy(true);
                  setErrorMsg(null);
                  try {
                    await onUploadOfflineDrafts();
                  } catch (err) {
                    setErrorMsg(formatPhase2Error(err, language));
                  } finally {
                    setBusy(false);
                  }
                }}
                className="inline-flex items-center gap-1.5 px-3 py-2 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold hover:bg-neutral-800 disabled:opacity-50 shrink-0 cursor-pointer"
              >
                <UploadCloud className="w-3.5 h-3.5" />
                <span>{t(language, 'syncOfflineDraftsBtn')}</span>
              </button>
            )}
          </div>
          <div className="divide-y divide-amber-200/70 bg-white/80 rounded-lg border border-amber-200/80">
            {offlineDrafts.map((draft) => (
              <div
                key={draft.id}
                className="px-3 py-2 flex flex-wrap items-center justify-between gap-2 text-xs"
              >
                <div>
                  <span className="font-semibold text-[#0B0C0E]">
                    {translateEnumLabel(language, draft.docType)} · {draft.customerName || draft.customerId}
                  </span>
                  <span className="text-neutral-600 ml-2">
                    ({draft.items.map((it) => `${it.quantity}x ${it.productName}`).join(', ')})
                  </span>
                </div>
                {onDiscardOfflineDraft && (
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() => void onDiscardOfflineDraft(draft.id)}
                    className="inline-flex items-center gap-1 text-[11px] font-semibold text-red-700 hover:underline cursor-pointer"
                  >
                    <Trash2 className="w-3.5 h-3.5" />
                    <span>{t(language, 'deleteOfflineDraftBtn')}</span>
                  </button>
                )}
              </div>
            ))}
          </div>
        </div>
      )}

      {/* Tabs */}
      <div className="flex flex-wrap items-center gap-6 border-b border-neutral-200 no-print">
        <button
          type="button"
          onClick={() => {
            setActiveTab('sales');
            scrollToTop();
          }}
          className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
            resolvedTab === 'sales'
              ? 'border-[#0B0C0E] text-[#0B0C0E]'
              : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabSalesInvoices')} ({visibleSales.length})
        </button>
        {canSeeSellerRanking && (
          <button
            type="button"
            onClick={() => {
              setActiveTab('sellers');
              scrollToTop();
            }}
            className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
              resolvedTab === 'sellers'
                ? 'border-[#0B0C0E] text-[#0B0C0E]'
                : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
            }`}
          >
            {t(language, 'tabSalesBySeller')} ({sellerSummary.length})
          </button>
        )}
        <button
          type="button"
          onClick={() => {
            setActiveTab('customers');
            scrollToTop();
          }}
          className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
            resolvedTab === 'customers'
              ? 'border-[#0B0C0E] text-[#0B0C0E]'
              : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabCustomers')} ({customers.length})
        </button>
      </div>

      {/* Filter Bar */}
      {resolvedTab !== 'sellers' && (
        <div className="bg-white border border-neutral-200 rounded-xl p-4 grid grid-cols-1 sm:grid-cols-12 gap-3 no-print">
          <div
            className={
              resolvedTab === 'sales'
                ? canSeeSellerRanking
                  ? 'sm:col-span-6 relative'
                  : 'sm:col-span-9 relative'
                : 'sm:col-span-12 relative'
            }
          >
            <Search className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
            <input
              type="search"
              value={search}
              onChange={(e) => setSearch(e.target.value)}
              placeholder={
                resolvedTab === 'sales'
                  ? t(language, 'salesSearchPlaceholder')
                  : t(language, 'customerSearchPlaceholder')
              }
              className="w-full pl-9 pr-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            />
          </div>
          {resolvedTab === 'sales' && (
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
              {canSeeSellerRanking && (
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
              )}
            </>
          )}
        </div>
      )}

      {/* Tab Views */}
      {resolvedTab === 'sales' && (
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
                      s.docType === 'Invoice' && s.status !== 'draft' && s.status !== 'credited'
                        ? Math.max(0, roundEtb(s.totalAmountEtb - s.paidAmountEtb))
                        : 0;
                    const statusColor =
                      s.paymentStatus === 'Paid'
                        ? 'text-emerald-700'
                        : s.paymentStatus === 'Partial'
                          ? 'text-amber-700'
                          : s.paymentStatus === 'Unpaid'
                            ? 'text-red-700'
                            : s.paymentStatus === 'Credited'
                              ? 'text-purple-700'
                              : s.paymentStatus === 'Draft'
                                ? 'text-blue-700'
                                : 'text-neutral-600';
                    const isDraft = s.status === 'draft';
                    const isFinalizedInvoice =
                      s.docType === 'Invoice' && (s.status === 'finalized' || !supabaseMode);
                    const needsDiscountApproval =
                      supabaseMode &&
                      isDraft &&
                      (s.discountPercent ?? 0) >
                        (financialSettings.maxUnapprovedDiscountPercent ?? 5) &&
                      !s.discountApprovedBy;
                    return (
                      <tr key={s.id} className="hover:bg-neutral-50">
                        <td className="py-3 px-4 whitespace-nowrap">
                          <div className="font-mono font-bold text-[#0B0C0E]">{s.documentNumber}</div>
                          <div className="text-[11px] text-neutral-500">
                            {translateEnumLabel(language, s.docType)} · {new Date(s.createdAt).toLocaleDateString()}
                          </div>
                          {isDraft && (
                            <div className="text-[10px] font-semibold text-blue-700 mt-0.5">
                              {t(language, 'draftBadgeLabel')}
                            </div>
                          )}
                          {s.expiresAt && isDraft && (
                            <div className="text-[10px] text-amber-700 flex items-center gap-1 mt-0.5">
                              <Clock className="w-3 h-3" />
                              <span>
                                {t(language, 'reservedUntilLabel')}:{' '}
                                {new Date(s.expiresAt).toLocaleString()}
                              </span>
                            </div>
                          )}
                          {s.creditNoteNumber && (
                            <div className="font-mono text-[10px] font-semibold text-purple-700 mt-0.5">
                              CN: {s.creditNoteNumber}
                            </div>
                          )}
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
                          {(s.discountPercent ?? 0) > 0 && (
                            <div className="text-[10px] text-neutral-500">
                              -{s.discountPercent}%
                            </div>
                          )}
                          {s.docType === 'Invoice' && !isDraft && (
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
                          {s.docType === 'Quotation' &&
                            s.status !== 'finalized' &&
                            s.status !== 'cancelled' &&
                            permissions.canRegisterSales && (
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
                          {needsDiscountApproval &&
                            permissions.canReassignSeller &&
                            onApproveDiscount && (
                              <button
                                type="button"
                                disabled={busy}
                                onClick={async () => {
                                  setBusy(true);
                                  setErrorMsg(null);
                                  try {
                                    await onApproveDiscount(s.id);
                                  } catch (err) {
                                    setErrorMsg(formatPhase2Error(err, language));
                                  } finally {
                                    setBusy(false);
                                  }
                                }}
                                className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded border border-amber-400 bg-amber-50 text-amber-900 text-xs font-semibold hover:bg-amber-100 cursor-pointer"
                              >
                                <CheckCircle2 className="w-3.5 h-3.5" />
                                <span>{s.discountPercent}% OK</span>
                              </button>
                            )}
                          {supabaseMode &&
                            s.docType === 'Invoice' &&
                            isDraft &&
                            permissions.canRegisterSales &&
                            onFinalizeDraft && (
                              <button
                                type="button"
                                onClick={() => {
                                  setErrorMsg(null);
                                  setFinalizePaid('0');
                                  setFinalizeAccount(s.paymentAccount || 'Bank');
                                  setFinalizeRef('');
                                  setFinalizeTarget(s);
                                }}
                                className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
                              >
                                <CheckCircle2 className="w-3.5 h-3.5" />
                                <span>{t(language, 'finalizeInvoiceBtn')}</span>
                              </button>
                            )}
                          {isFinalizedInvoice &&
                            permissions.canRecordPayments &&
                            remaining > 0.01 && (
                              <button
                                type="button"
                                onClick={() => {
                                  setErrorMsg(null);
                                  setPayAmount(String(remaining));
                                  setPayAccount(s.paymentAccount);
                                  setPayReference(s.documentNumber);
                                  setPayDate(new Date().toISOString().slice(0, 10));
                                  setPayTarget(s);
                                }}
                                className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
                              >
                                <DollarSign className="w-3.5 h-3.5" />
                                <span>{t(language, 'recordPaymentBtn')}</span>
                              </button>
                            )}
                          {supabaseMode &&
                            s.docType === 'Invoice' &&
                            s.status === 'finalized' &&
                            (permissions.canRecordPayments || permissions.canReassignSeller) &&
                            onIssueCreditNote && (
                              <button
                                type="button"
                                onClick={() => {
                                  setErrorMsg(null);
                                  setCnReason('');
                                  setCnAccount(s.paymentAccount || 'Bank');
                                  setCnRestock(true);
                                  setCreditNoteTarget(s);
                                }}
                                className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded border border-purple-300 bg-purple-50 text-purple-800 text-xs font-semibold hover:bg-purple-100 cursor-pointer"
                              >
                                <RotateCcw className="w-3.5 h-3.5" />
                                <span>{t(language, 'issueCreditNoteBtn')}</span>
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

      {resolvedTab === 'sellers' && canSeeSellerRanking && (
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

      {resolvedTab === 'customers' && (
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
                    {canManageCustomerCreditAndStatement && (
                      <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
                    )}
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
                        <div>{formatEtb(c.outstandingBalanceEtb)}</div>
                        {(c.creditLimitEtb ?? 0) > 0 && (
                          <div className="text-[10px] text-neutral-500">
                            Limit: {formatEtb(c.creditLimitEtb ?? 0)}
                          </div>
                        )}
                      </td>
                      {canManageCustomerCreditAndStatement && (
                        <td className="py-3 px-4 text-right whitespace-nowrap space-x-1.5">
                          <button
                            type="button"
                            onClick={() => {
                              setErrorMsg(null);
                              setCreditLimitTarget(c);
                              setCreditLimitInput(String(c.creditLimitEtb ?? 0));
                              setCreditLimitReason('');
                            }}
                            className="px-2.5 py-1 rounded border border-neutral-300 text-[11px] font-semibold hover:bg-neutral-100 cursor-pointer"
                          >
                            {t(language, 'editCreditLimitBtn')}
                          </button>
                          <button
                            type="button"
                            onClick={() => void handleOpenCustomerStatement(c.id)}
                            className="px-2.5 py-1 rounded border border-neutral-300 text-[11px] font-semibold hover:bg-neutral-100 cursor-pointer"
                          >
                            {t(language, 'customerStatementBtn')}
                          </button>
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
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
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
                <div>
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
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldCreditLimitEtb')}
                  </label>
                  <input
                    type="number"
                    min="0"
                    step="0.01"
                    value={custCreditLimit}
                    onChange={(e) => setCustCreditLimit(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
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
              {supabaseMode && !isOnline && (
                <div className="p-3 rounded-lg bg-amber-50 border border-amber-200 text-xs text-amber-900 flex items-start gap-2">
                  <AlertTriangle className="w-4 h-4 shrink-0 mt-0.5 text-amber-700" />
                  <span>{t(language, 'errOfflineServerConfirmationRequired')}</span>
                </div>
              )}
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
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
                          warrantyMonths: String(p.defaultWarrantyMonths ?? 12),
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
                        <div className="sm:col-span-5">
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
                                        warrantyMonths: nextProd
                                          ? String(nextProd.defaultWarrantyMonths ?? 12)
                                          : row.warrantyMonths,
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
                        <div className="sm:col-span-2">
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
                        <div className="sm:col-span-2">
                          <input
                            type="number"
                            min="0"
                            step="1"
                            value={line.warrantyMonths}
                            onChange={(e) =>
                              setSaleLines((prev) =>
                                prev.map((row, i) =>
                                  i === idx ? { ...row, warrantyMonths: e.target.value } : row,
                                ),
                              )
                            }
                            title={t(language, 'fieldLineWarrantyMonths')}
                            placeholder={t(language, 'fieldLineWarrantyMonths')}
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
                          <div className="flex items-center justify-between">
                            <p className="text-[11px] font-semibold text-neutral-600">
                              {t(language, 'selectSerialsForSale')} ({line.serialNumbers.length} / {qtyNum})
                            </p>
                            <button
                              type="button"
                              onClick={() => setScanSaleLineIdx(idx)}
                              className="inline-flex items-center gap-1 text-[11px] font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                            >
                              <QrCode className="w-3.5 h-3.5" />
                              <span>{t(language, 'scanSerialBtn')}</span>
                            </button>
                          </div>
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

              <div className="grid grid-cols-1 sm:grid-cols-4 gap-4 items-end">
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

                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldDiscountPercent')}
                  </label>
                  <input
                    type="number"
                    min="0"
                    max="100"
                    step="0.01"
                    value={saleDiscountPercent}
                    onChange={(e) => setSaleDiscountPercent(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>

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

              <div className="flex flex-wrap justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setSaleModalOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                {supabaseMode && onSaveOfflineDraft && (
                  <button
                    type="button"
                    disabled={busy}
                    onClick={handleSaveOfflineDraftClick}
                    className={`px-4 py-2 rounded-lg text-xs font-bold cursor-pointer disabled:opacity-60 ${
                      !isOnline
                        ? 'bg-[#FACC15] text-[#0B0C0E] hover:bg-[#EAB308]'
                        : 'border border-neutral-300 text-[#0B0C0E] hover:bg-neutral-50'
                    }`}
                  >
                    {t(language, 'saveOfflineDraftBtn')}
                  </button>
                )}
                {supabaseMode && onSaveServerDraft && isOnline && (
                  <button
                    type="button"
                    disabled={busy}
                    onClick={handleSaveServerDraftClick}
                    className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 disabled:opacity-60 cursor-pointer"
                  >
                    {t(language, 'saveDraftBtn')}
                  </button>
                )}
                {(!supabaseMode || isOnline) && (
                  <button
                    type="submit"
                    disabled={busy}
                    className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                  >
                    {saleDocType === 'Invoice'
                      ? supabaseMode
                        ? t(language, 'finalizeInvoiceBtn')
                        : t(language, 'issueInvoiceBtn')
                      : t(language, 'saveQuotationBtn')}
                  </button>
                )}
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
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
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
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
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
              {supabaseMode && (
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'paymentDateLabel')}
                  </label>
                  <input
                    type="date"
                    required
                    value={payDate}
                    onChange={(e) => setPayDate(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
              )}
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

      {/* Finalize Server Draft Invoice Modal */}
      {finalizeTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'finalizeInvoiceBtn')} · {finalizeTarget.documentNumber}
              </h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setFinalizeTarget(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleFinalizeSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldInitialPaidEtb')}
                </label>
                <input
                  type="number"
                  step="0.01"
                  min="0"
                  value={finalizePaid}
                  onChange={(e) => setFinalizePaid(e.target.value)}
                  className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                />
              </div>
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldAccountLabel')}
                </label>
                <select
                  value={finalizeAccount}
                  onChange={(e) => setFinalizeAccount(e.target.value as FinancialAccount)}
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
                  value={finalizeRef}
                  onChange={(e) => setFinalizeRef(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setFinalizeTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'finalizeInvoiceBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Issue Credit Note Modal */}
      {creditNoteTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'creditNoteModalTitle')} · {creditNoteTarget.documentNumber}
              </h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setCreditNoteTarget(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleCreditNoteSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'creditNoteReasonLabel')}
                </label>
                <input
                  type="text"
                  required
                  value={cnReason}
                  onChange={(e) => setCnReason(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldAccountLabel')}
                </label>
                <select
                  value={cnAccount}
                  onChange={(e) => setCnAccount(e.target.value as FinancialAccount)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                >
                  <option value="Bank">{t(language, 'accountBank')}</option>
                  <option value="Cash">{t(language, 'accountCash')}</option>
                </select>
              </div>
              <label className="flex items-center gap-2 text-xs font-semibold text-[#0B0C0E] cursor-pointer">
                <input
                  type="checkbox"
                  checked={cnRestock}
                  onChange={(e) => setCnRestock(e.target.checked)}
                  className="w-4 h-4 accent-[#0B0C0E]"
                />
                <span>{t(language, 'creditNoteRestockLabel')}</span>
              </label>
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setCreditNoteTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-purple-700 text-white text-xs font-bold hover:bg-purple-800 disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'issueCreditNoteBtn')}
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
                {(inspectSale.discountPercent ?? 0) > 0 && (
                  <div className="flex justify-between w-64 text-neutral-600">
                    <span>{t(language, 'fieldDiscountPercent')}:</span>
                    <span>-{inspectSale.discountPercent}%</span>
                  </div>
                )}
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

      <QrScannerModal
        isOpen={scanSaleLineIdx !== null}
        language={language}
        onDetected={(code) => {
          if (scanSaleLineIdx === null) return;
          setSaleLines((prev) =>
            prev.map((row, idx) => {
              if (idx !== scanSaleLineIdx) return row;
              const match = serialUnits.find(
                (u) =>
                  u.productId === row.productId &&
                  u.serialNumber.toUpperCase() === code.toUpperCase() &&
                  (u.status === SerialStatus.IN_STOCK || u.status === SerialStatus.RESERVED),
              );
              if (!match || row.serialNumbers.includes(match.serialNumber)) return row;
              const nextSerials = [...row.serialNumbers, match.serialNumber];
              const maxQty = Math.max(1, Math.trunc(Number(row.quantity) || 1));
              return {
                ...row,
                quantity: nextSerials.length > maxQty ? String(nextSerials.length) : row.quantity,
                serialNumbers: nextSerials,
              };
            }),
          );
        }}
        onClose={() => setScanSaleLineIdx(null)}
      />

      {/* Credit Limit Edit Modal */}
      {creditLimitTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'creditLimitLabel')} · {creditLimitTarget.name}
              </h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setCreditLimitTarget(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleUpdateCreditLimitSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold mb-1">{t(language, 'creditLimitLabel')}</label>
                <input
                  type="number"
                  min="0"
                  step="0.01"
                  required
                  value={creditLimitInput}
                  onChange={(e) => setCreditLimitInput(e.target.value)}
                  className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                />
              </div>
              <div>
                <label className="block text-xs font-semibold mb-1">{t(language, 'colReason')}</label>
                <input
                  type="text"
                  value={creditLimitReason}
                  onChange={(e) => setCreditLimitReason(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setCreditLimitTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold cursor-pointer"
                >
                  {t(language, 'saveChanges')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Customer Statement Modal */}
      {customerStatement && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-3xl max-h-[88vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <div>
                <h2 className="font-display text-base font-bold">
                  {t(language, 'customerStatementBtn')} · {customerStatement.customerName}
                </h2>
                <p className="text-xs text-neutral-300">
                  {t(language, 'creditLimitLabel')}: {formatEtb(customerStatement.creditLimitEtb)} ·{' '}
                  {t(language, 'availableCreditLabel')}:{' '}
                  {customerStatement.availableCreditEtb != null
                    ? formatEtb(customerStatement.availableCreditEtb)
                    : 'Unlimited'}
                </p>
              </div>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setCustomerStatement(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <div className="p-6 overflow-y-auto space-y-4">
              <div className="grid grid-cols-2 sm:grid-cols-4 gap-3 text-xs">
                <div className="p-3 rounded-lg bg-[#F6F7F9]">
                  <div className="text-neutral-500">Invoiced</div>
                  <div className="font-mono font-bold mt-1">{formatEtb(customerStatement.totalInvoicedEtb)}</div>
                </div>
                <div className="p-3 rounded-lg bg-[#F6F7F9]">
                  <div className="text-neutral-500">Credited</div>
                  <div className="font-mono font-bold mt-1">{formatEtb(customerStatement.totalCreditedEtb)}</div>
                </div>
                <div className="p-3 rounded-lg bg-[#F6F7F9]">
                  <div className="text-neutral-500">Net Collected</div>
                  <div className="font-mono font-bold text-emerald-700 mt-1">
                    {formatEtb(customerStatement.totalNetCollectedEtb)}
                  </div>
                </div>
                <div className="p-3 rounded-lg bg-[#0B0C0E] text-white">
                  <div className="text-neutral-300">Open Balance</div>
                  <div className="font-mono font-bold text-[#FACC15] mt-1">
                    {formatEtb(customerStatement.openBalanceEtb)}
                  </div>
                </div>
              </div>
              <table className="w-full text-left border-collapse text-xs">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-2.5 px-3">{t(language, 'colDate')}</th>
                    <th className="py-2.5 px-3">Doc #</th>
                    <th className="py-2.5 px-3">{t(language, 'colReason')}</th>
                    <th className="py-2.5 px-3 text-right">{t(language, 'debitEtbLabel')}</th>
                    <th className="py-2.5 px-3 text-right">{t(language, 'creditEtbLabel')}</th>
                    <th className="py-2.5 px-3 text-right">Balance</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100">
                  {customerStatement.transactions.map((tx, idx) => (
                    <tr key={`${tx.docNumber}-${idx}`}>
                      <td className="py-2 px-3 font-mono">{tx.txDate}</td>
                      <td className="py-2 px-3 font-mono font-semibold">{tx.docNumber}</td>
                      <td className="py-2 px-3">{tx.description}</td>
                      <td className="py-2 px-3 text-right font-mono">{formatEtb(tx.debitEtb)}</td>
                      <td className="py-2 px-3 text-right font-mono">{formatEtb(tx.creditEtb)}</td>
                      <td className="py-2 px-3 text-right font-mono font-bold">
                        {formatEtb(tx.runningBalanceEtb)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
