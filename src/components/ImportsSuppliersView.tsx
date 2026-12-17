import { useCallback, useEffect, useMemo, useState, type FormEvent } from 'react';
import {
  AlertTriangle,
  Building2,
  CheckCircle2,
  DollarSign,
  FileText,
  Landmark,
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
  LcExpiryAlertRecord,
  LetterOfCreditRecord,
  LetterOfCreditStatus,
  PoLandedCostReport,
  Product,
  PurchaseOrderCostLineInput,
  PurchaseOrderCostType,
  Supplier,
  SupplierStatementReport,
} from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import { formatEtb, formatInteger } from '../utils/inventoryLogic';
import {
  allocateImportLandedCosts,
  allocateImportLandedCostsV2,
  computeRealizedFxVariance,
  roundEtb,
} from '../utils/phase234Logic';
import { formatPhase2Error } from '../services/supabasePhase2';
import { scrollToTop, useScrollToFeedback } from '../utils/scrollFeedback';
import {
  createPurchaseOrderV2Supabase,
  getLcExpiryAlertsSupabase,
  getPoLandedCostReportSupabase,
  getSupplierStatementSupabase,
  listLettersOfCreditSupabase,
  receivePurchaseOrderPartialSupabase,
  recordImportCostPaymentSupabase,
  recordImportPaymentFxSupabase,
  upsertLetterOfCreditSupabase,
} from '../services/supabasePhase5';
import { RolePermissions } from '../utils/rbac';

interface ImportsSuppliersViewProps {
  language: Language;
  products: Product[];
  suppliers: Supplier[];
  importOrders: ImportOrder[];
  permissions: RolePermissions;
  supabaseMode?: boolean;
  defaultAllocationMethod?: 'value' | 'weight';
  vatInputEnabled?: boolean;
  lcExpiryAlerts?: LcExpiryAlertRecord[];
  onRefreshData?: () => Promise<void>;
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
    paymentDate?: string,
  ) => Promise<void>;
}

const CURRENCIES: ImportCurrency[] = ['USD', 'EUR', 'CNY', 'AED', 'ETB'];
const COST_TYPES: PurchaseOrderCostType[] = ['freight', 'duty', 'clearing', 'port_charges', 'other'];
const LC_STATUSES: LetterOfCreditStatus[] = [
  'draft',
  'opened',
  'utilized',
  'amended',
  'expired',
  'closed',
];

