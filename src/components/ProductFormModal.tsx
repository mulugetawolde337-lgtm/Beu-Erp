import { useState, type FormEvent } from 'react';
import { X } from 'lucide-react';
import { EquipmentType, FuelType, Language, Product } from '../types/erp';
import {
  GENERATOR_CATEGORIES,
  GENERATOR_IMAGE_PRESETS,
  WAREHOUSE_LOCATIONS,
  WATER_PUMP_CATEGORIES,
  WATER_PUMP_IMAGE_PRESETS,
} from '../data/starterCatalog';
import {
  inferEquipmentType,
  parseSerialNumbersInput,
  validateSerialList,
} from '../utils/inventoryLogic';
import { mapInventoryErrorCode } from '../utils/localStateEngine';
import { t, translateEnumLabel } from '../i18n/translations';
import { RegisterProductPayload } from '../types/erpPayloads';
import { formatPhase2Error } from '../services/supabasePhase2';
import { useScrollToFeedback } from '../utils/scrollFeedback';

interface ProductFormModalProps {
  language: Language;
  editingProduct: Product | null;
  existingSerialNumbers: Set<string>;
  onClose: () => void;
  onSubmitNew: (payload: RegisterProductPayload) => Promise<void>;
  onSubmitEdit: (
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
  ) => Promise<void>;
}

function isSafeImageUrl(url: string): boolean {
  const trimmed = url.trim();
  if (!trimmed) return true;
  if (trimmed.startsWith('/src/assets/images/')) return true;
  try {
    const parsed = new URL(trimmed);
    return parsed.protocol === 'https:';
  } catch {
    return false;
  }
}

