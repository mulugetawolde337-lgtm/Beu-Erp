export type Language = 'en' | 'am';

export enum UserRole {
  SUPER_ADMIN = 'Super Administrator',
  GENERAL_MANAGER = 'General Manager',
  SALES_MANAGER = 'Sales Manager',
  SALESPERSON = 'Salesperson',
  WAREHOUSE_MANAGER = 'Warehouse Manager',
  WAREHOUSE_EMPLOYEE = 'Warehouse Employee',
  ACCOUNTANT = 'Accountant',
}

export const ALL_USER_ROLES: UserRole[] = [
  UserRole.SUPER_ADMIN,
  UserRole.GENERAL_MANAGER,
  UserRole.SALES_MANAGER,
  UserRole.SALESPERSON,
  UserRole.WAREHOUSE_MANAGER,
  UserRole.WAREHOUSE_EMPLOYEE,
  UserRole.ACCOUNTANT,
];

export enum EquipmentType {
  GENERATOR = 'Generator',
  WATER_PUMP = 'Water Pump',
}

export enum FuelType {
  DIESEL = 'Diesel',
  PETROL = 'Petrol',
  GAS = 'Gas',
  DUAL_FUEL = 'Dual Fuel',
  HYBRID = 'Hybrid',
  ELECTRIC = 'Electric',
  SOLAR = 'Solar',
}

export enum StockStatus {
  IN_STOCK = 'In Stock',
  LOW_STOCK = 'Low Stock',
  OUT_OF_STOCK = 'Out of Stock',
}

export enum SerialStatus {
  IN_STOCK = 'In Stock',
  RESERVED = 'Reserved',
  SOLD = 'Sold',
  IN_TRANSIT = 'In Transit',
  DAMAGED = 'Damaged',
  RETURNED = 'Returned',
}

export enum MovementType {
  RECEIVE = 'receive',
  TRANSFER = 'transfer',
  ADJUSTMENT = 'adjustment',
  RESERVE = 'reserve',
  RELEASE = 'release',
  SALE = 'sale',
  RETURN = 'return',
}

export interface CompanyProfile {
  companyName: string;
  businessSubtitle: string;
  logoUrl?: string;
  companyEmail?: string;
  registrationNumber?: string;
  phone?: string;
  address?: string;
  isConfigured: boolean;
  updatedByUid?: string;
  updatedAt: string;
}

export interface OrgSetupStatus {
  isConfigured: boolean;
  configuredAt?: string;
  updatedByUid?: string;
}

export interface UserProfile {
  uid: string;
  email: string;
  displayName: string;
  role: UserRole;
  department: string;
  isActive: boolean;
  mustChangePassword?: boolean;
  createdByUid?: string;
  preferredLanguage: Language;
  createdAt: string;
  updatedAt: string;
}

export interface Product {
  id: string;
  equipmentType?: EquipmentType;
  name: string;
  brand: string;
  modelNumber: string;
  category: string;
  specifications: string;
  powerKva: number;
  fuelType: FuelType;
  manufacturer: string;
  purchaseCostEtb: number;
  sellingPriceEtb: number;
  quantityOnHand: number;
  quantityReserved: number;
  minStockLevel: number;
  warehouseLocation: string;
  imageUrl: string;
  isSerialized: boolean;
  weightKg?: number;
  stockStatus: StockStatus;
  defaultWarrantyMonths?: number;
  serviceIntervalMonths?: number | null;
  serviceIntervalHours?: number | null;
  createdByUid: string;
  createdAt: string;
  updatedAt: string;
}

export interface SerialUnit {
  id: string;
  serialNumber: string;
  productId: string;
  productName: string;
  modelNumber: string;
  powerKva: number;
  warehouseLocation: string;
  status: SerialStatus;
  purchaseCostEtb: number;
  notes: string;
  soldToCustomerName?: string;
  soldByUid?: string;
  soldByName?: string;
  soldByEmail?: string;
  saleInvoiceId?: string;
  soldAt?: string;
  reservedDocId?: string;
  reservedExpiresAt?: string;
  warrantyStartsAt?: string;
  warrantyMonths?: number;
  lastServiceDate?: string;
  nextServiceDate?: string;
  runningHours?: number;
  supplierPurchaseOrderId?: string;
  createdByUid: string;
  createdAt: string;
  updatedAt: string;
}

