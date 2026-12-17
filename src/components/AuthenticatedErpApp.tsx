import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { AlertTriangle, ArrowLeft, CheckCircle2, Globe } from 'lucide-react';
import {
  clearLocalSessionUid,
  loadLocalWorkspace,
  readLocalSessionUid,
  saveCloudOfflineSnapshot,
  saveLocalWorkspace,
  setLocalModeActiveFlag,
  writeLocalSessionUid,
} from '../services/localErpDb';
import {
  ActiveView,
  AuditLog,
  CompanyProfile,
  Customer,
  CustomerType,
  DashboardDrilldownMetric,
  DashboardPeriod,
  DeliveryNoteRecord,
  ExpenseCategory,
  ExpenseRecord,
  FinancialAccount,
  FinancialSettings,
  FinancialSummary,
  ImportCurrency,
  ImportOrder,
  ImportOrderStatus,
  Language,
  LcExpiryAlertRecord,
  LedgerEntry,
  OwnerDashboardPayload,
  PaymentMethod,
  Product,
  SaleDocType,
  SaleRecord,
  SerialUnit,
  ServiceRecord,
  StockMovement,
  Supplier,
  UserProfile,
  UserRole,
  WarrantyClaimRecord,
  WarrantyExpiryAlertPayload,
  WarrantyRecord,
} from '../types/erp';
import type {
  CompleteFirstTimeSetupPayload,
  ExecuteStockMovementPayload,
  RegisterProductPayload,
  SaveCompanyProfilePayload,
} from '../types/erpPayloads';
import { canAccessView, canViewUsersDirectory, getPermissionsForRole } from '../utils/rbac';
import {
  canModifyTargetUser,
  resolveEntryRoute,
} from '../utils/authSecurity';
import {
  applyLocalAdvanceImportStatus,
  applyLocalCompanyUpdate,
  applyLocalConvertQuotationToInvoice,
  applyLocalCreateCustomer,
  applyLocalCreateEmployee,
  applyLocalCreateExpense,
  applyLocalCreateImportOrder,
  applyLocalCreateSale,
  applyLocalCreateSupplier,
  applyLocalPasswordChange,
  applyLocalProductRegistration,
  applyLocalProductUpdate,
  applyLocalReceiveImportOrder,
  applyLocalRecordImportPayment,
  applyLocalRecordSalePayment,
  applyLocalResetEmployeeAccess,
  applyLocalSeedSampleCompany,
  applyLocalSeedStarterCatalog,
  applyLocalStockOperation,
  applyLocalUpdateEmployee,
  applyLocalUpdateFinancialSettings,
  authenticateLocalUser,
  createDefaultCompanyProfile,
  LocalWorkspaceData,
  parseLocalWorkspaceBackup,
} from '../utils/localStateEngine';
import { markWorkspacePendingPush } from '../utils/syncEngine';
import { computeFinancialSummary, createDefaultFinancialSettings } from '../utils/phase234Logic';
import { t, TranslationKey } from '../i18n/translations';
import { SignInScreen } from './SignInScreen';
import { FirstTimeSetupWizard } from './FirstTimeSetupWizard';
import { Sidebar } from './Sidebar';
import { TopBar } from './TopBar';
import { DashboardView } from './DashboardView';
import { StockOverviewView } from './StockOverviewView';
import { DashboardDrilldownView } from './DashboardDrilldownView';
import { ActivityFeedView } from './ActivityFeedView';
import { InventoryView } from './InventoryView';
import { ProductFormModal } from './ProductFormModal';
import { ProductDetailModal } from './ProductDetailModal';
import { StockOperationModal } from './StockOperationModal';
import { SerialUnitsView } from './SerialUnitsView';
import { MovementsView } from './MovementsView';
import { ReportsView } from './ReportsView';
import { UsersRolesView, type OneTimeCredentialHandoff } from './UsersRolesView';
import { ImportsSuppliersView } from './ImportsSuppliersView';
import { SalesCustomersView } from './SalesCustomersView';
import { FinanceAccountingView } from './FinanceAccountingView';
import { WarrantyServiceDeliveryView } from './WarrantyServiceDeliveryView';
import { AdminBackupRestoreView } from './AdminBackupRestoreView';
import { PublicLandingPage } from './PublicLandingPage';
import {
  bootstrapCompanyViaEdgeFunction,
  completeSupabasePasswordChange,
  createStaffViaEdgeFunction,
  fetchSupabaseAuditLogs,
  fetchSupabaseCompanyAndSettings,
  fetchSupabaseProfile,
  fetchSupabaseUsersDirectory,
  fetchSupabaseWorkspaceBootStatus,
  getSupabaseMfaState,
  logSupabaseSecurityEvent,
  resetStaffPasswordViaEdgeFunction,
  sendSupabasePasswordReset,
  signInWithSupabaseIdentifier,
  signOutSupabase,
  updateStaffRoleStatusViaEdgeFunction,
  updateSupabaseCompanyProfile,
  updateSupabaseUserLanguage,
  verifySupabaseAuditChain,
} from '../services/supabaseAuth';
import {
  fetchOwnerDashboardSupabase,
  invalidateDashboardCache,
} from '../services/supabaseDashboard';
import { buildLocalOwnerDashboard } from '../utils/localDashboardEngine';
import { canViewOwnerActivityFeed } from '../utils/dashboardFormatters';
import {
  approveSaleDiscountSupabase,
  createCustomerSupabase,
  executeStockMovementSupabase,
  expireStaleReservationsSupabase,
  fetchSupabaseCatalogWithStock,
  fetchSupabaseCustomersAndSales,
  fetchSupabaseMovementsEnriched,
  fetchSupabaseSerialUnitsWithProducts,
  finalizeInvoiceSupabase,
  issueCreditNoteSupabase,
  recordSalePaymentSupabase,
  registerProductSupabase,
  saveSaleDraftSupabase,
  updateProductSupabase,
} from '../services/supabasePhase2';
import {
  advanceImportOrderStatusSupabase,
  createExpenseSupabase,
  createImportOrderSupabase,
  createSupplierSupabase,
  fetchSupabaseCashBankLedger,
  fetchSupabaseExpenses,
  fetchSupabaseImportOrders,
  fetchSupabaseSuppliers,
  receiveImportOrderSupabase,
  recordImportPaymentSupabase,
  updateFinancialSettingsSupabase,
} from '../services/supabasePhase3';
import {
  createWarrantyClaimSupabase,
  fetchPhase4OperationsData,
  recordServiceSupabase,
} from '../services/supabasePhase4';
import {
  getArApAgingReportSupabase,
  getCashBankJournalReportSupabase,
  getLcExpiryAlertsSupabase,
  getProfitAndLossReportSupabase,
  getTrialBalanceReportSupabase,
} from '../services/supabasePhase5';
import { seedSupabaseSampleCompanyData } from '../services/supabaseSampleData';
import { formatPhase2Error } from '../services/supabasePhase2';
import { getSupabaseClient, getSupabaseConfigStatus } from '../lib/supabase';
import { roleRequiresMfa } from '../utils/roleMapping';
import {
  checkClientLoginRateLimit,
  mapSupabaseAuthError,
  recordClientLoginAttempt,
  SESSION_INACTIVITY_TIMEOUT_MS,
} from '../utils/supabaseAuthSecurity';
import {
  clearPinCacheForUser,
  readPinMetaForUser,
  savePinEncryptedCache,
  unlockPinEncryptedCache,
} from '../utils/pinCryptoCache';
import {
  enqueueOfflineDraft,
  enqueueOfflineServiceDraft,
  enqueueOfflineWarrantyClaimDraft,
  loadOfflineDrafts,
  loadOfflineServiceDrafts,
  loadOfflineWarrantyClaimDrafts,
  OfflineSaleDraft,
  OfflineServiceDraft,
  OfflineWarrantyClaimDraft,
  removeOfflineDraft,
  removeOfflineServiceDraft,
  removeOfflineWarrantyClaimDraft,
  saveOfflineDrafts,
} from '../utils/offlineDraftQueue';
import { useOnlineStatus } from '../hooks/useOnlineStatus';
import { scrollToTop } from '../utils/scrollFeedback';
import {
  CreateEmployeeModal,
  type ExtendedCreateEmployeePayload,
} from './CreateEmployeeModal';
import { ChangePasswordModal } from './ChangePasswordModal';
import { AccountStatusScreen } from './AccountStatusScreen';
import { CompanySettingsModal } from './CompanySettingsModal';
import { CloudSyncModal } from './CloudSyncModal';
import { OfflineIndicator } from './OfflineIndicator';
import { BrandLogo } from './BrandLogo';
import { MfaGateScreen } from './MfaGateScreen';
import { PinLockOverlay } from './PinLockOverlay';

export interface AuthenticatedErpAppProps {
  language: Language;
  onSelectLanguage: (lang: Language) => void;
  pathname: string;
  navigatePath: (nextPath: string, replace?: boolean) => void;
  onSessionAuthenticated?: () => void;
  onSessionCleared?: () => void;
}