export function ProductFormModal({
  language,
  editingProduct,
  existingSerialNumbers,
  onClose,
  onSubmitNew,
  onSubmitEdit,
}: ProductFormModalProps) {
  const isEditing = Boolean(editingProduct);

  const initialType = editingProduct
    ? inferEquipmentType(editingProduct)
    : EquipmentType.GENERATOR;

  const [equipmentType, setEquipmentType] = useState<EquipmentType>(initialType);
  const [name, setName] = useState(editingProduct?.name ?? '');
  const [brand, setBrand] = useState(editingProduct?.brand ?? '');
  const [modelNumber, setModelNumber] = useState(editingProduct?.modelNumber ?? '');
  const [category, setCategory] = useState(
    editingProduct?.category ??
      (initialType === EquipmentType.WATER_PUMP
        ? WATER_PUMP_CATEGORIES[0]
        : GENERATOR_CATEGORIES[0]),
  );
  const [powerKva, setPowerKva] = useState(editingProduct ? String(editingProduct.powerKva) : '100');
  const [fuelType, setFuelType] = useState<FuelType>(editingProduct?.fuelType ?? FuelType.DIESEL);
  const [manufacturer, setManufacturer] = useState(editingProduct?.manufacturer ?? '');
  const [purchaseCostEtb, setPurchaseCostEtb] = useState(
    editingProduct ? String(editingProduct.purchaseCostEtb) : '',
  );
  const [sellingPriceEtb, setSellingPriceEtb] = useState(
    editingProduct ? String(editingProduct.sellingPriceEtb) : '',
  );
  const [quantityOnHand, setQuantityOnHand] = useState(
    editingProduct ? String(editingProduct.quantityOnHand) : '1',
  );
  const [minStockLevel, setMinStockLevel] = useState(
    editingProduct ? String(editingProduct.minStockLevel) : '2',
  );
  const [warehouseLocation, setWarehouseLocation] = useState(
    editingProduct?.warehouseLocation ?? WAREHOUSE_LOCATIONS[0],
  );
  const [specifications, setSpecifications] = useState(editingProduct?.specifications ?? '');
  const [imageUrl, setImageUrl] = useState(
    editingProduct?.imageUrl ??
      (initialType === EquipmentType.WATER_PUMP
        ? WATER_PUMP_IMAGE_PRESETS[0].url
        : GENERATOR_IMAGE_PRESETS[2].url),
  );
  const [isSerialized, setIsSerialized] = useState(editingProduct?.isSerialized ?? true);
  const [defaultWarrantyMonths, setDefaultWarrantyMonths] = useState(
    editingProduct?.defaultWarrantyMonths != null
      ? String(editingProduct.defaultWarrantyMonths)
      : '12',
  );
  const [serviceIntervalMonths, setServiceIntervalMonths] = useState(
    editingProduct?.serviceIntervalMonths != null
      ? String(editingProduct.serviceIntervalMonths)
      : '',
  );
  const [serviceIntervalHours, setServiceIntervalHours] = useState(
    editingProduct?.serviceIntervalHours != null
      ? String(editingProduct.serviceIntervalHours)
      : '',
  );
  const [weightKg, setWeightKg] = useState(
    editingProduct?.weightKg != null ? String(editingProduct.weightKg) : '0',
  );
  const [serialsRaw, setSerialsRaw] = useState('');
  const [error, setError] = useState<string | null>(null);
  const errorRef = useScrollToFeedback<HTMLDivElement>(error);
  const [submitting, setSubmitting] = useState(false);

  const isPump = equipmentType === EquipmentType.WATER_PUMP;
  const activeCategories = isPump ? WATER_PUMP_CATEGORIES : GENERATOR_CATEGORIES;
  const activeImagePresets = isPump
    ? [...WATER_PUMP_IMAGE_PRESETS, ...GENERATOR_IMAGE_PRESETS]
    : [...GENERATOR_IMAGE_PRESETS, ...WATER_PUMP_IMAGE_PRESETS];

  const handleEquipmentTypeChange = (nextType: EquipmentType) => {
    setEquipmentType(nextType);
    if (nextType === EquipmentType.WATER_PUMP) {
      if (!WATER_PUMP_CATEGORIES.includes(category)) {
        setCategory(WATER_PUMP_CATEGORIES[0]);
      }
      if (!editingProduct) {
        setPowerKva('30');
        setImageUrl(WATER_PUMP_IMAGE_PRESETS[0].url);
      }
    } else {
      if (!GENERATOR_CATEGORIES.includes(category)) {
        setCategory(GENERATOR_CATEGORIES[0]);
      }
      if (!editingProduct) {
        setPowerKva('100');
        setImageUrl(GENERATOR_IMAGE_PRESETS[2].url);
      }
    }
  };

  const parsedSerials = parseSerialNumbersInput(serialsRaw);
  const parsedQty = Math.max(0, Math.trunc(Number(quantityOnHand) || 0));

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setError(null);

    const kva = Number(powerKva);
    const cost = Number(purchaseCostEtb);
    const price = Number(sellingPriceEtb);
    const minLevel = Math.trunc(Number(minStockLevel));

    if (
      name.trim().length < 2 ||
      brand.trim().length < 1 ||
      modelNumber.trim().length < 1 ||
      manufacturer.trim().length < 1 ||
      !Number.isFinite(kva) ||
      kva <= 0 ||
      !Number.isFinite(cost) ||
      cost < 0 ||
      !Number.isFinite(price) ||
      price < 0 ||
      !Number.isFinite(minLevel) ||
      minLevel < 0 ||
      !isSafeImageUrl(imageUrl)
    ) {
      setError(t(language, 'errRequiredFields'));
      return;
    }

    if (!isEditing) {
      if (!Number.isFinite(parsedQty) || parsedQty < 0) {
        setError(t(language, 'errRequiredFields'));
        return;
      }
      if (isSerialized && parsedQty > 0) {
        const serialCheck = validateSerialList(parsedSerials, parsedQty, existingSerialNumbers);
        if (!serialCheck.valid) {
          if (serialCheck.errorCode === 'COUNT_MISMATCH' || serialCheck.errorCode === 'EMPTY_SERIALS') {
            setError(t(language, 'errSerialCountMismatch'));
          } else if (serialCheck.errorCode === 'INVALID_FORMAT') {
            setError(t(language, 'errInvalidSerialFormat'));
          } else {
            setError(
              `${t(language, 'errDuplicateSerials')} (${(serialCheck.duplicates ?? []).join(', ')})`,
            );
          }
          return;
        }
      }
    }

    const warrantyMo = Math.max(0, Math.trunc(Number(defaultWarrantyMonths) || 0));
    const srvMo =
      serviceIntervalMonths.trim() !== ''
        ? Math.max(1, Math.trunc(Number(serviceIntervalMonths) || 0))
        : null;
    const srvHrs =
      serviceIntervalHours.trim() !== ''
        ? Math.max(1, Math.trunc(Number(serviceIntervalHours) || 0))
        : null;

    const weightVal = Math.max(0, Number(weightKg) || 0);

    setSubmitting(true);
    try {
      if (isEditing && editingProduct) {
        await onSubmitEdit(editingProduct, {
          name: name.trim(),
          brand: brand.trim(),
          modelNumber: modelNumber.trim(),
          equipmentType,
          category,
          specifications: specifications.trim(),
          powerKva: kva,
          fuelType,
          manufacturer: manufacturer.trim(),
          purchaseCostEtb: cost,
          sellingPriceEtb: price,
          minStockLevel: minLevel,
          imageUrl: imageUrl.trim(),
          defaultWarrantyMonths: warrantyMo,
          serviceIntervalMonths: srvMo,
          serviceIntervalHours: srvHrs,
          weightKg: weightVal,
        });
      } else {
        await onSubmitNew({
          name: name.trim(),
          brand: brand.trim(),
          modelNumber: modelNumber.trim(),
          equipmentType,
          category,
          specifications: specifications.trim(),
          powerKva: kva,
          fuelType,
          manufacturer: manufacturer.trim(),
          purchaseCostEtb: cost,
          sellingPriceEtb: price,
          quantityOnHand: parsedQty,
          minStockLevel: minLevel,
          warehouseLocation,
          imageUrl: imageUrl.trim(),
          isSerialized,
          serialNumbers: isSerialized ? parsedSerials : [],
          defaultWarrantyMonths: warrantyMo,
          serviceIntervalMonths: srvMo,
          serviceIntervalHours: srvHrs,
          weightKg: weightVal,
        });
      }
      onClose();
    } catch (err) {
      setError(formatPhase2Error(err, language) || t(language, mapInventoryErrorCode(err)));
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <div
      className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4 overflow-y-auto"
      role="dialog"
      aria-modal="true"
      aria-labelledby="product-modal-title"
    >
      <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-3xl max-h-[92vh] flex flex-col overflow-hidden">
        <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between bg-[#0B0C0E] text-white">
          <h2 id="product-modal-title" className="font-display text-lg font-bold">
            {isEditing ? t(language, 'editProduct') : t(language, 'registerProduct')}
          </h2>
          <button
            type="button"
            onClick={onClose}
            aria-label={t(language, 'close')}
            className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
          >
            <X className="w-5 h-5" />
          </button>
        </div>

        <form onSubmit={handleSubmit} className="p-6 overflow-y-auto space-y-5">
          {error && (
            <div ref={errorRef} role="alert" className="p-3.5 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-medium">
              {error}
            </div>
          )}

          {/* Equipment Type Selector */}
          <div>
            <span className="block text-xs font-semibold text-[#0B0C0E] mb-1.5">
              {t(language, 'equipmentTypeLabel')} *
            </span>
            <div className="inline-flex items-center gap-1 p-1 bg-neutral-100 border border-neutral-200 rounded-lg">
              <button
                type="button"
                onClick={() => handleEquipmentTypeChange(EquipmentType.GENERATOR)}
                className={`px-4 py-1.5 text-xs font-bold rounded-md transition-colors cursor-pointer ${
                  equipmentType === EquipmentType.GENERATOR
                    ? 'bg-[#0B0C0E] text-[#FACC15]'
                    : 'text-neutral-600 hover:text-[#0B0C0E]'
                }`}
              >
                {t(language, 'equipmentGenerator')}
              </button>
              <button
                type="button"
                onClick={() => handleEquipmentTypeChange(EquipmentType.WATER_PUMP)}
                className={`px-4 py-1.5 text-xs font-bold rounded-md transition-colors cursor-pointer ${
                  equipmentType === EquipmentType.WATER_PUMP
                    ? 'bg-[#0B0C0E] text-[#FACC15]'
                    : 'text-neutral-600 hover:text-[#0B0C0E]'
                }`}
              >
                {t(language, 'equipmentWaterPump')}
              </button>
            </div>
          </div>

          <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
            <div className="sm:col-span-2">
              <label htmlFor="prod-name" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldName')} *
              </label>
              <input
                id="prod-name"
                type="text"
                required
                value={name}
                onChange={(e) => setName(e.target.value)}
                placeholder={
                  isPump
                    ? 'e.g. BEU AquaFlow 30 kW Diesel Irrigation Pump'
                    : 'e.g. BEU PowerLine 150 kVA Silent Diesel'
                }
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="prod-brand" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldBrand')} *
              </label>
              <input
                id="prod-brand"
                type="text"
                required
                value={brand}
                onChange={(e) => setBrand(e.target.value)}
                placeholder={isPump ? 'Grundfos / Pedrollo / Lorentz' : 'Perkins / Cummins / Baudouin'}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="prod-model" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldModel')} *
              </label>
              <input
                id="prod-model"
                type="text"
                required
                value={modelNumber}
                onChange={(e) => setModelNumber(e.target.value)}
                placeholder={isPump ? 'BEU-WP30D' : 'BEU-P150S'}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="prod-category" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldCategory')} *
              </label>
              <select
                id="prod-category"
                value={category}
                onChange={(e) => setCategory(e.target.value)}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              >
                {activeCategories.map((c) => (
                  <option key={c} value={c}>
                    {c}
                  </option>
                ))}
                {!activeCategories.includes(category) && (
                  <option value={category}>{category}</option>
                )}
              </select>
            </div>

            <div>
              <label htmlFor="prod-manufacturer" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldManufacturer')} *
              </label>
              <input
                id="prod-manufacturer"
                type="text"
                required
                value={manufacturer}
                onChange={(e) => setManufacturer(e.target.value)}
                placeholder={isPump ? 'Grundfos Water Systems' : 'Perkins Engines UK'}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="prod-kva" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {isPump ? t(language, 'fieldPowerKw') : t(language, 'fieldKva')} *
              </label>
              <input
                id="prod-kva"
                type="number"
                min="0.5"
                step="0.5"
                required
                value={powerKva}
                onChange={(e) => setPowerKva(e.target.value)}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="prod-fuel" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldFuel')} *
              </label>
              <select
                id="prod-fuel"
                value={fuelType}
                onChange={(e) => setFuelType(e.target.value as FuelType)}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              >
                {Object.values(FuelType).map((ft) => (
                  <option key={ft} value={ft}>
                    {translateEnumLabel(language, ft)}
                  </option>
                ))}
              </select>
            </div>

            <div>
              <label htmlFor="prod-cost" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldCost')} *
              </label>
              <input
                id="prod-cost"
                type="number"
                min="0"
                step="0.01"
                required
                value={purchaseCostEtb}
                onChange={(e) => setPurchaseCostEtb(e.target.value)}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="prod-price" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldPrice')} *
              </label>
              <input
                id="prod-price"
                type="number"
                min="0"
                step="0.01"
                required
                value={sellingPriceEtb}
                onChange={(e) => setSellingPriceEtb(e.target.value)}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            {!isEditing && (
              <>
                <div>
                  <label htmlFor="prod-qty" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldQty')} *
                  </label>
                  <input
                    id="prod-qty"
                    type="number"
                    min="0"
                    step="1"
                    required
                    value={quantityOnHand}
                    onChange={(e) => setQuantityOnHand(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>

                <div>
                  <label htmlFor="prod-wh" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldWarehouse')} *
                  </label>
                  <select
                    id="prod-wh"
                    value={warehouseLocation}
                    onChange={(e) => setWarehouseLocation(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  >
                    {WAREHOUSE_LOCATIONS.map((wh) => (
                      <option key={wh} value={wh}>
                        {wh}
                      </option>
                    ))}
                  </select>
                </div>
              </>
            )}

            <div>
              <label htmlFor="prod-min" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldMinStock')} *
              </label>
              <input
                id="prod-min"
                type="number"
                min="0"
                step="1"
                required
                value={minStockLevel}
                onChange={(e) => setMinStockLevel(e.target.value)}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="prod-img" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldImage')}
              </label>
              <select
                id="prod-img"
                value={imageUrl}
                onChange={(e) => setImageUrl(e.target.value)}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              >
                {activeImagePresets.map((preset) => (
                  <option key={preset.url} value={preset.url}>
                    {preset.label}
                  </option>
                ))}
              </select>
            </div>

            <div>
              <label htmlFor="prod-warranty-mo" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldDefaultWarrantyMonths')}
              </label>
              <input
                id="prod-warranty-mo"
                type="number"
                min="0"
                step="1"
                value={defaultWarrantyMonths}
                onChange={(e) => setDefaultWarrantyMonths(e.target.value)}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="prod-srv-mo" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldServiceIntervalMonths')}
              </label>
              <input
                id="prod-srv-mo"
                type="number"
                min="1"
                step="1"
                placeholder="e.g. 6"
                value={serviceIntervalMonths}
                onChange={(e) => setServiceIntervalMonths(e.target.value)}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="prod-srv-hrs" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldServiceIntervalHours')}
              </label>
              <input
                id="prod-srv-hrs"
                type="number"
                min="1"
                step="1"
                placeholder="e.g. 250"
                value={serviceIntervalHours}
                onChange={(e) => setServiceIntervalHours(e.target.value)}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="prod-weight-kg" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldWeightKg')}
              </label>
              <input
                id="prod-weight-kg"
                type="number"
                min="0"
                step="0.1"
                value={weightKg}
                onChange={(e) => setWeightKg(e.target.value)}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div className="sm:col-span-2">
              <label htmlFor="prod-specs" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldSpecs')}
              </label>
              <textarea
                id="prod-specs"
                rows={2}
                value={specifications}
                onChange={(e) => setSpecifications(e.target.value)}
                placeholder={
                  isPump
                    ? '30 kW Centrifugal Pump, Max Head 75m, Flow 180 m³/h, Heavy Cast-Iron Impeller...'
                    : '400V/230V 3-Phase, 50Hz, 1500 RPM, DeepSea controller, Acoustic canopy...'
                }
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            {!isEditing && (
              <div className="sm:col-span-2 pt-2 border-t border-neutral-200 space-y-3">
                <label className="inline-flex items-center gap-2.5 text-sm font-semibold text-[#0B0C0E] cursor-pointer">
                  <input
                    type="checkbox"
                    checked={isSerialized}
                    onChange={(e) => setIsSerialized(e.target.checked)}
                    className="w-4 h-4 accent-[#0B0C0E]"
                  />
                  <span>{t(language, 'fieldSerialized')}</span>
                </label>

                {isSerialized && parsedQty > 0 && (
                  <div>
                    <div className="flex items-center justify-between mb-1">
                      <label htmlFor="prod-serials" className="block text-xs font-semibold text-[#0B0C0E]">
                        {t(language, 'fieldSerialNumbers')} *
                      </label>
                      <span
                        className={`text-xs font-mono font-semibold tabular-nums ${
                          parsedSerials.length === parsedQty ? 'text-emerald-700' : 'text-amber-700'
                        }`}
                      >
                        {parsedSerials.length} / {parsedQty}
                      </span>
                    </div>
                    <textarea
                      id="prod-serials"
                      rows={3}
                      value={serialsRaw}
                      onChange={(e) => setSerialsRaw(e.target.value)}
                      placeholder={isPump ? 'SN-WP-001\nSN-WP-002' : 'SN-BEU-001\nSN-BEU-002'}
                      className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                    />
                    <p className="text-[11px] text-neutral-500 mt-1">{t(language, 'serialHint')}</p>
                  </div>
                )}
              </div>
            )}
          </div>

          <div className="pt-4 border-t border-neutral-200 flex items-center justify-end gap-3">
            <button
              type="button"
              onClick={onClose}
              className="px-4 py-2 text-sm font-semibold rounded-lg border border-neutral-300 text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
            >
              {t(language, 'cancel')}
            </button>
            <button
              type="submit"
              disabled={submitting}
              className="px-5 py-2 text-sm font-bold rounded-lg bg-[#FACC15] text-[#0B0C0E] hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
            >
              {submitting
                ? '...'
                : isEditing
                  ? t(language, 'updateProduct')
                  : t(language, 'saveProduct')}
            </button>
          </div>
        </form>
      </div>
    </div>
  );
}