export interface StockMovement {
  id: string;
  productId: string;
  productName: string;
  serialNumber: string;
  movementType: MovementType;
  quantityDelta: number;
  quantityAfter: number;
  fromLocation: string;
  toLocation: string;
  reason: string;
  referenceCode: string;
  performedByUid: string;
  performedByEmail: string;
  createdAt: string;
}

export interface AuditLog {
  id: string;
  actorUid: string;
  actorEmail: string;
  actorRole: UserRole;
  action: string;
  entityType: string;
  entityId: string;
  summary: string;
  createdAt: string;
}

// Phase 2: Imports & Suppliers
export type ImportCurrency = 'USD' | 'EUR' | 'CNY' | 'AED' | 'ETB';
export type ImportOrderStatus =
  | 'Ordered'
  | 'In Transit'
  | 'Customs Clearance'
  | 'Partially Received'
  | 'Received';

export interface Supplier {
  id: string;
  name: string;
  country: string;
  contactPerson: string;
  phone: string;
  email: string;
  currency: ImportCurrency;
  paymentTerms: string;
  totalPayableEtb: number;
  createdByUid: string;
  createdAt: string;
  updatedAt: string;
}

export interface ImportOrderItem {
  id?: string;
  productId: string;
  productName: string;
  modelNumber: string;
  isSerialized: boolean;
  quantity: number;
  receivedQuantity?: number;
  unitForeignCost: number;
  unitLandedCostEtb: number;
  allocatedOverheadEtb?: number;
  lineLandedTotalEtb?: number;
  receivedSerials?: string[];
}

export interface ImportOrder {
  id: string;
  poNumber: string;
  supplierId: string;
  supplierName: string;
  status: ImportOrderStatus;
  currency: ImportCurrency;
  exchangeRateToEtb: number;
  foreignTotal?: number;
  paidForeign?: number;
  freightCostEtb: number;
  customsDutyEtb: number;
  clearingCostEtb?: number;
  portChargesEtb?: number;
  otherCostsEtb: number;
  allocationMethod?: 'value' | 'weight';
  items: ImportOrderItem[];
  warehouseLocation: string;
  subtotalEtb: number;
  totalLandedCostEtb: number;
  paidAmountEtb: number;
  notes: string;
  createdByUid: string;
  createdByName: string;
  createdByEmail: string;
  receivedAt?: string;
  createdAt: string;
  updatedAt: string;
}

// Phase 3: Customers, Sales & Seller Attribution
export type CustomerType = 'Corporate' | 'Government' | 'Individual';
export type SaleDocType = 'Invoice' | 'Quotation';
export type SalePaymentStatus = 'Paid' | 'Partial' | 'Unpaid' | 'Quotation' | 'Draft' | 'Credited';
export type PaymentMethod = 'Cash' | 'Bank Transfer' | 'Mobile Money' | 'Cheque';
export type FinancialAccount = 'Cash' | 'Bank';

export interface Customer {
  id: string;
  name: string;
  customerType: CustomerType;
  tinNumber: string;
  phone: string;
  email: string;
  address: string;
  creditLimitEtb?: number;
  totalPurchasedEtb: number;
  outstandingBalanceEtb: number;
  createdByUid: string;
  createdByName: string;
  createdAt: string;
  updatedAt: string;
}

export interface SaleLineItem {
  id?: string;
  productId: string;
  productName: string;
  modelNumber: string;
  quantity: number;
  unitPriceEtb: number;
  unitCostEtb: number;
  serialNumbers: string[];
  warrantyMonths?: number;
  lineTotalEtb: number;
}

export interface SaleRecord {
  id: string;
  documentNumber: string;
  draftToken?: string;
  docType: SaleDocType;
  status?: 'draft' | 'finalized' | 'cancelled' | 'credited';
  customerId: string;
  customerName: string;
  customerTin: string;
  items: SaleLineItem[];
  subtotalEtb: number;
  discountPercent?: number;
  discountApprovedBy?: string;
  taxRatePercent: number;
  taxAmountEtb: number;
  totalAmountEtb: number;
  paidAmountEtb: number;
  paymentStatus: SalePaymentStatus;
  paymentAccount: FinancialAccount;
  soldByUid: string;
  soldByName: string;
  soldByEmail: string;
  soldByRole: UserRole;
  registeredByUid: string;
  registeredByName: string;
  expiresAt?: string;
  finalizedAt?: string;
  creditNoteNumber?: string;
  isOfflineDraft?: boolean;
  notes: string;
  createdAt: string;
  updatedAt: string;
}

