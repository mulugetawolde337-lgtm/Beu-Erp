import type {
  EquipmentType,
  FuelType,
  Language,
  MovementType,
  Product,
  UserRole,
} from './erp';

export interface CreateEmployeePayload {
  displayName: string;
  email: string;
  role: UserRole;
  department: string;
  setupMode: 'initial_password' | 'email_setup';
  initialPassword?: string;
}

export interface SaveCompanyProfilePayload {
  companyName: string;
  businessSubtitle?: string;
  logoUrl?: string;
  companyEmail?: string;
  registrationNumber?: string;
  phone?: string;
  address?: string;
  isInitialSetup?: boolean;
}

export interface CompleteFirstTimeSetupPayload {
  companyName: string;
  companyEmail?: string;
  phone?: string;
  address?: string;
  adminDisplayName: string;
  adminEmail: string;
  adminPassword: string;
  preferredLanguage: Language;
  useLocalOnly?: boolean;
}

export interface RegisterProductPayload {
  name: string;
  brand: string;
  modelNumber: string;
  equipmentType?: EquipmentType;
  category: string;
  specifications: string;
  powerKva: number;
  fuelType: FuelType;
  manufacturer: string;
  purchaseCostEtb: number;
  sellingPriceEtb: number;
  quantityOnHand: number;
  minStockLevel: number;
  warehouseLocation: string;
  imageUrl: string;
  isSerialized: boolean;
  serialNumbers: string[];
  weightKg?: number;
  defaultWarrantyMonths?: number;
  serviceIntervalMonths?: number | null;
  serviceIntervalHours?: number | null;
}

export interface ExecuteStockMovementPayload {
  product: Product;
  movementType: MovementType;
  quantity: number;
  toLocation?: string;
  reason: string;
  referenceCode?: string;
  selectedSerials: string[];
  newSerials: string[];
}
