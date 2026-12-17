import { useMemo, useState, FormEvent } from 'react';
import {
  AlertTriangle,
  CheckCircle2,
  ClipboardCheck,
  FileCheck2,
  PackagePlus,
  Printer,
  QrCode,
  Search,
  ShieldCheck,
  Trash2,
  Truck,
  UploadCloud,
  Wrench,
  X,
} from 'lucide-react';
import {
  CompanyProfile,
  Customer,
  DeliveryNoteRecord,
  FinancialSettings,
  Language,
  Product,
  SaleRecord,
  SerialStatus,
  SerialTimelinePayload,
  SerialUnit,
  ServiceRecord,
  ServiceType,
  UserProfile,
  UserRole,
  WarrantyClaimRecord,
  WarrantyExpiryAlertPayload,
  WarrantyRecord,
  WarrantyReplacementMode,
  WarrantyStartMode,
} from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import { formatEtb, formatInteger } from '../utils/inventoryLogic';
import { roleCanViewCosts } from '../utils/roleMapping';
import {
  OfflineServiceDraft,
  OfflineWarrantyClaimDraft,
} from '../utils/offlineDraftQueue';
import {
  cancelDeliveryNoteSupabase,
  confirmDeliveryNoteSupabase,
  createDeliveryNoteSupabase,
  createWarrantyClaimSupabase,
  decideWarrantyClaimSupabase,
  dispatchDeliveryNoteSupabase,
  formatPhase4Error,
  lookupSerialTimelineSupabase,
  parseScannedSerialCode,
  recordServiceSupabase,
  resolveWarrantyClaimSupabase,
  updateWarrantySettingsSupabase,
} from '../services/supabasePhase4';
import { QrScannerModal } from './QrScannerModal';
import { QrLabelPrintModal, PrintableQrLabelItem } from './QrLabelPrintModal';
import { scrollToTop, useScrollToFeedback } from '../utils/scrollFeedback';

interface WarrantyServiceDeliveryViewProps {
  language: Language;
  company: CompanyProfile;
  currentUser: UserProfile;
  products: Product[];
  serialUnits: SerialUnit[];
  sales: SaleRecord[];
  customers: Customer[];
  financialSettings: FinancialSettings;
  supabaseMode: boolean;
  isOnline: boolean;
  warranties: WarrantyRecord[];
  claims: WarrantyClaimRecord[];
  services: ServiceRecord[];
  deliveryNotes: DeliveryNoteRecord[];
  alerts: WarrantyExpiryAlertPayload;
  offlineClaimDrafts: OfflineWarrantyClaimDraft[];
  offlineServiceDrafts: OfflineServiceDraft[];
  onRefreshData: () => Promise<void>;
  onSaveOfflineClaimDraft: (
    draft: Omit<OfflineWarrantyClaimDraft, 'id' | 'idempotencyKey' | 'createdAt' | 'updatedAt'>,
  ) => Promise<void>;
  onSaveOfflineServiceDraft: (
    draft: Omit<OfflineServiceDraft, 'id' | 'idempotencyKey' | 'createdAt' | 'updatedAt'>,
  ) => Promise<void>;
  onDiscardOfflineClaimDraft: (draftId: string) => Promise<void>;
  onDiscardOfflineServiceDraft: (draftId: string) => Promise<void>;
  onSyncOfflinePhase4Drafts: () => Promise<void>;
}

type Phase4Tab = 'warranties' | 'service' | 'deliveries' | 'lookup';