// Phase 4: Accounting, Expenses & P&L
export type ExpenseCategory =
  | 'Warehouse Rent'
  | 'Customs & Clearing'
  | 'Fuel & Logistics'
  | 'Staff Salaries'
  | 'Equipment Maintenance'
  | 'Utilities'
  | 'Marketing'
  | 'Other';

export interface ExpenseRecord {
  id: string;
  category: ExpenseCategory;
  description: string;
  amountEtb: number;
  paymentMethod: PaymentMethod;
  account: FinancialAccount;
  referenceCode: string;
  incurredDate: string;
  expenseAccountCode?: string;
  vatInputEtb?: number;
  recordedByUid: string;
  recordedByName: string;
  recordedByEmail: string;
  createdAt: string;
}

export interface LedgerEntry {
  id: string;
  account: FinancialAccount;
  entryType: 'Inflow' | 'Outflow';
  sourceType: 'Sale Payment' | 'Import Payment' | 'Expense' | 'Manual' | 'LC Margin Deposit';
  sourceId: string;
  reference: string;
  description: string;
  amountEtb: number;
  recordedByUid: string;
  recordedByName: string;
  createdAt: string;
}

export interface FinancialSettings {
  vatRatePercent: number;
  vatInputEnabled?: boolean;
  defaultCurrency: 'ETB';
  quoteExpiryHours?: number;
  maxUnapprovedDiscountPercent?: number;
  periodLockBefore?: string;
  lastBackupAt?: string;
  backupPublicKeyPem?: string;
  warrantyStartMode?: 'sale' | 'delivery';
  warrantyReplacementMode?: 'carry_over' | 'restart';
  landedCostAllocationMethod?: 'value' | 'weight';
  disableLegacyOfflineModes?: boolean;
  updatedByUid?: string;
  updatedAt: string;
}

export interface FinancialSummary {
  grossSalesRevenueEtb: number;
  taxCollectedEtb: number;
  netSalesRevenueEtb: number;
  cogsEtb: number;
  grossProfitEtb: number;
  totalExpensesEtb: number;
  netProfitEtb: number;
  accountsReceivableEtb: number;
  accountsPayableEtb: number;
  cashBalanceEtb: number;
  bankBalanceEtb: number;
  invoiceCount: number;
  quotationCount: number;
  activeImportsCount: number;
}

export interface DashboardMetrics {
  totalGeneratorsOnHand: number;
  totalAvailableGenerators: number;
  totalReservedGenerators: number;
  totalInventoryValueEtb: number;
  totalRetailValueEtb: number;
  activeSkuCount: number;
  serializedUnitCount: number;
  lowStockProducts: Product[];
  outOfStockCount: number;
  warehouseBreakdown: Array<{
    warehouse: string;
    units: number;
    valueEtb: number;
  }>;
  categoryBreakdown: Array<{
    category: string;
    units: number;
    valueEtb: number;
  }>;
}

// Phase 4: Warranty Tracking, Service & Spare Parts History, Delivery Notes / Gate Passes
export type WarrantyStartMode = 'sale' | 'delivery';
export type WarrantyReplacementMode = 'carry_over' | 'restart';
export type WarrantyStatus = 'pending_delivery' | 'active' | 'expired' | 'claimed' | 'void';

export interface WarrantyRecord {
  id: string;
  serialId: string;
  serialNumber: string;
  productId: string;
  productName: string;
  modelNumber: string;
  saleId: string;
  invoiceNumber: string;
  customerId: string;
  customerName: string;
  deliveryNoteId?: string;
  startMode: WarrantyStartMode;
  warrantyMonths: number;
  startDate?: string;
  expiryDate?: string;
  status: WarrantyStatus;
  replacedFromWarrantyId?: string;
  voidReason: string;
  voidedAt?: string;
  createdAt: string;
  updatedAt: string;
}

