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
  productId: string;
  productName: string;
  modelNumber: string;
  isSerialized: boolean;
  quantity: number;
  unitForeignCost: number;
  unitLandedCostEtb: number;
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
  freightCostEtb: number;
  customsDutyEtb: number;
  otherCostsEtb: number;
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
  recordedByUid: string;
  recordedByName: string;
  recordedByEmail: string;
  createdAt: string;
}

export interface LedgerEntry {
  id: string;
  account: FinancialAccount;
  entryType: 'Inflow' | 'Outflow';
  sourceType: 'Sale Payment' | 'Import Payment' | 'Expense' | 'Manual';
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
  defaultCurrency: 'ETB';
  quoteExpiryHours?: number;
  maxUnapprovedDiscountPercent?: number;
  periodLockBefore?: string;
  lastBackupAt?: string;
  backupPublicKeyPem?: string;
  warrantyStartMode?: 'sale' | 'delivery';
  warrantyReplacementMode?: 'carry_over' | 'restart';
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
