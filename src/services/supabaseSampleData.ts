import { getSupabaseClient } from '../lib/supabase';
import {
  EquipmentType,
  FuelType,
  MovementType,
  UserRole,
} from '../types/erp';
import {
  createCustomerSupabase,
  executeStockMovementSupabase,
  fetchSupabaseCatalogWithStock,
  fetchSupabaseCustomersAndSales,
  fetchSupabaseSerialUnitsWithProducts,
  finalizeInvoiceSupabase,
  issueCreditNoteSupabase,
  registerProductSupabase,
  saveSaleDraftSupabase,
} from './supabasePhase2';
import {
  advanceImportOrderStatusSupabase,
  createExpenseSupabase,
  createSupplierSupabase,
  fetchSupabaseExpenses,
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
  listLettersOfCreditSupabase,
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
  d.setUTCDate(d.getUTCDate() + offsetDays);
  return d.toISOString().slice(0, 10);
}

/**
 * Picks a valid YYYY-MM-DD date inside the previous calendar month that also stays
 * within [prevMonthStart .. prevMonthSameDayAsToday] so Owner Dashboard "This month"
 * prior-period comparisons always include prior-month activity regardless of today's date.
 */
function isoDateInPreviousMonth(preferredDay: number): string {
  const now = new Date();
  const year = now.getUTCFullYear();
  const month = now.getUTCMonth(); // 0-indexed current month
  const todayDay = now.getUTCDate();
  const prevMonthLastDay = new Date(Date.UTC(year, month, 0)).getUTCDate();
  const maxEligibleDay = Math.min(todayDay, prevMonthLastDay);
  const clampedDay = Math.max(1, Math.min(preferredDay, maxEligibleDay));
  return new Date(Date.UTC(year, month - 1, clampedDay)).toISOString().slice(0, 10);
}

/**
 * Populates a realistic Ethiopian Generator & Water Pump Import/Distribution company
 * dataset strictly via server-authoritative Supabase RPCs so stock ledger, serials,
 * landed costs, FX gain/loss variance, credit notes, warranties, delivery notes,
 * multi-period expenses (losses & profits), and GL journals reconcile 100%.
 */