export type WarrantyClaimStatus = 'open' | 'under_review' | 'approved' | 'rejected' | 'resolved';
export type WarrantyClaimResolutionType = '' | 'repaired' | 'replaced' | 'rejected' | 'other';

export interface WarrantyClaimRecord {
  id: string;
  claimNumber: string;
  warrantyId: string;
  serialId: string;
  serialNumber: string;
  productName: string;
  customerId: string;
  customerName: string;
  reportedByUid: string;
  reportedByName: string;
  reportedAt: string;
  issueDescription: string;
  status: WarrantyClaimStatus;
  decisionNotes: string;
  decidedByUid?: string;
  decidedAt?: string;
  resolutionType: WarrantyClaimResolutionType;
  resolutionNotes: string;
  replacementSerialId?: string;
  replacementSerialNumber?: string;
  claimCostEtb: number | null;
  resolvedByUid?: string;
  resolvedAt?: string;
  createdAt: string;
  updatedAt: string;
}

export type ServiceType = 'installation' | 'scheduled_maintenance' | 'repair' | 'inspection';

export interface ServiceSparePartItem {
  productId: string;
  productName: string;
  modelNumber: string;
  warehouseId?: string;
  quantity: number;
}

export interface ServiceRecord {
  id: string;
  serviceNumber: string;
  serialId: string;
  serialNumber: string;
  productId: string;
  productName: string;
  modelNumber: string;
  customerId?: string;
  customerName: string;
  serviceType: ServiceType;
  serviceDate: string;
  runningHours?: number;
  technicianUid?: string;
  technicianName: string;
  workDescription: string;
  sparePartsUsed: ServiceSparePartItem[];
  partsCostEtb: number | null;
  laborCostEtb: number | null;
  isWarrantyCovered: boolean;
  warrantyClaimId?: string;
  chargeAmountEtb: number;
  linkedSaleId?: string;
  nextServiceDate?: string;
  recordedByUid: string;
  createdAt: string;
  updatedAt: string;
}

export type DeliveryNoteStatus = 'prepared' | 'dispatched' | 'delivered' | 'cancelled';

export interface DeliveryNoteItemRecord {
  id: string;
  deliveryNoteId: string;
  saleLineId: string;
  productId: string;
  productName: string;
  modelNumber: string;
  serialId?: string;
  serialNumber: string;
  quantity: number;
  isActive: boolean;
}

export interface DeliveryNoteRecord {
  id: string;
  dnNumber: string;
  saleId: string;
  invoiceNumber: string;
  customerId: string;
  customerName: string;
  warehouseId: string;
  warehouseName: string;
  branchCode: string;
  status: DeliveryNoteStatus;
  vehiclePlate: string;
  driverName: string;
  deliveryAddress: string;
  dispatchedAt?: string;
  deliveredAt?: string;
  receiverName: string;
  receiverPhoneLast4: string;
  deliveryNoteRemarks: string;
  cancelledReason: string;
  cancelledAt?: string;
  preparedByUid: string;
  preparedByName: string;
  confirmedByUid?: string;
  confirmedByName?: string;
  items: DeliveryNoteItemRecord[];
  createdAt: string;
  updatedAt: string;
}