export function ImportsSuppliersView({
  language,
  products,
  suppliers,
  importOrders,
  permissions,
  supabaseMode = false,
  defaultAllocationMethod = 'value',
  vatInputEnabled = false,
  lcExpiryAlerts: propLcAlerts = [],
  onRefreshData,
  onCreateSupplier,
  onCreateImportOrder,
  onAdvanceStatus,
  onReceiveOrder,
  onRecordPayment,
}: ImportsSuppliersViewProps) {
  const [activeTab, setActiveTab] = useState<'orders' | 'suppliers' | 'lc'>('orders');
  const [search, setSearch] = useState('');
  const [statusFilter, setStatusFilter] = useState<'all' | ImportOrderStatus>('all');
  const [busy, setBusy] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const feedbackRef = useScrollToFeedback<HTMLDivElement>(errorMsg);
  const modalFeedbackRef = useScrollToFeedback<HTMLDivElement>(errorMsg);

  // Create Supplier Modal
  const [supplierModalOpen, setSupplierModalOpen] = useState(false);
  const [supName, setSupName] = useState('');
  const [supCountry, setSupCountry] = useState('');
  const [supContact, setSupContact] = useState('');
  const [supPhone, setSupPhone] = useState('');
  const [supEmail, setSupEmail] = useState('');
  const [supCurrency, setSupCurrency] = useState<ImportCurrency>('USD');
  const [supTerms, setSupTerms] = useState('LC / Wire Transfer');

  // Create Import PO Modal (Phase 5 V2 itemized cost lines & value/weight allocation)
  const [poModalOpen, setPoModalOpen] = useState(false);
  const [poSupplierId, setPoSupplierId] = useState('');
  const [poCurrency, setPoCurrency] = useState<ImportCurrency>('USD');
  const [poRate, setPoRate] = useState('125');
  const [poWarehouse, setPoWarehouse] = useState('Addis Ababa Main Hub (Kaliti)');
  const [poAllocationMethod, setPoAllocationMethod] = useState<'value' | 'weight'>(defaultAllocationMethod);
  const [poFreight, setPoFreight] = useState('0');
  const [poCustoms, setPoCustoms] = useState('0');
  const [poOther, setPoOther] = useState('0');
  const [poCostLines, setPoCostLines] = useState<
    Array<{ costType: PurchaseOrderCostType; description: string; amountEtb: string; vatInputEtb: string }>
  >([{ costType: 'freight', description: 'Ocean Freight & Insurance', amountEtb: '0', vatInputEtb: '0' }]);
  const [poNotes, setPoNotes] = useState('');
  const [poLines, setPoLines] = useState<
    Array<{ productId: string; quantity: string; unitForeignCost: string }>
  >([{ productId: '', quantity: '1', unitForeignCost: '0' }]);

  // Receive Order Modal (supports partial GRN in Supabase mode)
  const [receiveTarget, setReceiveTarget] = useState<ImportOrder | null>(null);
  const [receiveQtys, setReceiveQtys] = useState<Record<string, string>>({});
  const [receiveSerialInputs, setReceiveSerialInputs] = useState<Record<string, string>>({});
  const [receiveDate, setReceiveDate] = useState(() => new Date().toISOString().slice(0, 10));
  const [receiveNotes, setReceiveNotes] = useState('');
  const [scanProductId, setScanProductId] = useState<string | null>(null);

  // Payment / FX Settlement Modal
  const [payTarget, setPayTarget] = useState<ImportOrder | null>(null);
  const [payAmount, setPayAmount] = useState('');
  const [payForeignAmount, setPayForeignAmount] = useState('');
  const [paySpotRate, setPaySpotRate] = useState('');
  const [payDate, setPayDate] = useState(() => new Date().toISOString().slice(0, 10));
  const [payAccount, setPayAccount] = useState<FinancialAccount>('Bank');
  const [payReference, setPayReference] = useState('');

  // Landed Cost Report & Cost Line Payment & Supplier Statement Modals
  const [landedReport, setLandedReport] = useState<PoLandedCostReport | null>(null);
  const [settlingCostLineId, setSettlingCostLineId] = useState<string | null>(null);
  const [costPayAmount, setCostPayAmount] = useState('');
  const [costPayVat, setCostPayVat] = useState('0');
  const [costPayAccount, setCostPayAccount] = useState<FinancialAccount>('Bank');
  const [costPayDate, setCostPayDate] = useState(() => new Date().toISOString().slice(0, 10));
  const [costPayRef, setCostPayRef] = useState('');
  const [supplierStatement, setSupplierStatement] = useState<SupplierStatementReport | null>(null);

  // Letters of Credit (Strictly finance roles)
  const [lettersOfCredit, setLettersOfCredit] = useState<LetterOfCreditRecord[]>([]);
  const [lcAlerts, setLcAlerts] = useState<LcExpiryAlertRecord[]>(propLcAlerts);
  const [lcModalOpen, setLcModalOpen] = useState(false);
  const [lcEditing, setLcEditing] = useState<LetterOfCreditRecord | null>(null);
  const [lcNumber, setLcNumber] = useState('');
  const [lcSupplierId, setLcSupplierId] = useState('');
  const [lcPoId, setLcPoId] = useState('');
  const [lcBank, setLcBank] = useState('');
  const [lcCurrency, setLcCurrency] = useState<ImportCurrency>('USD');
  const [lcAmountForeign, setLcAmountForeign] = useState('0');
  const [lcRate, setLcRate] = useState('125');
  const [lcMarginPct, setLcMarginPct] = useState('10');
  const [lcStatus, setLcStatus] = useState<LetterOfCreditStatus>('opened');
  const [lcIssueDate, setLcIssueDate] = useState(() => new Date().toISOString().slice(0, 10));
  const [lcExpiryDate, setLcExpiryDate] = useState(() => {
    const d = new Date(Date.now() + 20 * 86_400_000);
    return d.toISOString().slice(0, 10);
  });
  const [lcPostMargin, setLcPostMargin] = useState(true);
  const [lcNotes, setLcNotes] = useState('');

  const loadLcData = useCallback(async () => {
    if (!supabaseMode || !permissions.canViewFinance) return;
    try {
      const [list, alerts] = await Promise.all([
        listLettersOfCreditSupabase(),
        getLcExpiryAlertsSupabase(30),
      ]);
      setLettersOfCredit(list);
      setLcAlerts(alerts);
    } catch {
      // non-blocking for warehouse roles without finance access
    }
  }, [supabaseMode, permissions.canViewFinance]);

  useEffect(() => {
    setLcAlerts(propLcAlerts);
  }, [propLcAlerts]);

  useEffect(() => {
    void loadLcData();
  }, [loadLcData]);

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
      importOrders.reduce((acc, o) => acc + Math.max(0, o.subtotalEtb - o.paidAmountEtb), 0),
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
          unitWeightKg: prod.weightKg ?? 0,
        };
      })
      .filter((x): x is NonNullable<typeof x> => x !== null);

    if (validLines.length === 0) {
      return { subtotalEtb: 0, overheadEtb: 0, totalLandedCostEtb: 0, items: [] };
    }
    if (supabaseMode) {
      const costLines: PurchaseOrderCostLineInput[] = poCostLines
        .map((c) => ({
          costType: c.costType,
          description: c.description.trim() || c.costType,
          amountEtb: Math.max(0, Number(c.amountEtb) || 0),
        }))
        .filter((c) => c.amountEtb > 0);
      return allocateImportLandedCostsV2({
        items: validLines,
        exchangeRateToEtb: Math.max(0.0001, Number(poRate) || 1),
        costLines,
        allocationMethod: poAllocationMethod,
      });
    }
    const base = allocateImportLandedCosts({
      items: validLines,
      exchangeRateToEtb: Math.max(0.0001, Number(poRate) || 1),
      freightCostEtb: Math.max(0, Number(poFreight) || 0),
      customsDutyEtb: Math.max(0, Number(poCustoms) || 0),
      otherCostsEtb: Math.max(0, Number(poOther) || 0),
    });
    return {
      ...base,
      overheadEtb: roundEtb(base.totalLandedCostEtb - base.subtotalEtb),
    };
  }, [
    poLines,
    products,
    poRate,
    poFreight,
    poCustoms,
    poOther,
    poCostLines,
    poAllocationMethod,
    supabaseMode,
  ]);

  const liveFxPreview = useMemo(() => {
    if (!payTarget || !supabaseMode || payTarget.currency === 'ETB') return null;
    const fAmt = Math.max(0, Number(payForeignAmount) || 0);
    const sRate = Math.max(0.0001, Number(paySpotRate) || payTarget.exchangeRateToEtb);
    return computeRealizedFxVariance(fAmt, payTarget.exchangeRateToEtb, sRate);
  }, [payTarget, payForeignAmount, paySpotRate, supabaseMode]);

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

  const costTypeLabel = (ct: PurchaseOrderCostType) => {
    switch (ct) {
      case 'freight':
        return t(language, 'costTypeFreight');
      case 'duty':
        return t(language, 'costTypeDuty');
      case 'clearing':
        return t(language, 'costTypeClearing');
      case 'port_charges':
        return t(language, 'costTypePortCharges');
      default:
        return t(language, 'costTypeOther');
    }
  };

  const lcStatusLabel = (st: LetterOfCreditStatus) => {
    switch (st) {
      case 'draft':
        return t(language, 'lcStatusDraft');
      case 'opened':
        return t(language, 'lcStatusOpened');
      case 'utilized':
        return t(language, 'lcStatusUtilized');
      case 'amended':
        return t(language, 'lcStatusAmended');
      case 'expired':
        return t(language, 'lcStatusExpired');
      default:
        return t(language, 'lcStatusClosed');
    }
  };

  const openPoModal = () => {
    setErrorMsg(null);
    const defaultSupplier = suppliers[0];
    setPoSupplierId(defaultSupplier?.id ?? '');
    setPoCurrency(defaultSupplier?.currency ?? 'USD');
    setPoRate(defaultSupplier?.currency === 'ETB' ? '1' : '125');
    setPoWarehouse(warehouseOptions[0] ?? 'Addis Ababa Main Hub (Kaliti)');
    setPoAllocationMethod(defaultAllocationMethod);
    setPoFreight('0');
    setPoCustoms('0');
    setPoOther('0');
    setPoCostLines([{ costType: 'freight', description: 'Ocean Freight & Insurance', amountEtb: '0', vatInputEtb: '0' }]);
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
      .map((l) => {
        const prod = products.find((p) => p.id === l.productId);
        return {
          productId: l.productId,
          quantity: Math.trunc(Number(l.quantity)),
          unitForeignCost: Math.max(0, Number(l.unitForeignCost) || 0),
          unitWeightKg: prod?.weightKg ?? 0,
        };
      });
    if (!poSupplierId || items.length === 0) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    setBusy(true);
    try {
      if (supabaseMode) {
        const costLines: PurchaseOrderCostLineInput[] = poCostLines
          .map((c) => ({
            costType: c.costType,
            description: c.description.trim() || costTypeLabel(c.costType),
            amountEtb: Math.max(0, Number(c.amountEtb) || 0),
            vatInputEtb: vatInputEnabled ? Math.max(0, Number(c.vatInputEtb) || 0) : 0,
          }))
          .filter((c) => c.amountEtb > 0);
        await createPurchaseOrderV2Supabase({
          supplierId: poSupplierId,
          currency: poCurrency,
          exchangeRateToEtb: Math.max(0.0001, Number(poRate) || 1),
          warehouseLocation: poWarehouse,
          notes: poNotes,
          allocationMethod: poAllocationMethod,
          items,
          costLines,
        });
        if (onRefreshData) await onRefreshData();
      } else {
        await onCreateImportOrder({
          supplierId: poSupplierId,
          currency: poCurrency,
          exchangeRateToEtb: Math.max(0.0001, Number(poRate) || 1),
          freightCostEtb: Math.max(0, Number(poFreight) || 0),
          customsDutyEtb: Math.max(0, Number(poCustoms) || 0),
          otherCostsEtb: Math.max(0, Number(poOther) || 0),
          warehouseLocation: poWarehouse,
          notes: poNotes,
          items: items.map(({ productId, quantity, unitForeignCost }) => ({
            productId,
            quantity,
            unitForeignCost,
          })),
        });
      }
      setPoModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const openReceiveModal = (order: ImportOrder) => {
    setErrorMsg(null);
    setReceiveSerialInputs({});
    const initialQtys: Record<string, string> = {};
    for (const item of order.items) {
      const lineKey = item.id || item.productId;
      const remaining = Math.max(0, item.quantity - (item.receivedQuantity ?? 0));
      initialQtys[lineKey] = String(remaining);
    }
    setReceiveQtys(initialQtys);
    setReceiveDate(new Date().toISOString().slice(0, 10));
    setReceiveNotes('');
    setReceiveTarget(order);
  };

  const handleReceiveSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!receiveTarget) return;
    setErrorMsg(null);
    const serialMap: Record<string, string[]> = {};
    const receiptItems: Array<{
      poLineId?: string;
      productId: string;
      quantity: number;
      serialNumbers?: string[];
    }> = [];

    for (const item of receiveTarget.items) {
      const lineKey = item.id || item.productId;
      const remaining = Math.max(0, item.quantity - (item.receivedQuantity ?? 0));
      if (supabaseMode && remaining <= 0) {
        continue;
      }

      const raw = receiveSerialInputs[lineKey] ?? '';
      const serials = raw
        .split(/[\n,;]+/)
        .map((s) => s.trim())
        .filter(Boolean);
      serialMap[item.productId] = serials;

      const qtyNow = supabaseMode
        ? Math.max(0, Math.trunc(Number(receiveQtys[lineKey] ?? remaining) || 0))
        : item.quantity;

      if (qtyNow > remaining) {
        setErrorMsg(t(language, 'errOverReceiptBlocked'));
        return;
      }
      if (qtyNow > 0) {
        if (item.isSerialized && serials.length !== qtyNow) {
          setErrorMsg(t(language, 'errSerialCountMismatch'));
          return;
        }
        receiptItems.push({
          poLineId: item.id,
          productId: item.productId,
          quantity: qtyNow,
          serialNumbers: item.isSerialized ? serials : [],
        });
      }
    }

    if (supabaseMode && receiptItems.length === 0) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }

    setBusy(true);
    try {
      if (supabaseMode) {
        await receivePurchaseOrderPartialSupabase({
          poId: receiveTarget.id,
          receivedDate: receiveDate,
          notes: receiveNotes,
          receiptItems,
        });
        if (onRefreshData) await onRefreshData();
      } else {
        await onReceiveOrder(receiveTarget.id, serialMap);
      }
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
    setBusy(true);
    try {
      if (supabaseMode && payTarget.currency !== 'ETB') {
        const fAmt = Number(payForeignAmount);
        const sRate = Number(paySpotRate);
        if (!Number.isFinite(fAmt) || fAmt <= 0 || !Number.isFinite(sRate) || sRate <= 0) {
          setErrorMsg(t(language, 'errRequiredFields'));
          setBusy(false);
          return;
        }
        await recordImportPaymentFxSupabase({
          poId: payTarget.id,
          foreignAmount: fAmt,
          spotExchangeRate: sRate,
          account: payAccount,
          reference: payReference,
          paymentDate: payDate,
        });
        if (onRefreshData) await onRefreshData();
      } else {
        const amt = Number(payAmount);
        if (!Number.isFinite(amt) || amt <= 0) {
          setErrorMsg(t(language, 'errRequiredFields'));
          setBusy(false);
          return;
        }
        await onRecordPayment(payTarget.id, amt, payAccount, payReference, payDate);
      }
      setPayTarget(null);
      setPayAmount('');
      setPayForeignAmount('');
      setPayReference('');
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleOpenLandedReport = async (poId: string) => {
    setErrorMsg(null);
    setSettlingCostLineId(null);
    setBusy(true);
    try {
      const report = await getPoLandedCostReportSupabase(poId);
      setLandedReport(report);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleSettleCostLine = async (e: FormEvent) => {
    e.preventDefault();
    if (!landedReport || !settlingCostLineId) return;
    setErrorMsg(null);
    setBusy(true);
    try {
      await recordImportCostPaymentSupabase({
        costLineId: settlingCostLineId,
        amountEtb: Number(costPayAmount) || undefined,
        vatInputEtb: vatInputEnabled ? Math.max(0, Number(costPayVat) || 0) : 0,
        account: costPayAccount,
        reference: costPayRef,
        paymentDate: costPayDate,
      });
      const updated = await getPoLandedCostReportSupabase(landedReport.poId);
      setLandedReport(updated);
      setSettlingCostLineId(null);
      setCostPayRef('');
      if (onRefreshData) await onRefreshData();
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleOpenSupplierStatement = async (supplierId: string) => {
    setErrorMsg(null);
    setBusy(true);
    try {
      const report = await getSupplierStatementSupabase({ supplierId });
      setSupplierStatement(report);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const openLcModal = (existing?: LetterOfCreditRecord) => {
    setErrorMsg(null);
    if (existing) {
      setLcEditing(existing);
      setLcNumber(existing.lcNumber);
      setLcSupplierId(existing.supplierId);
      setLcPoId(existing.purchaseOrderId ?? '');
      setLcBank(existing.issuingBank);
      setLcCurrency(existing.currency);
      setLcAmountForeign(String(existing.lcAmountForeign));
      setLcRate(String(existing.exchangeRateToEtb));
      setLcMarginPct(String(existing.marginPercent));
      setLcStatus(existing.status);
      setLcIssueDate(existing.issueDate);
      setLcExpiryDate(existing.expiryDate);
      setLcPostMargin(false);
      setLcNotes(existing.notes);
    } else {
      const defSup = suppliers[0];
      setLcEditing(null);
      setLcNumber('');
      setLcSupplierId(defSup?.id ?? '');
      setLcPoId('');
      setLcBank('Commercial Bank of Ethiopia');
      setLcCurrency(defSup?.currency ?? 'USD');
      setLcAmountForeign('10000');
      setLcRate('125');
      setLcMarginPct('10');
      setLcStatus('opened');
      setLcIssueDate(new Date().toISOString().slice(0, 10));
      setLcExpiryDate(new Date(Date.now() + 25 * 86_400_000).toISOString().slice(0, 10));
      setLcPostMargin(true);
      setLcNotes('');
    }
    setLcModalOpen(true);
  };

  const handleSaveLcSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    if (!lcNumber.trim() || !lcBank.trim() || !lcSupplierId) {
      setErrorMsg(t(language, 'errLcFieldsRequired'));
      return;
    }
    setBusy(true);
    try {
      await upsertLetterOfCreditSupabase({
        id: lcEditing?.id,
        lcNumber: lcNumber.trim(),
        supplierId: lcSupplierId,
        purchaseOrderId: lcPoId || undefined,
        issuingBank: lcBank.trim(),
        currency: lcCurrency,
        lcAmountForeign: Math.max(0, Number(lcAmountForeign) || 0),
        exchangeRateToEtb: Math.max(0.0001, Number(lcRate) || 1),
        marginPercent: Math.max(0, Number(lcMarginPct) || 0),
        issueDate: lcIssueDate,
        expiryDate: lcExpiryDate,
        status: lcStatus,
        notes: lcNotes.trim(),
        postMarginJournal: lcPostMargin,
      });
      setLcModalOpen(false);
      await Promise.all([loadLcData(), onRefreshData ? onRefreshData() : Promise.resolve()]);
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

        <div className="flex flex-wrap items-center gap-2.5 shrink-0">
          {permissions.canManageImports && (
            <>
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
              {permissions.canViewPurchaseCosts && (
                <button
                  type="button"
                  onClick={openPoModal}
                  disabled={suppliers.length === 0 || products.length === 0}
                  className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 whitespace-nowrap cursor-pointer"
                >
                  <Plus className="w-4 h-4" />
                  <span>{t(language, 'newImportPoBtn')}</span>
                </button>
              )}
            </>
          )}
          {supabaseMode && permissions.canViewFinance && permissions.canManageExpenses && (
            <button
              type="button"
              onClick={() => openLcModal()}
              disabled={suppliers.length === 0}
              className="inline-flex items-center gap-2 px-3.5 py-2.5 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold hover:bg-neutral-800 disabled:opacity-50 whitespace-nowrap cursor-pointer"
            >
              <Landmark className="w-4 h-4" />
              <span>{t(language, 'newLcBtn')}</span>
            </button>
          )}
        </div>
      </div>

      {/* LC Expiry Alerts Banner (Strictly finance roles in Supabase mode) */}
      {supabaseMode && permissions.canViewFinance && lcAlerts.length > 0 && (
        <div className="bg-amber-50 border border-amber-300 rounded-xl p-4 space-y-2">
          <div className="flex items-center gap-2 text-xs font-bold text-amber-950">
            <AlertTriangle className="w-4 h-4 text-amber-700" />
            <span>
              {t(language, 'lcExpiryAlertsBanner')} ({lcAlerts.length})
            </span>
          </div>
          <div className="flex flex-wrap gap-3 text-xs">
            {lcAlerts.map((al) => (
              <div
                key={al.id}
                className="px-3 py-1.5 rounded-lg bg-white border border-amber-200 text-amber-900 font-mono"
              >
                <span className="font-bold">{al.lcNumber}</span> · {al.issuingBank} · {al.expiryDate} (
                {al.daysUntilExpiry} {t(language, 'daysLeftLabel')})
              </div>
            ))}
          </div>
        </div>
      )}

      {errorMsg &&
        !supplierModalOpen &&
        !poModalOpen &&
        !receiveTarget &&
        !payTarget &&
        !landedReport &&
        !lcModalOpen && (
          <div
            ref={feedbackRef}
            role="alert"
            className="p-3.5 rounded-xl bg-red-50 border border-red-200 text-xs text-red-800 font-medium"
          >
            {errorMsg}
          </div>
        )}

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
      <div className="flex flex-wrap items-center gap-6 border-b border-neutral-200">
        <button
          type="button"
          onClick={() => {
            setActiveTab('orders');
            scrollToTop();
          }}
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
          onClick={() => {
            setActiveTab('suppliers');
            scrollToTop();
          }}
          className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
            activeTab === 'suppliers'
              ? 'border-[#0B0C0E] text-[#0B0C0E]'
              : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabSuppliers')} ({suppliers.length})
        </button>
        {supabaseMode && permissions.canViewFinance && (
          <button
            type="button"
            onClick={() => {
              setActiveTab('lc');
              scrollToTop();
            }}
            className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
              activeTab === 'lc'
                ? 'border-[#0B0C0E] text-[#0B0C0E]'
                : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
            }`}
          >
            {t(language, 'tabLettersOfCredit')} ({lettersOfCredit.length})
          </button>
        )}
      </div>

      {/* Filter Bar */}
      {activeTab !== 'lc' && (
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
                <option value="Partially Received">
                  {translateEnumLabel(language, 'Partially Received')}
                </option>
                <option value="Received">{translateEnumLabel(language, 'Received')}</option>
              </select>
            </div>
          )}
        </div>
      )}

      {/* Tab Content */}
      {activeTab === 'orders' && (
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
                    const remaining = Math.max(0, roundEtb(o.subtotalEtb - o.paidAmountEtb));
                    const remainingForeign = Math.max(
                      0,
                      roundEtb((o.foreignTotal ?? 0) - (o.paidForeign ?? 0)),
                    );
                    const statusColor =
                      o.status === 'Received'
                        ? 'text-emerald-700'
                        : o.status === 'Customs Clearance' || o.status === 'Partially Received'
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
                              <span className="font-mono font-semibold">
                                {it.receivedQuantity != null && it.receivedQuantity > 0
                                  ? `${it.receivedQuantity}/${it.quantity}`
                                  : `${it.quantity}x`}
                              </span>{' '}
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
                          {supabaseMode && permissions.canViewPurchaseCosts && (
                            <button
                              type="button"
                              onClick={() => void handleOpenLandedReport(o.id)}
                              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                            >
                              <FileText className="w-3.5 h-3.5" />
                              <span>{t(language, 'landedCostReportBtn')}</span>
                            </button>
                          )}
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
                              onClick={() => openReceiveModal(o)}
                              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
                            >
                              <PackageCheck className="w-3.5 h-3.5" />
                              <span>
                                {supabaseMode ? t(language, 'partialReceiveBtn') : t(language, 'receiveShipmentBtn')}
                              </span>
                            </button>
                          )}
                          {permissions.canRecordPayments &&
                            (supabaseMode && o.currency !== 'ETB' ? remainingForeign > 0.01 : remaining > 0.01) && (
                              <button
                                type="button"
                                onClick={() => {
                                  setErrorMsg(null);
                                  setPayAmount(String(remaining));
                                  setPayForeignAmount(String(remainingForeign));
                                  setPaySpotRate(String(o.exchangeRateToEtb));
                                  setPayDate(new Date().toISOString().slice(0, 10));
                                  setPayAccount('Bank');
                                  setPayReference(o.poNumber);
                                  setPayTarget(o);
                                }}
                                className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                              >
                                <DollarSign className="w-3.5 h-3.5" />
                                <span>
                                  {supabaseMode && o.currency !== 'ETB'
                                    ? t(language, 'fxSettlePaymentBtn')
                                    : t(language, 'recordPaymentBtn')}
                                </span>
                              </button>
                            )}
                          {permissions.canViewPurchaseCosts && o.status === 'Received' && remaining <= 0.01 && (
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
      )}

      {activeTab === 'suppliers' && (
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
                    {supabaseMode && permissions.canViewFinance && (
                      <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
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
                      {supabaseMode && permissions.canViewFinance && (
                        <td className="py-3 px-4 text-right">
                          <button
                            type="button"
                            onClick={() => void handleOpenSupplierStatement(s.id)}
                            className="px-2.5 py-1 rounded border border-neutral-300 text-[11px] font-semibold hover:bg-neutral-100 cursor-pointer"
                          >
                            {t(language, 'supplierStatementBtn')}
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

      {/* Letters of Credit Tab (Finance Roles Only) */}
      {supabaseMode && permissions.canViewFinance && activeTab === 'lc' && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          {lettersOfCredit.length === 0 ? (
            <div className="p-10 text-center space-y-2">
              <Landmark className="w-8 h-8 text-neutral-400 mx-auto" />
              <p className="text-sm font-semibold text-[#0B0C0E]">{t(language, 'noPhase4RecordsYet')}</p>
            </div>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full text-left border-collapse text-xs">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-3 px-4">{t(language, 'lcNumberLabel')}</th>
                    <th className="py-3 px-4">{t(language, 'issuingBankLabel')}</th>
                    <th className="py-3 px-4">{t(language, 'colSupplier')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'lcAmountLabel')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'marginAmountEtbLabel')}</th>
                    <th className="py-3 px-4">{t(language, 'expiryDateLabel')}</th>
                    <th className="py-3 px-4">{t(language, 'colStatus')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100">
                  {lettersOfCredit.map((lc) => (
                    <tr key={lc.id} className="hover:bg-neutral-50">
                      <td className="py-3 px-4 font-mono font-bold text-[#0B0C0E]">
                        <div>{lc.lcNumber}</div>
                        {lc.poNumber && <div className="text-[11px] text-neutral-500">{lc.poNumber}</div>}
                      </td>
                      <td className="py-3 px-4">{lc.issuingBank}</td>
                      <td className="py-3 px-4 font-semibold">{lc.supplierName}</td>
                      <td className="py-3 px-4 text-right font-mono tabular-nums">
                        <div>
                          {lc.lcAmountForeign.toLocaleString()} {lc.currency}
                        </div>
                        <div className="text-[11px] text-neutral-500">{formatEtb(lc.lcAmountEtb)}</div>
                      </td>
                      <td className="py-3 px-4 text-right font-mono tabular-nums">
                        <div>{formatEtb(lc.marginAmountEtb)}</div>
                        <div className="text-[11px] text-neutral-500">
                          {lc.marginPercent}% {lc.marginPosted ? '· GL 1500' : ''}
                        </div>
                      </td>
                      <td className="py-3 px-4 font-mono">
                        <div>{lc.expiryDate}</div>
                        <div
                          className={`text-[11px] ${
                            lc.daysUntilExpiry <= 30 && lc.status !== 'closed'
                              ? 'text-red-700 font-bold'
                              : 'text-neutral-500'
                          }`}
                        >
                          {lc.daysUntilExpiry} {t(language, 'daysLeftLabel')}
                        </div>
                      </td>
                      <td className="py-3 px-4 font-semibold">{lcStatusLabel(lc.status)}</td>
                      <td className="py-3 px-4 text-right">
                        {permissions.canManageExpenses && (
                          <button
                            type="button"
                            onClick={() => openLcModal(lc)}
                            className="px-2.5 py-1 rounded border border-neutral-300 text-[11px] font-semibold hover:bg-neutral-100 cursor-pointer"
                          >
                            {t(language, 'editCoaAccountBtn')}
                          </button>
                        )}
                      </td>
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
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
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
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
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
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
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
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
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
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div className="sm:col-span-2">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldToWarehouse')}
                  </label>
                  <select
                    value={poWarehouse}
                    onChange={(e) => setPoWarehouse(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                  >
                    {warehouseOptions.map((w) => (
                      <option key={w} value={w}>{w}</option>
                    ))}
                  </select>
                </div>
                {supabaseMode ? (
                  <div>
                    <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                      {t(language, 'landedCostAllocationLabel')}
                    </label>
                    <select
                      value={poAllocationMethod}
                      onChange={(e) => setPoAllocationMethod(e.target.value as 'value' | 'weight')}
                      className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                    >
                      <option value="value">{t(language, 'allocationByValue')}</option>
                      <option value="weight">{t(language, 'allocationByWeight')}</option>
                    </select>
                  </div>
                ) : (
                  <div>
                    <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                      {t(language, 'fieldReason')}
                    </label>
                    <input
                      type="text"
                      value={poNotes}
                      onChange={(e) => setPoNotes(e.target.value)}
                      placeholder="Djibouti corridor shipment"
                      className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                    />
                  </div>
                )}
              </div>

              {supabaseMode ? (
                <div className="space-y-2 border-t border-neutral-200 pt-3">
                  <div className="flex items-center justify-between">
                    <h3 className="text-xs font-bold text-[#0B0C0E]">{t(language, 'itemizedCostsTitle')}</h3>
                    <button
                      type="button"
                      onClick={() =>
                        setPoCostLines((prev) => [
                          ...prev,
                          { costType: 'duty', description: 'Customs & Clearing Fee', amountEtb: '0', vatInputEtb: '0' },
                        ])
                      }
                      className="text-xs font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                    >
                      + {t(language, 'addCostLineBtn')}
                    </button>
                  </div>
                  {poCostLines.map((cl, idx) => (
                    <div key={idx} className="grid grid-cols-1 sm:grid-cols-12 gap-2 items-center">
                      <div className="sm:col-span-3">
                        <select
                          value={cl.costType}
                          onChange={(e) =>
                            setPoCostLines((prev) =>
                              prev.map((row, i) =>
                                i === idx
                                  ? { ...row, costType: e.target.value as PurchaseOrderCostType }
                                  : row,
                              ),
                            )
                          }
                          className="w-full px-2.5 py-2 text-xs border border-neutral-300 rounded-lg bg-white"
                        >
                          {COST_TYPES.map((ct) => (
                            <option key={ct} value={ct}>{costTypeLabel(ct)}</option>
                          ))}
                        </select>
                      </div>
                      <div className={vatInputEnabled ? 'sm:col-span-4' : 'sm:col-span-6'}>
                        <input
                          type="text"
                          value={cl.description}
                          onChange={(e) =>
                            setPoCostLines((prev) =>
                              prev.map((row, i) =>
                                i === idx ? { ...row, description: e.target.value } : row,
                              ),
                            )
                          }
                          placeholder={t(language, 'colReason')}
                          className="w-full px-2.5 py-2 text-xs border border-neutral-300 rounded-lg"
                        />
                      </div>
                      <div className="sm:col-span-2">
                        <input
                          type="number"
                          min="0"
                          step="0.01"
                          value={cl.amountEtb}
                          onChange={(e) =>
                            setPoCostLines((prev) =>
                              prev.map((row, i) =>
                                i === idx ? { ...row, amountEtb: e.target.value } : row,
                              ),
                            )
                          }
                          placeholder="ETB"
                          className="w-full px-2.5 py-2 text-xs font-mono border border-neutral-300 rounded-lg"
                        />
                      </div>
                      {vatInputEnabled && (
                        <div className="sm:col-span-2">
                          <input
                            type="number"
                            min="0"
                            step="0.01"
                            value={cl.vatInputEtb}
                            onChange={(e) =>
                              setPoCostLines((prev) =>
                                prev.map((row, i) =>
                                  i === idx ? { ...row, vatInputEtb: e.target.value } : row,
                                ),
                              )
                            }
                            placeholder="VAT 1350"
                            title={t(language, 'vatInputEtbLabel')}
                            className="w-full px-2.5 py-2 text-xs font-mono border border-neutral-300 rounded-lg"
                          />
                        </div>
                      )}
                      <div className="sm:col-span-1 text-right">
                        {poCostLines.length > 1 && (
                          <button
                            type="button"
                            onClick={() => setPoCostLines((prev) => prev.filter((_, i) => i !== idx))}
                            className="p-1 text-neutral-500 hover:text-red-700 cursor-pointer"
                          >
                            <X className="w-4 h-4" />
                          </button>
                        )}
                      </div>
                    </div>
                  ))}
                </div>
              ) : (
                <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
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
                      className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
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
                      className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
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
                      className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                    />
                  </div>
                </div>
              )}

              <div className="space-y-3 border-t border-neutral-200 pt-3">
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
                            {p.name} ({p.modelNumber}) {p.weightKg ? `· ${p.weightKg}kg` : ''}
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

              <div className="p-4 rounded-lg bg-[#F6F7F9] border border-neutral-200 space-y-2 text-xs">
                <div className="flex flex-wrap items-center justify-between gap-4">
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
                {livePoAllocation.items.length > 0 && (
                  <div className="pt-2 border-t border-neutral-200 space-y-1">
                    {livePoAllocation.items.map((item) => (
                      <div key={item.productId} className="flex justify-between font-mono text-[11px] text-neutral-700">
                        <span>{item.productName}</span>
                        <span>Unit Landed: {formatEtb(item.unitLandedCostEtb)}</span>
                      </div>
                    ))}
                  </div>
                )}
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

      {/* Receive Shipment Modal (Partial GRN supported in Supabase mode) */}
      {receiveTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-xl max-h-[88vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <div>
                <h2 className="font-display text-base font-bold">
                  {t(language, 'partialReceiveBtn')} · {receiveTarget.poNumber}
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
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              {supabaseMode && (
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                  <div>
                    <label className="block text-xs font-semibold mb-1">{t(language, 'colDate')}</label>
                    <input
                      type="date"
                      required
                      value={receiveDate}
                      onChange={(e) => setReceiveDate(e.target.value)}
                      className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg"
                    />
                  </div>
                  <div>
                    <label className="block text-xs font-semibold mb-1">{t(language, 'colReason')}</label>
                    <input
                      type="text"
                      value={receiveNotes}
                      onChange={(e) => setReceiveNotes(e.target.value)}
                      placeholder="GRN delivery note"
                      className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg"
                    />
                  </div>
                </div>
              )}

              {receiveTarget.items.map((item) => {
                const lineKey = item.id || item.productId;
                const alreadyRec = item.receivedQuantity ?? 0;
                const remaining = Math.max(0, item.quantity - alreadyRec);
                const qtyNow = supabaseMode
                  ? Math.max(0, Math.trunc(Number(receiveQtys[lineKey] ?? remaining) || 0))
                  : item.quantity;
                return (
                  <div key={lineKey} className="p-4 rounded-lg border border-neutral-200 space-y-2">
                    <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
                      <span className="font-semibold text-[#0B0C0E]">
                        {item.productName} ({item.modelNumber})
                      </span>
                      <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                        {t(language, 'qtyRemainingLabel')}: {remaining}/{item.quantity}
                        {permissions.canViewPurchaseCosts ? ` · ${formatEtb(item.unitLandedCostEtb)}/unit` : ''}
                      </span>
                    </div>
                    {supabaseMode && remaining > 0 && (
                      <div>
                        <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
                          {t(language, 'qtyToReceiveNowLabel')}
                        </label>
                        <input
                          type="number"
                          min="0"
                          max={remaining}
                          value={receiveQtys[lineKey] ?? String(remaining)}
                          onChange={(e) =>
                            setReceiveQtys((prev) => ({
                              ...prev,
                              [lineKey]: e.target.value,
                            }))
                          }
                          className="w-28 px-2.5 py-1.5 text-xs font-mono border border-neutral-300 rounded-lg"
                        />
                      </div>
                    )}
                    {item.isSerialized && remaining > 0 && qtyNow > 0 && (
                      <div>
                        <div className="flex items-center justify-between mb-1">
                          <label className="block text-[11px] font-medium text-neutral-600">
                            {t(language, 'fieldSerialNumbers')} ({qtyNow})
                          </label>
                          <button
                            type="button"
                            onClick={() => setScanProductId(lineKey)}
                            className="inline-flex items-center gap-1 text-[11px] font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                          >
                            <QrCode className="w-3.5 h-3.5" />
                            <span>{t(language, 'scanSerialBtn')}</span>
                          </button>
                        </div>
                        <textarea
                          rows={3}
                          required={qtyNow > 0}
                          value={receiveSerialInputs[lineKey] ?? ''}
                          onChange={(e) =>
                            setReceiveSerialInputs((prev) => ({
                              ...prev,
                              [lineKey]: e.target.value,
                            }))
                          }
                          placeholder={`Enter ${qtyNow} serial numbers (one per line or comma-separated)`}
                          className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg"
                        />
                      </div>
                    )}
                  </div>
                );
              })}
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

      {/* Supplier Payment / FX Settlement Modal */}
      {payTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {supabaseMode && payTarget.currency !== 'ETB'
                  ? t(language, 'fxSettlePaymentBtn')
                  : t(language, 'recordPaymentBtn')}{' '}
                · {payTarget.poNumber}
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
              {supabaseMode && payTarget.currency !== 'ETB' ? (
                <>
                  <div className="grid grid-cols-2 gap-3">
                    <div>
                      <label className="block text-xs font-semibold mb-1">
                        {t(language, 'foreignAmountLabel')} ({payTarget.currency})
                      </label>
                      <input
                        type="number"
                        step="0.01"
                        min="0.01"
                        required
                        value={payForeignAmount}
                        onChange={(e) => setPayForeignAmount(e.target.value)}
                        className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                      />
                    </div>
                    <div>
                      <label className="block text-xs font-semibold mb-1">
                        {t(language, 'spotRateLabel')} (ETB/{payTarget.currency})
                      </label>
                      <input
                        type="number"
                        step="0.01"
                        min="0.01"
                        required
                        value={paySpotRate}
                        onChange={(e) => setPaySpotRate(e.target.value)}
                        className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                      />
                    </div>
                  </div>
                  <div>
                    <label className="block text-xs font-semibold mb-1">{t(language, 'colDate')}</label>
                    <input
                      type="date"
                      required
                      value={payDate}
                      onChange={(e) => setPayDate(e.target.value)}
                      className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                    />
                  </div>
                  {liveFxPreview && (
                    <div className="p-3 rounded-lg bg-[#F6F7F9] border border-neutral-200 text-xs space-y-1 font-mono">
                      <div className="flex justify-between">
                        <span>AP Settled (Booked {payTarget.exchangeRateToEtb}):</span>
                        <span>{formatEtb(liveFxPreview.apSettledEtb)}</span>
                      </div>
                      <div className="flex justify-between">
                        <span>Cash Paid (Spot):</span>
                        <span>{formatEtb(liveFxPreview.cashPaidEtb)}</span>
                      </div>
                      <div
                        className={`flex justify-between font-bold ${
                          liveFxPreview.fxGainLossEtb >= 0 ? 'text-emerald-700' : 'text-red-700'
                        }`}
                      >
                        <span>{t(language, 'realizedFxVarianceLabel')}:</span>
                        <span>{formatEtb(liveFxPreview.fxGainLossEtb)}</span>
                      </div>
                    </div>
                  )}
                </>
              ) : (
                <div className="space-y-3">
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
                  {supabaseMode && (
                    <div>
                      <label className="block text-xs font-semibold mb-1">{t(language, 'paymentDateLabel')}</label>
                      <input
                        type="date"
                        required
                        value={payDate}
                        onChange={(e) => setPayDate(e.target.value)}
                        className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                      />
                    </div>
                  )}
                </div>
              )}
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

      {/* Per-PO Landed Cost Report Modal */}
      {landedReport && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-4xl max-h-[90vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <div>
                <h2 className="font-display text-base font-bold">
                  {t(language, 'landedCostReportBtn')} · {landedReport.poNumber}
                </h2>
                <p className="text-xs text-neutral-300">
                  {landedReport.supplierName} · {landedReport.allocationMethod.toUpperCase()} allocation ·{' '}
                  {landedReport.totalWeightKg} kg
                </p>
              </div>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setLandedReport(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <div className="p-6 overflow-y-auto space-y-5 text-xs">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div className="grid grid-cols-1 sm:grid-cols-4 gap-3">
                <div className="p-3 rounded-lg bg-[#F6F7F9]">
                  <div className="text-neutral-500">{t(language, 'merchandiseApLabel')}</div>
                  <div className="font-mono font-bold mt-1">{formatEtb(landedReport.subtotalEtb)}</div>
                </div>
                <div className="p-3 rounded-lg bg-[#F6F7F9]">
                  <div className="text-neutral-500">{t(language, 'accruedImportCostsLabel')}</div>
                  <div className="font-mono font-bold mt-1">{formatEtb(landedReport.overheadEtb)}</div>
                </div>
                <div className="p-3 rounded-lg bg-[#F6F7F9]">
                  <div className="text-neutral-500">{t(language, 'colLandedTotal')}</div>
                  <div className="font-mono font-bold mt-1">
                    {formatEtb(landedReport.totalLandedCostEtb)}
                  </div>
                </div>
                <div className="p-3 rounded-lg bg-[#0B0C0E] text-white">
                  <div className="text-neutral-300">Paid Supplier AP</div>
                  <div className="font-mono font-bold text-[#FACC15] mt-1">
                    {formatEtb(landedReport.paidAmountEtb)}
                  </div>
                </div>
              </div>

              <div>
                <h3 className="font-bold text-[#0B0C0E] mb-2">{t(language, 'itemizedCostsTitle')}</h3>
                <table className="w-full text-left border-collapse">
                  <thead>
                    <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                      <th className="py-2 px-3">Type</th>
                      <th className="py-2 px-3">{t(language, 'colReason')}</th>
                      <th className="py-2 px-3 text-right">{t(language, 'colTotalEtb')}</th>
                      <th className="py-2 px-3 text-right">VAT 1350</th>
                      <th className="py-2 px-3">{t(language, 'colStatus')}</th>
                      {permissions.canRecordPayments && permissions.canViewFinance && (
                        <th className="py-2 px-3 text-right">{t(language, 'colActions')}</th>
                      )}
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-neutral-100">
                    {landedReport.costLines.map((cl) => {
                      const isSettled = cl.paidAmountEtb >= cl.amountEtb - 0.01;
                      return (
                        <tr key={cl.id}>
                          <td className="py-2 px-3 font-semibold">{costTypeLabel(cl.costType)}</td>
                          <td className="py-2 px-3">{cl.description}</td>
                          <td className="py-2 px-3 text-right font-mono">{formatEtb(cl.amountEtb)}</td>
                          <td className="py-2 px-3 text-right font-mono text-neutral-600">
                            {cl.vatInputEtb > 0 ? formatEtb(cl.vatInputEtb) : '—'}
                          </td>
                          <td className="py-2 px-3">
                            {isSettled ? (
                              <span className="inline-flex items-center gap-1 text-emerald-700 font-semibold">
                                <CheckCircle2 className="w-3.5 h-3.5" />
                                <span>{t(language, 'costLineSettledLabel')}</span>
                              </span>
                            ) : (
                              <span className="text-amber-700 font-semibold">Unpaid (2050)</span>
                            )}
                          </td>
                          {permissions.canRecordPayments && permissions.canViewFinance && (
                            <td className="py-2 px-3 text-right">
                              {!isSettled && (
                                <button
                                  type="button"
                                  onClick={() => {
                                    setSettlingCostLineId(cl.id);
                                    setCostPayAmount(String(cl.amountEtb));
                                    setCostPayVat(String(cl.vatInputEtb || 0));
                                    setCostPayAccount('Bank');
                                    setCostPayDate(new Date().toISOString().slice(0, 10));
                                    setCostPayRef(`${landedReport.poNumber}-${cl.costType.toUpperCase()}`);
                                  }}
                                  className="px-2.5 py-1 rounded border border-neutral-300 text-[11px] font-semibold hover:bg-neutral-100 cursor-pointer"
                                >
                                  {t(language, 'payCostLineBtn')}
                                </button>
                              )}
                            </td>
                          )}
                        </tr>
                      );
                    })}
                  </tbody>
                </table>
                {settlingCostLineId && (
                  <form
                    onSubmit={handleSettleCostLine}
                    className="mt-3 p-3 rounded-lg bg-[#F6F7F9] border border-neutral-200 grid grid-cols-1 sm:grid-cols-6 gap-2 items-end"
                  >
                    <div>
                      <label className="block text-[11px] font-semibold mb-1">{t(language, 'colTotalEtb')}</label>
                      <input
                        type="number"
                        step="0.01"
                        min="0.01"
                        required
                        value={costPayAmount}
                        onChange={(e) => setCostPayAmount(e.target.value)}
                        className="w-full px-2 py-1.5 text-xs font-mono border border-neutral-300 rounded bg-white"
                      />
                    </div>
                    {vatInputEnabled && (
                      <div>
                        <label className="block text-[11px] font-semibold mb-1">VAT 1350</label>
                        <input
                          type="number"
                          step="0.01"
                          min="0"
                          value={costPayVat}
                          onChange={(e) => setCostPayVat(e.target.value)}
                          className="w-full px-2 py-1.5 text-xs font-mono border border-neutral-300 rounded bg-white"
                        />
                      </div>
                    )}
                    <div>
                      <label className="block text-[11px] font-semibold mb-1">{t(language, 'fieldAccountLabel')}</label>
                      <select
                        value={costPayAccount}
                        onChange={(e) => setCostPayAccount(e.target.value as FinancialAccount)}
                        className="w-full px-2 py-1.5 text-xs border border-neutral-300 rounded bg-white"
                      >
                        <option value="Bank">{t(language, 'accountBank')}</option>
                        <option value="Cash">{t(language, 'accountCash')}</option>
                      </select>
                    </div>
                    <div>
                      <label className="block text-[11px] font-semibold mb-1">{t(language, 'paymentDateLabel')}</label>
                      <input
                        type="date"
                        required
                        value={costPayDate}
                        onChange={(e) => setCostPayDate(e.target.value)}
                        className="w-full px-2 py-1.5 text-xs font-mono border border-neutral-300 rounded bg-white"
                      />
                    </div>
                    <div>
                      <label className="block text-[11px] font-semibold mb-1">{t(language, 'fieldRefCode')}</label>
                      <input
                        type="text"
                        value={costPayRef}
                        onChange={(e) => setCostPayRef(e.target.value)}
                        className="w-full px-2 py-1.5 text-xs border border-neutral-300 rounded bg-white"
                      />
                    </div>
                    <div className="flex gap-1.5">
                      <button
                        type="submit"
                        disabled={busy}
                        className="px-3 py-1.5 rounded bg-[#0B0C0E] text-[#FACC15] text-xs font-bold cursor-pointer"
                      >
                        {t(language, 'payCostLineBtn')}
                      </button>
                      <button
                        type="button"
                        onClick={() => setSettlingCostLineId(null)}
                        className="px-2 py-1.5 rounded border border-neutral-300 text-xs cursor-pointer"
                      >
                        {t(language, 'cancel')}
                      </button>
                    </div>
                  </form>
                )}
              </div>

              <div>
                <h3 className="font-bold text-[#0B0C0E] mb-2">{t(language, 'colEquipmentItems')}</h3>
                <table className="w-full text-left border-collapse">
                  <thead>
                    <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                      <th className="py-2 px-3">{t(language, 'colProduct')}</th>
                      <th className="py-2 px-3 text-right">Rec / Ord</th>
                      <th className="py-2 px-3 text-right">Weight (kg)</th>
                      <th className="py-2 px-3 text-right">Merch ETB</th>
                      <th className="py-2 px-3 text-right">Overhead ETB</th>
                      <th className="py-2 px-3 text-right">Unit Landed</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-neutral-100">
                    {landedReport.lines.map((line) => (
                      <tr key={line.poLineId}>
                        <td className="py-2 px-3 font-semibold">{line.productName}</td>
                        <td className="py-2 px-3 text-right font-mono">
                          {line.receivedQuantity}/{line.quantity}
                        </td>
                        <td className="py-2 px-3 text-right font-mono">{line.lineWeightKg}</td>
                        <td className="py-2 px-3 text-right font-mono">{formatEtb(line.merchandiseEtb)}</td>
                        <td className="py-2 px-3 text-right font-mono">
                          {formatEtb(line.allocatedOverheadEtb)}
                        </td>
                        <td className="py-2 px-3 text-right font-mono font-bold">
                          {formatEtb(line.unitLandedCostEtb)}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>

              {landedReport.receipts.length > 0 && (
                <div>
                  <h3 className="font-bold text-[#0B0C0E] mb-2">{t(language, 'grnHistoryTitle')}</h3>
                  <table className="w-full text-left border-collapse">
                    <thead>
                      <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                        <th className="py-2 px-3">GRN #</th>
                        <th className="py-2 px-3">{t(language, 'colDate')}</th>
                        <th className="py-2 px-3">{t(language, 'colReason')}</th>
                        <th className="py-2 px-3 text-right">{t(language, 'colTotalEtb')}</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-neutral-100">
                      {landedReport.receipts.map((grn) => (
                        <tr key={grn.id}>
                          <td className="py-2 px-3 font-mono font-bold">{grn.receiptNumber}</td>
                          <td className="py-2 px-3 font-mono">{grn.receivedDate}</td>
                          <td className="py-2 px-3">{grn.notes || '—'}</td>
                          <td className="py-2 px-3 text-right font-mono font-semibold">
                            {formatEtb(grn.subtotalLandedEtb)}
                          </td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
            </div>
          </div>
        </div>
      )}

      {/* Supplier Statement Modal */}
      {supplierStatement && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-3xl max-h-[88vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <div>
                <h2 className="font-display text-base font-bold">
                  {t(language, 'supplierStatementBtn')} · {supplierStatement.supplierName}
                </h2>
                <p className="text-xs text-neutral-300">
                  {supplierStatement.currency} · {formatEtb(supplierStatement.totalPayableEtb)}
                </p>
              </div>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setSupplierStatement(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <div className="p-6 overflow-y-auto">
              <table className="w-full text-left border-collapse text-xs">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-2.5 px-3">{t(language, 'colDate')}</th>
                    <th className="py-2.5 px-3">Doc #</th>
                    <th className="py-2.5 px-3">{t(language, 'colReason')}</th>
                    <th className="py-2.5 px-3 text-right">{t(language, 'creditEtbLabel')}</th>
                    <th className="py-2.5 px-3 text-right">{t(language, 'debitEtbLabel')}</th>
                    <th className="py-2.5 px-3 text-right">Balance</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100">
                  {supplierStatement.transactions.map((tx, idx) => (
                    <tr key={`${tx.docNumber}-${idx}`}>
                      <td className="py-2 px-3 font-mono">{tx.txDate}</td>
                      <td className="py-2 px-3 font-mono font-semibold">{tx.docNumber}</td>
                      <td className="py-2 px-3">{tx.description}</td>
                      <td className="py-2 px-3 text-right font-mono">{formatEtb(tx.creditEtb)}</td>
                      <td className="py-2 px-3 text-right font-mono">{formatEtb(tx.debitEtb)}</td>
                      <td className="py-2 px-3 text-right font-mono font-bold">
                        {formatEtb(tx.runningPayableEtb)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      )}

      {/* Letter of Credit Create / Edit Modal */}
      {lcModalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-2xl max-h-[90vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">{t(language, 'newLcBtn')}</h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setLcModalOpen(false)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleSaveLcSubmit} className="p-6 overflow-y-auto space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-4 text-xs">
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'lcNumberLabel')}</label>
                  <input
                    type="text"
                    required
                    value={lcNumber}
                    onChange={(e) => setLcNumber(e.target.value)}
                    placeholder="LC-2026-001"
                    className="w-full px-3 py-2 font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'issuingBankLabel')}</label>
                  <input
                    type="text"
                    required
                    value={lcBank}
                    onChange={(e) => setLcBank(e.target.value)}
                    className="w-full px-3 py-2 border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'colSupplier')}</label>
                  <select
                    value={lcSupplierId}
                    onChange={(e) => setLcSupplierId(e.target.value)}
                    className="w-full px-3 py-2 border border-neutral-300 rounded-lg bg-white"
                  >
                    {suppliers.map((s) => (
                      <option key={s.id} value={s.id}>{s.name}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'colPoNumber')}</label>
                  <select
                    value={lcPoId}
                    onChange={(e) => setLcPoId(e.target.value)}
                    className="w-full px-3 py-2 border border-neutral-300 rounded-lg bg-white"
                  >
                    <option value="">—</option>
                    {importOrders.map((po) => (
                      <option key={po.id} value={po.id}>{po.poNumber}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'fieldCurrency')}</label>
                  <select
                    value={lcCurrency}
                    onChange={(e) => setLcCurrency(e.target.value as ImportCurrency)}
                    className="w-full px-3 py-2 border border-neutral-300 rounded-lg bg-white"
                  >
                    {CURRENCIES.map((c) => (
                      <option key={c} value={c}>{c}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'lcAmountLabel')}</label>
                  <input
                    type="number"
                    min="0"
                    step="0.01"
                    required
                    value={lcAmountForeign}
                    onChange={(e) => setLcAmountForeign(e.target.value)}
                    className="w-full px-3 py-2 font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'fieldExchangeRate')}</label>
                  <input
                    type="number"
                    min="0.01"
                    step="0.01"
                    required
                    value={lcRate}
                    onChange={(e) => setLcRate(e.target.value)}
                    className="w-full px-3 py-2 font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'marginPercentLabel')}</label>
                  <input
                    type="number"
                    min="0"
                    max="100"
                    step="0.5"
                    required
                    value={lcMarginPct}
                    onChange={(e) => setLcMarginPct(e.target.value)}
                    className="w-full px-3 py-2 font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'issueDateLabel')}</label>
                  <input
                    type="date"
                    required
                    value={lcIssueDate}
                    onChange={(e) => setLcIssueDate(e.target.value)}
                    className="w-full px-3 py-2 font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'expiryDateLabel')}</label>
                  <input
                    type="date"
                    required
                    value={lcExpiryDate}
                    onChange={(e) => setLcExpiryDate(e.target.value)}
                    className="w-full px-3 py-2 font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block font-semibold mb-1">{t(language, 'colStatus')}</label>
                  <select
                    value={lcStatus}
                    onChange={(e) => setLcStatus(e.target.value as LetterOfCreditStatus)}
                    className="w-full px-3 py-2 border border-neutral-300 rounded-lg bg-white"
                  >
                    {LC_STATUSES.map((st) => (
                      <option key={st} value={st}>{lcStatusLabel(st)}</option>
                    ))}
                  </select>
                </div>
                <div className="flex items-end">
                  <div className="text-[11px] font-mono text-neutral-700">
                    {t(language, 'marginAmountEtbLabel')}:{' '}
                    <span className="font-bold">
                      {formatEtb(
                        roundEtb(
                          (Number(lcAmountForeign) || 0) *
                            (Number(lcRate) || 1) *
                            ((Number(lcMarginPct) || 0) / 100),
                        ),
                      )}
                    </span>
                  </div>
                </div>
              </div>
              {!lcEditing?.marginPosted && (
                <label className="inline-flex items-center gap-2 text-xs font-semibold text-[#0B0C0E] cursor-pointer">
                  <input
                    type="checkbox"
                    checked={lcPostMargin}
                    onChange={(e) => setLcPostMargin(e.target.checked)}
                    className="w-4 h-4 accent-[#0B0C0E]"
                  />
                  <span>{t(language, 'postMarginJournalLabel')}</span>
                </label>
              )}
              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={() => setLcModalOpen(false)}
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
