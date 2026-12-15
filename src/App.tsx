import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { onAuthStateChanged } from 'firebase/auth';
import {
  auth,
  logOut,
  reloadCurrentUser,
  resendVerificationEmail,
  sendPasswordReset,
  signInWithEmail,
  testFirestoreConnection,
} from './lib/firebase';
import {
  advanceImportOrderStatusAtomic,
  completeFirstTimeSetupAtomic,
  CompleteFirstTimeSetupPayload,
  completePasswordChange,
  convertQuotationToInvoiceAtomic,
  createCustomerAtomic,
  createEmployeeAccountAtomic,
  CreateEmployeePayload,
  createExpenseAtomic,
  createImportOrderAtomic,
  createSaleAtomic,
  createSupplierAtomic,
  ensureUserProfile,
  executeStockMovementAtomic,
  ExecuteStockMovementPayload,
  fetchAuditLogs,
  fetchCompanyProfile,
  fetchCustomers,
  fetchExpenses,
  fetchFinancialSettings,
  fetchImportOrders,
  fetchLedgerEntries,
  fetchOrgSetupStatus,
  fetchProducts,
  fetchSales,
  fetchSerialUnits,
  fetchStockMovements,
  fetchSuppliers,
  fetchUsersDirectory,
  receiveImportOrderAtomic,
  recordImportPaymentAtomic,
  recordSalePaymentAtomic,
  registerProductAtomic,
  RegisterProductPayload,
  resetEmployeeAccess,
  saveCompanyProfile,
  SaveCompanyProfilePayload,
  seedStarterCatalogOnce,
  updateEmployeeRoleAndStatus,
  updateFinancialSettingsAtomic,
  updateProductDetails,
  updateUserLanguage,
} from './services/erpFirestore';
import {
  clearLocalSessionUid,
  loadCloudOfflineSnapshot,
  loadLocalWorkspace,
  readLocalSessionUid,
  saveCloudOfflineSnapshot,
  saveLocalWorkspace,
  writeLocalSessionUid,
} from './services/localErpDb';
import {
  ActiveView,
  AuditLog,
  CompanyProfile,
  Customer,
  CustomerType,
  ExpenseCategory,
  ExpenseRecord,
  FinancialAccount,
  FinancialSettings,
  ImportCurrency,
  ImportOrder,
  ImportOrderStatus,
  Language,
  LedgerEntry,
  PaymentMethod,
  Product,
  SaleDocType,
  SaleRecord,
  SerialUnit,
  StockMovement,
  Supplier,
  UserProfile,
  UserRole,
} from './types/erp';
import { getPermissionsForRole } from './utils/rbac';
import {
  canModifyTargetUser,
  mapFirebaseAuthErrorCode,
  resolveEntryRoute,
} from './utils/authSecurity';
import { shouldFallbackToLocalSetup } from './utils/localAuth';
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
  applyLocalInitialSetup,
  applyLocalPasswordChange,
  applyLocalProductRegistration,
  applyLocalProductUpdate,
  applyLocalReceiveImportOrder,
  applyLocalRecordImportPayment,
  applyLocalRecordSalePayment,
  applyLocalResetEmployeeAccess,
  applyLocalSeedStarterCatalog,
  applyLocalStockOperation,
  applyLocalUpdateEmployee,
  applyLocalUpdateFinancialSettings,
  authenticateLocalUser,
  createDefaultCompanyProfile,
  LocalWorkspaceData,
  parseLocalWorkspaceBackup,
} from './utils/localStateEngine';
import { computeFinancialSummary, createDefaultFinancialSettings } from './utils/phase234Logic';
import { t, TranslationKey } from './i18n/translations';
import { ErrorBoundary } from './components/ErrorBoundary';
import { SignInScreen } from './components/SignInScreen';
import { FirstTimeSetupWizard } from './components/FirstTimeSetupWizard';
import { Sidebar } from './components/Sidebar';
import { TopBar } from './components/TopBar';
import { DashboardView } from './components/DashboardView';
import { InventoryView } from './components/InventoryView';
import { ProductFormModal } from './components/ProductFormModal';
import { ProductDetailModal } from './components/ProductDetailModal';
import { StockOperationModal } from './components/StockOperationModal';
import { SerialUnitsView } from './components/SerialUnitsView';
import { MovementsView } from './components/MovementsView';
import { ReportsView } from './components/ReportsView';
import { UsersRolesView } from './components/UsersRolesView';
import { ImportsSuppliersView } from './components/ImportsSuppliersView';
import { SalesCustomersView } from './components/SalesCustomersView';
import { FinanceAccountingView } from './components/FinanceAccountingView';
import { CreateEmployeeModal } from './components/CreateEmployeeModal';
import { ChangePasswordModal } from './components/ChangePasswordModal';
import { AccountStatusScreen } from './components/AccountStatusScreen';
import { CompanySettingsModal } from './components/CompanySettingsModal';
import { OfflineIndicator } from './components/OfflineIndicator';
import { BrandLogo } from './components/BrandLogo';

