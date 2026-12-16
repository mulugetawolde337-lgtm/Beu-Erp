import {
  DashboardMetrics,
  EquipmentType,
  MovementType,
  Product,
  SerialStatus,
  SerialUnit,
  StockMovement,
  StockStatus,
} from '../types/erp';

export function inferEquipmentType(
  product: Pick<Product, 'equipmentType' | 'category'>,
): EquipmentType {
  if (product.equipmentType === EquipmentType.WATER_PUMP) return EquipmentType.WATER_PUMP;
  if (product.equipmentType === EquipmentType.GENERATOR) return EquipmentType.GENERATOR;
  return product.category.toLowerCase().includes('pump')
    ? EquipmentType.WATER_PUMP
    : EquipmentType.GENERATOR;
}

export function getPowerUnitLabel(
  product: Pick<Product, 'equipmentType' | 'category'>,
): 'kW' | 'kVA' {
  return inferEquipmentType(product) === EquipmentType.WATER_PUMP ? 'kW' : 'kVA';
}

export function getAvailableQuantity(quantityOnHand: number, quantityReserved: number): number {
  return Math.max(0, quantityOnHand - quantityReserved);
}

export function computeStockStatus(
  quantityOnHand: number,
  quantityReserved: number,
  minStockLevel: number,
): StockStatus {
  const available = getAvailableQuantity(quantityOnHand, quantityReserved);
  if (quantityOnHand <= 0 || available <= 0) {
    return StockStatus.OUT_OF_STOCK;
  }
  if (available <= minStockLevel) {
    return StockStatus.LOW_STOCK;
  }
  return StockStatus.IN_STOCK;
}

export function normalizeSerialNumber(raw: string): string {
  return raw.trim().toUpperCase().replace(/[^A-Z0-9_-]/g, '');
}

export function parseSerialNumbersInput(raw: string): string[] {
  return raw
    .split(/[\n,;]+/)
    .map((s) => normalizeSerialNumber(s))
    .filter((s) => s.length > 0);
}

export interface SerialValidationResult {
  valid: boolean;
  errorCode?: 'EMPTY_SERIALS' | 'COUNT_MISMATCH' | 'DUPLICATE_IN_INPUT' | 'ALREADY_EXISTS' | 'INVALID_FORMAT';
  duplicates?: string[];
  normalized: string[];
}

export function validateSerialList(
  rawSerials: string[],
  expectedCount: number,
  existingSerialNumbers: Set<string>,
): SerialValidationResult {
  const normalized = rawSerials.map((s) => normalizeSerialNumber(s)).filter(Boolean);

  if (expectedCount > 0 && normalized.length === 0) {
    return { valid: false, errorCode: 'EMPTY_SERIALS', normalized };
  }

  for (const s of normalized) {
    if (s.length < 3 || s.length > 80 || !/^[A-Z0-9_-]+$/.test(s)) {
      return { valid: false, errorCode: 'INVALID_FORMAT', normalized };
    }
  }

  if (normalized.length !== expectedCount) {
    return { valid: false, errorCode: 'COUNT_MISMATCH', normalized };
  }

  const seen = new Set<string>();
  const inputDupes: string[] = [];
  for (const s of normalized) {
    if (seen.has(s)) {
      inputDupes.push(s);
    }
    seen.add(s);
  }
  if (inputDupes.length > 0) {
    return { valid: false, errorCode: 'DUPLICATE_IN_INPUT', duplicates: inputDupes, normalized };
  }

  const existingDupes = normalized.filter((s) => existingSerialNumbers.has(s));
  if (existingDupes.length > 0) {
    return { valid: false, errorCode: 'ALREADY_EXISTS', duplicates: existingDupes, normalized };
  }

  return { valid: true, normalized };
}

export interface StockOperationInput {
  movementType: MovementType;
  quantity: number; // positive integer for receive/transfer/reserve/release; signed integer for adjustment
  toLocation?: string;
  reason: string;
}

export interface StockOperationOutput {
  ok: boolean;
  errorCode?:
    | 'INVALID_QUANTITY'
    | 'REASON_REQUIRED'
    | 'INSUFFICIENT_AVAILABLE_STOCK'
    | 'INSUFFICIENT_RESERVED_STOCK'
    | 'SAME_WAREHOUSE'
    | 'DESTINATION_REQUIRED'
    | 'NEGATIVE_STOCK_BLOCKED';
  nextQuantityOnHand: number;
  nextQuantityReserved: number;
  nextWarehouseLocation: string;
  nextStockStatus: StockStatus;
  quantityDelta: number;
}

