import { getSupabaseClient } from '../lib/supabase';
import {
  EquipmentType,
  FuelType,
  MovementType,
  Product,
  UserRole,
} from '../types/erp';
import {
  createCustomerSupabase,
  executeStockMovementSupabase,
  fetchSupabaseCatalogWithStock,
  fetchSupabaseCustomersAndSales,
  fetchSupabaseSerialUnitsWithProducts,
  finalizeInvoiceSupabase,
  registerProductSupabase,
  saveSaleDraftSupabase,
} from './supabasePhase2';
import {
  createExpenseSupabase,
  createSupplierSupabase,
  fetchSupabaseImportOrders,
  fetchSupabaseSuppliers,
} from './supabasePhase3';
import {
  confirmDeliveryNoteSupabase,
  createDeliveryNoteSupabase,
  createWarrantyClaimSupabase,
  decideWarrantyClaimSupabase,
  dispatchDeliveryNoteSupabase,
  recordServiceSupabase,
  resolveWarrantyClaimSupabase,
} from './supabasePhase4';
import {
  createPurchaseOrderV2Supabase,
  getPoLandedCostReportSupabase,
  receivePurchaseOrderPartialSupabase,
  recordImportCostPaymentSupabase,
  recordImportPaymentFxSupabase,
  upsertLetterOfCreditSupabase,
} from './supabasePhase5';

export interface SampleCompanySeedResult {
  alreadyLoaded: boolean;
  productsCreated: number;
  suppliersCreated: number;
  customersCreated: number;
  purchaseOrdersCreated: number;
  invoicesCreated: number;
  expensesCreated: number;
}

function isoDateDaysFromToday(offsetDays: number): string {
  const d = new Date();
  d.setDate(d.getDate() + offsetDays);
  return d.toISOString().slice(0, 10);
}

/**
 * Populates a realistic Ethiopian Generator & Water Pump Import/Distribution company
 * dataset strictly via server-authoritative Supabase RPCs so stock ledger, serials,
 * landed costs, FX variance, warranties, delivery notes, and GL journals reconcile 100%.
 */