export async function seedSupabaseSampleCompanyData(): Promise<SampleCompanySeedResult> {
  const [existingProducts, existingSuppliers, existingExpenses, existingLcs] = await Promise.all([
    fetchSupabaseCatalogWithStock(UserRole.SUPER_ADMIN),
    fetchSupabaseSuppliers(true),
    fetchSupabaseExpenses().catch(() => []),
    listLettersOfCreditSupabase().catch(() => []),
  ]);
  const [existingSalesData, existingPOs] = await Promise.all([
    fetchSupabaseCustomersAndSales({
      role: UserRole.SUPER_ADMIN,
      usersDir: [],
      products: existingProducts,
    }),
    fetchSupabaseImportOrders(existingProducts, true),
  ]);

  const samplePoNotesSet = new Set([
    'q4 core power & irrigation import shipment (djibouti multimodal)',
    'showroom commercial, enclosed 30 kva & solar borehole stock',
    'oromia agricultural solar pump replenishment (batch 1/2 delivered)',
    '60 kva hybrid standby & enclosed restock (modjo dry port customs clearance)',
  ]);
  const sampleSaleNotesSet = new Set([
    'emergency icu backup power unit with ats commissioning',
    'phase-2 drip irrigation pump package',
    'annex wing standby generator & maintenance portable set (60% deposit, 40% net 30)',
    'borehole and booster pump tender batch #orw-14 (net 45 government purchase order)',
    'site dewatering & welding support unit — cash counter receipt',
    'spinning line standby upgrade (50% bank transfer, 50% net 30 credit)',
    'field portable set — subsequently returned under upgrade credit note',
  ]);

  const hasAnySampleProduct = existingProducts.some(
    (p) => p.modelNumber === 'BEU-P250S' || p.modelNumber === 'BEU-V30E',
  );
  const hasSampleProducts =
    existingProducts.some((p) => p.modelNumber === 'BEU-P250S') &&
    existingProducts.some((p) => p.modelNumber === 'BEU-V30E');
  const existingPoNotesSet = new Set(existingPOs.map((po) => po.notes.trim().toLowerCase()));
  const existingSaleNotesSet = new Set(existingSalesData.sales.map((s) => s.notes.trim().toLowerCase()));

  let samplePoCount = 0;
  for (const n of samplePoNotesSet) {
    if (existingPoNotesSet.has(n)) samplePoCount += 1;
  }
  let sampleSaleCount = 0;
  for (const n of sampleSaleNotesSet) {
    if (existingSaleNotesSet.has(n)) sampleSaleCount += 1;
  }
  const hasUnreceivedSamplePo = existingPOs.some(
    (po) => samplePoNotesSet.has(po.notes.trim().toLowerCase()) && po.status === 'Ordered',
  );

  const hasExistingActivity = existingSalesData.sales.length > 0 || existingPOs.length > 0;
  const isUpgradeableThinSample =
    hasExistingActivity &&
    existingSalesData.sales.length <= 6 &&
    existingPOs.length <= 3 &&
    existingProducts.some((p) => p.modelNumber === 'BEU-P250S') &&
    !existingProducts.some((p) => p.modelNumber === 'BEU-V30E');

  const isFullSampleAlreadyLoaded =
    hasSampleProducts &&
    samplePoCount >= samplePoNotesSet.size &&
    !hasUnreceivedSamplePo &&
    sampleSaleCount >= sampleSaleNotesSet.size &&
    existingExpenses.length >= 6;

  const hasRealNonSampleActivity =
    !hasAnySampleProduct &&
    samplePoCount === 0 &&
    sampleSaleCount === 0 &&
    (existingSalesData.sales.some((s) => s.status === 'finalized' || s.status === 'credited') ||
      existingPOs.some((po) => po.status !== 'Ordered'));

  if (isFullSampleAlreadyLoaded || hasRealNonSampleActivity) {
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

  const isIncompleteSampleResume =
    !isUpgradeableThinSample &&
    hasSampleProducts &&
    !hasUnreceivedSamplePo &&
    sampleSaleCount >= sampleSaleNotesSet.size &&
    existingExpenses.length === 0;

  const existingExpenseRefs = new Set(
    existingExpenses.map((e) => e.referenceCode.trim().toUpperCase()).filter(Boolean),
  );
  const existingLcByNo = new Map(
    existingLcs.map((lc) => [lc.lcNumber.trim().toUpperCase(), lc]),
  );

  const seedOperatingExpenses = async (): Promise<number> => {
    let created = 0;
    const currentExpenses = [
      {
        category: 'Equipment Maintenance' as const,
        description: 'Load-Bank Calibration & Forklift Inspection at Kaliti Hub',
        amountEtb: 42000,
        paymentMethod: 'Bank Transfer' as const,
        account: 'Bank' as const,
        referenceCode: 'EXP-MNT-039',
        incurredDate: isoDateDaysFromToday(-6),
      },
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
        category: 'Marketing' as const,
        description: 'Addis Construction & Energy Expo Exhibition Booth',
        amountEtb: 34000,
        paymentMethod: 'Bank Transfer' as const,
        account: 'Bank' as const,
        referenceCode: 'EXP-MKT-044',
        incurredDate: isoDateDaysFromToday(-1),
      },
      {
        category: 'Utilities' as const,
        description: 'Bole Showroom Electricity, Internet & Load-Bank Diesel',
        amountEtb: 19400,
        paymentMethod: 'Cash' as const,
        account: 'Cash' as const,
        referenceCode: 'EXP-UTL-045',
        incurredDate: isoDateDaysFromToday(0),
      },
    ];

    for (const exp of currentExpenses) {
      if (existingExpenseRefs.has(exp.referenceCode.toUpperCase())) continue;
      await createExpenseSupabase({ ...exp, vatInputEtb: 0 });
      existingExpenseRefs.add(exp.referenceCode.toUpperCase());
      created += 1;
    }

    const previousMonthExpenses = [
      {
        category: 'Warehouse Rent' as const,
        description: 'Prior Month Kaliti & Bole Showroom Lease',
        amountEtb: 145000,
        paymentMethod: 'Bank Transfer' as const,
        account: 'Bank' as const,
        referenceCode: 'EXP-PM-RENT',
        incurredDate: isoDateInPreviousMonth(1),
      },
      {
        category: 'Staff Salaries' as const,
        description: 'Prior Month Engineering & Operations Payroll',
        amountEtb: 285000,
        paymentMethod: 'Bank Transfer' as const,
        account: 'Bank' as const,
        referenceCode: 'EXP-PM-PAY',
        incurredDate: isoDateInPreviousMonth(2),
      },
      {
        category: 'Customs & Clearing' as const,
        description: 'Prior Month Port Storage & Clearing Brokerage',
        amountEtb: 94000,
        paymentMethod: 'Bank Transfer' as const,
        account: 'Bank' as const,
        referenceCode: 'EXP-PM-CLR',
        incurredDate: isoDateInPreviousMonth(3),
      },
      {
        category: 'Marketing' as const,
        description: 'Prior Month Tender Bid Documentation & Print Catalogs',
        amountEtb: 46000,
        paymentMethod: 'Bank Transfer' as const,
        account: 'Bank' as const,
        referenceCode: 'EXP-PM-MKT',
        incurredDate: isoDateInPreviousMonth(4),
      },
    ];

    for (const exp of previousMonthExpenses) {
      if (existingExpenseRefs.has(exp.referenceCode.toUpperCase())) continue;
      try {
        await createExpenseSupabase({ ...exp, vatInputEtb: 0 });
        existingExpenseRefs.add(exp.referenceCode.toUpperCase());
        created += 1;
      } catch {
        // Skip cleanly if previous month accounting period was explicitly locked by admin
      }
    }
    return created;
  };

  if (isIncompleteSampleResume) {
    const supabase = getSupabaseClient();
    const { data: existingServiceRows } = await supabase
      .from('service_records')
      .select('id')
      .limit(1);
    const { data: existingClaimRows } = await supabase
      .from('warranty_claims')
      .select('id')
      .limit(1);

    const svcKitId = existingProducts.find((p) => p.modelNumber === 'BEU-SVC-KIT')?.id;
    const { data: activeWarranties } = await supabase
      .from('warranties')
      .select('serial_id, status')
      .eq('status', 'active')
      .limit(2);

    if ((!existingServiceRows || existingServiceRows.length === 0) && activeWarranties?.[0]?.serial_id) {
      try {
        await recordServiceSupabase({
          serialId: String(activeWarranties[0].serial_id),
          serviceType: 'inspection',
          serviceDate: isoDateDaysFromToday(-1),
          runningHours: 250,
          technicianName: 'Eng. Yohannes Bekele',
          workDescription: '250-hour initial break-in oil & filter replacement + ATS transfer load test',
          spareParts: svcKitId ? [{ productId: svcKitId, quantity: 1 }] : [],
          laborCostEtb: 4500,
          isWarrantyCovered: false,
          chargeAmountEtb: 38500,
          createInvoiceDraft: false,
        });
      } catch {
        // Non-blocking if spare parts were already consumed or stock adjusted
      }
    }

    if ((!existingClaimRows || existingClaimRows.length === 0) && activeWarranties?.[0]?.serial_id) {
      try {
        const claim = await createWarrantyClaimSupabase({
          serialId: String(activeWarranties[0].serial_id),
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
      } catch {
        // Skip cleanly if warranty was already claimed or expired
      }
    }

    const expensesCreated = await seedOperatingExpenses();
    return {
      alreadyLoaded: false,
      productsCreated: 0,
      suppliersCreated: 0,
      customersCreated: 0,
      purchaseOrdersCreated: 0,
      invoicesCreated: 0,
      expensesCreated,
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
      specifications:
        '400V/230V 3-Phase, 50Hz, 1500 RPM, DeepSea DSE7320 Controller, Acoustic Canopy',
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
      minStockLevel: 2,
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
      name: 'VoltMast 30 kVA Enclosed Commercial',
      brand: 'Yanmar',
      modelNumber: 'BEU-V30E',
      category: 'Commercial Enclosed',
      specifications: '30 kVA Standby, Water-Cooled 4-Cylinder, Weatherproof Compact Canopy',
      powerKva: 30,
      fuelType: FuelType.DIESEL,
      manufacturer: 'Yanmar Power Tech',
      purchaseCostEtb: 840000,
      sellingPriceEtb: 1140000,
      minStockLevel: 3,
      warehouseLocation: 'Bole Showroom',
      imageUrl: '/src/assets/images/gen_inverter_compact_1797185683062.jpg',
      isSerialized: true,
      weightKg: 620,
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
      equipmentType: EquipmentType.GENERATOR,
      name: 'BEU DualGen 60 kVA Hybrid Standby',
      brand: 'Deutz',
      modelNumber: 'BEU-DG60H',
      category: 'Hybrid Backup Power',
      specifications: '60 kVA Dual-Fuel Diesel/Solar-Sync Controller, Heavy Industrial Skid',
      powerKva: 60,
      fuelType: FuelType.DUAL_FUEL,
      manufacturer: 'Deutz AG',
      purchaseCostEtb: 1560000,
      sellingPriceEtb: 1990000,
      minStockLevel: 2,
      warehouseLocation: 'Adama Depot',
      imageUrl: '/src/assets/images/gen_industrial_silent_1797185679512.jpg',
      isSerialized: true,
      weightKg: 980,
      defaultWarrantyMonths: 18,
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
  const idV30 = productByModel.get('BEU-V30E')!;
  const idFP15 = productByModel.get('BEU-FP15')!;
  const idDG60 = productByModel.get('BEU-DG60H')!;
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
    {
      name: 'Deutz & Yanmar Power Europe',
      country: 'Germany',
      contactPerson: 'Lukas Hoffmann',
      phone: '+492218220',
      email: 'industrial@deutz-demo.de',
      currency: 'EUR' as const,
      paymentTerms: 'LC 60 Days',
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
  const supDeutz = supplierByName.get('deutz & yanmar power europe')!;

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
    {
      name: 'Dire Dawa Textile & Bottling Share Co',
      customerType: 'Corporate' as const,
      tinNumber: '0084519203',
      phone: '+251251113840',
      email: 'plant@diredawatextile-demo.et',
      address: 'Dire Dawa Industrial Park',
      creditLimitEtb: 22000000,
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
  const custDireDawa = custByName.get('dire dawa textile & bottling share co')!;

  // Unique prefix if sample serials already exist in a partially used project
  const refreshedProducts = await fetchSupabaseCatalogWithStock(UserRole.SUPER_ADMIN);
  const existingSerials = await fetchSupabaseSerialUnitsWithProducts(
    UserRole.SUPER_ADMIN,
    refreshedProducts,
  );
  const usedSerialSet = new Set(existingSerials.map((s) => s.serialNumber.toUpperCase()));
  const snCode = (base: string): string => {
    if (!usedSerialSet.has(base.toUpperCase())) {
      usedSerialSet.add(base.toUpperCase());
      return base;
    }
    const candidate = `${base}-${Math.floor(100 + Math.random() * 900)}`;
    usedSerialSet.add(candidate.toUpperCase());
    return candidate;
  };

  if (isUpgradeableThinSample) {
    // Enrich an earlier thin sample dataset cleanly without duplicating PO1-3 or Inv1-5
    const snV30 = [1, 2, 3].map((i) => snCode(`SN-BEU-V30-00${i}`));
    const snFP15Extra = [1, 2].map((i) => snCode(`SN-BEU-15-SUP-${i}`));

    const poSup = await createPurchaseOrderV2Supabase({
      supplierId: supDeutz,
      currency: 'EUR',
      exchangeRateToEtb: 131.5,
      warehouseLocation: 'Bole Showroom',
      notes: '30 kVA Enclosed Commercial & Portable Refill Shipment',
      allocationMethod: 'value',
      items: [
        { productId: idV30, quantity: 3, unitForeignCost: 5900, unitWeightKg: 620 },
        { productId: idFP15, quantity: 2, unitForeignCost: 2780, unitWeightKg: 295 },
      ],
      costLines: [
        { costType: 'freight', description: 'Djibouti Container Haulage', amountEtb: 92000, vatInputEtb: 0 },
        { costType: 'duty', description: 'Customs Import Duty', amountEtb: 148000, vatInputEtb: 0 },
      ],
    });
    purchaseOrdersCreated += 1;

    await receivePurchaseOrderPartialSupabase({
      poId: poSup.id,
      receivedDate: isoDateDaysFromToday(-2),
      notes: 'Bole showroom stock checked & load-tested',
      receiptItems: [
        { productId: idV30, quantity: 3, serialNumbers: snV30 },
        { productId: idFP15, quantity: 2, serialNumbers: snFP15Extra },
      ],
    });

    // Open PO in Customs Clearance for Out-of-Stock 60 kVA Hybrid
    const poHybrid = await createPurchaseOrderV2Supabase({
      supplierId: supDeutz,
      currency: 'EUR',
      exchangeRateToEtb: 133.2,
      warehouseLocation: 'Adama Depot',
      notes: '60 kVA Hybrid Standby Replenishment (At Modjo Dry Port Customs)',
      allocationMethod: 'value',
      items: [{ productId: idDG60, quantity: 3, unitForeignCost: 10900, unitWeightKg: 980 }],
      costLines: [
        { costType: 'freight', description: 'Sea & Corridor Freight', amountEtb: 140000, vatInputEtb: 0 },
      ],
    });
    purchaseOrdersCreated += 1;
    await advanceImportOrderStatusSupabase(poHybrid.id, 'Customs Clearance');

    // Invoice #6 (Partial Credit -> leaves 1 BEU-V30E in low stock)
    const draftSup = await saveSaleDraftSupabase({
      docType: 'Invoice',
      customerId: custDireDawa,
      applyTax: true,
      notes: 'Factory utility backup expansion (50% Bank Transfer, 50% Net 30)',
      reserveSerials: false,
      items: [
        {
          productId: idV30,
          quantity: 2,
          unitPriceEtb: 1140000,
          serialNumbers: [snV30[0], snV30[1]],
          warrantyMonths: 18,
        },
      ],
    });
    await finalizeInvoiceSupabase({
      draftId: draftSup.id,
      initialPaidEtb: 1311000,
      paymentAccount: 'Bank',
      paymentMethod: 'Bank Transfer',
      reference: 'DDT-CPO-5521',
    });
    invoicesCreated += 1;

    // Credit Note Return example so Sales Returns (4100) appears in P&L
    const draftReturn = await saveSaleDraftSupabase({
      docType: 'Invoice',
      customerId: custHabesha,
      applyTax: true,
      notes: 'Portable unit later swapped via credit note return',
      reserveSerials: false,
      items: [
        {
          productId: idFP15,
          quantity: 1,
          unitPriceEtb: 545000,
          serialNumbers: [snFP15Extra[0]],
          warrantyMonths: 12,
        },
      ],
    });
    const invRet = await finalizeInvoiceSupabase({
      draftId: draftReturn.id,
      initialPaidEtb: 626750,
      paymentAccount: 'Bank',
      paymentMethod: 'Bank Transfer',
      reference: 'HAB-RTN-701',
    });
    invoicesCreated += 1;

    await issueCreditNoteSupabase({
      saleId: invRet.id,
      reason: 'Customer upgraded site order from 15 kVA portable to 100 kVA silent standby',
      refundAccount: 'Bank',
      restock: true,
    });

    // EUR Realized FX Gain settlement on PO
    await recordImportPaymentFxSupabase({
      poId: poSup.id,
      foreignAmount: 10000,
      spotExchangeRate: 129.6,
      account: 'Bank',
      paymentMethod: 'Wire / TT',
      reference: 'EUR-FX-GAIN-01',
      paymentDate: isoDateDaysFromToday(-1),
    });

    // Prior-month & current-month expenses showing Loss vs Profit
    const priorExpenses = [
      {
        category: 'Warehouse Rent' as const,
        description: 'Prior Month Kaliti & Bole Facilities Lease',
        amountEtb: 145000,
        paymentMethod: 'Bank Transfer' as const,
        account: 'Bank' as const,
        referenceCode: 'EXP-PM-RENT',
        incurredDate: isoDateInPreviousMonth(1),
      },
      {
        category: 'Staff Salaries' as const,
        description: 'Prior Month Engineering & Logistics Payroll',
        amountEtb: 285000,
        paymentMethod: 'Bank Transfer' as const,
        account: 'Bank' as const,
        referenceCode: 'EXP-PM-PAY',
        incurredDate: isoDateInPreviousMonth(2),
      },
      {
        category: 'Customs & Clearing' as const,
        description: 'Prior Month Port Demurrage & Customs Advisory',
        amountEtb: 94000,
        paymentMethod: 'Bank Transfer' as const,
        account: 'Bank' as const,
        referenceCode: 'EXP-PM-CLR',
        incurredDate: isoDateInPreviousMonth(3),
      },
    ];
    for (const exp of priorExpenses) {
      try {
        await createExpenseSupabase({ ...exp, vatInputEtb: 0 });
        expensesCreated += 1;
      } catch {
        // Ignore if prior month accounting period was intentionally closed
      }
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

  // Fresh or partially-completed active-company seed (idempotent across POs, receipts, sales & post-sale flows)
  const existingPoByNotes = new Map(
    existingPOs.map((po) => [po.notes.trim().toLowerCase(), po]),
  );
  const existingSaleByNotes = new Map(
    existingSalesData.sales.map((s) => [s.notes.trim().toLowerCase(), s]),
  );
  const receivedSerialsFor = (
    po: (typeof existingPOs)[number] | undefined,
    productId: string,
    fallback: string[],
  ): string[] => {
    const serials = po?.items.find((i) => i.productId === productId)?.receivedSerials;
    return serials && serials.length >= fallback.length ? serials.slice(0, fallback.length) : fallback;
  };

  // PO #1: Kaliti Main Hub heavy equipment + irrigation pumps + filter kits (Received 100%, -10 days)
  const po1Notes = 'Q4 Core Power & Irrigation Import Shipment (Djibouti Multimodal)';
  const existingPo1 = existingPoByNotes.get(po1Notes.toLowerCase());
  const sn250 =
    existingPo1?.status === 'Received'
      ? receivedSerialsFor(existingPo1, idP250, [1, 2, 3, 4].map((i) => `SN-BEU-250-00${i}`))
      : [1, 2, 3, 4].map((i) => snCode(`SN-BEU-250-00${i}`));
  const sn500 =
    existingPo1?.status === 'Received'
      ? receivedSerialsFor(existingPo1, idC500, [1, 2].map((i) => `SN-BEU-500-00${i}`))
      : [1, 2].map((i) => snCode(`SN-BEU-500-00${i}`));
  const snWP30 =
    existingPo1?.status === 'Received'
      ? receivedSerialsFor(existingPo1, idWP30, [1, 2, 3, 4].map((i) => `SN-BEU-WP30-00${i}`))
      : [1, 2, 3, 4].map((i) => snCode(`SN-BEU-WP30-00${i}`));

  const po1 = existingPo1
    ? {
        id: existingPo1.id,
        poNumber: existingPo1.poNumber,
        totalLandedCostEtb: existingPo1.totalLandedCostEtb,
      }
    : await (async () => {
        purchaseOrdersCreated += 1;
        return createPurchaseOrderV2Supabase({
          supplierId: supPerkins,
          currency: 'USD',
          exchangeRateToEtb: 122.5,
          warehouseLocation: 'Kaliti Main Hub',
          notes: po1Notes,
          allocationMethod: 'value',
          items: [
            { productId: idP250, quantity: 4, unitForeignCost: 34000, unitWeightKg: 2650 },
            { productId: idC500, quantity: 2, unitForeignCost: 69000, unitWeightKg: 4800 },
            { productId: idWP30, quantity: 4, unitForeignCost: 4750, unitWeightKg: 540 },
            { productId: idSvcKit, quantity: 16, unitForeignCost: 140, unitWeightKg: 14 },
          ],
          costLines: [
            { costType: 'freight', description: 'Ocean Freight & Multimodal Transit', amountEtb: 420000, vatInputEtb: 0 },
            { costType: 'duty', description: 'Ethiopian Customs Duty & Surtax', amountEtb: 680000, vatInputEtb: 0 },
            { costType: 'clearing', description: 'Djibouti Transit & Clearing Agent', amountEtb: 195000, vatInputEtb: 0 },
            { costType: 'port_charges', description: 'Dry Port & Handling Charges', amountEtb: 95000, vatInputEtb: 0 },
          ],
        });
      })();

  if (!existingPo1 || existingPo1.status === 'Ordered') {
    await receivePurchaseOrderPartialSupabase({
      poId: po1.id,
      receivedDate: isoDateDaysFromToday(-10),
      notes: 'Full Kaliti intake verified with factory inspection certificates',
      receiptItems: [
        { productId: idP250, quantity: 4, serialNumbers: sn250 },
        { productId: idC500, quantity: 2, serialNumbers: sn500 },
        { productId: idWP30, quantity: 4, serialNumbers: snWP30 },
        { productId: idSvcKit, quantity: 16 },
      ],
    });
  }

  // PO #2: Bole Showroom commercial canopy, 30 kVA enclosed, portable sets & solar borehole pumps (Received 100%, -6 days)
  const po2Notes = 'Showroom Commercial, Enclosed 30 kVA & Solar Borehole Stock';
  const existingPo2 = existingPoByNotes.get(po2Notes.toLowerCase());
  const sn100 =
    existingPo2?.status === 'Received'
      ? receivedSerialsFor(existingPo2, idS100, [1, 2, 3, 4, 5].map((i) => `SN-BEU-100-00${i}`))
      : [1, 2, 3, 4, 5].map((i) => snCode(`SN-BEU-100-00${i}`));
  const snV30 =
    existingPo2?.status === 'Received'
      ? receivedSerialsFor(existingPo2, idV30, [1, 2, 3].map((i) => `SN-BEU-V30-00${i}`))
      : [1, 2, 3].map((i) => snCode(`SN-BEU-V30-00${i}`));
  const sn15 =
    existingPo2?.status === 'Received'
      ? receivedSerialsFor(existingPo2, idFP15, [1, 2, 3, 4, 5, 6, 7].map((i) => `SN-BEU-15-00${i}`))
      : [1, 2, 3, 4, 5, 6, 7].map((i) => snCode(`SN-BEU-15-00${i}`));
  const snWSP75First4 =
    existingPo2?.status === 'Received'
      ? receivedSerialsFor(existingPo2, idWSP75, [1, 2, 3, 4].map((i) => `SN-BEU-WSP75-00${i}`))
      : [1, 2, 3, 4].map((i) => snCode(`SN-BEU-WSP75-00${i}`));

  const po2 = existingPo2
    ? {
        id: existingPo2.id,
        poNumber: existingPo2.poNumber,
        totalLandedCostEtb: existingPo2.totalLandedCostEtb,
      }
    : await (async () => {
        purchaseOrdersCreated += 1;
        return createPurchaseOrderV2Supabase({
          supplierId: supPedrollo,
          currency: 'EUR',
          exchangeRateToEtb: 131,
          warehouseLocation: 'Bole Showroom',
          notes: po2Notes,
          allocationMethod: 'value',
          items: [
            { productId: idS100, quantity: 5, unitForeignCost: 14500, unitWeightKg: 1380 },
            { productId: idV30, quantity: 3, unitForeignCost: 5900, unitWeightKg: 620 },
            { productId: idFP15, quantity: 7, unitForeignCost: 2800, unitWeightKg: 295 },
            { productId: idWSP75, quantity: 4, unitForeignCost: 3400, unitWeightKg: 145 },
          ],
          costLines: [
            { costType: 'freight', description: 'Mediterranean-Djibouti Freight', amountEtb: 310000, vatInputEtb: 0 },
            { costType: 'duty', description: 'Customs Clearance & Levy', amountEtb: 490000, vatInputEtb: 0 },
            { costType: 'clearing', description: 'Bole Staging Haulage & Clearing', amountEtb: 145000, vatInputEtb: 0 },
          ],
        });
      })();

  if (!existingPo2 || existingPo2.status === 'Ordered') {
    await receivePurchaseOrderPartialSupabase({
      poId: po2.id,
      receivedDate: isoDateDaysFromToday(-6),
      notes: 'Showroom units uncrated and load-tested',
      receiptItems: [
        { productId: idS100, quantity: 5, serialNumbers: sn100 },
        { productId: idV30, quantity: 3, serialNumbers: snV30 },
        { productId: idFP15, quantity: 7, serialNumbers: sn15 },
        { productId: idWSP75, quantity: 4, serialNumbers: snWSP75First4 },
      ],
    });
  }

  // PO #3: Adama Depot replenishment — Partially Received (2x WSP75 arrived, 3x WSP75 + 2x FP15 still on vessel)
  const po3Notes = 'Oromia Agricultural Solar Pump Replenishment (Batch 1/2 Delivered)';
  const existingPo3 = existingPoByNotes.get(po3Notes.toLowerCase());
  const snWSP75Batch2 =
    existingPo3 && existingPo3.status !== 'Ordered'
      ? receivedSerialsFor(existingPo3, idWSP75, [5, 6].map((i) => `SN-BEU-WSP75-00${i}`))
      : [5, 6].map((i) => snCode(`SN-BEU-WSP75-00${i}`));

  const po3 = existingPo3
    ? {
        id: existingPo3.id,
        poNumber: existingPo3.poNumber,
        totalLandedCostEtb: existingPo3.totalLandedCostEtb,
      }
    : await (async () => {
        purchaseOrdersCreated += 1;
        return createPurchaseOrderV2Supabase({
          supplierId: supGrundfos,
          currency: 'EUR',
          exchangeRateToEtb: 132.5,
          warehouseLocation: 'Adama Depot',
          notes: po3Notes,
          allocationMethod: 'value',
          items: [
            { productId: idWSP75, quantity: 5, unitForeignCost: 3450, unitWeightKg: 145 },
            { productId: idFP15, quantity: 2, unitForeignCost: 2820, unitWeightKg: 295 },
          ],
          costLines: [
            { costType: 'freight', description: 'Sea & Corridor Freight', amountEtb: 185000, vatInputEtb: 0 },
            { costType: 'duty', description: 'Estimated Customs Duty', amountEtb: 240000, vatInputEtb: 0 },
          ],
        });
      })();

  if (!existingPo3 || existingPo3.status === 'Ordered') {
    await receivePurchaseOrderPartialSupabase({
      poId: po3.id,
      receivedDate: isoDateDaysFromToday(-3),
      notes: 'First partial container of 2x Solar Borehole pumps cleared into Adama Depot',
      receiptItems: [{ productId: idWSP75, quantity: 2, serialNumbers: snWSP75Batch2 }],
    });
  }

  // PO #4: Adama Depot — In Customs Clearance (includes Out-of-Stock BEU-DG60H!)
  const po4Notes = '60 kVA Hybrid Standby & Enclosed Restock (Modjo Dry Port Customs Clearance)';
  const existingPo4 = existingPoByNotes.get(po4Notes.toLowerCase());
  const po4 = existingPo4
    ? {
        id: existingPo4.id,
        poNumber: existingPo4.poNumber,
        totalLandedCostEtb: existingPo4.totalLandedCostEtb,
      }
    : await (async () => {
        purchaseOrdersCreated += 1;
        return createPurchaseOrderV2Supabase({
          supplierId: supDeutz,
          currency: 'EUR',
          exchangeRateToEtb: 133.2,
          warehouseLocation: 'Adama Depot',
          notes: po4Notes,
          allocationMethod: 'value',
          items: [
            { productId: idDG60, quantity: 3, unitForeignCost: 10900, unitWeightKg: 980 },
            { productId: idV30, quantity: 2, unitForeignCost: 5950, unitWeightKg: 620 },
          ],
          costLines: [
            { costType: 'freight', description: 'Djibouti Corridor Freight', amountEtb: 165000, vatInputEtb: 0 },
            { costType: 'duty', description: 'Assessed Import Duty & Levy', amountEtb: 275000, vatInputEtb: 0 },
          ],
        });
      })();

  if (!existingPo4 || existingPo4.status === 'Ordered') {
    await advanceImportOrderStatusSupabase(po4.id, 'Customs Clearance');
  }

  const ensureFinalizedInvoice = async (params: {
    notes: string;
    customerId: string;
    items: Array<{
      productId: string;
      quantity: number;
      unitPriceEtb: number;
      serialNumbers: string[];
      warrantyMonths: number;
    }>;
    initialPaidEtb: number;
    paymentAccount: 'Cash' | 'Bank';
    paymentMethod: string;
    reference: string;
  }) => {
    const existing = existingSaleByNotes.get(params.notes.trim().toLowerCase());
    if (existing && existing.status !== 'draft') {
      return { id: existing.id, status: existing.status };
    }
    const draftId =
      existing?.status === 'draft'
        ? existing.id
        : (
            await saveSaleDraftSupabase({
              docType: 'Invoice',
              customerId: params.customerId,
              applyTax: true,
              notes: params.notes,
              reserveSerials: false,
              items: params.items,
            })
          ).id;
    const finalized = await finalizeInvoiceSupabase({
      draftId,
      initialPaidEtb: params.initialPaidEtb,
      paymentAccount: params.paymentAccount,
      paymentMethod: params.paymentMethod,
      reference: params.reference,
    });
    invoicesCreated += 1;
    return { id: finalized.id, status: 'finalized' as const };
  };

  // Sales #1: St. Paul Hospital (1x 250 kVA, 100% Bank Paid -> ETB 6,842,500)
  const inv1 = await ensureFinalizedInvoice({
    notes: 'Emergency ICU backup power unit with ATS commissioning',
    customerId: custHospital,
    items: [
      {
        productId: idP250,
        quantity: 1,
        unitPriceEtb: 5950000,
        serialNumbers: [sn250[0]],
        warrantyMonths: 24,
      },
    ],
    initialPaidEtb: 6842500,
    paymentAccount: 'Bank',
    paymentMethod: 'Bank Transfer',
    reference: 'CBE-TT-884120',
  });

  // Sales #2: Awash Valley Agro (2x 30kW Diesel Pump + 1x Solar Borehole Pump, 100% Bank Paid -> ETB 2,748,500)
  const inv2 = await ensureFinalizedInvoice({
    notes: 'Phase-2 drip irrigation pump package',
    customerId: custAwash,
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
        serialNumbers: [snWSP75First4[0]],
        warrantyMonths: 24,
      },
    ],
    initialPaidEtb: 2748500,
    paymentAccount: 'Bank',
    paymentMethod: 'Bank Transfer',
    reference: 'DB-CPO-309112',
  });

  // Sales #3: Addis Grand Hotel (1x 100 kVA + 1x 15 kVA, 60% Partial Bank Paid -> ETB 2,225,250 paid, 1,483,500 AR)
  const inv3 = await ensureFinalizedInvoice({
    notes: 'Annex wing standby generator & maintenance portable set (60% deposit, 40% net 30)',
    customerId: custHotel,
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
    initialPaidEtb: 2225250,
    paymentAccount: 'Bank',
    paymentMethod: 'Bank Transfer',
    reference: 'AWB-TT-44108',
  });

  // Sales #4: Oromia Rural Water Supply Bureau (Unpaid Credit Sale -> ETB 1,753,750 AR)
  await ensureFinalizedInvoice({
    notes: 'Borehole and booster pump tender batch #ORW-14 (Net 45 Government Purchase Order)',
    customerId: custOromia,
    items: [
      {
        productId: idWSP75,
        quantity: 1,
        unitPriceEtb: 660000,
        serialNumbers: [snWSP75First4[1]],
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
    initialPaidEtb: 0,
    paymentAccount: 'Bank',
    paymentMethod: 'Credit / Invoice',
    reference: 'ORW-PO-2026-14',
  });

  // Sales #5: Walk-in Contractor Cash Sale (1x 15 kVA Portable, 100% Cash Paid -> ETB 626,750)
  const inv5 = await ensureFinalizedInvoice({
    notes: 'Site dewatering & welding support unit — cash counter receipt',
    customerId: custHabesha,
    items: [
      {
        productId: idFP15,
        quantity: 1,
        unitPriceEtb: 545000,
        serialNumbers: [sn15[1]],
        warrantyMonths: 12,
      },
    ],
    initialPaidEtb: 626750,
    paymentAccount: 'Cash',
    paymentMethod: 'Cash',
    reference: 'CASH-RC-0092',
  });

  // Sales #6: Dire Dawa Textile (2x 30 kVA Enclosed + 1x 100 kVA Canopy, 50% Paid -> leaves 1x BEU-V30E LOW STOCK!)
  await ensureFinalizedInvoice({
    notes: 'Spinning line standby upgrade (50% Bank Transfer, 50% Net 30 Credit)',
    customerId: custDireDawa,
    items: [
      {
        productId: idV30,
        quantity: 2,
        unitPriceEtb: 1140000,
        serialNumbers: [snV30[0], snV30[1]],
        warrantyMonths: 18,
      },
      {
        productId: idS100,
        quantity: 1,
        unitPriceEtb: 2680000,
        serialNumbers: [sn100[1]],
        warrantyMonths: 18,
      },
    ],
    initialPaidEtb: 2852000,
    paymentAccount: 'Bank',
    paymentMethod: 'Bank Transfer',
    reference: 'DDT-BOA-77310',
  });

  // Sales #7 -> Credit Note Return (1x 15 kVA Portable sold and returned/upgraded -> shows Sales Returns 4100!)
  const inv7 = await ensureFinalizedInvoice({
    notes: 'Field portable set — subsequently returned under upgrade credit note',
    customerId: custHabesha,
    items: [
      {
        productId: idFP15,
        quantity: 1,
        unitPriceEtb: 545000,
        serialNumbers: [sn15[2]],
        warrantyMonths: 12,
      },
    ],
    initialPaidEtb: 626750,
    paymentAccount: 'Bank',
    paymentMethod: 'Bank Transfer',
    reference: 'HAB-CPO-3391',
  });

  if (inv7.status !== 'credited') {
    await issueCreditNoteSupabase({
      saleId: inv7.id,
      reason: 'Customer upgraded unit from 15 kVA portable to 100 kVA silent standby set',
      refundAccount: 'Bank',
      restock: true,
    });
  }

  // Active Quotation #1 with reserved 500 kVA containerized set (also puts BEU-C500C at Low Stock: 1 available <= min 2)
  const quote1Notes = '7-day Proforma Quotation for Kaliti Industrial Asphalt Plant';
  if (!existingSaleByNotes.has(quote1Notes.toLowerCase())) {
    await saveSaleDraftSupabase({
      docType: 'Quotation',
      customerId: custHabesha,
      applyTax: true,
      notes: quote1Notes,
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
  }

  // Active Quotation #2 with commercial discount
  const quote2Notes = 'Seasonal agricultural co-op fleet quote (7.5% volume discount)';
  if (!existingSaleByNotes.has(quote2Notes.toLowerCase())) {
    await saveSaleDraftSupabase({
      docType: 'Quotation',
      customerId: custAwash,
      applyTax: true,
      discountPercent: 7.5,
      notes: quote2Notes,
      reserveSerials: false,
      items: [
        {
          productId: idWSP75,
          quantity: 2,
          unitPriceEtb: 660000,
          serialNumbers: [],
          warrantyMonths: 24,
        },
      ],
    });
  }

  // Settle select freight & clearing cost lines while keeping Customs Duty & Port Charges unpaid in 2050 Accrued Import Costs
  const [po1Report, po2Report] = await Promise.all([
    getPoLandedCostReportSupabase(po1.id),
    getPoLandedCostReportSupabase(po2.id),
  ]);
  for (const line of [...po1Report.costLines, ...po2Report.costLines]) {
    if ((line.costType === 'freight' || line.costType === 'clearing') && (line.paidAmountEtb ?? 0) <= 0) {
      await recordImportCostPaymentSupabase({
        costLineId: line.id,
        amountEtb: line.amountEtb,
        account: 'Bank',
        paymentMethod: 'Bank Transfer',
        reference: `CLR-${line.costType.toUpperCase()}-${line.id.slice(0, 6)}`,
      });
    }
  }

  // Realized FX LOSS: Partial USD supplier payment ($25,000 at spot 123.40 vs booked 122.50 -> ETB 22,500 FX Loss 6300)
  if ((po1Report.paidForeign ?? 0) <= 0) {
    await recordImportPaymentFxSupabase({
      poId: po1.id,
      foreignAmount: 25000,
      spotExchangeRate: 123.4,
      account: 'Bank',
      paymentMethod: 'Wire / TT',
      reference: 'CBE-FX-TT-25K',
      paymentDate: isoDateDaysFromToday(-2),
    });
  }

  // Realized FX GAIN: Partial EUR supplier payment (€20,000 at spot 129.60 vs booked 131.00 -> ETB 28,000 FX Gain 4300)
  if ((po2Report.paidForeign ?? 0) <= 0) {
    await recordImportPaymentFxSupabase({
      poId: po2.id,
      foreignAmount: 20000,
      spotExchangeRate: 129.6,
      account: 'Bank',
      paymentMethod: 'Wire / TT',
      reference: 'AWB-FX-EUR-20K',
      paymentDate: isoDateDaysFromToday(-1),
    });
  }

  // Letters of Credit (1 active with posted bank margin deposit + 1 expiring within 21 days for LC alert)
  if (!existingLcByNo.has('LC-CBE-2026-041')) {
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
  }

  if (!existingLcByNo.has('LC-AWASH-2026-088')) {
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
      notes: 'Oromia solar borehole replenishment LC (requires vessel bill before expiry)',
      postMarginJournal: false,
    });
  }

  // Inter-warehouse stock transfer so Kaliti, Bole, and Adama all hold live equipment stock
  const productsNow = await fetchSupabaseCatalogWithStock(UserRole.SUPER_ADMIN);
  const serialsNow = await fetchSupabaseSerialUnitsWithProducts(UserRole.SUPER_ADMIN, productsNow);
  const fp15Product = productsNow.find((p) => p.id === idFP15);
  const transferSerialUnit = serialsNow.find((s) => s.serialNumber === sn15[6]);
  if (fp15Product && transferSerialUnit && transferSerialUnit.warehouseLocation !== 'Adama Depot') {
    await executeStockMovementSupabase({
      product: fp15Product,
      movementType: MovementType.TRANSFER,
      quantity: 1,
      toLocation: 'Adama Depot',
      selectedSerials: [sn15[6]],
      newSerials: [],
      reason: 'Regional dealer staging allocation to Adama Depot',
      referenceCode: 'TRF-2026-0012',
    });
  }

  // Delivery Notes, Service Logs & Warranty Claims (Phase 4)
  const supabase = getSupabaseClient();
  const [postSalesState, existingDnRes, existingSrvRes, existingClaimRes] = await Promise.all([
    fetchSupabaseCustomersAndSales({
      role: UserRole.SUPER_ADMIN,
      usersDir: [],
      products: productsNow,
    }),
    supabase.from('delivery_notes').select('id, sale_id, status'),
    supabase.from('service_records').select('id, serial_id'),
    supabase.from('warranty_claims').select('id, serial_id'),
  ]);
  const existingDnBySaleId = new Map<string, { id: string; status: string }>(
    (existingDnRes.data ?? []).map((d) => [String(d.sale_id), { id: String(d.id), status: String(d.status) }]),
  );
  const servicedSerialIds = new Set((existingSrvRes.data ?? []).map((r) => String(r.serial_id)));
  const claimedSerialIds = new Set((existingClaimRes.data ?? []).map((r) => String(r.serial_id)));

  const sale1Record = postSalesState.sales.find((s) => s.id === inv1.id);
  const sale2Record = postSalesState.sales.find((s) => s.id === inv2.id);
  const sale3Record = postSalesState.sales.find((s) => s.id === inv3.id);
  const sale5Record = postSalesState.sales.find((s) => s.id === inv5.id);

  if (sale1Record && sale1Record.items[0]?.id && !existingDnBySaleId.has(sale1Record.id)) {
    const dn1 = await createDeliveryNoteSupabase({
      saleId: sale1Record.id,
      warehouseRef: 'Kaliti Main Hub',
      vehiclePlate: 'AA-3-84920',
      driverName: 'Tadesse Lemma',
      deliveryAddress: 'St. Paul Hospital Compound, Gulele, Addis Ababa',
      remarks: 'Crane offload & plinth placement included',
      items: [{ saleLineId: sale1Record.items[0].id, serialNumbers: [sn250[0]] }],
    });
    await dispatchDeliveryNoteSupabase({ dnId: dn1.id });
    await confirmDeliveryNoteSupabase({
      dnId: dn1.id,
      receiverName: 'Dr. Kebede Alemu',
      receiverPhone: '+251911245890',
      remarks: 'Commissioned and signed off at Hospital Power House',
    });
  }

  if (sale2Record && sale2Record.items[0]?.id && sale2Record.items[1]?.id && !existingDnBySaleId.has(sale2Record.id)) {
    const dn2 = await createDeliveryNoteSupabase({
      saleId: sale2Record.id,
      warehouseRef: 'Kaliti Main Hub',
      vehiclePlate: 'AA-3-51204',
      driverName: 'Getachew Hailu',
      deliveryAddress: 'Awash Valley Farm Block 4, Adama',
      remarks: 'Irrigation pump fleet dispatch in transit',
      items: [
        { saleLineId: sale2Record.items[0].id, serialNumbers: [snWP30[0], snWP30[1]] },
        { saleLineId: sale2Record.items[1].id, serialNumbers: [snWSP75First4[0]] },
      ],
    });
    await dispatchDeliveryNoteSupabase({ dnId: dn2.id });
  }

  if (sale3Record && sale3Record.items[0]?.id && !existingDnBySaleId.has(sale3Record.id)) {
    await createDeliveryNoteSupabase({
      saleId: sale3Record.id,
      warehouseRef: 'Bole Showroom',
      vehiclePlate: 'AA-3-19044',
      driverName: 'Solomon Tsegaye',
      deliveryAddress: 'Addis Grand Hotel Annex, Kazanchis',
      remarks: 'Pending acoustic crane bay slot tomorrow morning',
      items: [{ saleLineId: sale3Record.items[0].id, serialNumbers: [sn100[0]] }],
    });
  }

  if (sale5Record && sale5Record.items[0]?.id && !existingDnBySaleId.has(sale5Record.id)) {
    const dn4 = await createDeliveryNoteSupabase({
      saleId: sale5Record.id,
      warehouseRef: 'Bole Showroom',
      vehiclePlate: 'COUNTER-PICKUP',
      driverName: 'Showroom Counter',
      deliveryAddress: 'Bole Showroom Counter Handover, Addis Ababa',
      remarks: 'Cash counter pickup verified & handed over',
      items: [{ saleLineId: sale5Record.items[0].id, serialNumbers: [sn15[1]] }],
    });
    await dispatchDeliveryNoteSupabase({ dnId: dn4.id });
    await confirmDeliveryNoteSupabase({
      dnId: dn4.id,
      receiverName: 'Dawit Mekonnen',
      receiverPhone: '+251911648210',
      remarks: 'Signed counter handover receipt',
    });
  }

  // Service logs & warranty claims (1 resolved, 1 active under investigation)
  const { data: sn250Row } = await supabase
    .from('serial_numbers')
    .select('id')
    .eq('serial_no', sn250[0])
    .maybeSingle();

  if (sn250Row?.id) {
    const serialId = String(sn250Row.id);
    if (!servicedSerialIds.has(serialId)) {
      await recordServiceSupabase({
        serialId,
        serviceType: 'inspection',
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
    }

    if (!claimedSerialIds.has(serialId)) {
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
  }

  const { data: sn100Row } = await supabase
    .from('serial_numbers')
    .select('id')
    .eq('serial_no', sn100[0])
    .maybeSingle();

  if (sn100Row?.id) {
    const sn100Id = String(sn100Row.id);
    if (!servicedSerialIds.has(sn100Id)) {
      await recordServiceSupabase({
        serialId: sn100Id,
        serviceType: 'repair',
        serviceDate: isoDateDaysFromToday(0),
        runningHours: 12,
        technicianName: 'Eng. Bereket Tesfaye',
        workDescription: 'Commissioning inspection & coolant sensor harness calibration',
        spareParts: [],
        laborCostEtb: 6500,
        isWarrantyCovered: false,
        chargeAmountEtb: 18500,
        createInvoiceDraft: false,
      });
    }
  }

  // Put active open warranty claim on sn15[1] (confirmed delivered via dn4 so it succeeds in both 'sale' and 'delivery' warranty modes)
  const { data: sn15Row } = await supabase
    .from('serial_numbers')
    .select('id')
    .eq('serial_no', sn15[1])
    .maybeSingle();

  if (sn15Row?.id && !claimedSerialIds.has(String(sn15Row.id))) {
    await createWarrantyClaimSupabase({
      serialId: String(sn15Row.id),
      issueDescription: 'Starter relay intermittent warning during initial site run',
      claimCostEtb: 9500,
    });
  }

  // Operating Expenses across Current Month/Week AND Previous Month
  // (Previous month expenses without prior-month revenue show net Loss comparison on Owner Dashboard!)
  expensesCreated += await seedOperatingExpenses();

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