export function calculateStockOperation(
  product: Pick<Product, 'quantityOnHand' | 'quantityReserved' | 'minStockLevel' | 'warehouseLocation'>,
  input: StockOperationInput,
): StockOperationOutput {
  const reason = input.reason.trim();
  if (reason.length < 2) {
    return {
      ok: false,
      errorCode: 'REASON_REQUIRED',
      nextQuantityOnHand: product.quantityOnHand,
      nextQuantityReserved: product.quantityReserved,
      nextWarehouseLocation: product.warehouseLocation,
      nextStockStatus: computeStockStatus(product.quantityOnHand, product.quantityReserved, product.minStockLevel),
      quantityDelta: 0,
    };
  }

  const qty = Math.trunc(input.quantity);
  if (input.movementType !== MovementType.ADJUSTMENT && (!Number.isFinite(qty) || qty <= 0)) {
    return {
      ok: false,
      errorCode: 'INVALID_QUANTITY',
      nextQuantityOnHand: product.quantityOnHand,
      nextQuantityReserved: product.quantityReserved,
      nextWarehouseLocation: product.warehouseLocation,
      nextStockStatus: computeStockStatus(product.quantityOnHand, product.quantityReserved, product.minStockLevel),
      quantityDelta: 0,
    };
  }

  const available = getAvailableQuantity(product.quantityOnHand, product.quantityReserved);
  let nextOnHand = product.quantityOnHand;
  let nextReserved = product.quantityReserved;
  let nextLocation = product.warehouseLocation;
  let delta = 0;

  switch (input.movementType) {
    case MovementType.RECEIVE: {
      nextOnHand = product.quantityOnHand + qty;
      delta = qty;
      if (input.toLocation && input.toLocation.trim()) {
        nextLocation = input.toLocation.trim();
      }
      break;
    }
    case MovementType.TRANSFER: {
      const dest = (input.toLocation ?? '').trim();
      if (!dest) {
        return {
          ok: false,
          errorCode: 'DESTINATION_REQUIRED',
          nextQuantityOnHand: product.quantityOnHand,
          nextQuantityReserved: product.quantityReserved,
          nextWarehouseLocation: product.warehouseLocation,
          nextStockStatus: computeStockStatus(product.quantityOnHand, product.quantityReserved, product.minStockLevel),
          quantityDelta: 0,
        };
      }
      if (dest.toLowerCase() === product.warehouseLocation.trim().toLowerCase()) {
        return {
          ok: false,
          errorCode: 'SAME_WAREHOUSE',
          nextQuantityOnHand: product.quantityOnHand,
          nextQuantityReserved: product.quantityReserved,
          nextWarehouseLocation: product.warehouseLocation,
          nextStockStatus: computeStockStatus(product.quantityOnHand, product.quantityReserved, product.minStockLevel),
          quantityDelta: 0,
        };
      }
      if (qty > available) {
        return {
          ok: false,
          errorCode: 'INSUFFICIENT_AVAILABLE_STOCK',
          nextQuantityOnHand: product.quantityOnHand,
          nextQuantityReserved: product.quantityReserved,
          nextWarehouseLocation: product.warehouseLocation,
          nextStockStatus: computeStockStatus(product.quantityOnHand, product.quantityReserved, product.minStockLevel),
          quantityDelta: 0,
        };
      }
      // Transfer moves stock location for this SKU when transferring whole lot or updates warehouse
      nextLocation = dest;
      delta = 0;
      break;
    }
    case MovementType.ADJUSTMENT: {
      if (!Number.isFinite(qty) || qty === 0) {
        return {
          ok: false,
          errorCode: 'INVALID_QUANTITY',
          nextQuantityOnHand: product.quantityOnHand,
          nextQuantityReserved: product.quantityReserved,
          nextWarehouseLocation: product.warehouseLocation,
          nextStockStatus: computeStockStatus(product.quantityOnHand, product.quantityReserved, product.minStockLevel),
          quantityDelta: 0,
        };
      }
      const proposed = product.quantityOnHand + qty;
      if (proposed < product.quantityReserved || proposed < 0) {
        return {
          ok: false,
          errorCode: 'NEGATIVE_STOCK_BLOCKED',
          nextQuantityOnHand: product.quantityOnHand,
          nextQuantityReserved: product.quantityReserved,
          nextWarehouseLocation: product.warehouseLocation,
          nextStockStatus: computeStockStatus(product.quantityOnHand, product.quantityReserved, product.minStockLevel),
          quantityDelta: 0,
        };
      }
      nextOnHand = proposed;
      delta = qty;
      break;
    }
    case MovementType.RESERVE: {
      if (qty > available) {
        return {
          ok: false,
          errorCode: 'INSUFFICIENT_AVAILABLE_STOCK',
          nextQuantityOnHand: product.quantityOnHand,
          nextQuantityReserved: product.quantityReserved,
          nextWarehouseLocation: product.warehouseLocation,
          nextStockStatus: computeStockStatus(product.quantityOnHand, product.quantityReserved, product.minStockLevel),
          quantityDelta: 0,
        };
      }
      nextReserved = product.quantityReserved + qty;
      delta = -qty;
      break;
    }
    case MovementType.RELEASE: {
      if (qty > product.quantityReserved) {
        return {
          ok: false,
          errorCode: 'INSUFFICIENT_RESERVED_STOCK',
          nextQuantityOnHand: product.quantityOnHand,
          nextQuantityReserved: product.quantityReserved,
          nextWarehouseLocation: product.warehouseLocation,
          nextStockStatus: computeStockStatus(product.quantityOnHand, product.quantityReserved, product.minStockLevel),
          quantityDelta: 0,
        };
      }
      nextReserved = product.quantityReserved - qty;
      delta = qty;
      break;
    }
    case MovementType.SALE: {
      if (qty > product.quantityOnHand) {
        return {
          ok: false,
          errorCode: 'INSUFFICIENT_AVAILABLE_STOCK',
          nextQuantityOnHand: product.quantityOnHand,
          nextQuantityReserved: product.quantityReserved,
          nextWarehouseLocation: product.warehouseLocation,
          nextStockStatus: computeStockStatus(product.quantityOnHand, product.quantityReserved, product.minStockLevel),
          quantityDelta: 0,
        };
      }
      nextOnHand = product.quantityOnHand - qty;
      nextReserved = Math.min(product.quantityReserved, nextOnHand);
      delta = -qty;
      break;
    }
  }

  return {
    ok: true,
    nextQuantityOnHand: nextOnHand,
    nextQuantityReserved: nextReserved,
    nextWarehouseLocation: nextLocation,
    nextStockStatus: computeStockStatus(nextOnHand, nextReserved, product.minStockLevel),
    quantityDelta: delta,
  };
}