export function WarrantyServiceDeliveryView({
  language,
  company,
  currentUser,
  products,
  serialUnits,
  sales,
  customers,
  financialSettings,
  supabaseMode,
  isOnline,
  warranties,
  claims,
  services,
  deliveryNotes,
  alerts,
  offlineClaimDrafts,
  offlineServiceDrafts,
  onRefreshData,
  onSaveOfflineClaimDraft,
  onSaveOfflineServiceDraft,
  onDiscardOfflineClaimDraft,
  onDiscardOfflineServiceDraft,
  onSyncOfflinePhase4Drafts,
}: WarrantyServiceDeliveryViewProps) {
  const [activeTab, setActiveTab] = useState<Phase4Tab>('warranties');
  const [search, setSearch] = useState('');
  const [busy, setBusy] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [noticeMsg, setNoticeMsg] = useState<string | null>(null);
  const feedbackRef = useScrollToFeedback<HTMLDivElement>(noticeMsg, errorMsg);
  const modalFeedbackRef = useScrollToFeedback<HTMLDivElement>(errorMsg);

  const canViewCosts = roleCanViewCosts(currentUser.role);
  const isSalesperson = currentUser.role === UserRole.SALESPERSON;
  const canViewServiceTab = !isSalesperson;
  const canViewDeliveriesTab = !isSalesperson;
  const resolvedTab: Phase4Tab =
    (activeTab === 'service' && !canViewServiceTab) ||
    (activeTab === 'deliveries' && !canViewDeliveriesTab)
      ? 'warranties'
      : activeTab;

  const isAdminOrGm =
    currentUser.role === UserRole.SUPER_ADMIN || currentUser.role === UserRole.GENERAL_MANAGER;
  const canDecideOrResolveClaim =
    isAdminOrGm || currentUser.role === UserRole.SALES_MANAGER;
  const canCreateOrDispatchDn =
    isAdminOrGm || currentUser.role === UserRole.WAREHOUSE_MANAGER;
  const canConfirmDn =
    canCreateOrDispatchDn || currentUser.role === UserRole.WAREHOUSE_EMPLOYEE;
  const isSuperAdmin = currentUser.role === UserRole.SUPER_ADMIN;

  // Warranty policy controls
  const [policyStartMode, setPolicyStartMode] = useState<WarrantyStartMode>(
    financialSettings.warrantyStartMode ?? 'sale',
  );
  const [policyReplaceMode, setPolicyReplaceMode] = useState<WarrantyReplacementMode>(
    financialSettings.warrantyReplacementMode ?? 'carry_over',
  );

  // QR Scanner & Label Print Modals
  const [scannerTarget, setScannerTarget] = useState<
    null | 'lookup' | 'claim' | 'service' | 'dn'
  >(null);
  const [qrPrintItems, setQrPrintItems] = useState<PrintableQrLabelItem[]>([]);

  // Log Claim Modal
  const [claimModalOpen, setClaimModalOpen] = useState(false);
  const [claimSerialId, setClaimSerialId] = useState('');
  const [claimIssue, setClaimIssue] = useState('');
  const [claimCostInput, setClaimCostInput] = useState('0');

  // Decide Claim Modal
  const [decideTarget, setDecideTarget] = useState<WarrantyClaimRecord | null>(null);
  const [decideStatus, setDecideStatus] = useState<'under_review' | 'approved' | 'rejected'>(
    'approved',
  );
  const [decideNotes, setDecideNotes] = useState('');
  const [decideCostInput, setDecideCostInput] = useState('');

  // Resolve Claim Modal
  const [resolveTarget, setResolveTarget] = useState<WarrantyClaimRecord | null>(null);
  const [resolveType, setResolveType] = useState<'repaired' | 'replaced' | 'other'>('repaired');
  const [resolveNotes, setResolveNotes] = useState('');
  const [resolveReplacementSerialId, setResolveReplacementSerialId] = useState('');
  const [resolveCostInput, setResolveCostInput] = useState('');

  // Record Service Modal
  const [serviceModalOpen, setServiceModalOpen] = useState(false);
  const [srvSerialId, setSrvSerialId] = useState('');
  const [srvType, setSrvType] = useState<ServiceType>('inspection');
  const [srvDate, setSrvDate] = useState(() => new Date().toISOString().slice(0, 10));
  const [srvRunningHours, setSrvRunningHours] = useState('');
  const [srvTechName, setSrvTechName] = useState(currentUser.displayName);
  const [srvWorkDesc, setSrvWorkDesc] = useState('');
  const [srvSpareParts, setSrvSpareParts] = useState<Array<{ productId: string; quantity: string }>>(
    [],
  );
  const [srvLaborCost, setSrvLaborCost] = useState('0');
  const [srvWarrantyCovered, setSrvWarrantyCovered] = useState(true);
  const [srvChargeAmount, setSrvChargeAmount] = useState('0');
  const [srvCreateDraftInvoice, setSrvCreateDraftInvoice] = useState(false);

  // Create Delivery Note Modal
  const [dnModalOpen, setDnModalOpen] = useState(false);
  const [dnSaleId, setDnSaleId] = useState('');
  const [dnVehiclePlate, setDnVehiclePlate] = useState('');
  const [dnDriverName, setDnDriverName] = useState('');
  const [dnAddress, setDnAddress] = useState('');
  const [dnRemarks, setDnRemarks] = useState('');
  const [dnLineSelections, setDnLineSelections] = useState<
    Record<string, { quantity: string; serialNumbers: string[] }>
  >({});

  // Confirm Delivery Modal (Mandatory Receiver Name, NO signature pad, NO photos)
  const [confirmDnTarget, setConfirmDnTarget] = useState<DeliveryNoteRecord | null>(null);
  const [receiverName, setReceiverName] = useState('');
  const [receiverPhone, setReceiverPhone] = useState('');
  const [confirmRemarks, setConfirmRemarks] = useState('');

  // Cancel DN Modal
  const [cancelDnTarget, setCancelDnTarget] = useState<DeliveryNoteRecord | null>(null);
  const [cancelDnReason, setCancelDnReason] = useState('');

  // Printable Gate Pass Modal
  const [printDnTarget, setPrintDnTarget] = useState<DeliveryNoteRecord | null>(null);

  // Serial Timeline Lookup
  const [lookupInput, setLookupInput] = useState('');
  const [timeline, setTimeline] = useState<SerialTimelinePayload | null>(null);

  const nonSerializedSpareProducts = useMemo(
    () => products.filter((p) => !p.isSerialized && p.quantityOnHand > p.quantityReserved),
    [products],
  );

  const inStockSerials = useMemo(
    () => serialUnits.filter((u) => u.status === SerialStatus.IN_STOCK),
    [serialUnits],
  );

  const mySaleIdSet = useMemo(() => {
    if (!isSalesperson) return null;
    return new Set(
      sales
        .filter((s) => s.soldByUid === currentUser.uid || s.registeredByUid === currentUser.uid)
        .map((s) => s.id),
    );
  }, [isSalesperson, sales, currentUser.uid]);

  const visibleWarranties = useMemo(() => {
    if (!mySaleIdSet) return warranties;
    return warranties.filter((w) => mySaleIdSet.has(w.saleId));
  }, [warranties, mySaleIdSet]);

  const visibleClaims = useMemo(() => {
    if (!mySaleIdSet) return claims;
    const myWarrantyIds = new Set(visibleWarranties.map((w) => w.id));
    return claims.filter(
      (c) => myWarrantyIds.has(c.warrantyId) || c.reportedByUid === currentUser.uid,
    );
  }, [claims, mySaleIdSet, visibleWarranties, currentUser.uid]);

  const soldSerialsWithWarranty = useMemo(() => {
    const activeWarrantySerialIds = new Set(
      visibleWarranties
        .filter((w) => w.status === 'active' || w.status === 'claimed')
        .map((w) => w.serialId),
    );
    return serialUnits.filter((u) => activeWarrantySerialIds.has(u.id));
  }, [serialUnits, visibleWarranties]);

  const finalizedInvoices = useMemo(
    () =>
      sales.filter(
        (s) => s.docType === 'Invoice' && s.status !== 'draft' && s.status !== 'credited' && s.status !== 'cancelled',
      ),
    [sales],
  );

  const activeDnSerialLockSet = useMemo(() => {
    const locked = new Set<string>();
    for (const dn of deliveryNotes) {
      if (dn.status === 'cancelled') continue;
      for (const item of dn.items) {
        if (item.serialNumber) locked.add(item.serialNumber.toUpperCase());
      }
    }
    return locked;
  }, [deliveryNotes]);

  const filteredWarranties = useMemo(() => {
    const q = search.trim().toLowerCase();
    if (!q) return visibleWarranties;
    return visibleWarranties.filter(
      (w) =>
        w.serialNumber.toLowerCase().includes(q) ||
        w.productName.toLowerCase().includes(q) ||
        w.customerName.toLowerCase().includes(q) ||
        w.invoiceNumber.toLowerCase().includes(q),
    );
  }, [visibleWarranties, search]);

  const filteredClaims = useMemo(() => {
    const q = search.trim().toLowerCase();
    if (!q) return visibleClaims;
    return visibleClaims.filter(
      (c) =>
        c.claimNumber.toLowerCase().includes(q) ||
        c.serialNumber.toLowerCase().includes(q) ||
        c.customerName.toLowerCase().includes(q) ||
        c.issueDescription.toLowerCase().includes(q),
    );
  }, [visibleClaims, search]);

  const filteredServices = useMemo(() => {
    const q = search.trim().toLowerCase();
    if (!q) return services;
    return services.filter(
      (s) =>
        s.serviceNumber.toLowerCase().includes(q) ||
        s.serialNumber.toLowerCase().includes(q) ||
        s.productName.toLowerCase().includes(q) ||
        s.technicianName.toLowerCase().includes(q) ||
        s.workDescription.toLowerCase().includes(q),
    );
  }, [services, search]);

  const filteredDns = useMemo(() => {
    const q = search.trim().toLowerCase();
    if (!q) return deliveryNotes;
    return deliveryNotes.filter(
      (d) =>
        d.dnNumber.toLowerCase().includes(q) ||
        d.invoiceNumber.toLowerCase().includes(q) ||
        d.customerName.toLowerCase().includes(q) ||
        d.receiverName.toLowerCase().includes(q) ||
        d.items.some((i) => i.serialNumber.toLowerCase().includes(q)),
    );
  }, [deliveryNotes, search]);

  const expiry30Ids = useMemo(
    () =>
      new Set(
        alerts.expiringWarranties
          .filter((a) => a.bucket === '30_days')
          .map((a) => a.warrantyId),
      ),
    [alerts.expiringWarranties],
  );
  const expiry60Ids = useMemo(
    () =>
      new Set(
        alerts.expiringWarranties
          .filter((a) => a.bucket === '60_days')
          .map((a) => a.warrantyId),
      ),
    [alerts.expiringWarranties],
  );

  const selectedDnSale = useMemo(
    () => finalizedInvoices.find((s) => s.id === dnSaleId) ?? null,
    [finalizedInvoices, dnSaleId],
  );

  const handleSaveWarrantyPolicy = async () => {
    if (!supabaseMode) return;
    setErrorMsg(null);
    setNoticeMsg(null);
    setBusy(true);
    try {
      await updateWarrantySettingsSupabase({
        warrantyStartMode: policyStartMode,
        warrantyReplacementMode: policyReplaceMode,
      });
      await onRefreshData();
      setNoticeMsg(t(language, 'warrantyPolicySaved'));
    } catch (err) {
      setErrorMsg(formatPhase4Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleOpenClaimModal = (presetSerialId?: string) => {
    setErrorMsg(null);
    setClaimSerialId(presetSerialId || soldSerialsWithWarranty[0]?.id || serialUnits[0]?.id || '');
    setClaimIssue('');
    setClaimCostInput('0');
    setClaimModalOpen(true);
  };

  const handleCreateClaimSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    setNoticeMsg(null);
    if (!claimSerialId || claimIssue.trim().length < 4) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    const unit = serialUnits.find((u) => u.id === claimSerialId);
    setBusy(true);
    try {
      if (supabaseMode && !isOnline) {
        await onSaveOfflineClaimDraft({
          serialId: claimSerialId,
          serialNumber: unit?.serialNumber ?? '',
          issueDescription: claimIssue.trim(),
        });
        setClaimModalOpen(false);
        return;
      }
      await createWarrantyClaimSupabase({
        serialId: claimSerialId,
        issueDescription: claimIssue.trim(),
        claimCostEtb: canViewCosts ? Math.max(0, Number(claimCostInput) || 0) : 0,
      });
      await onRefreshData();
      setClaimModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase4Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleDecideSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!decideTarget) return;
    setErrorMsg(null);
    setBusy(true);
    try {
      await decideWarrantyClaimSupabase({
        claimId: decideTarget.id,
        decision: decideStatus,
        decisionNotes: decideNotes.trim(),
        claimCostEtb:
          canViewCosts && decideCostInput.trim() !== ''
            ? Math.max(0, Number(decideCostInput) || 0)
            : null,
      });
      await onRefreshData();
      setDecideTarget(null);
    } catch (err) {
      setErrorMsg(formatPhase4Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleResolveSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!resolveTarget) return;
    setErrorMsg(null);
    if (resolveType === 'replaced' && !resolveReplacementSerialId) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    setBusy(true);
    try {
      await resolveWarrantyClaimSupabase({
        claimId: resolveTarget.id,
        resolutionType: resolveType,
        resolutionNotes: resolveNotes.trim(),
        replacementSerialId: resolveType === 'replaced' ? resolveReplacementSerialId : null,
        claimCostEtb:
          canViewCosts && resolveCostInput.trim() !== ''
            ? Math.max(0, Number(resolveCostInput) || 0)
            : null,
      });
      await onRefreshData();
      setResolveTarget(null);
    } catch (err) {
      setErrorMsg(formatPhase4Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleOpenServiceModal = (presetSerialId?: string) => {
    setErrorMsg(null);
    setSrvSerialId(presetSerialId || serialUnits[0]?.id || '');
    setSrvType('inspection');
    setSrvDate(new Date().toISOString().slice(0, 10));
    setSrvRunningHours('');
    setSrvTechName(currentUser.displayName);
    setSrvWorkDesc('');
    setSrvSpareParts([]);
    setSrvLaborCost('0');
    setSrvWarrantyCovered(true);
    setSrvChargeAmount('0');
    setSrvCreateDraftInvoice(false);
    setServiceModalOpen(true);
  };

  const handleRecordServiceSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    if (!srvSerialId || srvWorkDesc.trim().length < 3) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    const cleanParts = srvSpareParts
      .map((p) => ({
        productId: p.productId,
        quantity: Math.max(1, Math.trunc(Number(p.quantity) || 0)),
      }))
      .filter((p) => p.productId && p.quantity > 0);

    const unit = serialUnits.find((u) => u.id === srvSerialId);
    setBusy(true);
    try {
      if (supabaseMode && !isOnline) {
        if (cleanParts.length > 0) {
          setErrorMsg(t(language, 'offlineServicePartsBlockedNote'));
          setBusy(false);
          return;
        }
        await onSaveOfflineServiceDraft({
          serialId: srvSerialId,
          serialNumber: unit?.serialNumber ?? '',
          serviceType: srvType,
          serviceDate: srvDate,
          runningHours:
            srvRunningHours.trim() !== ''
              ? Math.max(0, Math.trunc(Number(srvRunningHours) || 0))
              : undefined,
          technicianName: srvTechName.trim(),
          workDescription: srvWorkDesc.trim(),
          isWarrantyCovered: srvWarrantyCovered,
          chargeAmountEtb: srvWarrantyCovered ? 0 : Math.max(0, Number(srvChargeAmount) || 0),
          createInvoiceDraft: !srvWarrantyCovered && srvCreateDraftInvoice,
        });
        setServiceModalOpen(false);
        return;
      }

      await recordServiceSupabase({
        serialId: srvSerialId,
        serviceType: srvType,
        serviceDate: srvDate,
        runningHours:
          srvRunningHours.trim() !== '' ? Math.max(0, Math.trunc(Number(srvRunningHours) || 0)) : null,
        technicianUid: currentUser.uid,
        technicianName: srvTechName.trim(),
        workDescription: srvWorkDesc.trim(),
        spareParts: cleanParts,
        laborCostEtb: canViewCosts ? Math.max(0, Number(srvLaborCost) || 0) : 0,
        isWarrantyCovered: srvWarrantyCovered,
        chargeAmountEtb: srvWarrantyCovered ? 0 : Math.max(0, Number(srvChargeAmount) || 0),
        createInvoiceDraft: !srvWarrantyCovered && srvCreateDraftInvoice,
      });
      await onRefreshData();
      setServiceModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase4Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const initDnSelectionsForSale = (sale: SaleRecord | undefined) => {
    if (!sale) {
      setDnLineSelections({});
      return;
    }
    const next: Record<string, { quantity: string; serialNumbers: string[] }> = {};
    for (const item of sale.items) {
      const lineKey = item.id || item.productId;
      const unlockedSerials = item.serialNumbers.filter(
        (sn) => !activeDnSerialLockSet.has(sn.toUpperCase()),
      );
      next[lineKey] = {
        quantity: unlockedSerials.length > 0 ? String(unlockedSerials.length) : String(item.quantity),
        serialNumbers: unlockedSerials,
      };
    }
    setDnLineSelections(next);
  };

  const handleOpenDnModal = () => {
    setErrorMsg(null);
    const firstSale = finalizedInvoices[0];
    setDnSaleId(firstSale?.id ?? '');
    setDnVehiclePlate('');
    setDnDriverName('');
    setDnAddress(
      firstSale
        ? customers.find((c) => c.id === firstSale.customerId)?.address ?? ''
        : '',
    );
    setDnRemarks('');
    initDnSelectionsForSale(firstSale);
    setDnModalOpen(true);
  };

  const handleCreateDnSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!selectedDnSale) return;
    setErrorMsg(null);

    const payloadItems: Array<{ saleLineId: string; quantity?: number; serialNumbers?: string[] }> = [];
    for (const line of selectedDnSale.items) {
      const lineKey = line.id || line.productId;
      const sel = dnLineSelections[lineKey];
      if (!sel) continue;
      if (line.serialNumbers.length > 0) {
        if (sel.serialNumbers.length > 0) {
          payloadItems.push({
            saleLineId: lineKey,
            serialNumbers: sel.serialNumbers,
          });
        }
      } else {
        const qty = Math.max(0, Math.trunc(Number(sel.quantity) || 0));
        if (qty > 0) {
          payloadItems.push({
            saleLineId: lineKey,
            quantity: qty,
          });
        }
      }
    }

    if (payloadItems.length === 0) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }

    setBusy(true);
    try {
      await createDeliveryNoteSupabase({
        saleId: selectedDnSale.id,
        items: payloadItems,
        vehiclePlate: dnVehiclePlate.trim(),
        driverName: dnDriverName.trim(),
        deliveryAddress: dnAddress.trim(),
        remarks: dnRemarks.trim(),
      });
      await onRefreshData();
      setDnModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase4Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleDispatchDn = async (dnId: string) => {
    setErrorMsg(null);
    setBusy(true);
    try {
      await dispatchDeliveryNoteSupabase({ dnId });
      await onRefreshData();
    } catch (err) {
      setErrorMsg(formatPhase4Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleConfirmDnSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!confirmDnTarget) return;
    setErrorMsg(null);
    if (receiverName.trim().length < 2) {
      setErrorMsg(t(language, 'errReceiverNameRequired'));
      return;
    }
    setBusy(true);
    try {
      await confirmDeliveryNoteSupabase({
        dnId: confirmDnTarget.id,
        receiverName: receiverName.trim(),
        receiverPhone: receiverPhone.trim(),
        remarks: confirmRemarks.trim(),
      });
      await onRefreshData();
      setConfirmDnTarget(null);
    } catch (err) {
      setErrorMsg(formatPhase4Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleCancelDnSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!cancelDnTarget) return;
    setErrorMsg(null);
    if (cancelDnReason.trim().length < 3) {
      setErrorMsg(t(language, 'errReasonRequired'));
      return;
    }
    setBusy(true);
    try {
      await cancelDeliveryNoteSupabase({
        dnId: cancelDnTarget.id,
        reason: cancelDnReason.trim(),
      });
      await onRefreshData();
      setCancelDnTarget(null);
    } catch (err) {
      setErrorMsg(formatPhase4Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const runTimelineLookup = async (rawCode: string) => {
    const clean = parseScannedSerialCode(rawCode);
    if (!clean) return;
    setLookupInput(clean);
    setErrorMsg(null);
    setBusy(true);
    try {
      const result = await lookupSerialTimelineSupabase(clean);
      setTimeline(result);
    } catch (err) {
      setTimeline(null);
      setErrorMsg(formatPhase4Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleScannerDetected = (code: string) => {
    const unit = serialUnits.find((u) => u.serialNumber.toUpperCase() === code.toUpperCase());
    if (scannerTarget === 'lookup') {
      void runTimelineLookup(code);
    } else if (scannerTarget === 'claim') {
      if (unit) setClaimSerialId(unit.id);
      else setErrorMsg(t(language, 'errSerialNotFound'));
    } else if (scannerTarget === 'service') {
      if (unit) setSrvSerialId(unit.id);
      else setErrorMsg(t(language, 'errSerialNotFound'));
    } else if (scannerTarget === 'dn' && selectedDnSale) {
      let matched = false;
      for (const line of selectedDnSale.items) {
        if (line.serialNumbers.some((s) => s.toUpperCase() === code.toUpperCase())) {
          const lineKey = line.id || line.productId;
          const existing = dnLineSelections[lineKey]?.serialNumbers ?? [];
          if (!existing.some((s) => s.toUpperCase() === code.toUpperCase())) {
            setDnLineSelections((prev) => ({
              ...prev,
              [lineKey]: {
                quantity: String(existing.length + 1),
                serialNumbers: [...existing, code.toUpperCase()],
              },
            }));
          }
          matched = true;
          break;
        }
      }
      if (!matched) {
        setErrorMsg(t(language, 'errSerialNotFound'));
      }
    }
  };

  return (
    <div className="space-y-6">
      {/* Header */}
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4 no-print">
        <div>
          <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
            {t(language, 'warrantyServiceTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'warrantyServiceSubtitle')}</p>
        </div>
        <div className="flex flex-wrap items-center gap-2 shrink-0">
          <button
            type="button"
            onClick={() => {
              setActiveTab('lookup');
              setScannerTarget('lookup');
            }}
            className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 whitespace-nowrap shrink-0 cursor-pointer"
          >
            <QrCode className="w-3.5 h-3.5" />
            <span>{t(language, 'scanQrOrBarcode')}</span>
          </button>
          <button
            type="button"
            onClick={() => handleOpenClaimModal()}
            className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 whitespace-nowrap shrink-0 cursor-pointer"
          >
            <ShieldCheck className="w-3.5 h-3.5" />
            <span>{t(language, 'logClaimBtn')}</span>
          </button>
          {canViewServiceTab && (
            <button
              type="button"
              onClick={() => handleOpenServiceModal()}
              className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 whitespace-nowrap shrink-0 cursor-pointer"
            >
              <Wrench className="w-3.5 h-3.5" />
              <span>{t(language, 'recordServiceBtn')}</span>
            </button>
          )}
          {canCreateOrDispatchDn && (
            <button
              type="button"
              disabled={!isOnline || finalizedInvoices.length === 0}
              onClick={handleOpenDnModal}
              className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 whitespace-nowrap shrink-0 cursor-pointer"
            >
              <Truck className="w-3.5 h-3.5" />
              <span>{t(language, 'createDeliveryNoteBtn')}</span>
            </button>
          )}
        </div>
      </div>

      {/* KPI Strip */}
      <div
        className={`grid grid-cols-2 ${
          canViewServiceTab || canViewDeliveriesTab ? 'lg:grid-cols-4' : 'lg:grid-cols-2'
        } gap-4 no-print`}
      >
        <div className="bg-white border border-neutral-200 rounded-xl p-4">
          <p className="text-xs text-neutral-500 font-medium">{t(language, 'tabWarrantiesClaims')}</p>
          <p className="font-mono text-2xl font-bold text-[#0B0C0E] mt-1 tabular-nums">
            {formatInteger(visibleWarranties.filter((w) => w.status === 'active').length)}
          </p>
          <p className="text-[11px] text-neutral-500 mt-1 tabular-nums">
            {t(language, 'expiring30DaysLabel')}:{' '}
            <span className="font-semibold text-red-700">{expiry30Ids.size}</span>
          </p>
        </div>

        <div className="bg-white border border-neutral-200 rounded-xl p-4">
          <p className="text-xs text-neutral-500 font-medium">{t(language, 'expiring60DaysLabel')}</p>
          <p className="font-mono text-2xl font-bold text-amber-700 mt-1 tabular-nums">
            {formatInteger(
              isSalesperson
                ? visibleWarranties.filter((w) => expiry30Ids.has(w.id) || expiry60Ids.has(w.id)).length
                : alerts.expiringWarranties.length,
            )}
          </p>
          <p className="text-[11px] text-neutral-500 mt-1 tabular-nums">
            {visibleClaims.filter((c) => c.status !== 'resolved' && c.status !== 'rejected').length} open claims
          </p>
        </div>

        {canViewServiceTab && (
          <div className="bg-white border border-neutral-200 rounded-xl p-4">
            <p className="text-xs text-neutral-500 font-medium">{t(language, 'serviceDueUnitsLabel')}</p>
            <p className="font-mono text-2xl font-bold text-[#0B0C0E] mt-1 tabular-nums">
              {formatInteger(alerts.serviceDueUnits.length)}
            </p>
            <p className="text-[11px] text-neutral-500 mt-1 tabular-nums">
              {services.length} total service logs
            </p>
          </div>
        )}

        {canViewDeliveriesTab && (
          <div className="bg-white border border-neutral-200 rounded-xl p-4">
            <p className="text-xs text-neutral-500 font-medium">{t(language, 'tabDeliveryNotes')}</p>
            <p className="font-mono text-2xl font-bold text-[#0B0C0E] mt-1 tabular-nums">
              {formatInteger(
                deliveryNotes.filter((d) => d.status === 'prepared' || d.status === 'dispatched').length,
              )}
            </p>
            <p className="text-[11px] text-neutral-500 mt-1 tabular-nums">
              {deliveryNotes.filter((d) => d.status === 'delivered').length} delivered
            </p>
          </div>
        )}
      </div>

      {/* Offline Draft Queues Banner */}
      {(offlineClaimDrafts.length > 0 || offlineServiceDrafts.length > 0) && (
        <div className="bg-white border border-amber-300 rounded-xl p-4 space-y-3 no-print">
          <div className="flex flex-wrap items-center justify-between gap-3">
            <div className="text-xs font-semibold text-[#0B0C0E]">
              {offlineClaimDrafts.length > 0 && (
                <span>
                  {t(language, 'offlineWarrantyClaimsQueueTitle')}: {offlineClaimDrafts.length}
                </span>
              )}
              {offlineClaimDrafts.length > 0 && offlineServiceDrafts.length > 0 && ' · '}
              {offlineServiceDrafts.length > 0 && (
                <span>
                  {t(language, 'offlineServiceQueueTitle')}: {offlineServiceDrafts.length}
                </span>
              )}
            </div>
            {isOnline && (
              <button
                type="button"
                disabled={busy}
                onClick={async () => {
                  setErrorMsg(null);
                  setBusy(true);
                  try {
                    await onSyncOfflinePhase4Drafts();
                  } catch (err) {
                    setErrorMsg(formatPhase4Error(err, language));
                  } finally {
                    setBusy(false);
                  }
                }}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold hover:bg-neutral-800 disabled:opacity-50 whitespace-nowrap cursor-pointer"
              >
                <UploadCloud className="w-3.5 h-3.5" />
                <span>{t(language, 'syncQueueNowBtn')}</span>
              </button>
            )}
          </div>

          <div className="divide-y divide-neutral-100 text-xs">
            {offlineClaimDrafts.map((d) => (
              <div key={d.id} className="py-2 flex items-center justify-between gap-2">
                <div>
                  <span className="font-mono font-bold text-[#0B0C0E]">{d.serialNumber || d.serialId}</span>
                  <span className="text-neutral-600 ml-2">{d.issueDescription}</span>
                </div>
                <button
                  type="button"
                  onClick={() => onDiscardOfflineClaimDraft(d.id)}
                  className="text-red-700 hover:underline inline-flex items-center gap-1 cursor-pointer"
                >
                  <Trash2 className="w-3 h-3" />
                  <span>{t(language, 'deleteOfflineDraftBtn')}</span>
                </button>
              </div>
            ))}
            {offlineServiceDrafts.map((d) => (
              <div key={d.id} className="py-2 flex items-center justify-between gap-2">
                <div>
                  <span className="font-mono font-bold text-[#0B0C0E]">{d.serialNumber || d.serialId}</span>
                  <span className="text-neutral-600 ml-2">
                    {translateEnumLabel(language, d.serviceType)} · {d.workDescription}
                  </span>
                </div>
                <button
                  type="button"
                  onClick={() => onDiscardOfflineServiceDraft(d.id)}
                  className="text-red-700 hover:underline inline-flex items-center gap-1 cursor-pointer"
                >
                  <Trash2 className="w-3 h-3" />
                  <span>{t(language, 'deleteOfflineDraftBtn')}</span>
                </button>
              </div>
            ))}
          </div>
        </div>
      )}

      {noticeMsg && (
        <div
          ref={feedbackRef}
          role="status"
          className="p-3 rounded-lg bg-emerald-50 border border-emerald-200 text-xs font-medium text-emerald-800 no-print"
        >
          {noticeMsg}
        </div>
      )}
      {errorMsg &&
        !claimModalOpen &&
        !decideTarget &&
        !resolveTarget &&
        !serviceModalOpen &&
        !dnModalOpen &&
        !confirmDnTarget &&
        !cancelDnTarget && (
          <div
            ref={feedbackRef}
            role="alert"
            className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs font-medium text-red-800 no-print"
          >
            {errorMsg}
          </div>
        )}

      {/* Tabs + Search Bar */}
      <div className="flex flex-col lg:flex-row lg:items-center justify-between gap-3 no-print">
        <div className="inline-flex flex-wrap items-center gap-1 p-1 bg-white border border-neutral-200 rounded-lg">
          {(
            [
              ['warranties', 'tabWarrantiesClaims'],
              ...(canViewServiceTab ? ([['service', 'tabServiceHistory']] as const) : []),
              ...(canViewDeliveriesTab ? ([['deliveries', 'tabDeliveryNotes']] as const) : []),
              ['lookup', 'tabSerialLookup'],
            ] as const
          ).map(([id, key]) => (
            <button
              key={id}
              type="button"
              onClick={() => {
                setActiveTab(id);
                scrollToTop();
              }}
              className={`px-3.5 py-2 rounded-md text-xs font-semibold whitespace-nowrap shrink-0 cursor-pointer ${
                resolvedTab === id
                  ? 'bg-[#0B0C0E] text-[#FACC15]'
                  : 'text-neutral-600 hover:text-[#0B0C0E]'
              }`}
            >
              {t(language, key)}
            </button>
          ))}
        </div>

        {resolvedTab !== 'lookup' && (
          <div className="relative w-full lg:w-72">
            <Search className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
            <input
              type="search"
              value={search}
              onChange={(e) => setSearch(e.target.value)}
              placeholder={t(language, 'serialSearchPlaceholder')}
              className="w-full pl-9 pr-3 py-2 text-xs bg-white border border-neutral-200 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            />
          </div>
        )}
      </div>

      {/* TAB 1: WARRANTIES & CLAIMS */}
      {resolvedTab === 'warranties' && (
        <div className="space-y-6 no-print">
          {isAdminOrGm && (
            <div className="bg-white border border-neutral-200 rounded-xl p-4 flex flex-wrap items-end justify-between gap-4">
              <div>
                <h2 className="text-sm font-bold text-[#0B0C0E]">{t(language, 'warrantyPolicyTitle')}</h2>
                <p className="text-xs text-neutral-500 mt-0.5">
                  {t(language, 'warrantyStartModeLabel')} & {t(language, 'warrantyReplacementModeLabel')}
                </p>
              </div>
              <div className="flex flex-wrap items-end gap-3">
                <div>
                  <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
                    {t(language, 'warrantyStartModeLabel')}
                  </label>
                  <select
                    value={policyStartMode}
                    onChange={(e) => setPolicyStartMode(e.target.value as WarrantyStartMode)}
                    className="px-3 py-1.5 text-xs border border-neutral-300 rounded-lg bg-white"
                  >
                    <option value="sale">{t(language, 'warrantyModeSale')}</option>
                    <option value="delivery">{t(language, 'warrantyModeDelivery')}</option>
                  </select>
                </div>
                <div>
                  <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
                    {t(language, 'warrantyReplacementModeLabel')}
                  </label>
                  <select
                    value={policyReplaceMode}
                    onChange={(e) => setPolicyReplaceMode(e.target.value as WarrantyReplacementMode)}
                    className="px-3 py-1.5 text-xs border border-neutral-300 rounded-lg bg-white"
                  >
                    <option value="carry_over">{t(language, 'warrantyReplaceCarryOver')}</option>
                    <option value="restart">{t(language, 'warrantyReplaceRestart')}</option>
                  </select>
                </div>
                <button
                  type="button"
                  disabled={busy || !isOnline}
                  onClick={handleSaveWarrantyPolicy}
                  className="px-4 py-1.5 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold hover:bg-neutral-800 disabled:opacity-50 whitespace-nowrap cursor-pointer"
                >
                  {t(language, 'saveWarrantyPolicyBtn')}
                </button>
              </div>
            </div>
          )}

          {/* Warranties Table */}
          <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
            <div className="px-4 py-3 border-b border-neutral-200 bg-[#F9FAFB] flex items-center justify-between">
              <h3 className="text-xs font-bold text-[#0B0C0E]">{t(language, 'tabWarrantiesClaims')}</h3>
              <span className="font-mono text-xs text-neutral-500 tabular-nums">
                {filteredWarranties.length}
              </span>
            </div>
            {filteredWarranties.length === 0 ? (
              <p className="p-6 text-xs text-neutral-500">{t(language, 'noPhase4RecordsYet')}</p>
            ) : (
              <div className="overflow-x-auto">
                <table className="w-full text-left border-collapse">
                  <thead>
                    <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                      <th className="py-2.5 px-4">{t(language, 'colSerialNumber')}</th>
                      <th className="py-2.5 px-4">{t(language, 'colProduct')}</th>
                      <th className="py-2.5 px-4">{t(language, 'colCustomer')}</th>
                      <th className="py-2.5 px-4">{t(language, 'colDocNumber')}</th>
                      <th className="py-2.5 px-4">Start / Expiry</th>
                      <th className="py-2.5 px-4">{t(language, 'colStatus')}</th>
                      <th className="py-2.5 px-4 text-right">{t(language, 'colActions')}</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-neutral-100 text-xs">
                    {filteredWarranties.map((w) => {
                      const is30 = expiry30Ids.has(w.id);
                      const is60 = !is30 && expiry60Ids.has(w.id);
                      return (
                        <tr key={w.id} className="hover:bg-neutral-50">
                          <td className="py-2.5 px-4 font-mono font-bold text-[#0B0C0E] whitespace-nowrap">
                            {w.serialNumber || w.serialId.slice(0, 8)}
                          </td>
                          <td className="py-2.5 px-4">
                            <div className="font-medium text-[#0B0C0E]">{w.productName}</div>
                            <div className="text-[11px] text-neutral-500 font-mono">
                              {w.modelNumber} · {w.warrantyMonths}m
                            </div>
                          </td>
                          <td className="py-2.5 px-4 text-neutral-700">{w.customerName}</td>
                          <td className="py-2.5 px-4 font-mono text-neutral-600 whitespace-nowrap">
                            {w.invoiceNumber || '—'}
                          </td>
                          <td className="py-2.5 px-4 font-mono text-neutral-700 tabular-nums whitespace-nowrap">
                            <div>{w.startDate ?? '—'} → {w.expiryDate ?? '—'}</div>
                            {is30 && (
                              <span className="text-[10px] font-semibold text-red-700">
                                {t(language, 'expiring30DaysLabel')}
                              </span>
                            )}
                            {is60 && (
                              <span className="text-[10px] font-semibold text-amber-700">
                                {t(language, 'expiring60DaysLabel')}
                              </span>
                            )}
                          </td>
                          <td className="py-2.5 px-4 font-semibold whitespace-nowrap">
                            <span
                              className={
                                w.status === 'active'
                                  ? 'text-emerald-700'
                                  : w.status === 'void' || w.status === 'expired'
                                    ? 'text-red-700'
                                    : 'text-amber-700'
                              }
                            >
                              {translateEnumLabel(language, w.status)}
                            </span>
                          </td>
                          <td className="py-2.5 px-4 text-right whitespace-nowrap">
                            {(w.status === 'active' || w.status === 'claimed') && (
                              <button
                                type="button"
                                onClick={() => handleOpenClaimModal(w.serialId)}
                                className="px-2.5 py-1 rounded border border-neutral-300 text-[11px] font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                              >
                                {t(language, 'logClaimBtn')}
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

          {/* Claims Table */}
          <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
            <div className="px-4 py-3 border-b border-neutral-200 bg-[#F9FAFB] flex items-center justify-between">
              <h3 className="text-xs font-bold text-[#0B0C0E]">{t(language, 'logClaimTitle')}s</h3>
              <span className="font-mono text-xs text-neutral-500 tabular-nums">
                {filteredClaims.length}
              </span>
            </div>
            {filteredClaims.length === 0 ? (
              <p className="p-6 text-xs text-neutral-500">{t(language, 'noPhase4RecordsYet')}</p>
            ) : (
              <div className="overflow-x-auto">
                <table className="w-full text-left border-collapse">
                  <thead>
                    <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                      <th className="py-2.5 px-4">Claim #</th>
                      <th className="py-2.5 px-4">{t(language, 'colSerialNumber')}</th>
                      <th className="py-2.5 px-4">{t(language, 'colCustomer')}</th>
                      <th className="py-2.5 px-4">{t(language, 'claimIssueLabel')}</th>
                      <th className="py-2.5 px-4">{t(language, 'colStatus')}</th>
                      {canViewCosts && (
                        <th className="py-2.5 px-4 text-right">{t(language, 'claimCostEtbLabel')}</th>
                      )}
                      <th className="py-2.5 px-4 text-right">{t(language, 'colActions')}</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-neutral-100 text-xs">
                    {filteredClaims.map((c) => (
                      <tr key={c.id} className="hover:bg-neutral-50">
                        <td className="py-2.5 px-4 font-mono font-bold text-[#0B0C0E] whitespace-nowrap">
                          {c.claimNumber}
                        </td>
                        <td className="py-2.5 px-4 font-mono text-neutral-700 whitespace-nowrap">
                          {c.serialNumber || c.serialId.slice(0, 8)}
                        </td>
                        <td className="py-2.5 px-4 text-neutral-700">{c.customerName}</td>
                        <td className="py-2.5 px-4 max-w-xs">
                          <div className="text-[#0B0C0E]">{c.issueDescription}</div>
                          {c.resolutionType && (
                            <div className="text-[11px] text-neutral-500 mt-0.5">
                              {translateEnumLabel(language, c.resolutionType)}
                              {c.replacementSerialNumber ? ` → ${c.replacementSerialNumber}` : ''}
                            </div>
                          )}
                        </td>
                        <td className="py-2.5 px-4 font-semibold whitespace-nowrap">
                          {translateEnumLabel(language, c.status)}
                        </td>
                        {canViewCosts && (
                          <td className="py-2.5 px-4 text-right font-mono tabular-nums whitespace-nowrap">
                            {formatEtb(c.claimCostEtb ?? 0)}
                          </td>
                        )}
                        <td className="py-2.5 px-4 text-right whitespace-nowrap space-x-1.5">
                          {canDecideOrResolveClaim &&
                            (c.status === 'open' || c.status === 'under_review') && (
                              <button
                                type="button"
                                disabled={!isOnline}
                                onClick={() => {
                                  setErrorMsg(null);
                                  setDecideTarget(c);
                                  setDecideStatus('approved');
                                  setDecideNotes(c.decisionNotes || '');
                                  setDecideCostInput(
                                    c.claimCostEtb != null ? String(c.claimCostEtb) : '',
                                  );
                                }}
                                className="px-2.5 py-1 rounded border border-neutral-300 text-[11px] font-semibold text-[#0B0C0E] hover:bg-neutral-100 disabled:opacity-50 cursor-pointer"
                              >
                                {t(language, 'decideClaimBtn')}
                              </button>
                            )}
                          {canDecideOrResolveClaim && c.status === 'approved' && (
                            <button
                              type="button"
                              disabled={!isOnline}
                              onClick={() => {
                                setErrorMsg(null);
                                setResolveTarget(c);
                                setResolveType('repaired');
                                setResolveNotes('');
                                setResolveReplacementSerialId(inStockSerials[0]?.id ?? '');
                                setResolveCostInput(
                                  c.claimCostEtb != null ? String(c.claimCostEtb) : '',
                                );
                              }}
                              className="px-2.5 py-1 rounded bg-[#FACC15] text-[#0B0C0E] text-[11px] font-bold hover:bg-[#EAB308] disabled:opacity-50 cursor-pointer"
                            >
                              {t(language, 'resolveClaimBtn')}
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
        </div>
      )}

      {/* TAB 2: SERVICE & SPARE PARTS */}
      {resolvedTab === 'service' && canViewServiceTab && (
        <div className="space-y-6 no-print">
          {alerts.serviceDueUnits.length > 0 && (
            <div className="bg-white border border-amber-300 rounded-xl p-4 space-y-2">
              <div className="flex items-center gap-2 text-xs font-bold text-[#0B0C0E]">
                <AlertTriangle className="w-4 h-4 text-amber-600" />
                <span>{t(language, 'serviceDueUnitsLabel')}</span>
              </div>
              <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-2 text-xs">
                {alerts.serviceDueUnits.slice(0, 6).map((sd) => (
                  <div
                    key={sd.serialId}
                    className="p-2.5 rounded-lg border border-neutral-200 flex items-center justify-between gap-2"
                  >
                    <div className="min-w-0">
                      <div className="font-mono font-bold text-[#0B0C0E] truncate">{sd.serialNo}</div>
                      <div className="text-[11px] text-neutral-500 truncate">
                        {sd.productName} · Due {sd.nextServiceDate}
                      </div>
                    </div>
                    <button
                      type="button"
                      onClick={() => handleOpenServiceModal(sd.serialId)}
                      className="px-2 py-1 rounded bg-[#FACC15] text-[#0B0C0E] text-[11px] font-bold whitespace-nowrap cursor-pointer"
                    >
                      {t(language, 'recordServiceBtn')}
                    </button>
                  </div>
                ))}
              </div>
            </div>
          )}

          <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
            {filteredServices.length === 0 ? (
              <p className="p-6 text-xs text-neutral-500">{t(language, 'noPhase4RecordsYet')}</p>
            ) : (
              <div className="overflow-x-auto">
                <table className="w-full text-left border-collapse">
                  <thead>
                    <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                      <th className="py-2.5 px-4">Service #</th>
                      <th className="py-2.5 px-4">{t(language, 'colSerialNumber')}</th>
                      <th className="py-2.5 px-4">{t(language, 'serviceTypeLabel')}</th>
                      <th className="py-2.5 px-4">{t(language, 'technicianNameLabel')}</th>
                      <th className="py-2.5 px-4">{t(language, 'sparePartsUsedLabel')}</th>
                      {canViewCosts && (
                        <th className="py-2.5 px-4 text-right">Parts + Labor</th>
                      )}
                      <th className="py-2.5 px-4 text-right">{t(language, 'chargeAmountEtbLabel')}</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-neutral-100 text-xs">
                    {filteredServices.map((sr) => (
                      <tr key={sr.id} className="hover:bg-neutral-50">
                        <td className="py-2.5 px-4 font-mono font-bold text-[#0B0C0E] whitespace-nowrap">
                          <div>{sr.serviceNumber}</div>
                          <div className="text-[11px] font-normal text-neutral-500">{sr.serviceDate}</div>
                        </td>
                        <td className="py-2.5 px-4">
                          <div className="font-mono font-bold text-[#0B0C0E]">
                            {sr.serialNumber || sr.serialId.slice(0, 8)}
                          </div>
                          <div className="text-[11px] text-neutral-500">
                            {sr.runningHours != null ? `${sr.runningHours} hrs` : sr.productName}
                          </div>
                        </td>
                        <td className="py-2.5 px-4">
                          <div className="font-semibold text-[#0B0C0E]">
                            {translateEnumLabel(language, sr.serviceType)}
                          </div>
                          <div className="text-[11px] text-neutral-600 max-w-xs truncate">
                            {sr.workDescription}
                          </div>
                        </td>
                        <td className="py-2.5 px-4 text-neutral-700">{sr.technicianName || '—'}</td>
                        <td className="py-2.5 px-4 text-neutral-600">
                          {sr.sparePartsUsed.length === 0
                            ? '—'
                            : sr.sparePartsUsed
                                .map((p) => `${p.productName || p.modelNumber} ×${p.quantity}`)
                                .join(', ')}
                        </td>
                        {canViewCosts && (
                          <td className="py-2.5 px-4 text-right font-mono tabular-nums whitespace-nowrap">
                            {formatEtb((sr.partsCostEtb ?? 0) + (sr.laborCostEtb ?? 0))}
                          </td>
                        )}
                        <td className="py-2.5 px-4 text-right font-mono tabular-nums whitespace-nowrap">
                          {sr.isWarrantyCovered ? (
                            <span className="text-emerald-700 font-semibold">Warranty</span>
                          ) : (
                            formatEtb(sr.chargeAmountEtb)
                          )}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </div>
        </div>
      )}

      {/* TAB 3: DELIVERY NOTES / GATE PASSES */}
      {resolvedTab === 'deliveries' && canViewDeliveriesTab && (
        <div className="space-y-4 no-print">
          {!isOnline && (
            <div className="p-3 rounded-lg bg-amber-50 border border-amber-200 text-xs text-amber-900">
              {t(language, 'onlineRequiredForDeliveryNote')}
            </div>
          )}

          <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
            {filteredDns.length === 0 ? (
              <p className="p-6 text-xs text-neutral-500">{t(language, 'noPhase4RecordsYet')}</p>
            ) : (
              <div className="overflow-x-auto">
                <table className="w-full text-left border-collapse">
                  <thead>
                    <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                      <th className="py-2.5 px-4">DN #</th>
                      <th className="py-2.5 px-4">{t(language, 'colDocNumber')}</th>
                      <th className="py-2.5 px-4">{t(language, 'colCustomer')}</th>
                      <th className="py-2.5 px-4">Driver / Plate</th>
                      <th className="py-2.5 px-4">{t(language, 'colEquipmentItems')}</th>
                      <th className="py-2.5 px-4">{t(language, 'colStatus')}</th>
                      <th className="py-2.5 px-4 text-right">{t(language, 'colActions')}</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-neutral-100 text-xs">
                    {filteredDns.map((dn) => (
                      <tr key={dn.id} className="hover:bg-neutral-50">
                        <td className="py-2.5 px-4 font-mono font-bold text-[#0B0C0E] whitespace-nowrap">
                          {dn.dnNumber}
                        </td>
                        <td className="py-2.5 px-4 font-mono text-neutral-700 whitespace-nowrap">
                          {dn.invoiceNumber || '—'}
                        </td>
                        <td className="py-2.5 px-4">
                          <div className="font-semibold text-[#0B0C0E]">{dn.customerName}</div>
                          {dn.receiverName && (
                            <div className="text-[11px] text-emerald-700">
                              Receiver: {dn.receiverName}
                              {dn.receiverPhoneLast4 ? ` (••${dn.receiverPhoneLast4})` : ''}
                            </div>
                          )}
                        </td>
                        <td className="py-2.5 px-4 text-neutral-600">
                          <div>{dn.driverName || '—'}</div>
                          <div className="font-mono text-[11px]">{dn.vehiclePlate || '—'}</div>
                        </td>
                        <td className="py-2.5 px-4 text-neutral-700">
                          {dn.items.map((it) => (
                            <div key={it.id} className="text-[11px]">
                              {it.productName || it.modelNumber} ×{it.quantity}
                              {it.serialNumber ? ` (${it.serialNumber})` : ''}
                            </div>
                          ))}
                        </td>
                        <td className="py-2.5 px-4 font-semibold whitespace-nowrap">
                          <span
                            className={
                              dn.status === 'delivered'
                                ? 'text-emerald-700'
                                : dn.status === 'cancelled'
                                  ? 'text-red-700'
                                  : 'text-amber-700'
                            }
                          >
                            {translateEnumLabel(language, dn.status)}
                          </span>
                        </td>
                        <td className="py-2.5 px-4 text-right whitespace-nowrap space-x-1.5">
                          <button
                            type="button"
                            onClick={() => setPrintDnTarget(dn)}
                            className="inline-flex items-center gap-1 px-2.5 py-1 rounded border border-neutral-300 text-[11px] font-semibold text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer"
                          >
                            <Printer className="w-3 h-3" />
                            <span>{t(language, 'printGatePassBtn')}</span>
                          </button>
                          {canCreateOrDispatchDn && dn.status === 'prepared' && (
                            <button
                              type="button"
                              disabled={!isOnline || busy}
                              onClick={() => handleDispatchDn(dn.id)}
                              className="px-2.5 py-1 rounded bg-[#0B0C0E] text-[#FACC15] text-[11px] font-bold hover:bg-neutral-800 disabled:opacity-50 cursor-pointer"
                            >
                              {t(language, 'dispatchDnBtn')}
                            </button>
                          )}
                          {canConfirmDn &&
                            (dn.status === 'prepared' || dn.status === 'dispatched') && (
                              <button
                                type="button"
                                disabled={!isOnline || busy}
                                onClick={() => {
                                  setErrorMsg(null);
                                  setConfirmDnTarget(dn);
                                  setReceiverName('');
                                  setReceiverPhone('');
                                  setConfirmRemarks('');
                                }}
                                className="px-2.5 py-1 rounded bg-[#FACC15] text-[#0B0C0E] text-[11px] font-bold hover:bg-[#EAB308] disabled:opacity-50 cursor-pointer"
                              >
                                {t(language, 'confirmDeliveryBtn')}
                              </button>
                            )}
                          {dn.status !== 'cancelled' &&
                            (isSuperAdmin ||
                              (canCreateOrDispatchDn && dn.status !== 'delivered')) && (
                              <button
                                type="button"
                                disabled={!isOnline || busy}
                                onClick={() => {
                                  setErrorMsg(null);
                                  setCancelDnTarget(dn);
                                  setCancelDnReason('');
                                }}
                                className="px-2.5 py-1 rounded border border-red-300 text-red-700 text-[11px] font-semibold hover:bg-red-50 disabled:opacity-50 cursor-pointer"
                              >
                                {t(language, 'cancelDnBtn')}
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
        </div>
      )}

      {/* TAB 4: QR SCAN & SERIAL TIMELINE LOOKUP */}
      {resolvedTab === 'lookup' && (
        <div className="space-y-4 no-print">
          <form
            onSubmit={(e) => {
              e.preventDefault();
              void runTimelineLookup(lookupInput);
            }}
            className="bg-white border border-neutral-200 rounded-xl p-4 flex flex-wrap items-center gap-3"
          >
            <input
              type="text"
              value={lookupInput}
              onChange={(e) => setLookupInput(e.target.value)}
              placeholder={t(language, 'lookupSerialPlaceholder')}
              className="flex-1 min-w-[220px] px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            />
            <button
              type="button"
              onClick={() => setScannerTarget('lookup')}
              className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 whitespace-nowrap cursor-pointer"
            >
              <QrCode className="w-4 h-4" />
              <span>{t(language, 'scanSerialBtn')}</span>
            </button>
            <button
              type="submit"
              disabled={!isOnline || busy || !lookupInput.trim()}
              className="inline-flex items-center gap-1.5 px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 whitespace-nowrap cursor-pointer"
            >
              <Search className="w-3.5 h-3.5" />
              <span>{t(language, 'lookupSerialBtn')}</span>
            </button>
          </form>

          {timeline && (
            <div className="bg-white border border-neutral-200 rounded-xl p-6 space-y-6">
              <div className="flex flex-wrap items-start justify-between gap-4 border-b border-neutral-200 pb-4">
                <div>
                  <h2 className="font-mono text-xl font-bold text-[#0B0C0E]">
                    {timeline.serial.serialNo}
                  </h2>
                  <p className="text-sm font-semibold text-neutral-700 mt-0.5">
                    {timeline.product.name} ({timeline.product.modelNumber}) · {timeline.product.powerKva} kVA
                  </p>
                  <p className="text-xs text-neutral-500 mt-1">
                    {timeline.serial.warehouseName} · {translateEnumLabel(language, timeline.serial.status)}
                    {timeline.serial.customerName ? ` · ${timeline.serial.customerName}` : ''}
                    {timeline.serial.saleNumber ? ` (${timeline.serial.saleNumber})` : ''}
                  </p>
                </div>
                <button
                  type="button"
                  onClick={() =>
                    setQrPrintItems([
                      {
                        serialNumber: timeline.serial.serialNo,
                        productName: timeline.product.name,
                        modelNumber: timeline.product.modelNumber,
                        powerKva: timeline.product.powerKva,
                      },
                    ])
                  }
                  className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
                >
                  <QrCode className="w-3.5 h-3.5" />
                  <span>{t(language, 'printQrLabelsBtn')}</span>
                </button>
              </div>

              {/* Warranty & Maintenance Summary */}
              <div className="grid grid-cols-1 md:grid-cols-2 gap-4 text-xs">
                <div className="p-4 rounded-lg border border-neutral-200 space-y-1">
                  <div className="font-bold text-[#0B0C0E]">{t(language, 'tabWarrantiesClaims')}</div>
                  {timeline.warranty ? (
                    <>
                      <div>
                        Status: <span className="font-semibold">{translateEnumLabel(language, timeline.warranty.status)}</span>{' '}
                        ({timeline.warranty.warrantyMonths}m, {timeline.warranty.startMode})
                      </div>
                      <div className="font-mono">
                        {timeline.warranty.startDate ?? '—'} → {timeline.warranty.expiryDate ?? '—'}
                      </div>
                    </>
                  ) : (
                    <div className="text-neutral-500">No warranty issued yet</div>
                  )}
                </div>

                <div className="p-4 rounded-lg border border-neutral-200 space-y-1">
                  <div className="font-bold text-[#0B0C0E]">{t(language, 'tabServiceHistory')}</div>
                  <div>
                    Last Service: <span className="font-mono">{timeline.serial.lastServiceDate ?? '—'}</span>
                  </div>
                  <div>
                    Next Service Due: <span className="font-mono">{timeline.serial.nextServiceDate ?? '—'}</span> ·{' '}
                    {timeline.serial.runningHours} hrs
                  </div>
                </div>
              </div>

              {/* Deliveries, Services, Claims, Movements */}
              <div className="grid grid-cols-1 lg:grid-cols-2 gap-4 text-xs">
                <div className="p-4 rounded-lg border border-neutral-200 space-y-2">
                  <div className="font-bold text-[#0B0C0E]">{t(language, 'tabDeliveryNotes')}</div>
                  {timeline.deliveries.length === 0 ? (
                    <div className="text-neutral-500">{t(language, 'noPhase4RecordsYet')}</div>
                  ) : (
                    timeline.deliveries.map((d) => (
                      <div key={d.id} className="py-1.5 border-b border-neutral-100 last:border-0">
                        <span className="font-mono font-bold">{d.dnNumber}</span> ·{' '}
                        {translateEnumLabel(language, d.status)}
                        {d.receiverName ? ` · Receiver: ${d.receiverName}` : ''}
                      </div>
                    ))
                  )}
                </div>

                <div className="p-4 rounded-lg border border-neutral-200 space-y-2">
                  <div className="font-bold text-[#0B0C0E]">{t(language, 'tabServiceHistory')} & Claims</div>
                  {timeline.services.map((sr) => (
                    <div key={sr.id} className="py-1.5 border-b border-neutral-100 last:border-0">
                      <span className="font-mono font-bold">{sr.serviceNumber}</span> · {sr.serviceDate} ·{' '}
                      {sr.workDescription}
                    </div>
                  ))}
                  {timeline.claims.map((cl) => (
                    <div key={cl.id} className="py-1.5 border-b border-neutral-100 last:border-0">
                      <span className="font-mono font-bold">{cl.claimNumber}</span> ·{' '}
                      {translateEnumLabel(language, cl.status)} · {cl.issueDescription}
                    </div>
                  ))}
                  {timeline.services.length === 0 && timeline.claims.length === 0 && (
                    <div className="text-neutral-500">{t(language, 'noPhase4RecordsYet')}</div>
                  )}
                </div>
              </div>
            </div>
          )}
        </div>
      )}

      {/* MODALS */}

      {/* Log Warranty Claim Modal */}
      {claimModalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-lg overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">{t(language, 'logClaimTitle')}</h2>
              <button
                type="button"
                onClick={() => setClaimModalOpen(false)}
                className="p-1.5 text-neutral-300 hover:text-white cursor-pointer"
                aria-label={t(language, 'close')}
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleCreateClaimSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <div className="flex items-center justify-between mb-1">
                  <label className="text-xs font-semibold text-[#0B0C0E]">
                    {t(language, 'colSerialNumber')} *
                  </label>
                  <button
                    type="button"
                    onClick={() => setScannerTarget('claim')}
                    className="inline-flex items-center gap-1 text-[11px] font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                  >
                    <QrCode className="w-3.5 h-3.5" />
                    <span>{t(language, 'scanSerialBtn')}</span>
                  </button>
                </div>
                <select
                  value={claimSerialId}
                  onChange={(e) => setClaimSerialId(e.target.value)}
                  className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg bg-white"
                >
                  {(soldSerialsWithWarranty.length > 0 ? soldSerialsWithWarranty : serialUnits).map((u) => (
                    <option key={u.id} value={u.id}>
                      {u.serialNumber} · {u.productName}
                    </option>
                  ))}
                </select>
              </div>
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'claimIssueLabel')} *
                </label>
                <textarea
                  rows={3}
                  required
                  value={claimIssue}
                  onChange={(e) => setClaimIssue(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>
              {canViewCosts && (
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'claimCostEtbLabel')}
                  </label>
                  <input
                    type="number"
                    min="0"
                    step="0.01"
                    value={claimCostInput}
                    onChange={(e) => setClaimCostInput(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
              )}
              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={() => setClaimModalOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {isOnline ? t(language, 'logClaimBtn') : t(language, 'saveOfflineClaimBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Decide Warranty Claim Modal */}
      {decideTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'decideClaimBtn')} · {decideTarget.claimNumber}
              </h2>
              <button
                type="button"
                onClick={() => setDecideTarget(null)}
                className="p-1.5 text-neutral-300 hover:text-white cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleDecideSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'claimDecisionLabel')}
                </label>
                <select
                  value={decideStatus}
                  onChange={(e) =>
                    setDecideStatus(e.target.value as 'under_review' | 'approved' | 'rejected')
                  }
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                >
                  <option value="under_review">{translateEnumLabel(language, 'under_review')}</option>
                  <option value="approved">{translateEnumLabel(language, 'approved')}</option>
                  <option value="rejected">{translateEnumLabel(language, 'rejected')}</option>
                </select>
              </div>
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldReason')}
                </label>
                <textarea
                  rows={2}
                  value={decideNotes}
                  onChange={(e) => setDecideNotes(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>
              {canViewCosts && (
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'claimCostEtbLabel')}
                  </label>
                  <input
                    type="number"
                    min="0"
                    step="0.01"
                    value={decideCostInput}
                    onChange={(e) => setDecideCostInput(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
              )}
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setDecideTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'confirm')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Resolve Warranty Claim Modal */}
      {resolveTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'resolveClaimBtn')} · {resolveTarget.claimNumber}
              </h2>
              <button
                type="button"
                onClick={() => setResolveTarget(null)}
                className="p-1.5 text-neutral-300 hover:text-white cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleResolveSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'claimResolutionLabel')}
                </label>
                <select
                  value={resolveType}
                  onChange={(e) =>
                    setResolveType(e.target.value as 'repaired' | 'replaced' | 'other')
                  }
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                >
                  <option value="repaired">{translateEnumLabel(language, 'repaired')}</option>
                  <option value="replaced">{translateEnumLabel(language, 'replaced')}</option>
                  <option value="other">{translateEnumLabel(language, 'other')}</option>
                </select>
              </div>
              {resolveType === 'replaced' && (
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'replacementSerialLabel')} *
                  </label>
                  <select
                    value={resolveReplacementSerialId}
                    onChange={(e) => setResolveReplacementSerialId(e.target.value)}
                    className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg bg-white"
                  >
                    {inStockSerials.map((u) => (
                      <option key={u.id} value={u.id}>
                        {u.serialNumber} · {u.productName}
                      </option>
                    ))}
                  </select>
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldReason')}
                </label>
                <textarea
                  rows={2}
                  value={resolveNotes}
                  onChange={(e) => setResolveNotes(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>
              {canViewCosts && (
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'claimCostEtbLabel')}
                  </label>
                  <input
                    type="number"
                    min="0"
                    step="0.01"
                    value={resolveCostInput}
                    onChange={(e) => setResolveCostInput(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
              )}
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setResolveTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'resolveClaimBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Record Service Modal */}
      {serviceModalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-2xl max-h-[90vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between shrink-0">
              <h2 className="font-display text-base font-bold">{t(language, 'recordServiceBtn')}</h2>
              <button
                type="button"
                onClick={() => setServiceModalOpen(false)}
                className="p-1.5 text-neutral-300 hover:text-white cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleRecordServiceSubmit} className="p-6 overflow-y-auto space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                <div>
                  <div className="flex items-center justify-between mb-1">
                    <label className="text-xs font-semibold text-[#0B0C0E]">
                      {t(language, 'colSerialNumber')} *
                    </label>
                    <button
                      type="button"
                      onClick={() => setScannerTarget('service')}
                      className="inline-flex items-center gap-1 text-[11px] font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                    >
                      <QrCode className="w-3.5 h-3.5" />
                      <span>{t(language, 'scanSerialBtn')}</span>
                    </button>
                  </div>
                  <select
                    value={srvSerialId}
                    onChange={(e) => setSrvSerialId(e.target.value)}
                    className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg bg-white"
                  >
                    {serialUnits.map((u) => (
                      <option key={u.id} value={u.id}>
                        {u.serialNumber} · {u.productName}
                      </option>
                    ))}
                  </select>
                </div>

                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'serviceTypeLabel')}
                  </label>
                  <select
                    value={srvType}
                    onChange={(e) => setSrvType(e.target.value as ServiceType)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                  >
                    {!supabaseMode && (
                      <>
                        <option value="installation">{translateEnumLabel(language, 'installation')}</option>
                        <option value="scheduled_maintenance">{translateEnumLabel(language, 'scheduled_maintenance')}</option>
                      </>
                    )}
                    <option value="inspection">{translateEnumLabel(language, 'inspection')}</option>
                    <option value="repair">{translateEnumLabel(language, 'repair')}</option>
                  </select>
                </div>

                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'serviceDateLabel')}
                  </label>
                  <input
                    type="date"
                    required
                    value={srvDate}
                    onChange={(e) => setSrvDate(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>

                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'runningHoursLabel')}
                  </label>
                  <input
                    type="number"
                    min="0"
                    step="1"
                    value={srvRunningHours}
                    onChange={(e) => setSrvRunningHours(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>

                <div className="sm:col-span-2">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'technicianNameLabel')}
                  </label>
                  <input
                    type="text"
                    value={srvTechName}
                    onChange={(e) => setSrvTechName(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>

                <div className="sm:col-span-2">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'workDescriptionLabel')} *
                  </label>
                  <textarea
                    rows={2}
                    required
                    value={srvWorkDesc}
                    onChange={(e) => setSrvWorkDesc(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>
              </div>

              {/* Spare Parts Picker (Non-Serialized Only) */}
              <div className="space-y-2 pt-2 border-t border-neutral-200">
                <div className="flex items-center justify-between">
                  <span className="text-xs font-bold text-[#0B0C0E]">
                    {t(language, 'sparePartsUsedLabel')}
                  </span>
                  {nonSerializedSpareProducts.length > 0 && (
                    <button
                      type="button"
                      onClick={() =>
                        setSrvSpareParts((prev) => [
                          ...prev,
                          { productId: nonSerializedSpareProducts[0].id, quantity: '1' },
                        ])
                      }
                      className="text-xs font-semibold text-[#0B0C0E] hover:underline cursor-pointer inline-flex items-center gap-1"
                    >
                      <PackagePlus className="w-3.5 h-3.5" />
                      <span>{t(language, 'addSparePartBtn')}</span>
                    </button>
                  )}
                </div>
                {!isOnline && srvSpareParts.length > 0 && (
                  <p className="text-[11px] text-amber-800 bg-amber-50 p-2 rounded border border-amber-200">
                    {t(language, 'offlineServicePartsBlockedNote')}
                  </p>
                )}
                {srvSpareParts.map((sp, idx) => (
                  <div key={idx} className="grid grid-cols-12 gap-2 items-center">
                    <select
                      value={sp.productId}
                      onChange={(e) =>
                        setSrvSpareParts((prev) =>
                          prev.map((row, i) => (i === idx ? { ...row, productId: e.target.value } : row)),
                        )
                      }
                      className="col-span-8 px-3 py-1.5 text-xs border border-neutral-300 rounded-lg bg-white"
                    >
                      {nonSerializedSpareProducts.map((p) => (
                        <option key={p.id} value={p.id}>
                          {p.name} ({p.modelNumber}) · Stock: {p.quantityOnHand - p.quantityReserved}
                        </option>
                      ))}
                    </select>
                    <input
                      type="number"
                      min="1"
                      step="1"
                      value={sp.quantity}
                      onChange={(e) =>
                        setSrvSpareParts((prev) =>
                          prev.map((row, i) => (i === idx ? { ...row, quantity: e.target.value } : row)),
                        )
                      }
                      className="col-span-3 px-3 py-1.5 text-xs font-mono border border-neutral-300 rounded-lg"
                    />
                    <button
                      type="button"
                      onClick={() => setSrvSpareParts((prev) => prev.filter((_, i) => i !== idx))}
                      className="col-span-1 text-neutral-500 hover:text-red-700 cursor-pointer"
                    >
                      <X className="w-4 h-4" />
                    </button>
                  </div>
                ))}
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-4 pt-2 border-t border-neutral-200">
                {canViewCosts && (
                  <div>
                    <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                      {t(language, 'laborCostEtbLabel')}
                    </label>
                    <input
                      type="number"
                      min="0"
                      step="0.01"
                      value={srvLaborCost}
                      onChange={(e) => setSrvLaborCost(e.target.value)}
                      className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                    />
                  </div>
                )}
                <div className="flex flex-col justify-end">
                  <label className="inline-flex items-center gap-2 text-xs font-semibold text-[#0B0C0E] cursor-pointer py-2">
                    <input
                      type="checkbox"
                      checked={srvWarrantyCovered}
                      onChange={(e) => setSrvWarrantyCovered(e.target.checked)}
                      className="w-4 h-4 accent-[#0B0C0E]"
                    />
                    <span>{t(language, 'warrantyCoveredLabel')}</span>
                  </label>
                </div>
                {!srvWarrantyCovered && (
                  <>
                    <div>
                      <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                        {t(language, 'chargeAmountEtbLabel')}
                      </label>
                      <input
                        type="number"
                        min="0"
                        step="0.01"
                        value={srvChargeAmount}
                        onChange={(e) => setSrvChargeAmount(e.target.value)}
                        className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                      />
                    </div>
                    <div className="flex items-end pb-2">
                      <label className="inline-flex items-center gap-2 text-xs font-semibold text-[#0B0C0E] cursor-pointer">
                        <input
                          type="checkbox"
                          checked={srvCreateDraftInvoice}
                          onChange={(e) => setSrvCreateDraftInvoice(e.target.checked)}
                          className="w-4 h-4 accent-[#0B0C0E]"
                        />
                        <span>{t(language, 'createDraftInvoiceForServiceLabel')}</span>
                      </label>
                    </div>
                  </>
                )}
              </div>

              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={() => setServiceModalOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {isOnline ? t(language, 'recordServiceBtn') : t(language, 'saveOfflineServiceBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Create Delivery Note Modal */}
      {dnModalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-2xl max-h-[90vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between shrink-0">
              <h2 className="font-display text-base font-bold">{t(language, 'createDeliveryNoteBtn')}</h2>
              <button
                type="button"
                onClick={() => setDnModalOpen(false)}
                className="p-1.5 text-neutral-300 hover:text-white cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleCreateDnSubmit} className="p-6 overflow-y-auto space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                <div className="sm:col-span-2">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'selectInvoiceForDnLabel')}
                  </label>
                  <select
                    value={dnSaleId}
                    onChange={(e) => {
                      const nextSale = finalizedInvoices.find((s) => s.id === e.target.value);
                      setDnSaleId(e.target.value);
                      initDnSelectionsForSale(nextSale);
                      setDnAddress(
                        nextSale
                          ? customers.find((c) => c.id === nextSale.customerId)?.address ?? ''
                          : '',
                      );
                    }}
                    className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg bg-white"
                  >
                    {finalizedInvoices.map((inv) => (
                      <option key={inv.id} value={inv.id}>
                        {inv.documentNumber} · {inv.customerName}
                      </option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'driverNameLabel')}
                  </label>
                  <input
                    type="text"
                    value={dnDriverName}
                    onChange={(e) => setDnDriverName(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'vehiclePlateLabel')}
                  </label>
                  <input
                    type="text"
                    value={dnVehiclePlate}
                    onChange={(e) => setDnVehiclePlate(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div className="sm:col-span-2">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'deliveryAddressLabel')}
                  </label>
                  <input
                    type="text"
                    value={dnAddress}
                    onChange={(e) => setDnAddress(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>
              </div>

              {selectedDnSale && (
                <div className="space-y-3 pt-2 border-t border-neutral-200">
                  <div className="flex items-center justify-between">
                    <span className="text-xs font-bold text-[#0B0C0E]">
                      {t(language, 'colEquipmentItems')}
                    </span>
                    <button
                      type="button"
                      onClick={() => setScannerTarget('dn')}
                      className="inline-flex items-center gap-1 text-xs font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                    >
                      <QrCode className="w-3.5 h-3.5" />
                      <span>{t(language, 'scanSerialBtn')}</span>
                    </button>
                  </div>

                  {selectedDnSale.items.map((line) => {
                    const lineKey = line.id || line.productId;
                    const sel = dnLineSelections[lineKey] ?? { quantity: '0', serialNumbers: [] };
                    return (
                      <div key={lineKey} className="p-3 rounded-lg border border-neutral-200 space-y-2 text-xs">
                        <div className="flex items-center justify-between">
                          <span className="font-semibold text-[#0B0C0E]">
                            {line.productName} ({line.modelNumber})
                          </span>
                          <span className="font-mono text-neutral-500">Invoice Qty: {line.quantity}</span>
                        </div>
                        {line.serialNumbers.length > 0 ? (
                          <div className="flex flex-wrap gap-1.5">
                            {line.serialNumbers.map((sn) => {
                              const lockedElsewhere = activeDnSerialLockSet.has(sn.toUpperCase());
                              const checked = sel.serialNumbers.includes(sn);
                              return (
                                <button
                                  key={sn}
                                  type="button"
                                  disabled={lockedElsewhere}
                                  onClick={() => {
                                    const next = checked
                                      ? sel.serialNumbers.filter((s) => s !== sn)
                                      : [...sel.serialNumbers, sn];
                                    setDnLineSelections((prev) => ({
                                      ...prev,
                                      [lineKey]: {
                                        quantity: String(next.length),
                                        serialNumbers: next,
                                      },
                                    }));
                                  }}
                                  className={`px-2 py-1 rounded text-[11px] font-mono border cursor-pointer disabled:opacity-40 ${
                                    checked
                                      ? 'bg-[#0B0C0E] text-[#FACC15] border-[#0B0C0E] font-bold'
                                      : 'bg-white text-[#0B0C0E] border-neutral-300'
                                  }`}
                                >
                                  {sn}
                                </button>
                              );
                            })}
                          </div>
                        ) : (
                          <div className="flex items-center gap-2">
                            <span className="text-neutral-600">{t(language, 'fieldOpQty')}:</span>
                            <input
                              type="number"
                              min="0"
                              max={line.quantity}
                              value={sel.quantity}
                              onChange={(e) =>
                                setDnLineSelections((prev) => ({
                                  ...prev,
                                  [lineKey]: { quantity: e.target.value, serialNumbers: [] },
                                }))
                              }
                              className="w-24 px-2 py-1 font-mono border border-neutral-300 rounded"
                            />
                          </div>
                        )}
                      </div>
                    );
                  })}
                </div>
              )}

              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldReason')}
                </label>
                <input
                  type="text"
                  value={dnRemarks}
                  onChange={(e) => setDnRemarks(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>

              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setDnModalOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'createDeliveryNoteBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Confirm Delivery Modal (Receiver Name mandatory, NO signature pad, NO photos) */}
      {confirmDnTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <div className="flex items-center gap-2">
                <ClipboardCheck className="w-4 h-4 text-[#FACC15]" />
                <h2 className="font-display text-base font-bold">
                  {t(language, 'confirmDeliveryBtn')} · {confirmDnTarget.dnNumber}
                </h2>
              </div>
              <button
                type="button"
                onClick={() => setConfirmDnTarget(null)}
                className="p-1.5 text-neutral-300 hover:text-white cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleConfirmDnSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'receiverNameLabel')}
                </label>
                <input
                  type="text"
                  required
                  minLength={2}
                  value={receiverName}
                  onChange={(e) => setReceiverName(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                />
              </div>
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'receiverPhoneLabel')}
                </label>
                <input
                  type="text"
                  value={receiverPhone}
                  onChange={(e) => setReceiverPhone(e.target.value)}
                  placeholder="+251..."
                  className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                />
              </div>
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'deliveryRemarksLabel')}
                </label>
                <textarea
                  rows={2}
                  value={confirmRemarks}
                  onChange={(e) => setConfirmRemarks(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setConfirmDnTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer inline-flex items-center gap-1.5"
                >
                  <CheckCircle2 className="w-3.5 h-3.5" />
                  <span>{t(language, 'confirmDeliveryBtn')}</span>
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Cancel DN Modal */}
      {cancelDnTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'cancelDnBtn')} · {cancelDnTarget.dnNumber}
              </h2>
              <button
                type="button"
                onClick={() => setCancelDnTarget(null)}
                className="p-1.5 text-neutral-300 hover:text-white cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleCancelDnSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'fieldReason')} *
                </label>
                <textarea
                  rows={2}
                  required
                  value={cancelDnReason}
                  onChange={(e) => setCancelDnReason(e.target.value)}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                />
              </div>
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setCancelDnTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-red-600 text-white text-xs font-bold hover:bg-red-700 disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'cancelDnBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Printable Bilingual Gate Pass & Delivery Note Modal (Handwritten Signature Line Only) */}
      {printDnTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4 print:static print:bg-white print:p-0" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-2xl max-h-[92vh] flex flex-col overflow-hidden print:max-h-none print:border-0">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between no-print">
              <div className="flex items-center gap-2">
                <FileCheck2 className="w-4 h-4 text-[#FACC15]" />
                <span className="font-mono text-sm font-bold">{printDnTarget.dnNumber}</span>
              </div>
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
                  onClick={() => setPrintDnTarget(null)}
                  className="p-1.5 text-neutral-300 hover:text-white cursor-pointer"
                >
                  <X className="w-5 h-5" />
                </button>
              </div>
            </div>

            <div className="p-8 overflow-y-auto space-y-6 text-xs print:overflow-visible">
              <div className="flex items-start justify-between border-b border-neutral-300 pb-4">
                <div>
                  <div className="font-display text-lg font-bold text-[#0B0C0E]">
                    {company.isConfigured ? company.companyName : t(language, 'brandName')}
                  </div>
                  <div className="text-neutral-600">{company.address}</div>
                  <div className="text-neutral-600">{company.phone} · {company.companyEmail || '—'}</div>
                </div>
                <div className="text-right">
                  <div className="font-bold text-[#0B0C0E]">{t(language, 'gatePassDocTitle')}</div>
                  <div className="font-mono text-base font-bold text-[#0B0C0E] mt-1">
                    {printDnTarget.dnNumber}
                  </div>
                  <div className="font-mono text-neutral-600">
                    Invoice: {printDnTarget.invoiceNumber || '—'}
                  </div>
                </div>
              </div>

              <div className="grid grid-cols-2 gap-4 border border-neutral-200 rounded-lg p-3">
                <div>
                  <div className="font-semibold text-neutral-500">{t(language, 'colCustomer')}</div>
                  <div className="font-bold text-[#0B0C0E] mt-0.5">{printDnTarget.customerName}</div>
                  <div className="text-neutral-600">{printDnTarget.deliveryAddress || '—'}</div>
                </div>
                <div>
                  <div className="font-semibold text-neutral-500">{t(language, 'colWarehouse')}</div>
                  <div className="font-bold text-[#0B0C0E] mt-0.5">{printDnTarget.warehouseName}</div>
                  <div className="text-neutral-600">
                    Driver: {printDnTarget.driverName || '—'} · Plate: {printDnTarget.vehiclePlate || '—'}
                  </div>
                </div>
              </div>

              <table className="w-full text-left border-collapse border border-neutral-300">
                <thead>
                  <tr className="bg-neutral-100 border-b border-neutral-300 text-[11px] font-semibold">
                    <th className="py-2 px-3">{t(language, 'colProduct')}</th>
                    <th className="py-2 px-3">{t(language, 'colSerialNumber')}</th>
                    <th className="py-2 px-3 text-right">{t(language, 'fieldOpQty')}</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-200">
                  {printDnTarget.items.map((it) => (
                    <tr key={it.id}>
                      <td className="py-2 px-3 font-medium">
                        {it.productName} ({it.modelNumber})
                      </td>
                      <td className="py-2 px-3 font-mono">{it.serialNumber || '—'}</td>
                      <td className="py-2 px-3 text-right font-mono tabular-nums">{it.quantity}</td>
                    </tr>
                  ))}
                </tbody>
              </table>

              <div className="border border-neutral-200 rounded-lg p-3 space-y-1">
                <div>
                  <span className="font-semibold">{t(language, 'receiverNameLabel')}:</span>{' '}
                  {printDnTarget.receiverName || '______________________________'}
                  {printDnTarget.receiverPhoneLast4 ? ` (••${printDnTarget.receiverPhoneLast4})` : ''}
                </div>
                <div>
                  <span className="font-semibold">{t(language, 'deliveryRemarksLabel')}:</span>{' '}
                  {printDnTarget.deliveryNoteRemarks || '—'}
                </div>
              </div>

              {/* Blank Paper Handwritten Signature Line Only — No Digital Signature Pad */}
              <div className="grid grid-cols-2 gap-8 pt-8">
                <div>
                  <div className="border-b border-neutral-800 h-10" />
                  <p className="text-[11px] text-neutral-600 mt-1.5">
                    {t(language, 'gatePassHandSignatureLine')}
                  </p>
                </div>
                <div>
                  <div className="border-b border-neutral-800 h-10" />
                  <p className="text-[11px] text-neutral-600 mt-1.5">
                    {t(language, 'gatePassSecurityStampLine')}
                  </p>
                </div>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* QR / Barcode Scanner Modal */}
      <QrScannerModal
        isOpen={scannerTarget !== null}
        language={language}
        onDetected={handleScannerDetected}
        onClose={() => setScannerTarget(null)}
      />

      {/* QR Serial Label Print Modal */}
      <QrLabelPrintModal
        isOpen={qrPrintItems.length > 0}
        language={language}
        companyName={company.isConfigured ? company.companyName : t(language, 'brandName')}
        items={qrPrintItems}
        onClose={() => setQrPrintItems([])}
      />
    </div>
  );
}
