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
  productId: string;
  productName: string;
  modelNumber: string;
  quantity: number;
  unitPriceEtb: number;
  unitCostEtb: number;
  serialNumbers: string[];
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
  | 'admin_backup';