export interface SerialTimelinePayload {
  serial: {
    id: string;
    serialNo: string;
    productId: string;
    warehouseId: string;
    warehouseName: string;
    status: string;
    soldSaleId?: string;
    saleNumber?: string;
    customerName?: string;
    lastServiceDate?: string;
    nextServiceDate?: string;
    runningHours: number;
    purchaseCostEtb: number | null;
  };
  product: {
    id: string;
    name: string;
    brand: string;
    modelNumber: string;
    equipmentType: string;
    powerKva: number;
    sellingPriceEtb: number;
    defaultWarrantyMonths: number;
    serviceIntervalMonths: number | null;
    serviceIntervalHours: number | null;
  };
  warranty: {
    id: string;
    status: WarrantyStatus;
    startMode: WarrantyStartMode;
    warrantyMonths: number;
    startDate?: string;
    expiryDate?: string;
    voidReason?: string;
  } | null;
  claims: Array<{
    id: string;
    claimNumber: string;
    status: WarrantyClaimStatus;
    issueDescription: string;
    decisionNotes: string;
    resolutionType: WarrantyClaimResolutionType;
    resolutionNotes: string;
    replacementSerialId?: string;
    reportedAt: string;
    resolvedAt?: string;
    claimCostEtb: number | null;
  }>;
  services: Array<{
    id: string;
    serviceNumber: string;
    serviceType: ServiceType;
    serviceDate: string;
    runningHours?: number;
    technicianName: string;
    workDescription: string;
    sparePartsUsed: ServiceSparePartItem[];
    isWarrantyCovered: boolean;
    chargeAmountEtb: number;
    nextServiceDate?: string;
    partsCostEtb: number | null;
    laborCostEtb: number | null;
  }>;
  deliveries: Array<{
    id: string;
    dnNumber: string;
    status: DeliveryNoteStatus;
    driverName: string;
    vehiclePlate: string;
    deliveryAddress: string;
    dispatchedAt?: string;
    deliveredAt?: string;
    receiverName: string;
    receiverPhoneLast4: string;
    createdAt: string;
  }>;
  movements: Array<{
    id: string;
    movementType: string;
    quantityDelta: number;
    reason: string;
    referenceCode: string;
    createdAt: string;
  }>;
}

export interface WarrantyExpiryAlertItem {
  warrantyId: string;
  serialId: string;
  serialNo: string;
  productName: string;
  modelNumber: string;
  customerName: string;
  expiryDate: string;
  daysRemaining: number;
  bucket: '30_days' | '60_days';
  status: WarrantyStatus;
}

export interface ServiceDueAlertItem {
  serialId: string;
  serialNo: string;
  productName: string;
  modelNumber: string;
  customerName: string;
  nextServiceDate: string;
  runningHours: number;
  daysUntilDue: number;
}

export interface WarrantyExpiryAlertPayload {
  generatedAt: string;
  daysAhead: number;
  expiringWarranties: WarrantyExpiryAlertItem[];
  serviceDueUnits: ServiceDueAlertItem[];
}

export type ActiveView =
  | 'dashboard'
  | 'dashboard_drilldown'
  | 'activity'
  | 'stock_overview'
  | 'inventory'
  | 'serials'
  | 'movements'
  | 'reports'
  | 'users'
  | 'phase2_imports'
  | 'phase3_sales'
  | 'phase4_finance'
  | 'warranty_service'
  | 'admin_backup';

// Phase 5: Accounting Integrity, COA, Periods, FX, Landed Cost & Letters of Credit
export type AccountType = 'asset' | 'liability' | 'equity' | 'revenue' | 'cogs' | 'expense';
export type NormalBalance = 'debit' | 'credit';

export interface ChartOfAccountRecord {
  code: string;
  name: string;
  nameAm: string;
  accountType: AccountType;
  normalBalance: NormalBalance;
  isSystem: boolean;
  isActive: boolean;
  description: string;
  lineCount: number;
  debitTotalEtb: number;
  creditTotalEtb: number;
  netBalanceEtb: number;
  updatedAt: string;
}

export interface AccountingPeriodRecord {
  periodYear: number;
  periodMonth: number;
  periodLabel: string;
  status: 'open' | 'closed';
  closedAt?: string;
  closedByName: string;
  reopenedAt?: string;
  reopenedByName: string;
  reopenReason: string;
  notes: string;
  journalCount: number;
}

export interface JournalLineRecord {
  id?: string;
  accountCode: string;
  accountName: string;
  debitEtb: number;
  creditEtb: number;
}

export interface JournalEntryRecord {
  id: string;
  entryNumber: string;
  sourceType: string;
  sourceId: string;
  entryDate: string;
  description: string;
  reversedEntryId?: string;
  reversedByEntryId?: string;
  reversedByEntryNumber?: string;
  postedByUid: string;
  postedByName: string;
  createdAt: string;
  totalDebitEtb: number;
  totalCreditEtb: number;
  lines: JournalLineRecord[];
}

export interface TrialBalanceAccountRow {
  accountCode: string;
  accountName: string;
  accountNameAm: string;
  accountType: AccountType;
  normalBalance: NormalBalance;
  debitTotalEtb: number;
  creditTotalEtb: number;
  netDebitEtb: number;
  netCreditEtb: number;
}