export default function AuthenticatedErpApp({
  language,
  onSelectLanguage,
  pathname,
  navigatePath,
  onSessionAuthenticated,
  onSessionCleared,
}: AuthenticatedErpAppProps) {
  const setupCompletingRef = useRef(false);

  const [orgConfigured, setOrgConfigured] = useState<boolean | null>(null);
  const [bootChecked, setBootChecked] = useState<boolean>(false);
  const [authReady, setAuthReady] = useState<boolean>(false);
  const [isLocalMode, setIsLocalMode] = useState<boolean>(false);
  const [hasLocalWorkspace, setHasLocalWorkspace] = useState<boolean>(false);
  const [pendingOfflineSyncCount, setPendingOfflineSyncCount] = useState<number>(0);
  const hasPendingCloudWrites = false;
  const [lastCloudSyncAt, setLastCloudSyncAt] = useState<string | undefined>(undefined);
  const isLocalModeRef = useRef(false);
  isLocalModeRef.current = isLocalMode;
  const localWorkspaceRef = useRef<LocalWorkspaceData | null>(null);
  const [userProfile, setUserProfile] = useState<UserProfile | null>(null);
  const userProfileRef = useRef<UserProfile | null>(null);
  userProfileRef.current = userProfile;
  const explicitSignOutRef = useRef(false);

  const [signingIn, setSigningIn] = useState(false);
  const [authErrorKey, setAuthErrorKey] = useState<TranslationKey | null>(null);
  const [usersNotice, setUsersNotice] = useState<string | null>(null);
  const [connectionOk, setConnectionOk] = useState(true);
  const [loadingData, setLoadingData] = useState(false);
  const [seeding, setSeeding] = useState(false);
  const [sampleSeedNotice, setSampleSeedNotice] = useState<string | null>(null);
  const [sampleSeedError, setSampleSeedError] = useState<string | null>(null);
  const [mobileMenuOpen, setMobileMenuOpen] = useState(false);
  const [activeView, setActiveView] = useState<ActiveView>('dashboard');
  const [dashboardPeriod, setDashboardPeriod] = useState<DashboardPeriod>('month');
  const [ownerDashboard, setOwnerDashboard] = useState<OwnerDashboardPayload | null>(null);
  const [dashboardLoading, setDashboardLoading] = useState(false);
  const [drilldownMetric, setDrilldownMetric] = useState<DashboardDrilldownMetric>('sales');

  const [products, setProducts] = useState<Product[]>([]);
  const [serialUnits, setSerialUnits] = useState<SerialUnit[]>([]);
  const [movements, setMovements] = useState<StockMovement[]>([]);
  const [usersDir, setUsersDir] = useState<UserProfile[]>([]);
  const [auditLogs, setAuditLogs] = useState<AuditLog[]>([]);
  const [suppliers, setSuppliers] = useState<Supplier[]>([]);
  const [importOrders, setImportOrders] = useState<ImportOrder[]>([]);
  const [customers, setCustomers] = useState<Customer[]>([]);
  const [sales, setSales] = useState<SaleRecord[]>([]);
  const [expenses, setExpenses] = useState<ExpenseRecord[]>([]);
  const [ledgerEntries, setLedgerEntries] = useState<LedgerEntry[]>([]);
  const [financialSettings, setFinancialSettings] = useState<FinancialSettings>(() =>
    createDefaultFinancialSettings(),
  );
  const [companyProfile, setCompanyProfile] = useState<CompanyProfile>(() =>
    createDefaultCompanyProfile(),
  );

  const [productModalOpen, setProductModalOpen] = useState(false);
  const [editingProduct, setEditingProduct] = useState<Product | null>(null);
  const [detailProduct, setDetailProduct] = useState<Product | null>(null);
  const [stockOpProduct, setStockOpProduct] = useState<Product | null>(null);
  const [createEmployeeOpen, setCreateEmployeeOpen] = useState(false);
  const [oneTimeCredentialHandoff, setOneTimeCredentialHandoff] =
    useState<OneTimeCredentialHandoff | null>(null);
  const [changePasswordOpen, setChangePasswordOpen] = useState(false);
  const [companyModalOpen, setCompanyModalOpen] = useState(false);
  const [syncModalOpen, setSyncModalOpen] = useState(false);

  const supabaseConfig = getSupabaseConfigStatus();
  const supabaseEnabled = supabaseConfig.configured;
  const [legacyModesDisabled, setLegacyModesDisabled] = useState<boolean>(false);
  const legacyModesDisabledRef = useRef<boolean>(false);
  legacyModesDisabledRef.current = legacyModesDisabled;
  const isOnline = useOnlineStatus();
  const [mfaGateRequired, setMfaGateRequired] = useState(false);
  const [pinOverlayMode, setPinOverlayMode] = useState<'unlock' | 'setup' | null>(null);
  const [pinEnabled, setPinEnabled] = useState(false);
  const activeSessionPinRef = useRef<string | null>(null);
  const [loginCooldownSec, setLoginCooldownSec] = useState(0);
  const [offlineDrafts, setOfflineDrafts] = useState<OfflineSaleDraft[]>([]);
  const [phase4Warranties, setPhase4Warranties] = useState<WarrantyRecord[]>([]);
  const [phase4Claims, setPhase4Claims] = useState<WarrantyClaimRecord[]>([]);
  const [phase4Services, setPhase4Services] = useState<ServiceRecord[]>([]);
  const [phase4DeliveryNotes, setPhase4DeliveryNotes] = useState<DeliveryNoteRecord[]>([]);
  const [phase4Alerts, setPhase4Alerts] = useState<WarrantyExpiryAlertPayload | null>(null);
  const [offlineClaimDrafts, setOfflineClaimDrafts] = useState<OfflineWarrantyClaimDraft[]>([]);
  const [offlineServiceDrafts, setOfflineServiceDrafts] = useState<OfflineServiceDraft[]>([]);
  const [journalSummaryOverride, setJournalSummaryOverride] = useState<Partial<FinancialSummary> | null>(null);
  const [lcExpiryAlerts, setLcExpiryAlerts] = useState<LcExpiryAlertRecord[]>([]);

  // Lock down /setup once organization setup has been completed
  useEffect(() => {
    if (orgConfigured === true && pathname.replace(/\/+$/, '') === '/setup') {
      navigatePath('/', true);
    }
  }, [orgConfigured, pathname, navigatePath]);

  // Redirect signed-in users off /signin or /login straight into app
  useEffect(() => {
    const cleanPath = pathname.replace(/\/+$/, '') || '/';
    if (userProfile?.isActive && (cleanPath === '/signin' || cleanPath === '/login')) {
      navigatePath('/', true);
    }
  }, [userProfile, pathname, navigatePath]);

  const handleSelectView = useCallback((nextView: ActiveView) => {
    const current = userProfileRef.current;
    const perms = getPermissionsForRole(current?.role, current?.isActive ?? false);
    if (
      current?.isActive &&
      !canAccessView(nextView, current.role, perms, isLocalModeRef.current)
    ) {
      setActiveView('dashboard');
      scrollToTop();
      return;
    }
    setActiveView(nextView);
    scrollToTop();
  }, []);

  // Scroll to top when changing ERP views or auth stages
  useEffect(() => {
    scrollToTop();
  }, [
    activeView,
    mfaGateRequired,
    userProfile?.uid,
    userProfile?.mustChangePassword,
    userProfile?.isActive,
  ]);

  // Document title reflects registered company after login, or neutral BEU ERP before login
  useEffect(() => {
    if (userProfile?.isActive && companyProfile.isConfigured) {
      document.title = `${companyProfile.companyName} | BEU ERP`;
    } else {
      document.title = 'BEU ERP';
    }
  }, [userProfile, companyProfile]);

  const refreshSupabaseData = useCallback(async (profile: UserProfile) => {
    if (typeof navigator !== 'undefined' && navigator.onLine === false) {
      const [queued, queuedClaims, queuedServices] = await Promise.all([
        loadOfflineDrafts(profile.uid, activeSessionPinRef.current ?? undefined).catch(() => []),
        loadOfflineWarrantyClaimDrafts(profile.uid, activeSessionPinRef.current ?? undefined).catch(
          () => [],
        ),
        loadOfflineServiceDrafts(profile.uid, activeSessionPinRef.current ?? undefined).catch(
          () => [],
        ),
      ]);
      setOfflineDrafts(queued);
      setOfflineClaimDrafts(queuedClaims);
      setOfflineServiceDrafts(queuedServices);
      return;
    }
    setLoadingData(true);
    invalidateDashboardCache();
    try {
      const perms = getPermissionsForRole(profile.role, profile.isActive);
      const canViewMovements = canAccessView('movements', profile.role, perms, false);
      const canViewImportsView = canAccessView('phase2_imports', profile.role, perms, false);
      const canViewSalesView = canAccessView('phase3_sales', profile.role, perms, false);
      const [
        { company: remoteCompany, settings: remoteSettings },
        prods,
        movs,
        dir,
        queuedDrafts,
        queuedClaims,
        queuedServices,
      ] = await Promise.all([
        fetchSupabaseCompanyAndSettings(),
        fetchSupabaseCatalogWithStock(profile.role),
        canViewMovements ? fetchSupabaseMovementsEnriched() : Promise.resolve([]),
        fetchSupabaseUsersDirectory(profile),
        loadOfflineDrafts(profile.uid, activeSessionPinRef.current ?? undefined).catch(() => []),
        loadOfflineWarrantyClaimDrafts(profile.uid, activeSessionPinRef.current ?? undefined).catch(
          () => [],
        ),
        loadOfflineServiceDrafts(profile.uid, activeSessionPinRef.current ?? undefined).catch(
          () => [],
        ),
      ]);

      const [serials, salesBundle, remoteSuppliers, remoteExpenses, remoteLedger] =
        await Promise.all([
          fetchSupabaseSerialUnitsWithProducts(profile.role, prods),
          perms.canViewSales
            ? fetchSupabaseCustomersAndSales({ role: profile.role, usersDir: dir, products: prods })
            : Promise.resolve({ customers: [], sales: [] }),
          canViewImportsView
            ? fetchSupabaseSuppliers(perms.canViewPurchaseCosts).catch(() => [])
            : Promise.resolve([]),
          perms.canViewFinance ? fetchSupabaseExpenses().catch(() => []) : Promise.resolve([]),
          perms.canViewFinance ? fetchSupabaseCashBankLedger().catch(() => []) : Promise.resolve([]),
        ]);

      const [remoteImportOrders, p4Bundle] = await Promise.all([
        canViewImportsView
          ? fetchSupabaseImportOrders(prods, perms.canViewPurchaseCosts).catch(() => [])
          : Promise.resolve([]),
        fetchPhase4OperationsData({
          role: profile.role,
          products: prods,
          serialUnits: serials,
          sales: salesBundle.sales,
          customers: salesBundle.customers,
          usersDir: dir,
        }).catch(() => ({
          warranties: [],
          claims: [],
          services: [],
          deliveryNotes: [],
          alerts: null,
        })),
      ]);

      const resolvedCompany = remoteCompany ?? createDefaultCompanyProfile();
      if (remoteCompany?.isConfigured) {
        setOrgConfigured(true);
      }
      const lockedLegacy = Boolean(remoteSettings.disableLegacyOfflineModes);
      setLegacyModesDisabled(lockedLegacy);
      if (lockedLegacy) {
        void setLocalModeActiveFlag(false).catch(() => {});
      }
      setCompanyProfile(resolvedCompany);
      setFinancialSettings(remoteSettings);
      setProducts(prods);
      setSerialUnits(serials);
      setMovements(movs);
      setUsersDir(dir);
      setSuppliers(remoteSuppliers);
      setImportOrders(remoteImportOrders);
      setCustomers(canViewSalesView ? salesBundle.customers : []);
      setSales(
        canViewSalesView
          ? salesBundle.sales
          : salesBundle.sales.filter((s) => s.status === 'finalized'),
      );
      setExpenses(remoteExpenses);
      setLedgerEntries(remoteLedger);
      setOfflineDrafts(queuedDrafts);
      setOfflineClaimDrafts(queuedClaims);
      setOfflineServiceDrafts(queuedServices);
      setPhase4Warranties(p4Bundle.warranties);
      setPhase4Claims(p4Bundle.claims);
      setPhase4Services(p4Bundle.services);
      setPhase4DeliveryNotes(p4Bundle.deliveryNotes);
      setPhase4Alerts(p4Bundle.alerts);

      let logs: AuditLog[] = [];
      if (perms.canViewAuditLogs) {
        logs = await fetchSupabaseAuditLogs();
        setAuditLogs(logs);
      } else {
        setAuditLogs([]);
      }

      if (perms.canViewFinance) {
        const [pnlReport, cbReport, agingReport, tbReport, lcAlerts] = await Promise.all([
          getProfitAndLossReportSupabase().catch(() => null),
          getCashBankJournalReportSupabase().catch(() => null),
          getArApAgingReportSupabase().catch(() => null),
          getTrialBalanceReportSupabase().catch(() => null),
          getLcExpiryAlertsSupabase(30).catch(() => []),
        ]);
        const vat2200Row = tbReport?.accounts.find((a) => a.accountCode === '2200');
        const taxCollectedFromTb = vat2200Row
          ? Math.max(0, vat2200Row.netCreditEtb - vat2200Row.netDebitEtb)
          : undefined;
        if (pnlReport || cbReport || agingReport || tbReport) {
          setJournalSummaryOverride({
            ...(pnlReport
              ? {
                  grossSalesRevenueEtb: pnlReport.grossSalesRevenueEtb,
                  netSalesRevenueEtb: pnlReport.netRevenueEtb,
                  cogsEtb: pnlReport.cogsEtb,
                  grossProfitEtb: pnlReport.grossProfitEtb,
                  totalExpensesEtb: pnlReport.operatingExpensesEtb,
                  netProfitEtb: pnlReport.netProfitEtb,
                }
              : {}),
            ...(cbReport
              ? {
                  cashBalanceEtb: cbReport.cashBalanceEtb,
                  bankBalanceEtb: cbReport.bankBalanceEtb,
                }
              : {}),
            ...(agingReport
              ? {
                  accountsReceivableEtb: agingReport.arTotals.totalDueEtb,
                  accountsPayableEtb: agingReport.apTotals.totalDueEtb,
                }
              : {}),
            ...(taxCollectedFromTb !== undefined
              ? { taxCollectedEtb: taxCollectedFromTb }
              : {}),
          });
        } else {
          setJournalSummaryOverride(null);
        }
        setLcExpiryAlerts(lcAlerts);
      } else {
        setJournalSummaryOverride(null);
        setLcExpiryAlerts([]);
      }

      const nowIso = new Date().toISOString();
      setLastCloudSyncAt(nowIso);

      if (activeSessionPinRef.current) {
        await savePinEncryptedCache(profile.uid, activeSessionPinRef.current, {
          profile,
          company: resolvedCompany,
          products: prods,
          serialUnits: serials,
          movements: movs,
          usersDir: dir,
          suppliers: remoteSuppliers,
          importOrders: remoteImportOrders,
          customers: salesBundle.customers,
          sales: salesBundle.sales,
          expenses: remoteExpenses,
          ledgerEntries: remoteLedger,
          financialSettings: remoteSettings,
          auditLogs: logs,
          updatedAt: nowIso,
        }).catch(() => {});
      }
    } finally {
      setLoadingData(false);
    }
  }, []);

  const refreshAllData = refreshSupabaseData;

  const applyLocalWorkspaceToState = useCallback(
    (ws: LocalWorkspaceData, activeUser?: UserProfile | null) => {
      localWorkspaceRef.current = ws;
      setHasLocalWorkspace(Boolean(ws.company?.isConfigured));
      setPendingOfflineSyncCount(ws.pendingOfflineSyncCount ?? 0);
      if (ws.lastCloudSyncAt) {
        setLastCloudSyncAt(ws.lastCloudSyncAt);
      }
      setIsLocalMode(true);
      setOrgConfigured(Boolean(ws.company?.isConfigured));
      if (activeUser !== undefined) {
        setUserProfile(activeUser);
      }
      if (activeUser && activeUser.isActive) {
        const perms = getPermissionsForRole(activeUser.role, activeUser.isActive);
        const canViewMovements = canAccessView('movements', activeUser.role, perms, true);
        const canViewImportsView = canAccessView('phase2_imports', activeUser.role, perms, true);
        const canViewSalesView = canAccessView('phase3_sales', activeUser.role, perms, true);
        const isSalesperson = activeUser.role === UserRole.SALESPERSON;
        const scopedProducts = perms.canViewPurchaseCosts
          ? ws.products
          : ws.products.map((p) => ({ ...p, purchaseCostEtb: 0 }));
        const scopedSerials = perms.canViewPurchaseCosts
          ? ws.serialUnits
          : ws.serialUnits.map((u) => ({ ...u, purchaseCostEtb: 0 }));
        const rawSales = ws.sales ?? [];
        const scopedSales = isSalesperson
          ? rawSales.filter(
              (s) => s.soldByUid === activeUser.uid || s.registeredByUid === activeUser.uid,
            )
          : canViewSalesView
            ? rawSales
            : rawSales.filter((s) => s.status === 'finalized');
        const sanitizedSales = perms.canViewPurchaseCosts
          ? scopedSales
          : scopedSales.map((s) => ({
              ...s,
              items: s.items.map((it) => ({ ...it, unitCostEtb: 0 })),
            }));

        setCompanyProfile(ws.company ?? createDefaultCompanyProfile());
        setProducts(scopedProducts);
        setSerialUnits(scopedSerials);
        setMovements(canViewMovements ? ws.movements : []);
        setUsersDir(canViewUsersDirectory(activeUser.role) ? ws.users : [activeUser]);
        setSuppliers(canViewImportsView ? (ws.suppliers ?? []) : []);
        setImportOrders(canViewImportsView ? (ws.importOrders ?? []) : []);
        setCustomers(canViewSalesView ? (ws.customers ?? []) : []);
        setSales(sanitizedSales);
        setExpenses(perms.canViewFinance ? (ws.expenses ?? []) : []);
        setLedgerEntries(perms.canViewFinance ? (ws.ledgerEntries ?? []) : []);
        setFinancialSettings(ws.financialSettings ?? createDefaultFinancialSettings());
        setAuditLogs(perms.canViewAuditLogs ? ws.auditLogs : []);
      } else {
        setCompanyProfile(ws.company ?? createDefaultCompanyProfile());
        setProducts([]);
        setSerialUnits([]);
        setMovements([]);
        setUsersDir([]);
        setSuppliers([]);
        setImportOrders([]);
        setCustomers([]);
        setSales([]);
        setExpenses([]);
        setLedgerEntries([]);
        setFinancialSettings(createDefaultFinancialSettings());
        setAuditLogs([]);
      }
    },
    [],
  );

  // Initial local workspace detection on boot
  useEffect(() => {
    let active = true;
    const boot = async () => {
      let lockedLegacyOnServer = false;
      if (supabaseEnabled && (typeof navigator === 'undefined' || navigator.onLine !== false)) {
        try {
          const bootStatus = await fetchSupabaseWorkspaceBootStatus();
          if (!active) return;
          setOrgConfigured(bootStatus.isConfigured);
          setLegacyModesDisabled(bootStatus.disableLegacyOfflineModes);
          lockedLegacyOnServer = bootStatus.disableLegacyOfflineModes;
          if (lockedLegacyOnServer) {
            await setLocalModeActiveFlag(false).catch(() => {});
          }
        } catch {
          // fall back cleanly if offline/unreachable
        }
      }

      const existingLocal = await loadLocalWorkspace().catch(() => null);
      if (!active) return;

      if (existingLocal) {
        localWorkspaceRef.current = existingLocal;
        setHasLocalWorkspace(Boolean(existingLocal.company?.isConfigured));
        setPendingOfflineSyncCount(existingLocal.pendingOfflineSyncCount ?? 0);
        if (existingLocal.lastCloudSyncAt) {
          setLastCloudSyncAt(existingLocal.lastCloudSyncAt);
        }
      }

      if (
        !lockedLegacyOnServer &&
        existingLocal &&
        existingLocal.activeMode === 'local' &&
        existingLocal.company?.isConfigured
      ) {
        const sessionUid = readLocalSessionUid();
        const matchedUser = sessionUid
          ? existingLocal.users.find((u) => u.uid === sessionUid) ?? null
          : null;
        if (!matchedUser) {
          clearLocalSessionUid();
          onSessionCleared?.();
        } else {
          onSessionAuthenticated?.();
        }
        applyLocalWorkspaceToState(existingLocal, matchedUser);
        setConnectionOk(true);
        setAuthReady(true);
        setBootChecked(true);
        return;
      }

      setIsLocalMode(false);
      if (!supabaseEnabled) {
        setOrgConfigured(false);
        setAuthReady(true);
      }
      setBootChecked(true);
    };

    void boot();
    return () => {
      active = false;
    };
  }, [applyLocalWorkspaceToState, supabaseEnabled, onSessionAuthenticated, onSessionCleared]);

  // Supabase Auth listener
  useEffect(() => {
    if (!bootChecked || isLocalMode || !supabaseEnabled) return;
    let active = true;
    const supabase = getSupabaseClient();

    const syncSupabaseSession = async () => {
      try {
        const bootStatus = await fetchSupabaseWorkspaceBootStatus();
        if (active) {
          setOrgConfigured(bootStatus.isConfigured);
          setLegacyModesDisabled(bootStatus.disableLegacyOfflineModes);
        }
      } catch {
        if (active) setOrgConfigured((prev) => prev ?? false);
      }

      const { data } = await supabase.auth.getSession();
      if (!active) return;

      if (!data.session?.user) {
        const hadActiveUser = Boolean(userProfileRef.current) && !explicitSignOutRef.current;
        setUserProfile(null);
        setMfaGateRequired(false);
        setAuthReady(true);
        setConnectionOk(true);
        if (hadActiveUser) {
          setAuthErrorKey('errSessionExpired');
          navigatePath('/signin', true);
        }
        onSessionCleared?.();
        return;
      }

      let profile: UserProfile | null = null;
      try {
        profile = await fetchSupabaseProfile(data.session.user.id);
      } catch {
        if (!active) return;
        // Transient network/API error: never kick an already signed-in user back to the landing page
        if (userProfileRef.current?.uid === data.session.user.id) {
          setConnectionOk(false);
          setAuthReady(true);
          return;
        }
        setConnectionOk(false);
        setAuthReady(true);
        return;
      }
      if (!active) return;
      if (!profile) {
        setUserProfile(null);
        setMfaGateRequired(false);
        setAuthReady(true);
        onSessionCleared?.();
        return;
      }

      setUserProfile(profile);
      onSessionAuthenticated?.();
      setPinEnabled(readPinMetaForUser(profile.uid).enabled);
      setConnectionOk(true);

      if (profile.isActive && roleRequiresMfa(profile.role)) {
        try {
          const mfa = await getSupabaseMfaState();
          if (!active) return;
          if (mfa.currentLevel !== 'aal2') {
            setMfaGateRequired(true);
            setAuthReady(true);
            return;
          }
        } catch {
          if (!active) return;
          if (userProfileRef.current?.uid === profile.uid) {
            setConnectionOk(false);
            setAuthReady(true);
            return;
          }
          setMfaGateRequired(true);
          setAuthReady(true);
          return;
        }
      }

      setMfaGateRequired(false);
      setAuthReady(true);
      if (profile.isActive && !profile.mustChangePassword) {
        try {
          await refreshSupabaseData(profile);
        } catch {
          if (active) setConnectionOk(false);
        }
      }
    };

    void syncSupabaseSession();

    const {
      data: { subscription },
    } = supabase.auth.onAuthStateChange((event, session) => {
      if (!active || setupCompletingRef.current || isLocalModeRef.current) return;
      if (!session?.user) {
        const hadActiveUser = Boolean(userProfileRef.current) && !explicitSignOutRef.current;
        setUserProfile(null);
        setMfaGateRequired(false);
        setCompanyProfile(createDefaultCompanyProfile());
        setAuthReady(true);
        if (hadActiveUser) {
          setAuthErrorKey('errSessionExpired');
          navigatePath('/signin', true);
        }
        onSessionCleared?.();
        return;
      }
      if (
        (event === 'TOKEN_REFRESHED' || event === 'SIGNED_IN') &&
        userProfileRef.current?.uid === session.user.id
      ) {
        onSessionAuthenticated?.();
        setConnectionOk(true);
        return;
      }
      void syncSupabaseSession();
    });

    return () => {
      active = false;
      subscription.unsubscribe();
    };
  }, [
    bootChecked,
    isLocalMode,
    supabaseEnabled,
    refreshSupabaseData,
    navigatePath,
    onSessionAuthenticated,
    onSessionCleared,
  ]);

  useEffect(() => {
    if (loginCooldownSec <= 0) return;
    const timer = setInterval(() => {
      setLoginCooldownSec((prev) => (prev <= 1 ? 0 : prev - 1));
    }, 1000);
    return () => clearInterval(timer);
  }, [loginCooldownSec]);

  useEffect(() => {
    if (!userProfile) {
      setPinEnabled(false);
      setPinOverlayMode(null);
      activeSessionPinRef.current = null;
      return;
    }
    setPinEnabled(readPinMetaForUser(userProfile.uid).enabled);
  }, [userProfile]);

  useEffect(() => {
    if (!userProfile?.isActive || mfaGateRequired) return;
    let timeoutId: ReturnType<typeof setTimeout>;
    let lastResetMs = 0;

    const scheduleTimeout = () => {
      clearTimeout(timeoutId);
      timeoutId = setTimeout(() => {
        const meta = readPinMetaForUser(userProfile.uid);
        if (meta.enabled) {
          setPinOverlayMode('unlock');
          if (supabaseEnabled && !isLocalModeRef.current) {
            void logSupabaseSecurityEvent(
              'PIN_LOCK_ACTIVATED',
              'session',
              userProfile.uid,
              'Session auto-locked after inactivity timeout',
            ).catch(() => {});
          }
        } else if (supabaseEnabled && !isLocalModeRef.current) {
          setAuthErrorKey('errSessionExpired');
          void signOutSupabase()
            .catch(() => {})
            .finally(() => {
              setUserProfile(null);
              onSessionCleared?.();
              navigatePath('/signin', true);
            });
        }
      }, SESSION_INACTIVITY_TIMEOUT_MS);
    };

    const resetTimer = () => {
      const now = Date.now();
      if (now - lastResetMs < 1500) return;
      lastResetMs = now;
      scheduleTimeout();
    };

    const events = ['mousedown', 'pointerdown', 'mousemove', 'keydown', 'touchstart', 'scroll', 'wheel'];
    events.forEach((ev) => window.addEventListener(ev, resetTimer, { passive: true }));
    scheduleTimeout();

    return () => {
      clearTimeout(timeoutId);
      events.forEach((ev) => window.removeEventListener(ev, resetTimer));
    };
  }, [userProfile, mfaGateRequired, supabaseEnabled, navigatePath, onSessionCleared]);

  useEffect(() => {
    if (isLocalMode) return;
    const handleOnline = () => {
      setConnectionOk(true);
    };
    const handleOffline = () => {
      setConnectionOk(false);
    };
    window.addEventListener('online', handleOnline);
    window.addEventListener('offline', handleOffline);
    return () => {
      window.removeEventListener('online', handleOnline);
      window.removeEventListener('offline', handleOffline);
    };
  }, [isLocalMode]);

  useEffect(() => {
    if (isLocalMode || !userProfile?.isActive) return;
    const timer = setTimeout(() => {
      saveCloudOfflineSnapshot(userProfile.uid, {
        profile: userProfile,
        company: companyProfile,
        products,
        serialUnits,
        movements,
        usersDir,
        suppliers,
        importOrders,
        customers,
        sales,
        expenses,
        ledgerEntries,
        financialSettings,
        auditLogs,
        updatedAt: new Date().toISOString(),
      }).catch(() => {});
    }, 800);
    return () => clearTimeout(timer);
  }, [
    isLocalMode,
    userProfile,
    companyProfile,
    products,
    serialUnits,
    movements,
    usersDir,
    suppliers,
    importOrders,
    customers,
    sales,
    expenses,
    ledgerEntries,
    financialSettings,
    auditLogs,
  ]);

  const permissions = useMemo(
    () => getPermissionsForRole(userProfile?.role, userProfile?.isActive ?? false),
    [userProfile],
  );

  useEffect(() => {
    if (
      userProfile?.isActive &&
      !canAccessView(activeView, userProfile.role, permissions, isLocalMode)
    ) {
      setActiveView('dashboard');
    }
  }, [activeView, userProfile?.isActive, userProfile?.role, permissions, isLocalMode]);

  const canViewSalesSection = canAccessView(
    'phase3_sales',
    userProfile?.role,
    permissions,
    isLocalMode,
  );
  const canViewImportsSection = canAccessView(
    'phase2_imports',
    userProfile?.role,
    permissions,
    isLocalMode,
  );
  const canViewMovementsSection = canAccessView(
    'movements',
    userProfile?.role,
    permissions,
    isLocalMode,
  );

  const roleScopedSales = useMemo(() => {
    if (!userProfile?.isActive) return [];
    if (userProfile.role === UserRole.SALESPERSON) {
      return sales.filter(
        (s) => s.soldByUid === userProfile.uid || s.registeredByUid === userProfile.uid,
      );
    }
    return canViewSalesSection ? sales : [];
  }, [sales, userProfile?.isActive, userProfile?.role, userProfile?.uid, canViewSalesSection]);

  const financialSummary = useMemo(() => {
    const base = computeFinancialSummary({
      sales: canViewSalesSection || permissions.canViewFinance ? roleScopedSales : [],
      importOrders: permissions.canViewFinance ? importOrders : [],
      expenses: permissions.canViewFinance ? expenses : [],
      ledgerEntries: permissions.canViewFinance ? ledgerEntries : [],
      customers: permissions.canViewFinance ? customers : [],
      suppliers: permissions.canViewFinance ? suppliers : [],
    });
    const merged =
      supabaseEnabled && !isLocalMode && journalSummaryOverride
        ? { ...base, ...journalSummaryOverride }
        : base;
    if (!permissions.canViewFinance) {
      return {
        ...merged,
        cogsEtb: 0,
        grossProfitEtb: 0,
        netProfitEtb: 0,
        totalImportCostEtb: 0,
        totalExpensesEtb: 0,
        accountsPayableEtb: 0,
        cashBalanceEtb: 0,
        bankBalanceEtb: 0,
        taxCollectedEtb: 0,
      };
    }
    return merged;
  }, [
    permissions.canViewFinance,
    canViewSalesSection,
    roleScopedSales,
    importOrders,
    expenses,
    ledgerEntries,
    customers,
    suppliers,
    supabaseEnabled,
    isLocalMode,
    journalSummaryOverride,
  ]);

  const existingSerialSet = useMemo(
    () => new Set(serialUnits.map((u) => u.serialNumber.toUpperCase())),
    [serialUnits],
  );

  // Load Owner / Role-scoped Dashboard payload cleanly (cached briefly on Supabase)
  useEffect(() => {
    if (!userProfile?.isActive || userProfile.mustChangePassword || mfaGateRequired) {
      return;
    }
    let active = true;
    const loadDashboard = async () => {
      if (isLocalMode || !supabaseEnabled) {
        const localPayload = buildLocalOwnerDashboard({
          role: userProfile.role,
          userId: userProfile.uid,
          period: dashboardPeriod,
          products,
          serialUnits,
          sales: roleScopedSales,
          importOrders: canViewImportsSection ? importOrders : [],
          expenses: permissions.canViewFinance ? expenses : [],
          financialSummary,
          auditLogs: permissions.canViewAuditLogs ? auditLogs : [],
          warrantyAlerts: phase4Alerts,
          lastBackupAt: financialSettings.lastBackupAt,
        });
        if (active) setOwnerDashboard(localPayload);
        return;
      }

      setDashboardLoading(true);
      try {
        const remote = await fetchOwnerDashboardSupabase({
          userId: userProfile.uid,
          role: userProfile.role,
          period: dashboardPeriod,
        });
        if (active) setOwnerDashboard(remote);
      } catch {
        // Keep last valid dashboard snapshot on transient failure
      } finally {
        if (active) setDashboardLoading(false);
      }
    };
    void loadDashboard();
    return () => {
      active = false;
    };
  }, [
    userProfile?.uid,
    userProfile?.role,
    userProfile?.isActive,
    userProfile?.mustChangePassword,
    mfaGateRequired,
    dashboardPeriod,
    isLocalMode,
    supabaseEnabled,
    products,
    serialUnits,
    sales,
    importOrders,
    expenses,
    financialSummary,
    auditLogs,
    phase4Alerts,
    financialSettings.lastBackupAt,
  ]);

  const persistLocalWorkspaceMutation = useCallback(
    async (
      mutate: (ws: LocalWorkspaceData) => LocalWorkspaceData,
      nextActiveUser?: UserProfile | null,
      countAsPendingPush = true,
    ) => {
      const base = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (!base) {
        throw new Error('LOCAL_WORKSPACE_MISSING');
      }
      const mutated = mutate(base);
      const nextWs = countAsPendingPush ? markWorkspacePendingPush(mutated) : mutated;
      await saveLocalWorkspace(nextWs);
      const resolvedUser =
        nextActiveUser !== undefined
          ? nextActiveUser
          : nextWs.users.find((u) => u.uid === userProfile?.uid) ?? userProfile;
      applyLocalWorkspaceToState(nextWs, resolvedUser);
    },
    [applyLocalWorkspaceToState, userProfile],
  );

  const handleSetLanguage = async (next: Language) => {
    onSelectLanguage(next);
    if (isLocalModeRef.current && localWorkspaceRef.current) {
      await persistLocalWorkspaceMutation(
        (ws) => ({
          ...ws,
          language: next,
          users: userProfile
            ? ws.users.map((u) =>
                u.uid === userProfile.uid
                  ? { ...u, preferredLanguage: next, updatedAt: new Date().toISOString() }
                  : u,
              )
            : ws.users,
        }),
        undefined,
        false,
      ).catch(() => {});
      return;
    }
    if (userProfile && supabaseEnabled && !isLocalModeRef.current) {
      try {
        await updateSupabaseUserLanguage(userProfile.uid, next);
      } catch {
        // non-blocking preference sync
      }
    }
  };

  const handleToggleLanguage = async () => {
    const next: Language = language === 'en' ? 'am' : 'en';
    await handleSetLanguage(next);
  };

  const handleSignIn = async (email: string, password: string, rememberMe: boolean) => {
    setAuthErrorKey(null);
    const rate = checkClientLoginRateLimit(email);
    if (rate.locked) {
      setLoginCooldownSec(rate.retryAfterSec);
      setAuthErrorKey('errLoginRateLimited');
      return;
    }

    setSigningIn(true);
    try {
      const localWs = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (
        !(supabaseEnabled && legacyModesDisabledRef.current) &&
        (isLocalModeRef.current ||
          (localWs && localWs.activeMode === 'local' && localWs.company?.isConfigured))
      ) {
        const profile = await authenticateLocalUser(localWs!, email, password);
        recordClientLoginAttempt(email, true);
        setLoginCooldownSec(0);
        const updatedWs: LocalWorkspaceData = {
          ...localWs!,
          currentUserId: profile.uid,
          updatedAt: new Date().toISOString(),
        };
        await saveLocalWorkspace(updatedWs);
        writeLocalSessionUid(profile.uid, rememberMe);
        applyLocalWorkspaceToState(updatedWs, profile);
        onSessionAuthenticated?.();
        setConnectionOk(true);
        navigatePath('/', true);
        return;
      }

      if (!supabaseEnabled) {
        throw new Error('SUPABASE_NOT_CONFIGURED');
      }

      const profile = await signInWithSupabaseIdentifier(email, password);
      recordClientLoginAttempt(email, true);
      setLoginCooldownSec(0);
      setUserProfile(profile);
      onSessionAuthenticated?.();

      if (profile.isActive && roleRequiresMfa(profile.role)) {
        const mfa = await getSupabaseMfaState().catch(() => null);
        if (!mfa || mfa.currentLevel !== 'aal2') {
          setMfaGateRequired(true);
          navigatePath('/', true);
          return;
        }
      }
      setMfaGateRequired(false);
      navigatePath('/', true);
      if (profile.isActive && !profile.mustChangePassword) {
        await refreshSupabaseData(profile);
      }
    } catch (err) {
      const attempt = recordClientLoginAttempt(email, false);
      if (attempt.locked) {
        setLoginCooldownSec(attempt.retryAfterSec);
      }
      const mapped = mapSupabaseAuthError(err);
      const nonEnumeratingKey: TranslationKey =
        mapped === 'errAccountNotProvisioned' ||
        mapped === 'errAccountDeactivated' ||
        mapped === 'errInvalidEmail' ||
        mapped === 'errAuthGeneric'
          ? 'errInvalidCredentials'
          : mapped;
      setAuthErrorKey(nonEnumeratingKey);
    } finally {
      setSigningIn(false);
    }
  };

  const handleSwitchToCloudSignIn = async () => {
    clearLocalSessionUid();
    await setLocalModeActiveFlag(false);
    setUsersNotice(null);
    setUserProfile(null);
    setCompanyProfile(createDefaultCompanyProfile());
    setProducts([]);
    setSerialUnits([]);
    setMovements([]);
    setUsersDir([]);
    invalidateDashboardCache();
    setOwnerDashboard(null);
    setSuppliers([]);
    setImportOrders([]);
    setCustomers([]);
    setSales([]);
    setExpenses([]);
    setLedgerEntries([]);
    setFinancialSettings(createDefaultFinancialSettings());
    setAuditLogs([]);
    setJournalSummaryOverride(null);
    setLcExpiryAlerts([]);
    setSyncModalOpen(false);
    setAuthErrorKey(null);
    isLocalModeRef.current = false;
    setIsLocalMode(false);
    setAuthReady(!supabaseEnabled);
    navigatePath('/signin', true);
  };

  const handleSwitchToLocalMode = async () => {
    if (supabaseEnabled && legacyModesDisabledRef.current) return;
    const existing = localWorkspaceRef.current ?? (await loadLocalWorkspace());
    if (!existing || !existing.company?.isConfigured) return;
    const updated: LocalWorkspaceData = {
      ...existing,
      activeMode: 'local',
    };
    await saveLocalWorkspace(updated);
    if (supabaseEnabled) {
      await signOutSupabase().catch(() => {});
    }
    clearLocalSessionUid();
    setAuthErrorKey(null);
    applyLocalWorkspaceToState(updated, null);
    setConnectionOk(true);
    setAuthReady(true);
    navigatePath('/signin', true);
  };

  const handleRefreshCloudNow = async () => {
    if (userProfile && supabaseEnabled) {
      await refreshAllData(userProfile);
      setLastCloudSyncAt(new Date().toISOString());
    }
  };

  const handleRefreshAccountStatus = async () => {
    if (isLocalModeRef.current && userProfile) {
      const ws = await loadLocalWorkspace();
      const matched = ws?.users.find((u) => u.uid === userProfile.uid) ?? null;
      if (ws && matched) {
        applyLocalWorkspaceToState(ws, matched);
      }
      return;
    }
    if (!supabaseEnabled) return;
    const { data, error } = await getSupabaseClient().auth.getUser();
    if (error || !data.user) return;
    const profile = await fetchSupabaseProfile(data.user.id);
    if (!profile) return;
    setUserProfile(profile);
    if (profile.isActive && !profile.mustChangePassword) {
      await refreshSupabaseData(profile);
    }
  };

  const handleSendPasswordReset = async (email: string) => {
    const localWs = localWorkspaceRef.current ?? (await loadLocalWorkspace());
    if (
      !(supabaseEnabled && legacyModesDisabledRef.current) &&
      (isLocalModeRef.current ||
        (localWs && localWs.activeMode === 'local' && localWs.company?.isConfigured))
    ) {
      throw new Error('LOCAL_PASSWORD_RESET_UNSUPPORTED');
    }
    if (!supabaseEnabled) {
      throw new Error('SUPABASE_NOT_CONFIGURED');
    }
    await sendSupabasePasswordReset(email);
  };

  const handleSignOut = async () => {
    const uid = userProfile?.uid;
    explicitSignOutRef.current = true;
    activeSessionPinRef.current = null;
    setPinOverlayMode(null);
    setMfaGateRequired(false);
    setOneTimeCredentialHandoff(null);

    const resetAllState = () => {
      setUsersNotice(null);
      setUserProfile(null);
      setCompanyProfile(createDefaultCompanyProfile());
      setProducts([]);
      setSerialUnits([]);
      setMovements([]);
      setUsersDir([]);
      invalidateDashboardCache();
      setOwnerDashboard(null);
      setSuppliers([]);
      setImportOrders([]);
      setCustomers([]);
      setSales([]);
      setExpenses([]);
      setLedgerEntries([]);
      setFinancialSettings(createDefaultFinancialSettings());
      setAuditLogs([]);
      setOfflineDrafts([]);
      setOfflineClaimDrafts([]);
      setOfflineServiceDrafts([]);
      setPhase4Warranties([]);
      setPhase4Claims([]);
      setPhase4Services([]);
      setPhase4DeliveryNotes([]);
      setPhase4Alerts(null);
      setJournalSummaryOverride(null);
      setLcExpiryAlerts([]);
      onSessionCleared?.();
      navigatePath('/', true);
      setTimeout(() => {
        explicitSignOutRef.current = false;
      }, 100);
    };
    if (isLocalModeRef.current) {
      clearLocalSessionUid();
      resetAllState();
      return;
    }
    if (uid) clearPinCacheForUser(uid);
    if (supabaseEnabled) {
      await signOutSupabase().catch(() => {});
    }
    resetAllState();
  };

  const handleCompleteInitialSetup = async (payload: CompleteFirstTimeSetupPayload) => {
    if (!supabaseEnabled) {
      throw new Error('SUPABASE_NOT_CONFIGURED');
    }
    setupCompletingRef.current = true;
    try {
      const profile = await bootstrapCompanyViaEdgeFunction({
        companyName: payload.companyName,
        companyEmail: payload.companyEmail ?? '',
        phone: payload.phone ?? '',
        address: payload.address ?? '',
        adminDisplayName: payload.adminDisplayName,
        adminEmail: payload.adminEmail,
        adminPassword: payload.adminPassword,
        preferredLanguage: payload.preferredLanguage,
      });
      setIsLocalMode(false);
      setUserProfile(profile);
      onSessionAuthenticated?.();
      setOrgConfigured(true);
      setActiveView('dashboard');
      navigatePath('/', true);
      if (roleRequiresMfa(profile.role)) {
        const mfa = await getSupabaseMfaState().catch(() => null);
        if (!mfa || mfa.currentLevel !== 'aal2') {
          setMfaGateRequired(true);
          return;
        }
      }
      await refreshSupabaseData(profile);
    } finally {
      setupCompletingRef.current = false;
    }
  };

  const handleSeedCatalog = async () => {
    if (!userProfile || !isLocalModeRef.current) return;
    setSeeding(true);
    try {
      await persistLocalWorkspaceMutation((ws) => {
        const res = applyLocalSeedStarterCatalog(ws, userProfile);
        return res.workspace;
      });
    } finally {
      setSeeding(false);
    }
  };

  const runSeedSampleCompany = async (rethrow = false) => {
    if (!userProfile || userProfile.role !== UserRole.SUPER_ADMIN) {
      return;
    }
    if (isLocalModeRef.current) {
      setSeeding(true);
      setSampleSeedNotice(null);
      setSampleSeedError(null);
      try {
        let wasSeeded = false;
        await persistLocalWorkspaceMutation((ws) => {
          const res = applyLocalSeedSampleCompany(ws, userProfile);
          wasSeeded = res.seeded;
          return res.workspace;
        });
        setSampleSeedNotice(
          t(language, wasSeeded ? 'sampleCompanyLoadedNotice' : 'sampleCompanyAlreadyLoaded'),
        );
      } catch (err) {
        setSampleSeedError(formatPhase2Error(err, language));
        if (rethrow) throw err;
      } finally {
        setSeeding(false);
      }
      return;
    }
    if (!supabaseEnabled) {
      return;
    }
    setSeeding(true);
    setSampleSeedNotice(null);
    setSampleSeedError(null);
    try {
      const res = await seedSupabaseSampleCompanyData();
      invalidateDashboardCache();
      await refreshSupabaseData(userProfile);
      try {
        const freshDashboard = await fetchOwnerDashboardSupabase({
          userId: userProfile.uid,
          role: userProfile.role,
          period: dashboardPeriod,
          forceRefresh: true,
        });
        setOwnerDashboard(freshDashboard);
      } catch {
        // Effect will also re-sync dashboard on state update
      }
      setSampleSeedNotice(
        t(language, res.alreadyLoaded ? 'sampleCompanyAlreadyLoaded' : 'sampleCompanyLoadedNotice'),
      );
    } catch (err) {
      setSampleSeedError(formatPhase2Error(err, language));
      if (rethrow) throw err;
    } finally {
      setSeeding(false);
    }
  };

  const handleSeedSampleCompany = () => runSeedSampleCompany(false);

  const handleRegisterProduct = async (payload: RegisterProductPayload) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) => {
        const next = applyLocalProductRegistration(ws, userProfile, payload);
        return { ...ws, ...next, updatedAt: new Date().toISOString() };
      });
      return;
    }
    if (!supabaseEnabled) return;
    await registerProductSupabase(payload);
    await refreshSupabaseData(userProfile);
  };

  const handleSaveCompanyProfile = async (payload: SaveCompanyProfilePayload) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) => {
        const next = applyLocalCompanyUpdate(ws.auditLogs, userProfile, payload);
        return {
          ...ws,
          company: next.company,
          auditLogs: next.auditLogs,
          updatedAt: new Date().toISOString(),
        };
      });
      return;
    }
    if (!supabaseEnabled) return;
    const updated = await updateSupabaseCompanyProfile(userProfile.uid, payload);
    setCompanyProfile(updated);
    setOrgConfigured(true);
    await refreshSupabaseData(userProfile);
  };

  const handleEditProduct = async (
    product: Product,
    updates: Pick<
      Product,
      | 'name'
      | 'brand'
      | 'modelNumber'
      | 'equipmentType'
      | 'category'
      | 'specifications'
      | 'powerKva'
      | 'fuelType'
      | 'manufacturer'
      | 'purchaseCostEtb'
      | 'sellingPriceEtb'
      | 'minStockLevel'
      | 'imageUrl'
      | 'defaultWarrantyMonths'
      | 'serviceIntervalMonths'
      | 'serviceIntervalHours'
      | 'weightKg'
    >,
  ) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) => {
        const next = applyLocalProductUpdate(ws, userProfile, product, updates);
        return { ...ws, ...next, updatedAt: new Date().toISOString() };
      });
      return;
    }
    if (!supabaseEnabled) return;
    await updateProductSupabase(userProfile.role, product, updates);
    await refreshSupabaseData(userProfile);
  };

  const handleStockOperation = async (payload: ExecuteStockMovementPayload) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) => {
        const next = applyLocalStockOperation(ws, userProfile, payload);
        return { ...ws, ...next, updatedAt: new Date().toISOString() };
      });
      return;
    }
    if (!supabaseEnabled) return;
    await executeStockMovementSupabase(payload);
    await refreshSupabaseData(userProfile);
  };

  const handleCreateEmployee = async (payload: ExtendedCreateEmployeePayload) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      const base = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (!base) throw new Error('LOCAL_WORKSPACE_MISSING');
      const created = await applyLocalCreateEmployee(base, userProfile, payload);
      const nextWs = markWorkspacePendingPush(created.workspace);
      await saveLocalWorkspace(nextWs);
      applyLocalWorkspaceToState(nextWs, userProfile);
      const shownPw =
        created.temporaryPassword ||
        (payload.setupMode === 'initial_password' ? payload.initialPassword : null);
      if (shownPw) {
        setOneTimeCredentialHandoff({
          displayName: payload.displayName,
          contact: payload.email || payload.phone || '',
          role: payload.role,
          temporaryPassword: shownPw,
        });
      }
      setUsersNotice(t(language, 'empCreatedSuccess'));
      return;
    }
    if (!supabaseEnabled) return;
    const created = await createStaffViaEdgeFunction({
      displayName: payload.displayName,
      email: payload.email || undefined,
      phone: payload.phone,
      role: payload.role,
      department: payload.department,
      setupMode: payload.setupMode,
      initialPassword: payload.initialPassword,
      preferredLanguage: language,
    });
    if (created.temporaryPassword) {
      setOneTimeCredentialHandoff({
        displayName: payload.displayName,
        contact: payload.email || payload.phone || '',
        role: payload.role,
        temporaryPassword: created.temporaryPassword,
      });
    }
    setUsersNotice(t(language, 'empCreatedSuccess'));
    await refreshSupabaseData(userProfile);
  };

  const handleUpdateUserRole = async (
    targetUser: UserProfile,
    role: UserRole,
    department: string,
    isActive: boolean,
  ) => {
    if (!userProfile) return;
    const check = canModifyTargetUser({
      actorUid: userProfile.uid,
      actorRole: userProfile.role,
      actorIsActive: userProfile.isActive,
      targetUid: targetUser.uid,
      targetEmail: targetUser.email,
      targetRole: targetUser.role,
      targetCreatedByUid: targetUser.createdByUid,
    });
    if (!check.allowed) {
      const errKey =
        check.code === 'CANNOT_MODIFY_SELF'
          ? 'errCannotModifySelf'
          : check.code === 'CANNOT_MODIFY_BOOTSTRAP_ADMIN'
            ? 'errCannotModifyBootstrapAdmin'
            : 'errNoPermission';
      throw new Error(t(language, errKey));
    }
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) =>
        applyLocalUpdateEmployee(ws, userProfile, targetUser, role, department, isActive),
      );
      return;
    }
    if (!supabaseEnabled) return;
    await updateStaffRoleStatusViaEdgeFunction({
      targetUid: targetUser.uid,
      role,
      department,
      isActive,
    });
    await refreshSupabaseData(userProfile);
  };

  const handleResetEmployeeAccess = async (targetUser: UserProfile): Promise<string | void> => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      const base = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (!base) throw new Error('LOCAL_WORKSPACE_MISSING');
      const res = await applyLocalResetEmployeeAccess(base, userProfile, targetUser);
      const nextWs = markWorkspacePendingPush(res.workspace);
      await saveLocalWorkspace(nextWs);
      applyLocalWorkspaceToState(nextWs, userProfile);
      return res.temporaryPassword;
    }
    if (!supabaseEnabled) return;
    const tempPw = await resetStaffPasswordViaEdgeFunction(targetUser.uid);
    await refreshSupabaseData(userProfile);
    return tempPw;
  };

  const handleChangePassword = async (newPassword: string) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      const base = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (!base) throw new Error('LOCAL_WORKSPACE_MISSING');
      const nextWs = markWorkspacePendingPush(
        await applyLocalPasswordChange(base, userProfile, newPassword),
      );
      await saveLocalWorkspace(nextWs);
      const updatedUser =
        nextWs.users.find((u) => u.uid === userProfile.uid) ?? {
          ...userProfile,
          mustChangePassword: false,
        };
      applyLocalWorkspaceToState(nextWs, updatedUser);
      return;
    }
    if (!supabaseEnabled) return;
    await completeSupabasePasswordChange(userProfile.uid, newPassword);
    const updatedProfile = { ...userProfile, mustChangePassword: false };
    setUserProfile(updatedProfile);
    if (!mfaGateRequired) {
      await refreshSupabaseData(updatedProfile);
    }
  };

  const handleExportLocalBackup = () => {
    const ws = localWorkspaceRef.current;
    if (!ws) return;
    const blob = new Blob([JSON.stringify(ws, null, 2)], { type: 'application/json' });
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = url;
    link.download = `beu-erp-backup-${new Date().toISOString().slice(0, 10)}.json`;
    document.body.appendChild(link);
    link.click();
    document.body.removeChild(link);
    URL.revokeObjectURL(url);
  };

  const handleImportLocalBackup = async (rawJson: string): Promise<boolean> => {
    if (supabaseEnabled && legacyModesDisabledRef.current) return false;
    const parsed = parseLocalWorkspaceBackup(rawJson);
    if (!parsed) return false;
    const flagged = markWorkspacePendingPush(parsed);
    await saveLocalWorkspace(flagged);
    const matchedUser =
      flagged.users.find(
        (u) => u.uid === userProfile?.uid || u.email.toLowerCase() === userProfile?.email.toLowerCase(),
      ) ??
      flagged.users[0] ??
      userProfile;
    if (matchedUser) {
      writeLocalSessionUid(matchedUser.uid, true);
    }
    applyLocalWorkspaceToState(flagged, matchedUser ?? null);
    return true;
  };

  const handleCreateSupplier = async (input: {
    name: string;
    country: string;
    contactPerson: string;
    phone: string;
    email: string;
    currency: ImportCurrency;
    paymentTerms: string;
  }) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) => applyLocalCreateSupplier(ws, userProfile, input));
      return;
    }
    if (!supabaseEnabled) return;
    await createSupplierSupabase(input);
    await refreshSupabaseData(userProfile);
  };

  const handleCreateImportOrder = async (input: {
    supplierId: string;
    currency: ImportCurrency;
    exchangeRateToEtb: number;
    freightCostEtb: number;
    customsDutyEtb: number;
    otherCostsEtb: number;
    warehouseLocation: string;
    notes?: string;
    items: Array<{ productId: string; quantity: number; unitForeignCost: number }>;
  }) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) => applyLocalCreateImportOrder(ws, userProfile, input));
      return;
    }
    if (!supabaseEnabled) return;
    await createImportOrderSupabase(input);
    await refreshSupabaseData(userProfile);
  };

  const handleAdvanceImportStatus = async (
    orderId: string,
    nextStatus: Exclude<ImportOrderStatus, 'Received'>,
  ) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) =>
        applyLocalAdvanceImportStatus(ws, userProfile, orderId, nextStatus),
      );
      return;
    }
    if (!supabaseEnabled) return;
    await advanceImportOrderStatusSupabase(orderId, nextStatus);
    await refreshSupabaseData(userProfile);
  };

  const handleReceiveImportOrder = async (
    orderId: string,
    serialsByProductId: Record<string, string[]>,
  ) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) =>
        applyLocalReceiveImportOrder(ws, userProfile, orderId, serialsByProductId),
      );
      return;
    }
    if (!supabaseEnabled) return;
    await receiveImportOrderSupabase(orderId, serialsByProductId);
    await refreshSupabaseData(userProfile);
  };

  const handleRecordImportPayment = async (
    orderId: string,
    amountEtb: number,
    account: FinancialAccount,
    reference?: string,
    paymentDate?: string,
  ) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) =>
        applyLocalRecordImportPayment(ws, userProfile, orderId, amountEtb, account, reference),
      );
      return;
    }
    if (!supabaseEnabled) return;
    await recordImportPaymentSupabase({
      poId: orderId,
      amountEtb,
      account,
      reference,
      paymentDate,
    });
    await refreshSupabaseData(userProfile);
  };

  const handleCreateCustomer = async (input: {
    name: string;
    customerType: CustomerType;
    tinNumber: string;
    phone: string;
    email: string;
    address: string;
    creditLimitEtb?: number;
  }): Promise<Customer | void> => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      const base = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (!base) throw new Error('LOCAL_WORKSPACE_MISSING');
      const res = applyLocalCreateCustomer(base, userProfile, input);
      const nextWs = markWorkspacePendingPush(res.workspace);
      await saveLocalWorkspace(nextWs);
      applyLocalWorkspaceToState(nextWs, userProfile);
      return res.customer;
    }
    if (!supabaseEnabled) return;
    await createCustomerSupabase(input);
    await refreshSupabaseData(userProfile);
  };

  const handleCreateSale = async (input: {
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
  }) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation(
        (ws) => applyLocalCreateSale(ws, userProfile, input).workspace,
      );
      return;
    }
    if (!supabaseEnabled) return;
    const draft = await saveSaleDraftSupabase({
      docType: input.docType,
      customerId: input.customerId,
      soldByUid: input.soldByUid,
      applyTax: input.applyTax,
      discountPercent: input.discountPercent ?? 0,
      notes: input.notes,
      reserveSerials: input.docType === 'Quotation',
      items: input.items,
    });
    if (input.docType === 'Invoice') {
      await finalizeInvoiceSupabase({
        draftId: draft.id,
        initialPaidEtb: input.initialPaidEtb,
        paymentAccount: input.paymentAccount,
      });
    }
    await refreshSupabaseData(userProfile);
  };

  const handleSaveServerDraft = async (input: {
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
  }) => {
    if (!userProfile || !supabaseEnabled || isLocalModeRef.current) return;
    await saveSaleDraftSupabase(input);
    await refreshSupabaseData(userProfile);
  };

  const handleFinalizeDraft = async (
    draftId: string,
    initialPaidEtb: number,
    account: FinancialAccount,
    reference?: string,
  ) => {
    if (!userProfile || !supabaseEnabled || isLocalModeRef.current) return;
    await finalizeInvoiceSupabase({
      draftId,
      initialPaidEtb,
      paymentAccount: account,
      reference,
    });
    await refreshSupabaseData(userProfile);
  };

  const handleApproveDiscount = async (saleId: string) => {
    if (!userProfile || !supabaseEnabled || isLocalModeRef.current) return;
    await approveSaleDiscountSupabase(saleId);
    await refreshSupabaseData(userProfile);
  };

  const handleIssueCreditNote = async (
    saleId: string,
    reason: string,
    refundAccount: FinancialAccount,
    restock: boolean,
  ) => {
    if (!userProfile || !supabaseEnabled || isLocalModeRef.current) return;
    await issueCreditNoteSupabase({
      saleId,
      reason,
      refundAccount,
      restock,
    });
    await refreshSupabaseData(userProfile);
  };

  const handleExpireStaleReservations = async (): Promise<number> => {
    if (!userProfile || !supabaseEnabled || isLocalModeRef.current) return 0;
    const count = await expireStaleReservationsSupabase();
    await refreshSupabaseData(userProfile);
    return count;
  };

  const handleSaveOfflineDraft = async (
    draftInput: Omit<OfflineSaleDraft, 'id' | 'createdAt' | 'updatedAt'>,
  ) => {
    if (!userProfile) return;
    const nowIso = new Date().toISOString();
    const id =
      typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
        ? crypto.randomUUID()
        : `draft-${Date.now()}`;
    const next = await enqueueOfflineDraft(
      userProfile.uid,
      { ...draftInput, id, createdAt: nowIso, updatedAt: nowIso },
      activeSessionPinRef.current ?? undefined,
    );
    setOfflineDrafts(next);
  };

  const handleUploadOfflineDrafts = async () => {
    if (!userProfile || !supabaseEnabled || isLocalModeRef.current) return;
    for (const draft of offlineDrafts) {
      await saveSaleDraftSupabase({
        docType: draft.docType,
        customerId: draft.customerId,
        soldByUid: draft.soldByUid,
        applyTax: draft.applyTax,
        discountPercent: draft.discountPercent,
        notes: draft.notes,
        reserveSerials: draft.docType === 'Quotation',
        idempotencyKey: draft.id,
        items: draft.items.map((it) => ({
          productId: it.productId,
          quantity: it.quantity,
          unitPriceEtb: it.unitPriceEtb,
          serialNumbers: it.serialNumbers,
        })),
      });
      const remaining = await removeOfflineDraft(
        userProfile.uid,
        draft.id,
        activeSessionPinRef.current ?? undefined,
      );
      setOfflineDrafts(remaining);
    }
    await refreshSupabaseData(userProfile);
  };

  const handleDiscardOfflineDraft = async (draftId: string) => {
    if (!userProfile) return;
    const next = await removeOfflineDraft(
      userProfile.uid,
      draftId,
      activeSessionPinRef.current ?? undefined,
    );
    setOfflineDrafts(next);
  };

  const handleSaveOfflineClaimDraft = async (
    draftInput: Omit<OfflineWarrantyClaimDraft, 'id' | 'idempotencyKey' | 'createdAt' | 'updatedAt'>,
  ) => {
    if (!userProfile) return;
    const nowIso = new Date().toISOString();
    const id =
      typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
        ? crypto.randomUUID()
        : `claim-${Date.now()}`;
    const next = await enqueueOfflineWarrantyClaimDraft(
      userProfile.uid,
      { ...draftInput, id, idempotencyKey: id, createdAt: nowIso, updatedAt: nowIso },
      activeSessionPinRef.current ?? undefined,
    );
    setOfflineClaimDrafts(next);
  };

  const handleDiscardOfflineClaimDraft = async (draftId: string) => {
    if (!userProfile) return;
    const next = await removeOfflineWarrantyClaimDraft(
      userProfile.uid,
      draftId,
      activeSessionPinRef.current ?? undefined,
    );
    setOfflineClaimDrafts(next);
  };

  const handleSaveOfflineServiceDraft = async (
    draftInput: Omit<OfflineServiceDraft, 'id' | 'idempotencyKey' | 'createdAt' | 'updatedAt'>,
  ) => {
    if (!userProfile) return;
    const nowIso = new Date().toISOString();
    const id =
      typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
        ? crypto.randomUUID()
        : `srv-${Date.now()}`;
    const next = await enqueueOfflineServiceDraft(
      userProfile.uid,
      { ...draftInput, id, idempotencyKey: id, createdAt: nowIso, updatedAt: nowIso },
      activeSessionPinRef.current ?? undefined,
    );
    setOfflineServiceDrafts(next);
  };

  const handleDiscardOfflineServiceDraft = async (draftId: string) => {
    if (!userProfile) return;
    const next = await removeOfflineServiceDraft(
      userProfile.uid,
      draftId,
      activeSessionPinRef.current ?? undefined,
    );
    setOfflineServiceDrafts(next);
  };

  const handleSyncOfflinePhase4Drafts = async () => {
    if (!userProfile || !supabaseEnabled || isLocalModeRef.current) return;
    for (const claim of offlineClaimDrafts) {
      await createWarrantyClaimSupabase({
        serialId: claim.serialId,
        issueDescription: claim.issueDescription,
        idempotencyKey: claim.idempotencyKey,
      });
      const remaining = await removeOfflineWarrantyClaimDraft(
        userProfile.uid,
        claim.id,
        activeSessionPinRef.current ?? undefined,
      );
      setOfflineClaimDrafts(remaining);
    }
    for (const srv of offlineServiceDrafts) {
      await recordServiceSupabase({
        serialId: srv.serialId,
        serviceType: srv.serviceType,
        serviceDate: srv.serviceDate,
        runningHours: srv.runningHours ?? null,
        technicianUid: userProfile.uid,
        technicianName: srv.technicianName,
        workDescription: srv.workDescription,
        spareParts: [],
        isWarrantyCovered: srv.isWarrantyCovered,
        chargeAmountEtb: srv.chargeAmountEtb,
        createInvoiceDraft: srv.createInvoiceDraft,
        idempotencyKey: srv.idempotencyKey,
      });
      const remaining = await removeOfflineServiceDraft(
        userProfile.uid,
        srv.id,
        activeSessionPinRef.current ?? undefined,
      );
      setOfflineServiceDrafts(remaining);
    }
    await refreshSupabaseData(userProfile);
  };

  const handleConvertQuotation = async (
    quotationId: string,
    serialsByProductId: Record<string, string[]>,
  ) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation(
        (ws) => applyLocalConvertQuotationToInvoice(ws, userProfile, quotationId, serialsByProductId).workspace,
      );
      return;
    }
    if (!supabaseEnabled) return;
    const qt = sales.find((s) => s.id === quotationId && s.docType === 'Quotation');
    if (!qt) throw new Error('QUOTATION_NOT_FOUND');
    await saveSaleDraftSupabase({
      draftId: qt.id,
      docType: 'Quotation',
      customerId: qt.customerId,
      soldByUid: qt.soldByUid,
      applyTax: qt.taxRatePercent > 0,
      discountPercent: qt.discountPercent ?? 0,
      notes: qt.notes,
      reserveSerials: false,
      items: qt.items.map((it) => ({
        productId: it.productId,
        quantity: it.quantity,
        unitPriceEtb: it.unitPriceEtb,
        serialNumbers: serialsByProductId[it.productId] ?? it.serialNumbers ?? [],
      })),
    });
    await finalizeInvoiceSupabase({
      draftId: qt.id,
      initialPaidEtb: 0,
      paymentAccount: qt.paymentAccount || 'Bank',
    });
    await refreshSupabaseData(userProfile);
  };

  const handleRecordSalePayment = async (
    saleId: string,
    amountEtb: number,
    account: FinancialAccount,
    reference?: string,
    paymentDate?: string,
  ) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) =>
        applyLocalRecordSalePayment(ws, userProfile, saleId, amountEtb, account, reference),
      );
      return;
    }
    if (!supabaseEnabled) return;
    await recordSalePaymentSupabase({
      saleId,
      amountEtb,
      account,
      reference,
      paymentDate,
    });
    await refreshSupabaseData(userProfile);
  };

  const handleCreateExpense = async (input: {
    category: ExpenseCategory;
    description: string;
    amountEtb: number;
    paymentMethod: PaymentMethod;
    account: FinancialAccount;
    referenceCode?: string;
    incurredDate: string;
    expenseAccountCode?: string;
    vatInputEtb?: number;
  }) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) => applyLocalCreateExpense(ws, userProfile, input));
      return;
    }
    if (!supabaseEnabled) return;
    await createExpenseSupabase(input);
    await refreshSupabaseData(userProfile);
  };

  const handleUpdateFinancialSettings = async (
    vatRatePercent: number,
    periodLockBefore?: string | null,
    clearPeriodLock?: boolean,
    vatInputEnabled?: boolean,
    disableLegacyOfflineModes?: boolean,
  ) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) =>
        applyLocalUpdateFinancialSettings(ws, userProfile, vatRatePercent),
      );
      return;
    }
    if (!supabaseEnabled) return;
    const updated = await updateFinancialSettingsSupabase({
      vatRatePercent,
      periodLockBefore,
      clearPeriodLock,
      vatInputEnabled,
      disableLegacyOfflineModes,
    });
    setFinancialSettings(updated);
    const lockedLegacy = Boolean(updated.disableLegacyOfflineModes);
    setLegacyModesDisabled(lockedLegacy);
    if (lockedLegacy) {
      await setLocalModeActiveFlag(false).catch(() => {});
    }
    await refreshSupabaseData(userProfile);
  };

  if (!authReady || orgConfigured === null) {
    return (
      <>
        <div className="min-h-screen bg-[#0A0A0A] flex items-center justify-center p-6">
          <div className="text-center space-y-4">
            <BrandLogo size="splash" surface="dark" className="mx-auto" />
            <p className="text-sm font-medium text-neutral-300">{t(language, 'loadingSystem')}</p>
          </div>
        </div>
        <OfflineIndicator language={language} />
      </>
    );
  }

  const entryRoute = resolveEntryRoute({
    orgConfigured,
    isAuthenticated: Boolean(userProfile && userProfile.isActive),
    pathname,
  });

  const handleLockOrSetupPin = () => {
    if (!userProfile) return;
    if (pinEnabled) {
      setPinOverlayMode('unlock');
      if (supabaseEnabled && !isLocalModeRef.current) {
        void logSupabaseSecurityEvent(
          'PIN_LOCK_ACTIVATED',
          'session',
          userProfile.uid,
          'User manually locked workspace with App PIN',
        ).catch(() => {});
      }
    } else {
      setPinOverlayMode('setup');
    }
  };

  const handleSaveNewPin = async (pin: string) => {
    if (!userProfile) return;
    activeSessionPinRef.current = pin;
    await savePinEncryptedCache(userProfile.uid, pin, {
      profile: userProfile,
      company: companyProfile,
      products,
      serialUnits,
      movements,
      usersDir,
      suppliers,
      importOrders,
      customers,
      sales,
      expenses,
      ledgerEntries,
      financialSettings,
      auditLogs,
      updatedAt: new Date().toISOString(),
    });
    if (offlineDrafts.length > 0) {
      await saveOfflineDrafts(userProfile.uid, offlineDrafts, pin).catch(() => {});
    }
    setPinEnabled(true);
    setPinOverlayMode(null);
  };

  const handleUnlockWithPin = async (pin: string) => {
    if (!userProfile) return { ok: false };
    const result = await unlockPinEncryptedCache(userProfile.uid, pin);
    if (result.ok) {
      activeSessionPinRef.current = pin;
      const queued = await loadOfflineDrafts(userProfile.uid, pin).catch(() => []);
      setOfflineDrafts(queued);
      if (typeof navigator !== 'undefined' && navigator.onLine === false && result.data) {
        setCompanyProfile(result.data.company);
        setProducts(result.data.products);
        setSerialUnits(result.data.serialUnits);
        setMovements(result.data.movements);
        setUsersDir(result.data.usersDir);
        setSuppliers(result.data.suppliers ?? []);
        setImportOrders(result.data.importOrders ?? []);
        setCustomers(result.data.customers);
        setSales(result.data.sales);
        setExpenses(result.data.expenses ?? []);
        setLedgerEntries(result.data.ledgerEntries ?? []);
        setFinancialSettings(result.data.financialSettings);
        setAuditLogs(result.data.auditLogs);
      }
      setPinOverlayMode(null);
      return { ok: true };
    }
    if (result.wiped) {
      if (supabaseEnabled && !isLocalModeRef.current) {
        await logSupabaseSecurityEvent(
          'PIN_LOCKOUT_WIPE',
          'session',
          userProfile.uid,
          'Wiped local encrypted cache after 5 failed PIN attempts',
        ).catch(() => {});
      }
      await handleSignOut();
      return { ok: false, wiped: true, remainingAttempts: 0 };
    }
    return { ok: false, wiped: false, remainingAttempts: result.remainingAttempts };
  };

  if (!supabaseEnabled && !isLocalMode) {
    if (entryRoute === 'landing') {
      return (
        <PublicLandingPage
          language={language}
          onSelectLanguage={(lang) => void handleSetLanguage(lang)}
          onNavigateSignIn={() => navigatePath('/signin')}
        />
      );
    }

    return (
      <div className="min-h-screen bg-[#0A0A0A] text-white flex flex-col">
        <header className="h-16 px-6 lg:px-10 border-b border-white/10 flex items-center justify-between gap-4 bg-[#0A0A0A]">
          <div className="flex items-center gap-3 min-w-0">
            <BrandLogo size="header" surface="dark" />
            <span className="font-display font-bold text-base tracking-tight text-white truncate">
              BEU ERP
            </span>
          </div>

          <div className="flex items-center gap-2.5">
            <button
              type="button"
              onClick={() => navigatePath('/')}
              className="inline-flex items-center gap-1.5 px-3 py-2 text-xs font-semibold rounded-lg border border-white/15 bg-white/5 text-white hover:bg-white/15 transition-colors cursor-pointer"
            >
              <ArrowLeft className="w-3.5 h-3.5" />
              <span>{t(language, 'navBackHome')}</span>
            </button>
            <button
              type="button"
              onClick={() => void handleToggleLanguage()}
              aria-label={t(language, 'languageLabel')}
              className="inline-flex items-center gap-2 px-3.5 py-2 text-xs font-semibold rounded-lg border border-white/20 bg-white/5 text-white hover:bg-white/15 transition-colors cursor-pointer"
            >
              <Globe className="w-4 h-4 text-[#FACC15]" />
              <span>{t(language, 'switchLanguage')}</span>
            </button>
          </div>
        </header>

        <main className="flex-1 flex items-center justify-center p-6">
          <div className="bg-white text-[#0B0C0E] border border-neutral-200 rounded-2xl max-w-lg w-full p-7 shadow-2xl space-y-5">
            <div className="w-12 h-12 rounded-xl bg-amber-50 border border-amber-200 flex items-center justify-center">
              <AlertTriangle className="w-6 h-6 text-amber-600" />
            </div>

            <div>
              <h1 className="font-display text-xl font-bold text-[#0B0C0E]">
                {t(language, 'supabaseMissingConfigTitle')}
              </h1>
              <p className="text-sm text-neutral-600 mt-2 leading-relaxed">
                {t(language, 'supabaseMissingConfigDesc')}
              </p>
            </div>

            <div className="space-y-2">
              <div
                className={`flex items-center gap-2.5 px-3.5 py-2.5 rounded-lg border text-xs font-mono ${
                  supabaseConfig.missingUrl
                    ? 'bg-red-50 border-red-200 text-red-900'
                    : 'bg-emerald-50 border-emerald-200 text-emerald-900'
                }`}
              >
                {supabaseConfig.missingUrl ? (
                  <AlertTriangle className="w-4 h-4 text-red-600 shrink-0" />
                ) : (
                  <CheckCircle2 className="w-4 h-4 text-emerald-600 shrink-0" />
                )}
                <span>
                  {supabaseConfig.missingUrl
                    ? t(language, 'supabaseMissingUrlLabel')
                    : 'VITE_SUPABASE_URL ✓'}
                </span>
              </div>

              <div
                className={`flex items-center gap-2.5 px-3.5 py-2.5 rounded-lg border text-xs font-mono ${
                  supabaseConfig.missingAnonKey
                    ? 'bg-red-50 border-red-200 text-red-900'
                    : 'bg-emerald-50 border-emerald-200 text-emerald-900'
                }`}
              >
                {supabaseConfig.missingAnonKey ? (
                  <AlertTriangle className="w-4 h-4 text-red-600 shrink-0" />
                ) : (
                  <CheckCircle2 className="w-4 h-4 text-emerald-600 shrink-0" />
                )}
                <span>
                  {supabaseConfig.missingAnonKey
                    ? t(language, 'supabaseMissingAnonKeyLabel')
                    : 'VITE_SUPABASE_ANON_KEY ✓'}
                </span>
              </div>
            </div>

            <p className="text-xs text-neutral-600 bg-neutral-50 border border-neutral-200 rounded-lg p-3 leading-relaxed">
              {t(language, 'supabaseMissingConfigHint')}
            </p>
          </div>
        </main>
      </div>
    );
  }

  if (entryRoute === 'setup' && !orgConfigured) {
    return (
      <>
        <FirstTimeSetupWizard
          language={language}
          onToggleLanguage={handleToggleLanguage}
          onCompleteSetup={handleCompleteInitialSetup}
          onGoToLogin={() => navigatePath('/signin')}
          supabaseConfigured={supabaseEnabled}
          legacyModesDisabled={legacyModesDisabled}
        />
        <OfflineIndicator language={language} />
      </>
    );
  }

  if (!userProfile) {
    if (entryRoute === 'landing') {
      return (
        <PublicLandingPage
          language={language}
          onSelectLanguage={(lang) => void handleSetLanguage(lang)}
          onNavigateSignIn={() => navigatePath('/signin')}
        />
      );
    }

    return (
      <>
        <SignInScreen
          language={language}
          onSelectLanguage={(lang) => void handleSetLanguage(lang)}
          onSignIn={handleSignIn}
          onSendPasswordReset={handleSendPasswordReset}
          onNavigateHome={() => navigatePath('/')}
          signingIn={signingIn}
          authError={authErrorKey ? t(language, authErrorKey) : null}
          onClearError={() => setAuthErrorKey(null)}
          isLocalMode={isLocalMode}
          hasLocalWorkspace={hasLocalWorkspace}
          legacyModesDisabled={legacyModesDisabled}
          loginCooldownSec={loginCooldownSec}
          onSwitchToCloudSignIn={handleSwitchToCloudSignIn}
          onSwitchToLocalMode={legacyModesDisabled ? undefined : handleSwitchToLocalMode}
        />
        <OfflineIndicator language={language} isLocalMode={isLocalMode} />
      </>
    );
  }

  if (!userProfile.isActive) {
    return (
      <>
        <AccountStatusScreen
          language={language}
          company={companyProfile}
          onToggleLanguage={handleToggleLanguage}
          variant={userProfile.department === 'Pending Approval' ? 'pending_approval' : 'deactivated'}
          email={userProfile.email}
          onRefreshStatus={handleRefreshAccountStatus}
          onSignOut={handleSignOut}
        />
        <OfflineIndicator language={language} isLocalMode={isLocalMode} />
      </>
    );
  }

  if (userProfile.mustChangePassword) {
    return (
      <div className="min-h-screen bg-[#0A0A0A]">
        <ChangePasswordModal
          language={language}
          required={true}
          onSubmit={handleChangePassword}
        />
        <OfflineIndicator language={language} isLocalMode={isLocalMode} />
      </div>
    );
  }

  if (supabaseEnabled && !isLocalMode && mfaGateRequired) {
    return (
      <>
        <MfaGateScreen
          language={language}
          company={companyProfile}
          user={userProfile}
          onToggleLanguage={handleToggleLanguage}
          onMfaVerified={async () => {
            setMfaGateRequired(false);
            await refreshSupabaseData(userProfile);
          }}
          onSignOut={handleSignOut}
        />
        <OfflineIndicator language={language} />
      </>
    );
  }

  return (
    <div className="min-h-screen bg-[#F6F7F9] text-[#0B0C0E] flex">
      <Sidebar
        activeView={activeView}
        onSelectView={handleSelectView}
        language={language}
        user={userProfile}
        company={companyProfile}
        canManageCompany={permissions.canManageCompany}
        onOpenCompanySettings={() => setCompanyModalOpen(true)}
        onOpenChangePassword={() => setChangePasswordOpen(true)}
        onLockOrSetupPin={handleLockOrSetupPin}
        pinEnabled={pinEnabled}
        onSignOut={handleSignOut}
        mobileOpen={mobileMenuOpen}
        onCloseMobile={() => setMobileMenuOpen(false)}
        isLocalMode={isLocalMode}
        pendingOfflineSyncCount={pendingOfflineSyncCount}
        onOpenCloudSync={() => setSyncModalOpen(true)}
        permissions={permissions}
      />

      <div className="flex-1 flex flex-col min-w-0">
        <TopBar
          activeView={activeView}
          language={language}
          company={companyProfile}
          onToggleLanguage={handleToggleLanguage}
          onOpenMobileMenu={() => setMobileMenuOpen(true)}
          isLocalMode={isLocalMode}
          hasPendingCloudWrites={hasPendingCloudWrites}
          pendingOfflineSyncCount={pendingOfflineSyncCount}
          onOpenCloudSync={() => setSyncModalOpen(true)}
          pinEnabled={pinEnabled}
          onLockOrSetupPin={handleLockOrSetupPin}
        />

        {!isLocalMode && !connectionOk && (
          <div className="bg-amber-50 border-b border-amber-200 px-6 py-2.5 text-xs text-amber-900 font-medium">
            {t(language, 'connectionWarning')}
          </div>
        )}

        <main className="flex-1 p-4 sm:p-6 lg:p-8 max-w-[1400px] w-full mx-auto">
          {loadingData && products.length === 0 ? (
            <div className="space-y-4">
              <div className="h-8 w-56 bg-neutral-200 rounded animate-pulse" />
              <div className="grid grid-cols-1 sm:grid-cols-4 gap-4">
                {[1, 2, 3, 4].map((i) => (
                  <div key={i} className="h-28 bg-white border border-neutral-200 rounded-xl" />
                ))}
              </div>
            </div>
          ) : (
            <>
              {activeView === 'dashboard' && (
                <DashboardView
                  language={language}
                  company={companyProfile}
                  userRole={userProfile.role}
                  period={dashboardPeriod}
                  onChangePeriod={setDashboardPeriod}
                  dashboard={ownerDashboard}
                  loading={dashboardLoading}
                  onOpenDrilldown={(metric) => {
                    setDrilldownMetric(metric);
                    setActiveView('dashboard_drilldown');
                  }}
                  onNavigate={handleSelectView}
                  canSeedSampleCompany={
                    userProfile.role === UserRole.SUPER_ADMIN && (isLocalMode || supabaseEnabled)
                  }
                  seedingSample={seeding}
                  sampleNotice={sampleSeedNotice}
                  sampleError={sampleSeedError}
                  onSeedSampleCompany={() => void handleSeedSampleCompany()}
                />
              )}

              {activeView === 'stock_overview' && (
                <StockOverviewView
                  language={language}
                  company={companyProfile}
                  products={products}
                  serialUnits={serialUnits}
                  movements={canViewMovementsSection ? movements : []}
                  sales={roleScopedSales}
                  importOrders={canViewImportsSection ? importOrders : []}
                  financialSummary={
                    permissions.canViewFinance || canViewSalesSection
                      ? financialSummary
                      : undefined
                  }
                  warrantyAlerts={phase4Alerts}
                  lcAlerts={permissions.canViewFinance ? lcExpiryAlerts : []}
                  canViewPurchaseCosts={permissions.canViewPurchaseCosts}
                  canRegisterProduct={permissions.canRegisterProduct}
                  canViewImports={canViewImportsSection}
                  canViewSales={canViewSalesSection}
                  canViewFinance={permissions.canViewFinance}
                  canViewMovements={canViewMovementsSection}
                  supabaseMode={supabaseEnabled && !isLocalMode}
                  seeding={seeding}
                  onSeedCatalog={handleSeedCatalog}
                  canSeedSampleCompany={
                    userProfile.role === UserRole.SUPER_ADMIN && (isLocalMode || supabaseEnabled)
                  }
                  sampleNotice={sampleSeedNotice}
                  sampleError={sampleSeedError}
                  onSeedSampleCompany={() => void handleSeedSampleCompany()}
                  onOpenRegisterProduct={() => {
                    setEditingProduct(null);
                    setProductModalOpen(true);
                  }}
                  onQuickStockAction={(p) => setStockOpProduct(p)}
                  onNavigate={handleSelectView}
                />
              )}

              {activeView === 'dashboard_drilldown' &&
                canAccessView('dashboard_drilldown', userProfile.role, permissions, isLocalMode) && (
                  <DashboardDrilldownView
                    language={language}
                    metric={drilldownMetric}
                    period={dashboardPeriod}
                    supabaseMode={supabaseEnabled && !isLocalMode}
                    products={products}
                    sales={sales}
                    importOrders={importOrders}
                    expenses={expenses}
                    financialSummary={financialSummary}
                    onChangeMetric={setDrilldownMetric}
                    onChangePeriod={setDashboardPeriod}
                    onBack={() => setActiveView('dashboard')}
                  />
                )}

              {activeView === 'activity' &&
                canAccessView('activity', userProfile.role, permissions, isLocalMode) && (
                  <ActivityFeedView
                    language={language}
                    currentUser={userProfile}
                    supabaseMode={supabaseEnabled && !isLocalMode}
                    auditLogs={auditLogs}
                    usersDir={usersDir}
                    onBack={() => setActiveView('dashboard')}
                  />
                )}

              {activeView === 'inventory' && (
                <InventoryView
                  language={language}
                  products={products}
                  permissions={permissions}
                  onOpenRegister={() => {
                    setEditingProduct(null);
                    setProductModalOpen(true);
                  }}
                  onEditProduct={(p) => {
                    setEditingProduct(p);
                    setProductModalOpen(true);
                  }}
                  onViewProduct={(p) => setDetailProduct(p)}
                  onStockAction={(p) => setStockOpProduct(p)}
                />
              )}

              {activeView === 'serials' && (
                <SerialUnitsView
                  language={language}
                  company={companyProfile}
                  products={products}
                  serialUnits={serialUnits}
                  movements={movements}
                  canViewPurchaseCosts={permissions.canViewPurchaseCosts}
                  supabaseMode={supabaseEnabled && !isLocalMode}
                  onExpireStaleReservations={
                    supabaseEnabled &&
                    !isLocalMode &&
                    (permissions.canReserveStock || permissions.canAdjustStock || permissions.canRegisterSales)
                      ? handleExpireStaleReservations
                      : undefined
                  }
                />
              )}

              {activeView === 'warranty_service' && (
                <WarrantyServiceDeliveryView
                  language={language}
                  company={companyProfile}
                  currentUser={userProfile}
                  products={products}
                  serialUnits={serialUnits}
                  sales={sales}
                  customers={customers}
                  financialSettings={financialSettings}
                  supabaseMode={supabaseEnabled && !isLocalMode}
                  isOnline={isOnline}
                  warranties={phase4Warranties}
                  claims={phase4Claims}
                  services={phase4Services}
                  deliveryNotes={phase4DeliveryNotes}
                  alerts={
                    phase4Alerts ?? {
                      generatedAt: new Date().toISOString(),
                      daysAhead: 60,
                      expiringWarranties: [],
                      serviceDueUnits: [],
                    }
                  }
                  offlineClaimDrafts={offlineClaimDrafts}
                  offlineServiceDrafts={offlineServiceDrafts}
                  onRefreshData={() => refreshSupabaseData(userProfile)}
                  onSaveOfflineClaimDraft={handleSaveOfflineClaimDraft}
                  onSaveOfflineServiceDraft={handleSaveOfflineServiceDraft}
                  onDiscardOfflineClaimDraft={handleDiscardOfflineClaimDraft}
                  onDiscardOfflineServiceDraft={handleDiscardOfflineServiceDraft}
                  onSyncOfflinePhase4Drafts={handleSyncOfflinePhase4Drafts}
                />
              )}

              {activeView === 'movements' && canViewMovementsSection && (
                <MovementsView language={language} movements={movements} />
              )}

              {activeView === 'reports' &&
                canAccessView('reports', userProfile.role, permissions, isLocalMode) && (
                  <ReportsView
                    language={language}
                    company={companyProfile}
                    products={products}
                    movements={canViewMovementsSection ? movements : []}
                    permissions={permissions}
                    supabaseMode={supabaseEnabled && !isLocalMode}
                    isLocalMode={isLocalMode}
                    onExportLocalBackup={handleExportLocalBackup}
                    onImportLocalBackup={handleImportLocalBackup}
                  />
                )}

              {activeView === 'users' &&
                canAccessView('users', userProfile.role, permissions, isLocalMode) && (
                  <UsersRolesView
                    language={language}
                    company={companyProfile}
                    currentUser={userProfile}
                    users={usersDir}
                    auditLogs={auditLogs}
                    permissions={permissions}
                    onOpenCompanySettings={() => setCompanyModalOpen(true)}
                    onOpenCreateEmployee={() => {
                      setCreateEmployeeOpen(true);
                    }}
                    onUpdateUserRole={handleUpdateUserRole}
                    onResetEmployeeAccess={handleResetEmployeeAccess}
                    onVerifyAuditChain={
                      supabaseEnabled && !isLocalMode ? verifySupabaseAuditChain : undefined
                    }
                    oneTimeCredentialHandoff={oneTimeCredentialHandoff}
                    onDismissOneTimeCredentialHandoff={() => setOneTimeCredentialHandoff(null)}
                    externalNotice={usersNotice}
                    onClearExternalNotice={() => setUsersNotice(null)}
                  />
                )}

              {activeView === 'phase2_imports' && canViewImportsSection && (
                <ImportsSuppliersView
                  language={language}
                  products={products}
                  suppliers={suppliers}
                  importOrders={importOrders}
                  permissions={permissions}
                  supabaseMode={supabaseEnabled && !isLocalMode}
                  defaultAllocationMethod={financialSettings.landedCostAllocationMethod ?? 'value'}
                  vatInputEnabled={Boolean(financialSettings.vatInputEnabled)}
                  lcExpiryAlerts={lcExpiryAlerts}
                  onRefreshData={() => refreshSupabaseData(userProfile)}
                  onCreateSupplier={handleCreateSupplier}
                  onCreateImportOrder={handleCreateImportOrder}
                  onAdvanceStatus={handleAdvanceImportStatus}
                  onReceiveOrder={handleReceiveImportOrder}
                  onRecordPayment={handleRecordImportPayment}
                />
              )}

              {activeView === 'phase3_sales' && canViewSalesSection && (
                <SalesCustomersView
                  language={language}
                  company={companyProfile}
                  currentUser={userProfile}
                  users={usersDir}
                  products={products}
                  serialUnits={serialUnits}
                  customers={customers}
                  sales={roleScopedSales}
                  financialSettings={financialSettings}
                  permissions={permissions}
                  supabaseMode={supabaseEnabled && !isLocalMode}
                  isOnline={isOnline}
                  offlineDrafts={offlineDrafts}
                  onCreateCustomer={handleCreateCustomer}
                  onCreateSale={handleCreateSale}
                  onConvertQuotation={handleConvertQuotation}
                  onRecordPayment={handleRecordSalePayment}
                  onSaveServerDraft={handleSaveServerDraft}
                  onFinalizeDraft={handleFinalizeDraft}
                  onApproveDiscount={handleApproveDiscount}
                  onIssueCreditNote={handleIssueCreditNote}
                  onSaveOfflineDraft={handleSaveOfflineDraft}
                  onUploadOfflineDrafts={handleUploadOfflineDrafts}
                  onDiscardOfflineDraft={handleDiscardOfflineDraft}
                  onRefreshData={() => refreshSupabaseData(userProfile)}
                />
              )}

              {activeView === 'phase4_finance' &&
                canAccessView('phase4_finance', userProfile.role, permissions, isLocalMode) && (
                  <FinanceAccountingView
                    language={language}
                    company={companyProfile}
                    sales={sales}
                    importOrders={importOrders}
                    expenses={expenses}
                    ledgerEntries={ledgerEntries}
                    financialSettings={financialSettings}
                    permissions={permissions}
                    supabaseMode={supabaseEnabled && !isLocalMode}
                    isSuperAdmin={userProfile.role === UserRole.SUPER_ADMIN}
                    onRefreshData={() => refreshSupabaseData(userProfile)}
                    onCreateExpense={handleCreateExpense}
                    onUpdateFinancialSettings={handleUpdateFinancialSettings}
                  />
                )}

              {activeView === 'admin_backup' && (
                userProfile.role === UserRole.SUPER_ADMIN && supabaseEnabled && !isLocalMode ? (
                  <AdminBackupRestoreView
                    language={language}
                    financialSettings={financialSettings}
                    onDataMutated={() => refreshSupabaseData(userProfile)}
                    onSeedSampleCompany={() => runSeedSampleCompany(true)}
                    seedingSample={seeding}
                  />
                ) : (
                  <div className="bg-white border border-neutral-200 rounded-xl p-8">
                    <h1 className="font-display text-xl font-bold text-[#0B0C0E]">
                      {t(language, 'adminBackupTitle')}
                    </h1>
                    <p className="text-sm text-neutral-600 mt-2">
                      {t(language, 'permissionDeniedNote')}
                    </p>
                  </div>
                )
              )}
            </>
          )}
        </main>
      </div>

      <OfflineIndicator language={language} isLocalMode={isLocalMode} />

      {productModalOpen && (
        <ProductFormModal
          language={language}
          editingProduct={editingProduct}
          existingSerialNumbers={existingSerialSet}
          onClose={() => {
            setProductModalOpen(false);
            setEditingProduct(null);
          }}
          onSubmitNew={handleRegisterProduct}
          onSubmitEdit={handleEditProduct}
        />
      )}

      {detailProduct && (
        <ProductDetailModal
          language={language}
          product={detailProduct}
          serialUnits={serialUnits}
          movements={canViewMovementsSection ? movements : []}
          canViewPurchaseCosts={permissions.canViewPurchaseCosts}
          onClose={() => setDetailProduct(null)}
        />
      )}

      {stockOpProduct && (
        <StockOperationModal
          language={language}
          product={stockOpProduct}
          serialUnits={serialUnits}
          existingSerialNumbers={existingSerialSet}
          permissions={permissions}
          onClose={() => setStockOpProduct(null)}
          onSubmit={handleStockOperation}
        />
      )}

      {createEmployeeOpen && permissions.canManageUsers && (
        <CreateEmployeeModal
          language={language}
          onClose={() => {
            setCreateEmployeeOpen(false);
          }}
          onSubmit={handleCreateEmployee}
        />
      )}

      {changePasswordOpen && (
        <ChangePasswordModal
          language={language}
          required={false}
          onClose={() => setChangePasswordOpen(false)}
          onSubmit={handleChangePassword}
        />
      )}

      {companyModalOpen && (
        <CompanySettingsModal
          language={language}
          company={companyProfile}
          onClose={() => setCompanyModalOpen(false)}
          onSave={handleSaveCompanyProfile}
        />
      )}

      {syncModalOpen && (
        <CloudSyncModal
          language={language}
          isLocalMode={isLocalMode}
          hasPendingCloudWrites={hasPendingCloudWrites}
          lastCloudSyncAt={lastCloudSyncAt}
          onClose={() => setSyncModalOpen(false)}
          onSwitchToCloudSignIn={handleSwitchToCloudSignIn}
          onRefreshCloudNow={handleRefreshCloudNow}
        />
      )}

      {pinOverlayMode && (
        <PinLockOverlay
          mode={pinOverlayMode}
          language={language}
          user={userProfile}
          onUnlockWithPin={handleUnlockWithPin}
          onSaveNewPin={handleSaveNewPin}
          onCancelSetup={() => setPinOverlayMode(null)}
          onSignOut={handleSignOut}
        />
      )}
    </div>
  );
}