export async function seedSupabaseSampleCompanyData(): Promise<SampleCompanySeedResult> {
  const [existingProducts, existingSuppliers] = await Promise.all([
    fetchSupabaseCatalogWithStock(UserRole.SUPER_ADMIN),
    fetchSupabaseSuppliers(true),
  ]);
  const [existingSalesData, existingPOs] = await Promise.all([
    fetchSupabaseCustomersAndSales({
      role: UserRole.SUPER_ADMIN,
      usersDir: [],
      products: existingProducts,
    }),
    fetchSupabaseImportOrders(existingProducts, true),
  ]);

  if (existingSalesData.sales.length > 0 || existingPOs.length > 0) {
    return {
      alreadyLoaded: true,
      productsCreated: 0,
      suppliersCreated: 0,
      customersCreated: 0,
      purchaseOrdersCreated: 0,
      invoicesCreated: 0,
      expensesCreated: 0,
    };
  }

  let productsCreated = 0;
  let suppliersCreated = 0;
  let customersCreated = 0;
  let purchaseOrdersCreated = 0;
  let invoicesCreated = 0;
  let expensesCreated = 0;

  const productByModel = new Map<string, string>(
    existingProducts.map((p) => [p.modelNumber.trim().toUpperCase(), p.id]),
  );

  const sampleProducts = [
    {
      equipmentType: EquipmentType.GENERATOR,
      name: 'BEU PowerLine 250 kVA Silent Diesel',
      brand: 'Perkins / Stamford',
      modelNumber: 'BEU-P250S',
      category: 'Industrial Silent Canopy',
      specifications: '400V/230V 3-Phase, 50Hz, 1500 RPM, DeepSea DSE7320 Controller, Acoustic Canopy',
      powerKva: 250,
      fuelType: FuelType.DIESEL,
      manufacturer: 'Perkins Engines UK',
      purchaseCostEtb: 4510000,
      sellingPriceEtb: 5950000,
      minStockLevel: 2,
      warehouseLocation: 'Kaliti Main Hub',
      imageUrl: '/src/assets/images/hero_diesel_generator_1797185680153.jpg',
      isSerialized: true,
      weightKg: 2650,
      defaultWarrantyMonths: 24,
      serviceIntervalMonths: 6,
      serviceIntervalHours: 250,
    },
    {
      equipmentType: EquipmentType.GENERATOR,
      name: 'Atlas Heavy 500 kVA Containerized Set',
      brand: 'Cummins Power',
      modelNumber: 'BEU-C500C',
      category: 'Heavy Containerized',
      specifications: '20ft ISO Acoustic Container, 400V 3-Phase, Auto Transfer Switch Ready',
      powerKva: 500,
      fuelType: FuelType.DIESEL,
      manufacturer: 'Cummins Industrial',
      purchaseCostEtb: 9020000,
      sellingPriceEtb: 11450000,
      minStockLevel: 1,
      warehouseLocation: 'Kaliti Main Hub',
      imageUrl: '/src/assets/images/gen_heavy_container_1797185679715.jpg',
      isSerialized: true,
      weightKg: 4800,
      defaultWarrantyMonths: 24,
      serviceIntervalMonths: 6,
      serviceIntervalHours: 250,
    },
    {
      equipmentType: EquipmentType.GENERATOR,
      name: 'PowerForce S100 Silent Canopy',
      brand: 'Baudouin',
      modelNumber: 'BEU-S100SC',
      category: 'Industrial Silent Canopy',
      specifications: '100 kVA Prime Power, 68 dBA @ 7m, Integrated 240L Base Fuel Tank',
      powerKva: 100,
      fuelType: FuelType.DIESEL,
      manufacturer: 'Moteurs Baudouin',
      purchaseCostEtb: 2050000,
      sellingPriceEtb: 2680000,
      minStockLevel: 2,
      warehouseLocation: 'Bole Showroom',
      imageUrl: '/src/assets/images/gen_industrial_silent_1797185679512.jpg',
      isSerialized: true,
      weightKg: 1380,
      defaultWarrantyMonths: 18,
      serviceIntervalMonths: 6,
      serviceIntervalHours: 250,
    },
    {
      equipmentType: EquipmentType.GENERATOR,
      name: 'BEU FieldPro 15 kVA Portable Frame',
      brand: 'Kubota',
      modelNumber: 'BEU-FP15',
      category: 'Portable Diesel',
      specifications: '15 kVA Heavy Duty Roll-Cage, Electric Key Start, Twin 230V/400V Outlets',
      powerKva: 15,
      fuelType: FuelType.DIESEL,
      manufacturer: 'Kubota Corp',
      purchaseCostEtb: 395000,
      sellingPriceEtb: 545000,
      minStockLevel: 3,
      warehouseLocation: 'Bole Showroom',
      imageUrl: '/src/assets/images/gen_portable_yellow_1797185679277.jpg',
      isSerialized: true,
      weightKg: 295,
      defaultWarrantyMonths: 12,
      serviceIntervalMonths: 6,
      serviceIntervalHours: 250,
    },
    {
      equipmentType: EquipmentType.WATER_PUMP,
      name: 'BEU AquaFlow 30 kW Diesel Irrigation Pump',
      brand: 'Yanmar / Pedrollo',
      modelNumber: 'BEU-WP30D',
      category: 'Diesel Water Pump',
      specifications: '30 kW Centrifugal Pump, Max Head 75m, Flow 180 m3/h, Cast-Iron Impeller',
      powerKva: 30,
      fuelType: FuelType.DIESEL,
      manufacturer: 'Pedrollo / Yanmar Industrial',
      purchaseCostEtb: 640000,
      sellingPriceEtb: 865000,
      minStockLevel: 2,
      warehouseLocation: 'Kaliti Main Hub',
      imageUrl: '/src/assets/images/pump_diesel_irrigation_1797264867881.jpg',
      isSerialized: true,
      weightKg: 540,
      defaultWarrantyMonths: 12,
      serviceIntervalMonths: 6,
      serviceIntervalHours: 300,
    },
    {
      equipmentType: EquipmentType.WATER_PUMP,
      name: 'BEU HelioSub 7.5 kW Solar Borehole Pump',
      brand: 'Grundfos / Lorentz',
      modelNumber: 'BEU-WSP75',
      category: 'Solar Water Pump',
      specifications: '7.5 kW 6-inch Stainless Borehole Pump, Max Head 190m, MPPT Solar Inverter',
      powerKva: 7.5,
      fuelType: FuelType.SOLAR,
      manufacturer: 'Grundfos Water Systems',
      purchaseCostEtb: 485000,
      sellingPriceEtb: 660000,
      minStockLevel: 2,
      warehouseLocation: 'Bole Showroom',
      imageUrl: '/src/assets/images/pump_solar_submersible_1797264867016.jpg',
      isSerialized: true,
      weightKg: 145,
      defaultWarrantyMonths: 24,
      serviceIntervalMonths: 12,
      serviceIntervalHours: null,
    },
    {
      equipmentType: EquipmentType.GENERATOR,
      name: '250-Hour Preventive Maintenance Filter & Oil Kit',
      brand: 'Fleetguard / Perkins',
      modelNumber: 'BEU-SVC-KIT',
      category: 'Commercial Enclosed',
      specifications: 'OEM Fuel Filter, Dual Oil Filter, Air Element & 20L 15W-40 Heavy Duty Oil',
      powerKva: 0,
      fuelType: FuelType.DIESEL,
      manufacturer: 'Cummins Filtration',
      purchaseCostEtb: 18500,
      sellingPriceEtb: 32000,
      minStockLevel: 5,
      warehouseLocation: 'Kaliti Main Hub',
      imageUrl: '/src/assets/images/gen_inverter_compact_1797185683062.jpg',
      isSerialized: false,
      weightKg: 14,
      defaultWarrantyMonths: 0,
      serviceIntervalMonths: null,
      serviceIntervalHours: null,
    },
  ];

  for (const prod of sampleProducts) {
    if (!productByModel.has(prod.modelNumber)) {
      const id = await registerProductSupabase({
        ...prod,
        quantityOnHand: 0,
        serialNumbers: [],
      });
      productByModel.set(prod.modelNumber, id);
      productsCreated += 1;
    }
  }

  const idP250 = productByModel.get('BEU-P250S')!;
  const idC500 = productByModel.get('BEU-C500C')!;
  const idS100 = productByModel.get('BEU-S100SC')!;
  const idFP15 = productByModel.get('BEU-FP15')!;
  const idWP30 = productByModel.get('BEU-WP30D')!;
  const idWSP75 = productByModel.get('BEU-WSP75')!;
  const idSvcKit = productByModel.get('BEU-SVC-KIT')!;

  const supplierByName = new Map<string, string>(
    existingSuppliers.map((s) => [s.name.trim().toLowerCase(), s.id]),
  );

  const sampleSuppliers = [
    {
      name: 'Perkins Power Systems UK Ltd',
      country: 'United Kingdom',
      contactPerson: 'Arthur Pendelton',
      phone: '+442079460192',
      email: 'exports@perkinspower-demo.co.uk',
      currency: 'USD' as const,
      paymentTerms: 'LC 90 Days / 30% Margin',
    },
    {
      name: 'Pedrollo & Yanmar Fluid Group',
      country: 'Italy',
      contactPerson: 'Marco Bellini',
      phone: '+390456136311',
      email: 'orders@pedrollofluid-demo.it',
      currency: 'EUR' as const,
      paymentTerms: 'CAD / TT 30 Days',
    },
    {
      name: 'Grundfos Solar Water Solutions',
      country: 'Germany',
      contactPerson: 'Helena Weber',
      phone: '+4921192960',
      email: 'africa-desk@grundfos-demo.de',
      currency: 'EUR' as const,
      paymentTerms: 'Wire Transfer 30 Days',
    },
  ];

  for (const sup of sampleSuppliers) {
    if (!supplierByName.has(sup.name.toLowerCase())) {
      const id = await createSupplierSupabase(sup);
      supplierByName.set(sup.name.toLowerCase(), id);
      suppliersCreated += 1;
    }
  }

  const supPerkins = supplierByName.get('perkins power systems uk ltd')!;
  const supPedrollo = supplierByName.get('pedrollo & yanmar fluid group')!;
  const supGrundfos = supplierByName.get('grundfos solar water solutions')!;

  // Unique prefix if sample serials already exist in a partially used project
  const refreshedProducts = await fetchSupabaseCatalogWithStock(UserRole.SUPER_ADMIN);
  const existingSerials = await fetchSupabaseSerialUnitsWithProducts(
    UserRole.SUPER_ADMIN,
    refreshedProducts,
  );
  const usedSerialSet = new Set(existingSerials.map((s) => s.serialNumber.toUpperCase()));
  const snCode = (base: string): string => {
    if (!usedSerialSet.has(base.toUpperCase())) return base;
    return `${base}-${Math.floor(100 + Math.random() * 900)}`;
  };

  const sn250 = [1, 2, 3, 4].map((i) => snCode(`SN-BEU-250-00${i}`));
  const sn500 = [1, 2].map((i) => snCode(`SN-BEU-500-00${i}`));
  const snWP30 = [1, 2, 3, 4].map((i) => snCode(`SN-BEU-WP30-00${i}`));
  const sn100 = [1, 2, 3, 4].map((i) => snCode(`SN-BEU-100-00${i}`));
  const sn15 = [1, 2, 3, 4, 5, 6].map((i) => snCode(`SN-BEU-15-00${i}`));
  const snWSP75 = [1, 2, 3, 4].map((i) => snCode(`SN-BEU-WSP75-00${i}`));

  // PO #1: Kaliti Main Hub heavy equipment + irrigation pumps + filter kits (Received 100%)
  const po1 = await createPurchaseOrderV2Supabase({
    supplierId: supPerkins,
    currency: 'USD',
    exchangeRateToEtb: 122.5,
    warehouseLocation: 'Kaliti Main Hub',
    notes: 'Q4 Core Power & Irrigation Import Shipment (Djibouti Multimodal)',
    allocationMethod: 'value',
    items: [
      { productId: idP250, quantity: 4, unitForeignCost: 34000, unitWeightKg: 2650 },
      { productId: idC500, quantity: 2, unitForeignCost: 69000, unitWeightKg: 4800 },
      { productId: idWP30, quantity: 4, unitForeignCost: 4750, unitWeightKg: 540 },
      { productId: idSvcKit, quantity: 12, unitForeignCost: 140, unitWeightKg: 14 },
    ],
    costLines: [
      { costType: 'freight', description: 'Ocean Freight & Multimodal Transit', amountEtb: 420000, vatInputEtb: 0 },
      { costType: 'duty', description: 'Ethiopian Customs Duty & Surtax', amountEtb: 680000, vatInputEtb: 0 },
      { costType: 'clearing', description: 'Djibouti Transit & Clearing Agent', amountEtb: 195000, vatInputEtb: 0 },
      { costType: 'port_charges', description: 'Dry Port & Handling Charges', amountEtb: 95000, vatInputEtb: 0 },
    ],
  });
  purchaseOrdersCreated += 1;

  await receivePurchaseOrderPartialSupabase({
    poId: po1.id,
    receivedDate: isoDateDaysFromToday(-7),
    notes: 'Full Kaliti intake verified with factory inspection certificates',
    receiptItems: [
      { productId: idP250, quantity: 4, serialNumbers: sn250 },
      { productId: idC500, quantity: 2, serialNumbers: sn500 },
      { productId: idWP30, quantity: 4, serialNumbers: snWP30 },
      { productId: idSvcKit, quantity: 12 },
    ],
  });

  // PO #2: Bole Showroom commercial canopy, portable sets & solar borehole pumps (Received 100%)
  const po2 = await createPurchaseOrderV2Supabase({
    supplierId: supPedrollo,
    currency: 'EUR',
    exchangeRateToEtb: 131,
    warehouseLocation: 'Bole Showroom',
    notes: 'Showroom Commercial & Solar Borehole Stock',
    allocationMethod: 'value',
    items: [
      { productId: idS100, quantity: 4, unitForeignCost: 14500, unitWeightKg: 1380 },
      { productId: idFP15, quantity: 6, unitForeignCost: 2800, unitWeightKg: 295 },
      { productId: idWSP75, quantity: 4, unitForeignCost: 3400, unitWeightKg: 145 },
    ],
    costLines: [
      { costType: 'freight', description: 'Mediterranean-Djibouti Freight', amountEtb: 310000, vatInputEtb: 0 },
      { costType: 'duty', description: 'Customs Clearance & Levy', amountEtb: 490000, vatInputEtb: 0 },
      { costType: 'clearing', description: 'Bole Staging Haulage & Clearing', amountEtb: 145000, vatInputEtb: 0 },
    ],
  });
  purchaseOrdersCreated += 1;

  await receivePurchaseOrderPartialSupabase({
    poId: po2.id,
    receivedDate: isoDateDaysFromToday(-5),
    notes: 'Showroom units uncrated and load-tested',
    receiptItems: [
      { productId: idS100, quantity: 4, serialNumbers: sn100 },
      { productId: idFP15, quantity: 6, serialNumbers: sn15 },
      { productId: idWSP75, quantity: 4, serialNumbers: snWSP75 },
    ],
  });

  // PO #3: Adama Depot active replenishment order (Ordered + expiring LC alert)
  const po3 = await createPurchaseOrderV2Supabase({
    supplierId: supGrundfos,
    currency: 'EUR',
    exchangeRateToEtb: 132.5,
    warehouseLocation: 'Adama Depot',
    notes: 'Oromia Agricultural Solar Pump Replenishment (Awaiting Vessel Arrival)',
    allocationMethod: 'value',
    items: [
      { productId: idWSP75, quantity: 5, unitForeignCost: 3450, unitWeightKg: 145 },
      { productId: idFP15, quantity: 3, unitForeignCost: 2820, unitWeightKg: 295 },
    ],
    costLines: [
      { costType: 'freight', description: 'Estimated Sea Freight', amountEtb: 185000, vatInputEtb: 0 },
      { costType: 'duty', description: 'Estimated Customs Duty', amountEtb: 240000, vatInputEtb: 0 },
    ],
  });
  purchaseOrdersCreated += 1;

  // Customers (with generous credit limits so unpaid/partial credit invoices finalize cleanly)
  const custByName = new Map<string, string>(
    existingSalesData.customers.map((c) => [c.name.trim().toLowerCase(), c.id]),
  );

  const sampleCustomers = [
    {
      name: 'St. Paul Millennium Hospital Expansion',
      customerType: 'Government' as const,
      tinNumber: '0041928374',
      phone: '+251112750125',
      email: 'procurement@stpaul-demo.gov.et',
      address: 'Gulele Sub-City, Addis Ababa',
      creditLimitEtb: 25000000,
    },
    {
      name: 'Awash Valley Agro-Industrial PLC',
      customerType: 'Corporate' as const,
      tinNumber: '0058391024',
      phone: '+251221114890',
      email: 'engineering@awashagro-demo.et',
      address: 'Adama Industrial Zone, Oromia',
      creditLimitEtb: 18000000,
    },
    {
      name: 'Addis Grand Hotel & Convention Center',
      customerType: 'Corporate' as const,
      tinNumber: '0031948572',
      phone: '+251115519900',
      email: 'facilities@addisgrand-demo.et',
      address: 'Kazanchis, Kirkos Sub-City, Addis Ababa',
      creditLimitEtb: 15000000,
    },
    {
      name: 'Oromia Rural Water Supply Bureau',
      customerType: 'Government' as const,
      tinNumber: '0069201843',
      phone: '+251114402218',
      email: 'supply@oromiawater-demo.gov.et',
      address: 'Bishoftu Road, Finfinne',
      creditLimitEtb: 12000000,
    },
    {
      name: 'Habesha Construction & Logistics SC',
      customerType: 'Corporate' as const,
      tinNumber: '0077412905',
      phone: '+251911648210',
      email: 'tenders@habeshabuild-demo.et',
      address: 'Kaliti Ring Road, Addis Ababa',
      creditLimitEtb: 20000000,
    },
  ];

  for (const cust of sampleCustomers) {
    if (!custByName.has(cust.name.toLowerCase())) {
      const id = await createCustomerSupabase(cust);
      custByName.set(cust.name.toLowerCase(), id);
      customersCreated += 1;
    }
  }

  const custHospital = custByName.get('st. paul millennium hospital expansion')!;
  const custAwash = custByName.get('awash valley agro-industrial plc')!;
  const custHotel = custByName.get('addis grand hotel & convention center')!;
  const custOromia = custByName.get('oromia rural water supply bureau')!;
  const custHabesha = custByName.get('habesha construction & logistics sc')!;

  // Sales #1: St. Paul Hospital (1x 250 kVA, 100% Bank Paid -> ETB 6,842,500)
  const draft1 = await saveSaleDraftSupabase({
    docType: 'Invoice',
    customerId: custHospital,
    applyTax: true,
    notes: 'Emergency ICU backup power unit with ATS commissioning',
    reserveSerials: false,
    items: [
      {
        productId: idP250,
        quantity: 1,
        unitPriceEtb: 5950000,
        serialNumbers: [sn250[0]],
        warrantyMonths: 24,
      },
    ],
  });
  const inv1 = await finalizeInvoiceSupabase({
    draftId: draft1.id,
    initialPaidEtb: 6842500,
    paymentAccount: 'Bank',
    paymentMethod: 'Bank Transfer',
    reference: 'CBE-TT-884120',
  });
  invoicesCreated += 1;

  // Sales #2: Awash Valley Agro (2x 30kW Diesel Pump + 1x Solar Borehole Pump, 100% Bank Paid -> ETB 2,748,500)
  const draft2 = await saveSaleDraftSupabase({
    docType: 'Invoice',
    customerId: custAwash,
    applyTax: true,
    notes: 'Phase-2 drip irrigation pump package',
    reserveSerials: false,
    items: [
      {
        productId: idWP30,
        quantity: 2,
        unitPriceEtb: 865000,
        serialNumbers: [snWP30[0], snWP30[1]],
        warrantyMonths: 12,
      },
      {
        productId: idWSP75,
        quantity: 1,
        unitPriceEtb: 660000,
        serialNumbers: [snWSP75[0]],
        warrantyMonths: 24,
      },
    ],
  });
  const inv2 = await finalizeInvoiceSupabase({
    draftId: draft2.id,
    initialPaidEtb: 2748500,
    paymentAccount: 'Bank',
    paymentMethod: 'Bank Transfer',
    reference: 'DB-CPO-309112',
  });
  invoicesCreated += 1;

  // Sales #3: Addis Grand Hotel (1x 100 kVA + 1x 15 kVA, 60% Partial Bank Paid -> ETB 2,225,250 paid, 1,483,500 AR)
  const draft3 = await saveSaleDraftSupabase({
    docType: 'Invoice',
    customerId: custHotel,
    applyTax: true,
    notes: 'Annex wing standby generator & maintenance portable set (60% deposit, 40% net 30)',
    reserveSerials: false,
    items: [
      {
        productId: idS100,
        quantity: 1,
        unitPriceEtb: 2680000,
        serialNumbers: [sn100[0]],
        warrantyMonths: 18,
      },
      {
        productId: idFP15,
        quantity: 1,
        unitPriceEtb: 545000,
        serialNumbers: [sn15[0]],
        warrantyMonths: 12,
      },
    ],
  });
  await finalizeInvoiceSupabase({
    draftId: draft3.id,
    initialPaidEtb: 2225250,
    paymentAccount: 'Bank',
    paymentMethod: 'Bank Transfer',
    reference: 'AWB-TT-44108',
  });
  invoicesCreated += 1;

  // Sales #4: Oromia Rural Water Supply Bureau (Unpaid Credit Sale -> ETB 1,753,750 AR)
  const draft4 = await saveSaleDraftSupabase({
    docType: 'Invoice',
    customerId: custOromia,
    applyTax: true,
    notes: 'Borehole and booster pump tender batch #ORW-14 (Net 45 Government Purchase Order)',
    reserveSerials: false,
    items: [
      {
        productId: idWSP75,
        quantity: 1,
        unitPriceEtb: 660000,
        serialNumbers: [snWSP75[1]],
        warrantyMonths: 24,
      },
      {
        productId: idWP30,
        quantity: 1,
        unitPriceEtb: 865000,
        serialNumbers: [snWP30[2]],
        warrantyMonths: 12,
      },
    ],
  });
  await finalizeInvoiceSupabase({
    draftId: draft4.id,
    initialPaidEtb: 0,
    paymentAccount: 'Bank',
    paymentMethod: 'Credit / Invoice',
    reference: 'ORW-PO-2026-14',
  });
  invoicesCreated += 1;

  // Sales #5: Walk-in Contractor Cash Sale (1x 15 kVA Portable, 100% Cash Paid -> ETB 626,750)
  const draft5 = await saveSaleDraftSupabase({
    docType: 'Invoice',
    customerId: custHabesha,
    applyTax: true,
    notes: 'Site dewatering & welding support unit — cash counter receipt',
    reserveSerials: false,
    items: [
      {
        productId: idFP15,
        quantity: 1,
        unitPriceEtb: 545000,
        serialNumbers: [sn15[1]],
        warrantyMonths: 12,
      },
    ],
  });
  await finalizeInvoiceSupabase({
    draftId: draft5.id,
    initialPaidEtb: 626750,
    paymentAccount: 'Cash',
    paymentMethod: 'Cash',
    reference: 'CASH-RC-0092',
  });
  invoicesCreated += 1;

  // Active Quotation with reserved 500 kVA containerized set
  await saveSaleDraftSupabase({
    docType: 'Quotation',
    customerId: custHabesha,
    applyTax: true,
    notes: '7-day Proforma Quotation for Kaliti Industrial Asphalt Plant',
    reserveSerials: true,
    items: [
      {
        productId: idC500,
        quantity: 1,
        unitPriceEtb: 11450000,
        serialNumbers: [sn500[0]],
        warrantyMonths: 24,
      },
    ],
  });

  // Now Bank & Cash have healthy inflows -> settle freight/clearing, partial USD payment (with FX), and LC margin!
  const po1Report = await getPoLandedCostReportSupabase(po1.id);
  const freightLine = po1Report.costLines.find((c) => c.costType === 'freight');
  const clearingLine = po1Report.costLines.find((c) => c.costType === 'clearing');
  if (freightLine) {
    await recordImportCostPaymentSupabase({
      costLineId: freightLine.id,
      amountEtb: freightLine.amountEtb,
      account: 'Bank',
      paymentMethod: 'Bank Transfer',
      reference: 'ESL-FRT-8812',
    });
  }
  if (clearingLine) {
    await recordImportCostPaymentSupabase({
      costLineId: clearingLine.id,
      amountEtb: clearingLine.amountEtb,
      account: 'Bank',
      paymentMethod: 'Bank Transfer',
      reference: 'DJB-CLR-2041',
    });
  }

  // Partial USD supplier payment ($25,000 at spot rate 123.40 vs booked 122.50 -> ETB 22,500 realized FX loss)
  await recordImportPaymentFxSupabase({
    poId: po1.id,
    foreignAmount: 25000,
    spotExchangeRate: 123.4,
    account: 'Bank',
    paymentMethod: 'Wire / TT',
    reference: 'CBE-FX-TT-25K',
  });

  // Letters of Credit (1 active with posted bank margin deposit + 1 expiring within 21 days for LC alert)
  await upsertLetterOfCreditSupabase({
    lcNumber: 'LC-CBE-2026-041',
    supplierId: supPerkins,
    purchaseOrderId: po1.id,
    issuingBank: 'Commercial Bank of Ethiopia',
    currency: 'USD',
    lcAmountForeign: 100000,
    exchangeRateToEtb: 122.5,
    marginPercent: 20,
    issueDate: isoDateDaysFromToday(-20),
    expiryDate: isoDateDaysFromToday(65),
    status: 'utilized',
    notes: 'Perkins & Cummins shipment tranche LC',
    postMarginJournal: true,
  });

  await upsertLetterOfCreditSupabase({
    lcNumber: 'LC-AWASH-2026-088',
    supplierId: supGrundfos,
    purchaseOrderId: po3.id,
    issuingBank: 'Awash International Bank',
    currency: 'EUR',
    lcAmountForeign: 25710,
    exchangeRateToEtb: 132.5,
    marginPercent: 30,
    issueDate: isoDateDaysFromToday(-40),
    expiryDate: isoDateDaysFromToday(21),
    status: 'opened',
    notes: 'Oromia solar borehole replenishment LC (requires shipment before expiry)',
    postMarginJournal: false,
  });

  // Inter-warehouse stock transfer so Kaliti, Bole, and Adama all hold live equipment stock
  const productsNow = await fetchSupabaseCatalogWithStock(UserRole.SUPER_ADMIN);
  const fp15Product = productsNow.find((p) => p.id === idFP15);
  if (fp15Product) {
    await executeStockMovementSupabase({
      product: fp15Product,
      movementType: MovementType.TRANSFER,
      quantity: 1,
      toLocation: 'Adama Depot',
      selectedSerials: [sn15[5]],
      newSerials: [],
      reason: 'Regional dealer staging allocation to Adama Depot',
      referenceCode: 'TRF-2026-0012',
    });
  }

  // Delivery Notes, Service Logs & Warranty Claims (Phase 4)
  const postSalesState = await fetchSupabaseCustomersAndSales({
    role: UserRole.SUPER_ADMIN,
    usersDir: [],
    products: productsNow,
  });
  const sale1Record = postSalesState.sales.find((s) => s.id === inv1.id);
  const sale2Record = postSalesState.sales.find((s) => s.id === inv2.id);

  if (sale1Record && sale1Record.items[0]?.id) {
    const dn1 = await createDeliveryNoteSupabase({
      saleId: sale1Record.id,
      warehouseRef: 'Kaliti Main Hub',
      vehiclePlate: 'AA-3-84920',
      driverName: 'Tadesse Lemma',
      deliveryAddress: 'St. Paul Hospital Compound, Gulele, Addis Ababa',
      remarks: 'Crane offload & plinth placement included',
      items: [
        {
          saleLineId: sale1Record.items[0].id,
          serialNumbers: [sn250[0]],
        },
      ],
    });
    await dispatchDeliveryNoteSupabase({ dnId: dn1.id });
    await confirmDeliveryNoteSupabase({
      dnId: dn1.id,
      receiverName: 'Dr. Kebede Alemu',
      receiverPhone: '+251911245890',
      remarks: 'Commissioned and signed off at Hospital Power House',
    });
  }

  if (sale2Record && sale2Record.items[0]?.id && sale2Record.items[1]?.id) {
    const dn2 = await createDeliveryNoteSupabase({
      saleId: sale2Record.id,
      warehouseRef: 'Kaliti Main Hub',
      vehiclePlate: 'AA-3-51204',
      driverName: 'Getachew Hailu',
      deliveryAddress: 'Awash Valley Farm Block 4, Adama',
      remarks: 'Irrigation pump fleet dispatch in transit',
      items: [
        {
          saleLineId: sale2Record.items[0].id,
          serialNumbers: [snWP30[0], snWP30[1]],
        },
        {
          saleLineId: sale2Record.items[1].id,
          serialNumbers: [snWSP75[0]],
        },
      ],
    });
    await dispatchDeliveryNoteSupabase({ dnId: dn2.id });
  }

  // Find serial ID for sn250[0] to record commissioning service & warranty calibration claim
  const supabase = getSupabaseClient();
  const { data: sn250Row } = await supabase
    .from('serial_numbers')
    .select('id')
    .eq('serial_no', sn250[0])
    .maybeSingle();

  if (sn250Row?.id) {
    const serialId = String(sn250Row.id);
    await recordServiceSupabase({
      serialId,
      serviceType: 'scheduled_maintenance',
      serviceDate: isoDateDaysFromToday(-1),
      runningHours: 250,
      technicianName: 'Eng. Yohannes Bekele',
      workDescription: '250-hour initial break-in oil & filter replacement + ATS transfer load test',
      spareParts: [{ productId: idSvcKit, quantity: 1 }],
      laborCostEtb: 4500,
      isWarrantyCovered: false,
      chargeAmountEtb: 38500,
      createInvoiceDraft: false,
    });

    const claim = await createWarrantyClaimSupabase({
      serialId,
      issueDescription: 'Minor voltage fluctuation on DeepSea AVR module under 80% step-load test',
      claimCostEtb: 14500,
    });
    await decideWarrantyClaimSupabase({
      claimId: claim.id,
      decision: 'approved',
      decisionNotes: 'Covered under 24-month OEM Perkins warranty; AVR recalibrated & harness tightened',
      claimCostEtb: 14500,
    });
    await resolveWarrantyClaimSupabase({
      claimId: claim.id,
      resolutionType: 'repaired',
      resolutionNotes: 'Stable 400V +/-0.5% verified across 2-hour full load bank test',
      claimCostEtb: 14500,
    });
  }

  // Operating Expenses (Bank & Cash)
  const sampleExpenses = [
    {
      category: 'Warehouse Rent' as const,
      description: 'Kaliti Main Warehouse & Service Bay Monthly Lease',
      amountEtb: 145000,
      paymentMethod: 'Bank Transfer' as const,
      account: 'Bank' as const,
      referenceCode: 'EXP-RENT-041',
      incurredDate: isoDateDaysFromToday(-4),
    },
    {
      category: 'Staff Salaries' as const,
      description: 'Field Engineering, Warehouse & Sales Staff Payroll',
      amountEtb: 285000,
      paymentMethod: 'Bank Transfer' as const,
      account: 'Bank' as const,
      referenceCode: 'EXP-PAY-042',
      incurredDate: isoDateDaysFromToday(-3),
    },
    {
      category: 'Fuel & Logistics' as const,
      description: 'Lowbed Crane Haulage & Site Delivery Fuel',
      amountEtb: 68500,
      paymentMethod: 'Bank Transfer' as const,
      account: 'Bank' as const,
      referenceCode: 'EXP-TRN-043',
      incurredDate: isoDateDaysFromToday(-2),
    },
    {
      category: 'Utilities' as const,
      description: 'Bole Showroom Electricity, Internet & Load-Bank Diesel',
      amountEtb: 19400,
      paymentMethod: 'Cash' as const,
      account: 'Cash' as const,
      referenceCode: 'EXP-UTL-044',
      incurredDate: isoDateDaysFromToday(-1),
    },
  ];

  for (const exp of sampleExpenses) {
    await createExpenseSupabase({
      ...exp,
      vatInputEtb: 0,
    });
    expensesCreated += 1;
  }

  return {
    alreadyLoaded: false,
    productsCreated,
    suppliersCreated,
    customersCreated,
    purchaseOrdersCreated,
    invoicesCreated,
    expensesCreated,
  };
}