export interface TrialBalanceReport {
  asOfDate: string;
  startDate: string | null;
  accounts: TrialBalanceAccountRow[];
  totalDebitEtb: number;
  totalCreditEtb: number;
  differenceEtb: number;
  isBalanced: boolean;
}

export interface ProfitAndLossJournalReport {
  startDate: string | null;
  endDate: string;
  grossSalesRevenueEtb: number;
  salesReturnsEtb: number;
  realizedFxGainEtb: number;
  otherRevenueEtb: number;
  netRevenueEtb: number;
  cogsEtb: number;
  grossProfitEtb: number;
  realizedFxLossEtb: number;
  operatingExpensesEtb: number;
  netProfitEtb: number;
  accounts: Array<{
    accountCode: string;
    accountName: string;
    accountNameAm: string;
    accountType: AccountType;
    amountEtb: number;
  }>;
}

export interface BalanceSheetAccountRow {
  accountCode: string;
  accountName: string;
  accountNameAm: string;
  balanceEtb: number;
}

export interface BalanceSheetReport {
  asOfDate: string;
  assets: BalanceSheetAccountRow[];
  liabilities: BalanceSheetAccountRow[];
  equity: BalanceSheetAccountRow[];
  currentNetEarningsEtb: number;
  totalAssetsEtb: number;
  totalLiabilitiesEtb: number;
  totalEquityEtb: number;
  totalLiabilitiesAndEquityEtb: number;
  isBalanced: boolean;
}

export interface CashBankJournalReport {
  startDate: string | null;
  endDate: string;
  cashBalanceEtb: number;
  bankBalanceEtb: number;
  lcMarginDepositEtb: number;
  totalLiquidCashBankEtb: number;
  movements: Array<{
    entryNumber: string;
    entryDate: string;
    sourceType: string;
    accountCode: string;
    accountName: string;
    description: string;
    inflowEtb: number;
    outflowEtb: number;
  }>;
}

export interface AccountingReconciliationCheck {
  key: string;
  label: string;
  journalEtb: number;
  subledgerEtb: number;
  varianceEtb: number;
  matched: boolean;
}

export interface AccountingReconciliationReport {
  checkedAt: string;
  overallStatus: 'matched' | 'variance_detected';
  isReconciled: boolean;
  checks: AccountingReconciliationCheck[];
}

export interface AgingPartyRow {
  partyId: string;
  partyName: string;
  creditLimitEtb?: number;
  totalDueEtb: number;
  bucket030Etb: number;
  bucket3160Etb: number;
  bucket6190Etb: number;
  bucket90PlusEtb: number;
}

export interface AgingTotals {
  totalDueEtb: number;
  bucket030Etb: number;
  bucket3160Etb: number;
  bucket6190Etb: number;
  bucket90PlusEtb: number;
}

export interface ArApAgingReport {
  asOfDate: string;
  arRows: AgingPartyRow[];
  arTotals: AgingTotals;
  apRows: AgingPartyRow[];
  apTotals: AgingTotals;
}

export interface CustomerStatementReport {
  customerId: string;
  customerName: string;
  customerType: CustomerType;
  creditLimitEtb: number;
  totalInvoicedEtb: number;
  totalCreditedEtb: number;
  totalNetCollectedEtb: number;
  openBalanceEtb: number;
  availableCreditEtb: number | null;
  transactions: Array<{
    txDate: string;
    txType: string;
    docNumber: string;
    description: string;
    debitEtb: number;
    creditEtb: number;
    runningBalanceEtb: number;
  }>;
}

export interface SupplierStatementReport {
  supplierId: string;
  supplierName: string;
  currency: ImportCurrency;
  totalPayableEtb: number;
  transactions: Array<{
    txDate: string;
    txType: string;
    docNumber: string;
    description: string;
    creditEtb: number;
    debitEtb: number;
    foreignDelta: number;
    runningPayableEtb: number;
  }>;
}

export type PurchaseOrderCostType = 'freight' | 'duty' | 'clearing' | 'port_charges' | 'other';