export function computeDashboardMetrics(
  products: Product[],
  serialUnits: SerialUnit[],
  includeValuation = false,
): DashboardMetrics {
  let totalGeneratorsOnHand = 0;
  let totalReservedGenerators = 0;
  let totalInventoryValueEtb = 0;
  let totalRetailValueEtb = 0;
  let outOfStockCount = 0;
  const lowStockProducts: Product[] = [];

  const warehouseMap = new Map<string, { units: number; valueEtb: number }>();
  const categoryMap = new Map<string, { units: number; valueEtb: number }>();

  for (const p of products) {
    totalGeneratorsOnHand += p.quantityOnHand;
    totalReservedGenerators += p.quantityReserved;
    const costValue = includeValuation ? p.quantityOnHand * p.purchaseCostEtb : 0;
    const retailValue = p.quantityOnHand * p.sellingPriceEtb;
    totalInventoryValueEtb += costValue;
    totalRetailValueEtb += retailValue;

    const status = computeStockStatus(p.quantityOnHand, p.quantityReserved, p.minStockLevel);
    if (status === StockStatus.OUT_OF_STOCK) {
      outOfStockCount += 1;
      lowStockProducts.push(p);
    } else if (status === StockStatus.LOW_STOCK) {
      lowStockProducts.push(p);
    }

    const whKey = p.warehouseLocation || 'Unassigned';
    const whPrev = warehouseMap.get(whKey) ?? { units: 0, valueEtb: 0 };
    warehouseMap.set(whKey, {
      units: whPrev.units + p.quantityOnHand,
      valueEtb: whPrev.valueEtb + costValue,
    });

    const catKey = p.category || 'Other';
    const catPrev = categoryMap.get(catKey) ?? { units: 0, valueEtb: 0 };
    categoryMap.set(catKey, {
      units: catPrev.units + p.quantityOnHand,
      valueEtb: catPrev.valueEtb + costValue,
    });
  }

  const warehouseBreakdown = Array.from(warehouseMap.entries())
    .map(([warehouse, stats]) => ({ warehouse, ...stats }))
    .sort((a, b) => (includeValuation ? b.valueEtb - a.valueEtb : b.units - a.units));

  const categoryBreakdown = Array.from(categoryMap.entries())
    .map(([category, stats]) => ({ category, ...stats }))
    .sort((a, b) => (includeValuation ? b.valueEtb - a.valueEtb : b.units - a.units));

  const serializedActiveCount = serialUnits.filter((u) => u.status !== SerialStatus.SOLD).length;

  return {
    totalGeneratorsOnHand,
    totalAvailableGenerators: Math.max(0, totalGeneratorsOnHand - totalReservedGenerators),
    totalReservedGenerators,
    totalInventoryValueEtb: includeValuation ? totalInventoryValueEtb : 0,
    totalRetailValueEtb,
    activeSkuCount: products.length,
    serializedUnitCount: serializedActiveCount,
    lowStockProducts: lowStockProducts.sort((a, b) => a.quantityOnHand - b.quantityOnHand),
    outOfStockCount,
    warehouseBreakdown,
    categoryBreakdown,
  };
}