const UI_LANGUAGE_STORAGE_KEY = 'beu_erp_ui_language';

function readStoredUiLanguage(): Language {
  try {
    if (typeof localStorage !== 'undefined') {
      return localStorage.getItem(UI_LANGUAGE_STORAGE_KEY) === 'am' ? 'am' : 'en';
    }
  } catch {
    // ignore storage read error
  }
  return 'en';
}

function writeStoredUiLanguage(lang: Language): void {
  try {
    if (typeof localStorage !== 'undefined') {
      localStorage.setItem(UI_LANGUAGE_STORAGE_KEY, lang);
    }
  } catch {
    // ignore storage write error
  }
}

function AppContent() {
  const [language, setLanguage] = useState<Language>(() => readStoredUiLanguage());
  const languageRef = useRef<Language>(language);
  languageRef.current = language;
  const setupCompletingRef = useRef(false);

  const [pathname, setPathname] = useState<string>(() =>
    typeof window !== 'undefined' ? window.location.pathname : '/',
  );
  const [orgConfigured, setOrgConfigured] = useState<boolean | null>(null);
  const [authReady, setAuthReady] = useState<boolean>(false);
  const [isLocalMode, setIsLocalMode] = useState<boolean>(false);
  const isLocalModeRef = useRef(false);
  isLocalModeRef.current = isLocalMode;
  const localWorkspaceRef = useRef<LocalWorkspaceData | null>(null);
  const [userProfile, setUserProfile] = useState<UserProfile | null>(null);

  const [signingIn, setSigningIn] = useState(false);
  const [authErrorKey, setAuthErrorKey] = useState<TranslationKey | null>(null);
  const [pendingBootstrapEmail, setPendingBootstrapEmail] = useState<string | null>(null);
  const [usersNotice, setUsersNotice] = useState<string | null>(null);
  const [connectionOk, setConnectionOk] = useState(true);
  const [loadingData, setLoadingData] = useState(false);
  const [seeding, setSeeding] = useState(false);
  const [mobileMenuOpen, setMobileMenuOpen] = useState(false);
  const [activeView, setActiveView] = useState<ActiveView>('dashboard');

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

  // Modals
  const [productModalOpen, setProductModalOpen] = useState(false);
  const [editingProduct, setEditingProduct] = useState<Product | null>(null);
  const [detailProduct, setDetailProduct] = useState<Product | null>(null);
  const [stockOpProduct, setStockOpProduct] = useState<Product | null>(null);
  const [createEmployeeOpen, setCreateEmployeeOpen] = useState(false);
  const [changePasswordOpen, setChangePasswordOpen] = useState(false);
  const [companyModalOpen, setCompanyModalOpen] = useState(false);

  // Browser history synchronization
  useEffect(() => {
    const onPopState = () => {
      setPathname(window.location.pathname);
    };
    window.addEventListener('popstate', onPopState);
    return () => window.removeEventListener('popstate', onPopState);
  }, []);

  const navigatePath = useCallback((nextPath: string, replace = false) => {
    if (typeof window !== 'undefined' && window.location.pathname !== nextPath) {
      if (replace) {
        window.history.replaceState({}, '', nextPath);
      } else {
        window.history.pushState({}, '', nextPath);
      }
    }
    setPathname(nextPath);
  }, []);

  // Lock down /setup once organization setup has been completed
  useEffect(() => {
    if (orgConfigured === true && pathname.replace(/\/+$/, '') === '/setup') {
      navigatePath('/', true);
    }
  }, [orgConfigured, pathname, navigatePath]);

  // Document title reflects registered company after login, or neutral BEU ERP before login
  useEffect(() => {
    if (userProfile?.isActive && companyProfile.isConfigured) {
      document.title = `${companyProfile.companyName} | BEU ERP`;
    } else {
      document.title = 'BEU ERP';
    }
  }, [userProfile, companyProfile]);

  const refreshAllData = useCallback(async (profile: UserProfile) => {
    setLoadingData(true);
    try {
      const perms = getPermissionsForRole(profile.role, profile.isActive);
      const [
        prods,
        serials,
        movs,
        dir,
        remoteCompany,
        remoteSuppliers,
        remoteImportOrders,
        remoteCustomers,
        remoteSales,
        remoteExpenses,
        remoteLedger,
        remoteFinSettings,
      ] = await Promise.all([
        fetchProducts(),
        fetchSerialUnits(),
        fetchStockMovements(),
        fetchUsersDirectory(profile),
        fetchCompanyProfile().catch(() => null),
        perms.canViewImports ? fetchSuppliers().catch(() => []) : Promise.resolve([]),
        perms.canViewImports ? fetchImportOrders().catch(() => []) : Promise.resolve([]),
        perms.canViewSales ? fetchCustomers().catch(() => []) : Promise.resolve([]),
        perms.canViewSales ? fetchSales().catch(() => []) : Promise.resolve([]),
        perms.canViewFinance ? fetchExpenses().catch(() => []) : Promise.resolve([]),
        perms.canViewFinance ? fetchLedgerEntries().catch(() => []) : Promise.resolve([]),
        fetchFinancialSettings().catch(() => createDefaultFinancialSettings()),
      ]);
      const resolvedCompany = remoteCompany ?? createDefaultCompanyProfile();
      if (remoteCompany?.isConfigured) {
        setOrgConfigured(true);
      }
      setCompanyProfile(resolvedCompany);
      setProducts(prods);
      setSerialUnits(serials);
      setMovements(movs);
      setUsersDir(dir);
      setSuppliers(remoteSuppliers);
      setImportOrders(remoteImportOrders);
      setCustomers(remoteCustomers);
      setSales(remoteSales);
      setExpenses(remoteExpenses);
      setLedgerEntries(remoteLedger);
      setFinancialSettings(remoteFinSettings);

      let logs: AuditLog[] = [];
      if (perms.canViewAuditLogs) {
        logs = await fetchAuditLogs();
        setAuditLogs(logs);
      }

      await saveCloudOfflineSnapshot(profile.uid, {
        profile,
        company: resolvedCompany,
        products: prods,
        serialUnits: serials,
        movements: movs,
        usersDir: dir,
        suppliers: remoteSuppliers,
        importOrders: remoteImportOrders,
        customers: remoteCustomers,
        sales: remoteSales,
        expenses: remoteExpenses,
        ledgerEntries: remoteLedger,
        financialSettings: remoteFinSettings,
        auditLogs: logs,
        updatedAt: new Date().toISOString(),
      });
    } catch {
      const cached = await loadCloudOfflineSnapshot(profile.uid);
      if (cached) {
        if (cached.company) {
          setCompanyProfile(cached.company);
          if (cached.company.isConfigured) {
            setOrgConfigured(true);
          }
        }
        setProducts(cached.products);
        setSerialUnits(cached.serialUnits);
        setMovements(cached.movements);
        setUsersDir(cached.usersDir);
        setSuppliers(cached.suppliers ?? []);
        setImportOrders(cached.importOrders ?? []);
        setCustomers(cached.customers ?? []);
        setSales(cached.sales ?? []);
        setExpenses(cached.expenses ?? []);
        setLedgerEntries(cached.ledgerEntries ?? []);
        setFinancialSettings(cached.financialSettings ?? createDefaultFinancialSettings());
        setAuditLogs(cached.auditLogs);
      }
    } finally {
      setLoadingData(false);
    }
  }, []);

  const applyLocalWorkspaceToState = useCallback(
    (ws: LocalWorkspaceData, activeUser?: UserProfile | null) => {
      localWorkspaceRef.current = ws;
      setIsLocalMode(true);
      setOrgConfigured(Boolean(ws.company?.isConfigured));
      setLanguage(ws.language);
      writeStoredUiLanguage(ws.language);
      if (activeUser !== undefined) {
        setUserProfile(activeUser);
      }
      if (activeUser && activeUser.isActive) {
        setCompanyProfile(ws.company ?? createDefaultCompanyProfile());
        setProducts(ws.products);
        setSerialUnits(ws.serialUnits);
        setMovements(ws.movements);
        setUsersDir(ws.users);
        setSuppliers(ws.suppliers ?? []);
        setImportOrders(ws.importOrders ?? []);
        setCustomers(ws.customers ?? []);
        setSales(ws.sales ?? []);
        setExpenses(ws.expenses ?? []);
        setLedgerEntries(ws.ledgerEntries ?? []);
        setFinancialSettings(ws.financialSettings ?? createDefaultFinancialSettings());
        setAuditLogs(ws.auditLogs);
      } else {
        setCompanyProfile(createDefaultCompanyProfile());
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

  // Load initial local workspace or Firebase Auth session
  useEffect(() => {
    let active = true;
    let unsubAuth: (() => void) | null = null;

    const init = async () => {
      const existingLocal = await loadLocalWorkspace().catch(() => null);
      if (!active) return;

      if (existingLocal && existingLocal.activeMode === 'local' && existingLocal.company?.isConfigured) {
        const sessionUid = readLocalSessionUid();
        const matchedUser = sessionUid
          ? existingLocal.users.find((u) => u.uid === sessionUid) ?? null
          : null;
        applyLocalWorkspaceToState(existingLocal, matchedUser);
        setConnectionOk(true);
        setAuthReady(true);
        return;
      }

      if (typeof navigator !== 'undefined' && navigator.onLine === false) {
        setConnectionOk(false);
        setOrgConfigured(false);
        setAuthReady(true);
        return;
      }

      testFirestoreConnection().then((ok) => {
        if (active) setConnectionOk(ok);
      });

      fetchOrgSetupStatus()
        .then((configured) => {
          if (active) setOrgConfigured(configured);
        })
        .catch(() => {
          if (active) setOrgConfigured(false);
        });

      unsubAuth = onAuthStateChanged(auth, async (fbUser) => {
        if (!active || setupCompletingRef.current || isLocalModeRef.current) return;

        if (!fbUser) {
          setUserProfile(null);
          setPendingBootstrapEmail(null);
          setCompanyProfile(createDefaultCompanyProfile());
          setAuthReady(true);
          return;
        }

        try {
          const profile = await ensureUserProfile(fbUser, languageRef.current);
          if (!active) return;
          setPendingBootstrapEmail(null);
          setUserProfile(profile);
          setLanguage(profile.preferredLanguage);
          writeStoredUiLanguage(profile.preferredLanguage);
          setAuthReady(true);
          if (profile.isActive) {
            await refreshAllData(profile);
          }
        } catch (err) {
          if (!active) return;
          if (err instanceof Error && err.message === 'BOOTSTRAP_EMAIL_VERIFICATION_REQUIRED') {
            setPendingBootstrapEmail(fbUser.email ?? '');
            setUserProfile(null);
            setAuthReady(true);
            return;
          }
          if (typeof navigator !== 'undefined' && navigator.onLine === false) {
            const cached = await loadCloudOfflineSnapshot(fbUser.uid);
            if (cached && active) {
              if (cached.company) {
                setCompanyProfile(cached.company);
                if (cached.company.isConfigured) {
                  setOrgConfigured(true);
                }
              }
              setUserProfile(cached.profile);
              setLanguage(cached.profile.preferredLanguage);
              setProducts(cached.products);
              setSerialUnits(cached.serialUnits);
              setMovements(cached.movements);
              setUsersDir(cached.usersDir);
              setSuppliers(cached.suppliers ?? []);
              setImportOrders(cached.importOrders ?? []);
              setCustomers(cached.customers ?? []);
              setSales(cached.sales ?? []);
              setExpenses(cached.expenses ?? []);
              setLedgerEntries(cached.ledgerEntries ?? []);
              setFinancialSettings(cached.financialSettings ?? createDefaultFinancialSettings());
              setAuditLogs(cached.auditLogs);
              setConnectionOk(false);
              setAuthReady(true);
              return;
            }
          }
          setAuthErrorKey(mapFirebaseAuthErrorCode(err));
          setUserProfile(null);
          await logOut().catch(() => {});
          setAuthReady(true);
        }
      });
    };

    init();

    return () => {
      active = false;
      unsubAuth?.();
    };
  }, [applyLocalWorkspaceToState, refreshAllData]);

  const permissions = useMemo(
    () => getPermissionsForRole(userProfile?.role, userProfile?.isActive ?? false),
    [userProfile],
  );

  const financialSummary = useMemo(
    () =>
      computeFinancialSummary({
        sales,
        importOrders,
        expenses,
        ledgerEntries,
        customers,
        suppliers,
      }),
    [sales, importOrders, expenses, ledgerEntries, customers, suppliers],
  );

  const existingSerialSet = useMemo(
    () => new Set(serialUnits.map((u) => u.serialNumber.toUpperCase())),
    [serialUnits],
  );

  const persistLocalWorkspaceMutation = useCallback(
    async (
      mutate: (ws: LocalWorkspaceData) => LocalWorkspaceData,
      nextActiveUser?: UserProfile | null,
    ) => {
      const base = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (!base) {
        throw new Error('LOCAL_WORKSPACE_MISSING');
      }
      const nextWs = mutate(base);
      await saveLocalWorkspace(nextWs);
      const resolvedUser =
        nextActiveUser !== undefined
          ? nextActiveUser
          : nextWs.users.find((u) => u.uid === userProfile?.uid) ?? userProfile;
      applyLocalWorkspaceToState(nextWs, resolvedUser);
    },
    [applyLocalWorkspaceToState, userProfile],
  );

  const handleToggleLanguage = async () => {
    const next: Language = language === 'en' ? 'am' : 'en';
    setLanguage(next);
    writeStoredUiLanguage(next);
    if (isLocalModeRef.current && localWorkspaceRef.current) {
      await persistLocalWorkspaceMutation((ws) => ({
        ...ws,
        language: next,
        users: userProfile
          ? ws.users.map((u) =>
              u.uid === userProfile.uid
                ? { ...u, preferredLanguage: next, updatedAt: new Date().toISOString() }
                : u,
            )
          : ws.users,
      })).catch(() => {});
      return;
    }
    if (userProfile) {
      try {
        await updateUserLanguage(userProfile.uid, next);
      } catch {
        // non-blocking preference sync
      }
    }
  };

  const handleSignIn = async (email: string, password: string, rememberMe: boolean) => {
    setAuthErrorKey(null);
    setSigningIn(true);
    try {
      const localWs = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (
        isLocalModeRef.current ||
        (localWs && localWs.activeMode === 'local' && localWs.company?.isConfigured)
      ) {
        const profile = await authenticateLocalUser(localWs!, email, password);
        const updatedWs: LocalWorkspaceData = {
          ...localWs!,
          currentUserId: profile.uid,
          updatedAt: new Date().toISOString(),
        };
        await saveLocalWorkspace(updatedWs);
        writeLocalSessionUid(profile.uid, rememberMe);
        applyLocalWorkspaceToState(updatedWs, profile);
        setConnectionOk(true);
        return;
      }
      await signInWithEmail(email, password, rememberMe);
    } catch (err) {
      setAuthErrorKey(mapFirebaseAuthErrorCode(err));
    } finally {
      setSigningIn(false);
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
    await reloadCurrentUser();
    const current = auth.currentUser;
    if (!current) return;
    try {
      const profile = await ensureUserProfile(current, languageRef.current);
      setPendingBootstrapEmail(null);
      setUserProfile(profile);
      if (profile.isActive) {
        await refreshAllData(profile);
      }
    } catch (err) {
      if (err instanceof Error && err.message === 'BOOTSTRAP_EMAIL_VERIFICATION_REQUIRED') {
        throw new Error(t(languageRef.current, 'errBootstrapVerificationRequired'));
      }
      throw new Error(t(languageRef.current, mapFirebaseAuthErrorCode(err)));
    }
  };

  const handleSendPasswordReset = async (email: string) => {
    const localWs = localWorkspaceRef.current ?? (await loadLocalWorkspace());
    if (
      isLocalModeRef.current ||
      (localWs && localWs.activeMode === 'local' && localWs.company?.isConfigured)
    ) {
      throw new Error('LOCAL_PASSWORD_RESET_UNSUPPORTED');
    }
    await sendPasswordReset(email);
  };

  const handleSignOut = async () => {
    const resetAllState = () => {
      setPendingBootstrapEmail(null);
      setUsersNotice(null);
      setUserProfile(null);
      setCompanyProfile(createDefaultCompanyProfile());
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
      navigatePath('/', true);
    };
    if (isLocalModeRef.current) {
      clearLocalSessionUid();
      resetAllState();
      return;
    }
    await logOut();
    resetAllState();
  };

  const handleCompleteInitialSetup = async (payload: CompleteFirstTimeSetupPayload) => {
    setupCompletingRef.current = true;
    try {
      const forceLocal =
        Boolean(payload.useLocalOnly) ||
        (typeof navigator !== 'undefined' && navigator.onLine === false);

      if (!forceLocal) {
        try {
          const result = await completeFirstTimeSetupAtomic(payload);
          setIsLocalMode(false);
          setPendingBootstrapEmail(null);
          setUserProfile(result.profile);
          setCompanyProfile(result.company);
          setOrgConfigured(true);
          setActiveView('dashboard');
          navigatePath('/', true);
          await refreshAllData(result.profile);
          return;
        } catch (err) {
          if (!shouldFallbackToLocalSetup(err)) {
            throw err;
          }
        }
      }

      const localResult = await applyLocalInitialSetup({
        companyName: payload.companyName,
        companyEmail: payload.companyEmail,
        phone: payload.phone,
        address: payload.address,
        adminDisplayName: payload.adminDisplayName,
        adminEmail: payload.adminEmail,
        adminPassword: payload.adminPassword,
        preferredLanguage: payload.preferredLanguage,
      });
      await saveLocalWorkspace(localResult.workspace);
      writeLocalSessionUid(localResult.profile.uid, true);
      applyLocalWorkspaceToState(localResult.workspace, localResult.profile);
      setPendingBootstrapEmail(null);
      setConnectionOk(true);
      setActiveView('dashboard');
      navigatePath('/', true);
    } finally {
      setupCompletingRef.current = false;
    }
  };

  const handleSeedCatalog = async () => {
    if (!userProfile) return;
    setSeeding(true);
    try {
      if (isLocalModeRef.current) {
        await persistLocalWorkspaceMutation((ws) => {
          const res = applyLocalSeedStarterCatalog(ws, userProfile);
          return res.workspace;
        });
        return;
      }
      await seedStarterCatalogOnce(userProfile);
      await refreshAllData(userProfile);
    } finally {
      setSeeding(false);
    }
  };

  const handleRegisterProduct = async (payload: RegisterProductPayload) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) => {
        const next = applyLocalProductRegistration(ws, userProfile, payload);
        return { ...ws, ...next, updatedAt: new Date().toISOString() };
      });
      return;
    }
    await registerProductAtomic(userProfile, payload, existingSerialSet);
    await refreshAllData(userProfile);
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
    const updated = await saveCompanyProfile(userProfile, payload);
    setCompanyProfile(updated);
    setOrgConfigured(true);
    await refreshAllData(userProfile);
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
    await updateProductDetails(userProfile, product, updates);
    await refreshAllData(userProfile);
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
    await executeStockMovementAtomic(userProfile, payload, existingSerialSet);
    await refreshAllData(userProfile);
  };

  const handleCreateEmployee = async (payload: CreateEmployeePayload) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      const base = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (!base) throw new Error('LOCAL_WORKSPACE_MISSING');
      const created = await applyLocalCreateEmployee(base, userProfile, payload);
      await saveLocalWorkspace(created.workspace);
      applyLocalWorkspaceToState(created.workspace, userProfile);
      if (payload.setupMode === 'email_setup' && created.temporaryPassword) {
        setUsersNotice(
          `${t(language, 'localResetTempPasswordNotice')} ${created.temporaryPassword} (${payload.email.trim().toLowerCase()})`,
        );
      } else {
        setUsersNotice(t(language, 'empCreatedSuccess'));
      }
      return;
    }
    await createEmployeeAccountAtomic(userProfile, payload);
    await refreshAllData(userProfile);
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
    await updateEmployeeRoleAndStatus(userProfile, targetUser, role, department, isActive);
    await refreshAllData(userProfile);
  };

  const handleResetEmployeeAccess = async (targetUser: UserProfile): Promise<string | void> => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      const base = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (!base) throw new Error('LOCAL_WORKSPACE_MISSING');
      const res = await applyLocalResetEmployeeAccess(base, userProfile, targetUser);
      await saveLocalWorkspace(res.workspace);
      applyLocalWorkspaceToState(res.workspace, userProfile);
      return res.temporaryPassword;
    }
    await resetEmployeeAccess(userProfile, targetUser);
    await refreshAllData(userProfile);
  };

  const handleChangePassword = async (newPassword: string) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      const base = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (!base) throw new Error('LOCAL_WORKSPACE_MISSING');
      const nextWs = await applyLocalPasswordChange(base, userProfile, newPassword);
      await saveLocalWorkspace(nextWs);
      const updatedUser =
        nextWs.users.find((u) => u.uid === userProfile.uid) ?? {
          ...userProfile,
          mustChangePassword: false,
        };
      applyLocalWorkspaceToState(nextWs, updatedUser);
      return;
    }
    await completePasswordChange(userProfile, newPassword);
    setUserProfile((prev) => (prev ? { ...prev, mustChangePassword: false } : prev));
    await refreshAllData(userProfile);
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
    const parsed = parseLocalWorkspaceBackup(rawJson);
    if (!parsed) return false;
    await saveLocalWorkspace(parsed);
    const matchedUser =
      parsed.users.find(
        (u) => u.uid === userProfile?.uid || u.email.toLowerCase() === userProfile?.email.toLowerCase(),
      ) ??
      parsed.users[0] ??
      userProfile;
    if (matchedUser) {
      writeLocalSessionUid(matchedUser.uid, true);
    }
    applyLocalWorkspaceToState(parsed, matchedUser ?? null);
    return true;
  };

  // Phase 2 Handlers: Imports & Suppliers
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
    await createSupplierAtomic(userProfile, input);
    await refreshAllData(userProfile);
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
    const sup = suppliers.find((s) => s.id === input.supplierId);
    if (!sup) throw new Error('SUPPLIER_NOT_FOUND');
    await createImportOrderAtomic(userProfile, sup, products, importOrders.length, input);
    await refreshAllData(userProfile);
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
    const order = importOrders.find((o) => o.id === orderId);
    if (!order) throw new Error('IMPORT_ORDER_NOT_FOUND');
    await advanceImportOrderStatusAtomic(userProfile, order, nextStatus);
    await refreshAllData(userProfile);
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
    const order = importOrders.find((o) => o.id === orderId);
    if (!order) throw new Error('IMPORT_ORDER_NOT_FOUND');
    await receiveImportOrderAtomic(
      userProfile,
      order,
      products,
      existingSerialSet,
      serialsByProductId,
    );
    await refreshAllData(userProfile);
  };

  const handleRecordImportPayment = async (
    orderId: string,
    amountEtb: number,
    account: FinancialAccount,
    reference?: string,
  ) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) =>
        applyLocalRecordImportPayment(ws, userProfile, orderId, amountEtb, account, reference),
      );
      return;
    }
    const order = importOrders.find((o) => o.id === orderId);
    if (!order) throw new Error('IMPORT_ORDER_NOT_FOUND');
    const sup = suppliers.find((s) => s.id === order.supplierId);
    await recordImportPaymentAtomic(userProfile, order, sup, amountEtb, account, reference);
    await refreshAllData(userProfile);
  };

  // Phase 3 Handlers: Customers, Sales & Seller Attribution
  const handleCreateCustomer = async (input: {
    name: string;
    customerType: CustomerType;
    tinNumber: string;
    phone: string;
    email: string;
    address: string;
  }): Promise<Customer | void> => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      const base = localWorkspaceRef.current ?? (await loadLocalWorkspace());
      if (!base) throw new Error('LOCAL_WORKSPACE_MISSING');
      const res = applyLocalCreateCustomer(base, userProfile, input);
      await saveLocalWorkspace(res.workspace);
      applyLocalWorkspaceToState(res.workspace, userProfile);
      return res.customer;
    }
    await createCustomerAtomic(userProfile, input);
    await refreshAllData(userProfile);
  };

  const handleCreateSale = async (input: {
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
  }) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation(
        (ws) => applyLocalCreateSale(ws, userProfile, input).workspace,
      );
      return;
    }
    await createSaleAtomic(
      userProfile,
      usersDir,
      customers,
      products,
      serialUnits,
      sales.length,
      financialSettings.vatRatePercent,
      input,
    );
    await refreshAllData(userProfile);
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
    const qt = sales.find((s) => s.id === quotationId && s.docType === 'Quotation');
    if (!qt) throw new Error('QUOTATION_NOT_FOUND');
    await convertQuotationToInvoiceAtomic(
      userProfile,
      qt,
      products,
      serialUnits,
      sales.length,
      serialsByProductId,
    );
    await refreshAllData(userProfile);
  };

  const handleRecordSalePayment = async (
    saleId: string,
    amountEtb: number,
    account: FinancialAccount,
    reference?: string,
  ) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) =>
        applyLocalRecordSalePayment(ws, userProfile, saleId, amountEtb, account, reference),
      );
      return;
    }
    const sale = sales.find((s) => s.id === saleId && s.docType === 'Invoice');
    if (!sale) throw new Error('INVOICE_NOT_FOUND');
    const cust = customers.find((c) => c.id === sale.customerId);
    await recordSalePaymentAtomic(userProfile, sale, cust, amountEtb, account, reference);
    await refreshAllData(userProfile);
  };

  // Phase 4 Handlers: Operating Expenses & Tax Settings
  const handleCreateExpense = async (input: {
    category: ExpenseCategory;
    description: string;
    amountEtb: number;
    paymentMethod: PaymentMethod;
    account: FinancialAccount;
    referenceCode?: string;
    incurredDate: string;
  }) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) => applyLocalCreateExpense(ws, userProfile, input));
      return;
    }
    await createExpenseAtomic(userProfile, input);
    await refreshAllData(userProfile);
  };

  const handleUpdateFinancialSettings = async (vatRatePercent: number) => {
    if (!userProfile) return;
    if (isLocalModeRef.current) {
      await persistLocalWorkspaceMutation((ws) =>
        applyLocalUpdateFinancialSettings(ws, userProfile, vatRatePercent),
      );
      return;
    }
    const updated = await updateFinancialSettingsAtomic(userProfile, vatRatePercent);
    setFinancialSettings(updated);
    await refreshAllData(userProfile);
  };

  if (!authReady || orgConfigured === null) {
    return (
      <>
        <div className="min-h-screen bg-[#0B0C0E] flex items-center justify-center p-6">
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

  if (entryRoute === 'setup' && !orgConfigured) {
    return (
      <>
        <FirstTimeSetupWizard
          language={language}
          onToggleLanguage={handleToggleLanguage}
          onCompleteSetup={handleCompleteInitialSetup}
          onGoToLogin={() => navigatePath('/login')}
        />
        <OfflineIndicator language={language} />
      </>
    );
  }

  if (pendingBootstrapEmail) {
    return (
      <>
        <AccountStatusScreen
          language={language}
          company={companyProfile}
          onToggleLanguage={handleToggleLanguage}
          variant="verify_bootstrap"
          email={pendingBootstrapEmail}
          onRefreshStatus={handleRefreshAccountStatus}
          onResendVerification={resendVerificationEmail}
          onSignOut={handleSignOut}
        />
        <OfflineIndicator language={language} />
      </>
    );
  }

  if (!userProfile) {
    return (
      <>
        <SignInScreen
          language={language}
          onToggleLanguage={handleToggleLanguage}
          onSignIn={handleSignIn}
          onSendPasswordReset={handleSendPasswordReset}
          signingIn={signingIn}
          authError={authErrorKey ? t(language, authErrorKey) : null}
          onClearError={() => setAuthErrorKey(null)}
        />
        <OfflineIndicator language={language} />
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
          variant="deactivated"
          email={userProfile.email}
          onRefreshStatus={handleRefreshAccountStatus}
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
        onSelectView={setActiveView}
        language={language}
        user={userProfile}
        company={companyProfile}
        canManageCompany={permissions.canManageCompany}
        onOpenCompanySettings={() => setCompanyModalOpen(true)}
        onOpenChangePassword={() => setChangePasswordOpen(true)}
        onSignOut={handleSignOut}
        mobileOpen={mobileMenuOpen}
        onCloseMobile={() => setMobileMenuOpen(false)}
        isLocalMode={isLocalMode}
        permissions={permissions}
      />

      <div className="flex-1 flex flex-col min-w-0">
        <TopBar
          activeView={activeView}
          language={language}
          company={companyProfile}
          onToggleLanguage={handleToggleLanguage}
          onOpenMobileMenu={() => setMobileMenuOpen(true)}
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
                  products={products}
                  serialUnits={serialUnits}
                  movements={movements}
                  sales={sales}
                  importOrders={importOrders}
                  financialSummary={financialSummary}
                  canViewPurchaseCosts={permissions.canViewPurchaseCosts}
                  canRegisterProduct={permissions.canRegisterProduct}
                  canViewImports={permissions.canViewImports}
                  canViewSales={permissions.canViewSales}
                  canViewFinance={permissions.canViewFinance}
                  seeding={seeding}
                  onSeedCatalog={handleSeedCatalog}
                  onOpenRegisterProduct={() => {
                    setEditingProduct(null);
                    setProductModalOpen(true);
                  }}
                  onQuickStockAction={(p) => setStockOpProduct(p)}
                  onNavigate={setActiveView}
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
                  products={products}
                  serialUnits={serialUnits}
                  movements={movements}
                  canViewPurchaseCosts={permissions.canViewPurchaseCosts}
                />
              )}

              {activeView === 'movements' && (
                <MovementsView language={language} movements={movements} />
              )}

              {activeView === 'reports' && (
                <ReportsView
                  language={language}
                  company={companyProfile}
                  products={products}
                  movements={movements}
                  permissions={permissions}
                  isLocalMode={isLocalMode}
                  onExportLocalBackup={handleExportLocalBackup}
                  onImportLocalBackup={handleImportLocalBackup}
                />
              )}

              {activeView === 'users' && (
                <UsersRolesView
                  language={language}
                  company={companyProfile}
                  currentUser={userProfile}
                  users={usersDir}
                  auditLogs={auditLogs}
                  permissions={permissions}
                  onOpenCompanySettings={() => setCompanyModalOpen(true)}
                  onOpenCreateEmployee={() => setCreateEmployeeOpen(true)}
                  onUpdateUserRole={handleUpdateUserRole}
                  onResetEmployeeAccess={handleResetEmployeeAccess}
                  externalNotice={usersNotice}
                  onClearExternalNotice={() => setUsersNotice(null)}
                />
              )}

              {activeView === 'phase2_imports' && (
                <ImportsSuppliersView
                  language={language}
                  products={products}
                  suppliers={suppliers}
                  importOrders={importOrders}
                  permissions={permissions}
                  onCreateSupplier={handleCreateSupplier}
                  onCreateImportOrder={handleCreateImportOrder}
                  onAdvanceStatus={handleAdvanceImportStatus}
                  onReceiveOrder={handleReceiveImportOrder}
                  onRecordPayment={handleRecordImportPayment}
                />
              )}

              {activeView === 'phase3_sales' && (
                <SalesCustomersView
                  language={language}
                  company={companyProfile}
                  currentUser={userProfile}
                  users={usersDir}
                  products={products}
                  serialUnits={serialUnits}
                  customers={customers}
                  sales={sales}
                  financialSettings={financialSettings}
                  permissions={permissions}
                  onCreateCustomer={handleCreateCustomer}
                  onCreateSale={handleCreateSale}
                  onConvertQuotation={handleConvertQuotation}
                  onRecordPayment={handleRecordSalePayment}
                />
              )}

              {activeView === 'phase4_finance' && (
                <FinanceAccountingView
                  language={language}
                  company={companyProfile}
                  sales={sales}
                  importOrders={importOrders}
                  expenses={expenses}
                  ledgerEntries={ledgerEntries}
                  financialSettings={financialSettings}
                  permissions={permissions}
                  onCreateExpense={handleCreateExpense}
                  onUpdateFinancialSettings={handleUpdateFinancialSettings}
                />
              )}
            </>
          )}
        </main>
      </div>

      <OfflineIndicator language={language} isLocalMode={isLocalMode} />

      {/* Modals */}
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
          movements={movements}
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

      {createEmployeeOpen && (
        <CreateEmployeeModal
          language={language}
          onClose={() => setCreateEmployeeOpen(false)}
          onSubmit={handleCreateEmployee}
        />
      )}

      {(changePasswordOpen || userProfile.mustChangePassword) && (
        <ChangePasswordModal
          language={language}
          required={Boolean(userProfile.mustChangePassword)}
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
    </div>
  );
}

export default function App() {
  return (
    <ErrorBoundary>
      <AppContent />
    </ErrorBoundary>
  );
}