export interface PurchaseOrderCostLineInput {
  costType: PurchaseOrderCostType;
  description: string;
  currency?: ImportCurrency;
  foreignAmount?: number;
  exchangeRate?: number;
  amountEtb: number;
  vatInputEtb?: number;
}

export interface PoLandedCostReport {
  poId: string;
  poNumber: string;
  supplierName: string;
  status: ImportOrderStatus;
  currency: ImportCurrency;
  exchangeRateToEtb: number;
  foreignTotal: number;
  paidForeign: number;
  allocationMethod: 'value' | 'weight';
  totalWeightKg: number;
  subtotalEtb: number;
  overheadEtb: number;
  totalLandedCostEtb: number;
  paidAmountEtb: number;
  costLines: Array<{
    id: string;
    costType: PurchaseOrderCostType;
    description: string;
    amountEtb: number;
    vatInputEtb: number;
    paidAmountEtb: number;
    paidVatInputEtb: number;
    paidAt?: string;
    paymentAccount?: string;
    paymentReference?: string;
    currency: ImportCurrency;
    foreignAmount: number;
    exchangeRate: number;
  }>;
  lines: Array<{
    poLineId: string;
    productId: string;
    productName: string;
    modelNumber: string;
    weightKg: number;
    lineWeightKg: number;
    quantity: number;
    receivedQuantity: number;
    unitForeignCost: number;
    merchandiseEtb: number;
    allocatedOverheadEtb: number;
    unitLandedCostEtb: number;
    lineLandedTotalEtb: number;
  }>;
  receipts: Array<{
    id: string;
    receiptNumber: string;
    receivedDate: string;
    subtotalLandedEtb: number;
    merchandiseEtb: number;
    overheadEtb: number;
    notes: string;
  }>;
}

export interface InventoryValuationRow {
  productId: string;
  productName: string;
  modelNumber: string;
  warehouseId: string;
  warehouseCode: string;
  warehouseName: string;
  quantityOnHand: number;
  weightedUnitCostEtb: number;
  totalValueEtb: number;
}

export interface InventoryValuationReport {
  asOfDate: string;
  glInventoryEtb: number;
  subledgerTotalEtb: number;
  varianceEtb: number;
  hasVariance: boolean;
  totalUnits: number;
  rows: InventoryValuationRow[];
}

export interface UnrealizedFxReport {
  rows: Array<{
    poId: string;
    poNumber: string;
    supplierName: string;
    currency: ImportCurrency;
    openForeign: number;
    bookedRate: number;
    spotRate: number;
    bookedEtb: number;
    spotEtb: number;
    unrealizedGainLossEtb: number;
  }>;
  totalBookedEtb: number;
  totalRevaluedEtb: number;
  totalUnrealizedGainLossEtb: number;
}

export type LetterOfCreditStatus = 'draft' | 'opened' | 'utilized' | 'amended' | 'expired' | 'closed';

export interface LetterOfCreditRecord {
  id: string;
  lcNumber: string;
  purchaseOrderId?: string;
  poNumber: string;
  supplierId: string;
  supplierName: string;
  issuingBank: string;
  currency: ImportCurrency;
  lcAmountForeign: number;
  exchangeRateToEtb: number;
  lcAmountEtb: number;
  marginPercent: number;
  marginAmountEtb: number;
  marginPosted: boolean;
  status: LetterOfCreditStatus;
  issueDate: string;
  expiryDate: string;
  daysUntilExpiry: number;
  notes: string;
  updatedAt: string;
}

export interface LcExpiryAlertRecord {
  id: string;
  lcNumber: string;
  supplierName: string;
  issuingBank: string;
  currency: ImportCurrency;
  lcAmountForeign: number;
  marginAmountEtb: number;
  status: LetterOfCreditStatus;
  expiryDate: string;
  daysUntilExpiry: number;
}

export type DashboardPeriod = 'today' | 'week' | 'month' | 'year';

export type DashboardDrilldownMetric =
  | 'sales'
  | 'profit'
  | 'gross_profit'
  | 'receivables'
  | 'cash_bank'
  | 'payables';

export type ActivityCategory = 'sales' | 'stock' | 'money' | 'users' | 'settings';