export function formatEtb(value: number): string {
  return `${new Intl.NumberFormat('en-US', {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  }).format(value)} ETB`;
}

export function formatInteger(value: number): string {
  return new Intl.NumberFormat('en-US').format(value);
}

function escapeCsvCell(value: unknown): string {
  const raw = String(value ?? '');
  const safe = /^[=+\-@\t\r]/.test(raw) ? `'${raw}` : raw;
  return `"${safe.replace(/"/g, '""')}"`;
}

export function productsToCsv(
  products: Product[],
  includeCosts: boolean,
  companyName?: string,
): string {
  const headers = [
    ...(companyName ? ['Company'] : []),
    'Model Number',
    'Product Name',
    'Equipment Type',
    'Brand',
    'Category',
    'Power (kVA / kW)',
    'Fuel / Power Type',
    'Manufacturer',
    'Warehouse',
    'On Hand',
    'Reserved',
    'Available',
    'Min Stock',
    'Status',
    ...(includeCosts ? ['Purchase Cost (ETB)', 'Total Valuation (ETB)'] : []),
    'Selling Price (ETB)',
  ];

  const rows = products.map((p) => {
    const eqType = inferEquipmentType(p);
    const unit = getPowerUnitLabel(p);
    return [
      ...(companyName ? [companyName] : []),
      p.modelNumber,
      p.name,
      eqType,
      p.brand,
      p.category,
      `${p.powerKva} ${unit}`,
      p.fuelType,
      p.manufacturer,
      p.warehouseLocation,
      p.quantityOnHand,
      p.quantityReserved,
      getAvailableQuantity(p.quantityOnHand, p.quantityReserved),
      p.minStockLevel,
      p.stockStatus,
      ...(includeCosts ? [p.purchaseCostEtb.toFixed(2), (p.quantityOnHand * p.purchaseCostEtb).toFixed(2)] : []),
      p.sellingPriceEtb.toFixed(2),
    ];
  });

  return [headers.map(escapeCsvCell).join(','), ...rows.map((r) => r.map(escapeCsvCell).join(','))].join('\n');
}

export function movementsToCsv(movements: StockMovement[]): string {
  const headers = [
    'Date',
    'Product Name',
    'Serial Number',
    'Movement Type',
    'Quantity Delta',
    'Balance After',
    'From Warehouse',
    'To Warehouse',
    'Reason',
    'Reference',
    'Performed By',
  ];

  const rows = movements.map((m) => [
    m.createdAt,
    m.productName,
    m.serialNumber || '-',
    m.movementType,
    m.quantityDelta,
    m.quantityAfter,
    m.fromLocation || '-',
    m.toLocation || '-',
    m.reason,
    m.referenceCode || '-',
    m.performedByEmail,
  ]);

  return [headers.map(escapeCsvCell).join(','), ...rows.map((r) => r.map(escapeCsvCell).join(','))].join('\n');
}