export type DashboardAttentionId =
  | 'reconciliation_variance'
  | 'discount_approval'
  | 'overdue_receivables'
  | 'low_stock'
  | 'expiring_warranties'
  | 'backup_overdue'
  | 'database_size';

export interface DashboardKpiPair {
  current_etb: number;
  previous_etb: number;
}

export interface DashboardReceivablesKpi extends DashboardKpiPair {
  overdue_etb: number;
  overdue_count: number;
}

export interface DashboardCashBankKpi extends DashboardKpiPair {
  cash_etb: number;
  bank_etb: number;
}

export interface DashboardPayablesKpi extends DashboardKpiPair {
  merchandise_etb: number;
  accrued_costs_etb: number;
}

export interface DashboardAttentionItem {
  id: DashboardAttentionId;
  severity: 'critical' | 'warning' | 'info';
  count: number;
  amount_etb: number;
  target_view: ActiveView;
}

export interface DashboardTrendPoint {
  bucket_key: string;
  label: string;
  net_sales_etb: number;
  net_profit_etb: number;
}

export interface OwnerActivityEvent {
  id: string;
  actor_uid: string | null;
  actor_name: string;
  actor_role: string;
  action: string;
  category?: ActivityCategory;
  entity_type: string;
  entity_id: string | null;
  summary: string;
  metadata: Record<string, unknown>;
  created_at: string;
}

export interface OwnerDashboardPayload {
  scope: 'owner' | 'sales' | 'warehouse';
  role: string;
  period: DashboardPeriod;
  current_start: string;
  current_end: string;
  previous_start: string;
  previous_end: string;
  kpis?: {
    sales: DashboardKpiPair;
    profit: DashboardKpiPair;
    gross_profit: DashboardKpiPair;
    receivables: DashboardReceivablesKpi;
    cash_bank: DashboardCashBankKpi;
    payables: DashboardPayablesKpi;
  };
  attention_items: DashboardAttentionItem[];
  trend: DashboardTrendPoint[];
  recent_activity: OwnerActivityEvent[];
  sales_summary?: {
    net_sales_etb: number;
    open_receivables_etb: number;
    overdue_count: number;
    invoice_count: number;
    open_quotations_count: number;
    available_units: number;
  };
  warehouse_summary?: {
    active_skus: number;
    total_units_on_hand: number;
    available_units: number;
    reserved_units: number;
    low_or_out_count: number;
    pending_deliveries_count: number;
    open_pos_count: number;
  };
}

export interface DrilldownByCustomerRow {
  customer_id: string;
  customer_name: string;
  invoice_count: number;
  net_sales_etb: number;
}

export interface DrilldownByProductRow {
  product_id: string;
  product_name: string;
  model_number: string;
  quantity_sold: number;
  net_sales_etb: number;
}

export interface DrilldownBySalespersonRow {
  salesperson_uid: string | null;
  salesperson_name: string;
  invoice_count: number;
  net_sales_etb: number;
}

export interface DrilldownAccountRow {
  account_code: string;
  account_name: string;
  account_name_am?: string;
  account_type: string;
  amount_etb: number;
}

export interface DrilldownDocumentRow {
  id: string;
  doc_number: string;
  doc_type: string;
  doc_date: string;
  party_name: string;
  actor_name?: string;
  net_amount_etb?: number;
  total_amount_etb?: number;
  paid_amount_etb?: number;
  balance_due_etb?: number;
  days_open?: number;
  is_overdue?: boolean;
  description?: string;
  inflow_etb?: number;
  outflow_etb?: number;
  status?: string;
}

export interface DashboardDrilldownPayload {
  metric: DashboardDrilldownMetric;
  period: DashboardPeriod;
  start_date: string;
  end_date: string;
  summary: Record<string, number>;
  by_customer: DrilldownByCustomerRow[];
  by_product: DrilldownByProductRow[];
  by_salesperson: DrilldownBySalespersonRow[];
  accounts: DrilldownAccountRow[];
  documents: DrilldownDocumentRow[];
}

export interface ActivityFeedActor {
  uid: string;
  display_name: string;
  role: string;
}

export interface ActivityFeedPayload {
  chain_valid: boolean;
  chain_total_rows: number;
  chain_detail: string;
  actors: ActivityFeedActor[];
  events: OwnerActivityEvent[];
}


