import { X } from 'lucide-react';
import { Language, Product, SerialUnit, StockMovement } from '../types/erp';
import {
  formatEtb,
  formatInteger,
  getAvailableQuantity,
  getPowerUnitLabel,
  inferEquipmentType,
} from '../utils/inventoryLogic';
import { t, translateEnumLabel } from '../i18n/translations';

interface ProductDetailModalProps {
  language: Language;
  product: Product;
  serialUnits: SerialUnit[];
  movements: StockMovement[];
  canViewPurchaseCosts: boolean;
  onClose: () => void;
}

export function ProductDetailModal({
  language,
  product,
  serialUnits,
  movements,
  canViewPurchaseCosts,
  onClose,
}: ProductDetailModalProps) {
  const linkedSerials = serialUnits.filter((u) => u.productId === product.id);
  const linkedMovements = movements.filter((m) => m.productId === product.id).slice(0, 8);
  const available = getAvailableQuantity(product.quantityOnHand, product.quantityReserved);
  const eqType = inferEquipmentType(product);
  const powerUnit = getPowerUnitLabel(product);

  return (
    <div
      className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4 overflow-y-auto"
      role="dialog"
      aria-modal="true"
      aria-labelledby="detail-modal-title"
    >
      <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-3xl max-h-[90vh] flex flex-col overflow-hidden">
        <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between bg-[#0B0C0E] text-white">
          <div>
            <h2 id="detail-modal-title" className="font-display text-lg font-bold">
              {product.name}
            </h2>
            <p className="text-xs text-neutral-300 font-mono">
              {product.modelNumber} · {translateEnumLabel(language, eqType)} · {product.brand} · {product.powerKva} {powerUnit}
            </p>
          </div>
          <button
            type="button"
            onClick={onClose}
            aria-label={t(language, 'close')}
            className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
          >
            <X className="w-5 h-5" />
          </button>
        </div>

        <div className="p-6 overflow-y-auto space-y-6">
          <div className="grid grid-cols-1 sm:grid-cols-12 gap-6 items-start">
            <div className="sm:col-span-5">
              {product.imageUrl && (
                <img
                  src={product.imageUrl}
                  alt={product.name}
                  referrerPolicy="no-referrer"
                  className="w-full h-44 object-cover rounded-lg border border-neutral-200"
                />
              )}
            </div>
            <div className="sm:col-span-7 grid grid-cols-2 gap-4 text-xs">
              <div>
                <p className="text-neutral-500">{t(language, 'equipmentTypeLabel')}</p>
                <p className="font-semibold text-[#0B0C0E] mt-0.5">{translateEnumLabel(language, eqType)}</p>
              </div>
              <div>
                <p className="text-neutral-500">{t(language, 'fieldCategory')}</p>
                <p className="font-semibold text-[#0B0C0E] mt-0.5">{product.category}</p>
              </div>
              <div>
                <p className="text-neutral-500">{t(language, 'fieldManufacturer')}</p>
                <p className="font-semibold text-[#0B0C0E] mt-0.5">{product.manufacturer}</p>
              </div>
              <div>
                <p className="text-neutral-500">{t(language, 'fieldFuel')}</p>
                <p className="font-semibold text-[#0B0C0E] mt-0.5">
                  {translateEnumLabel(language, product.fuelType)}
                </p>
              </div>
              <div>
                <p className="text-neutral-500">{t(language, 'fieldWarehouse')}</p>
                <p className="font-semibold text-[#0B0C0E] mt-0.5">{product.warehouseLocation}</p>
              </div>
              <div>
                <p className="text-neutral-500">{t(language, 'colOnHand')} / {t(language, 'colAvailable')}</p>
                <p className="font-mono font-bold text-[#0B0C0E] mt-0.5 tabular-nums">
                  {formatInteger(product.quantityOnHand)} / {formatInteger(available)}
                </p>
              </div>
              <div>
                <p className="text-neutral-500">{t(language, 'colPrice')}</p>
                <p className="font-mono font-bold text-[#0B0C0E] mt-0.5 tabular-nums">
                  {formatEtb(product.sellingPriceEtb)}
                </p>
              </div>
              {canViewPurchaseCosts && (
                <div className="col-span-2">
                  <p className="text-neutral-500">{t(language, 'fieldCost')}</p>
                  <p className="font-mono font-semibold text-[#0B0C0E] mt-0.5 tabular-nums">
                    {formatEtb(product.purchaseCostEtb)}
                  </p>
                </div>
              )}
            </div>
          </div>

          {product.specifications && (
            <div className="pt-4 border-t border-neutral-200">
              <h3 className="text-xs font-bold text-[#0B0C0E] mb-1">
                {t(language, 'fieldSpecs')}
              </h3>
              <p className="text-sm text-neutral-700 leading-relaxed">{product.specifications}</p>
            </div>
          )}

          {/* Serialized Units */}
          <div className="pt-4 border-t border-neutral-200">
            <h3 className="text-xs font-bold text-[#0B0C0E] mb-3">
              {t(language, 'navSerials')} ({linkedSerials.length})
            </h3>
            {linkedSerials.length === 0 ? (
              <p className="text-xs text-neutral-500">{t(language, 'noSerialUnits')}</p>
            ) : (
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-2">
                {linkedSerials.map((unit) => (
                  <div
                    key={unit.id}
                    className="px-3 py-2 rounded-lg border border-neutral-200 flex items-center justify-between text-xs"
                  >
                    <div>
                      <p className="font-mono font-semibold text-[#0B0C0E]">{unit.serialNumber}</p>
                      <p className="text-[11px] text-neutral-500 truncate max-w-[180px]">
                        {unit.warehouseLocation}
                      </p>
                    </div>
                    <span className="font-semibold text-[#0B0C0E]">
                      {translateEnumLabel(language, unit.status)}
                    </span>
                  </div>
                ))}
              </div>
            )}
          </div>

          {/* Product Movement History */}
          <div className="pt-4 border-t border-neutral-200">
            <h3 className="text-xs font-bold text-[#0B0C0E] mb-3">
              {t(language, 'unitHistory')} ({linkedMovements.length})
            </h3>
            {linkedMovements.length === 0 ? (
              <p className="text-xs text-neutral-500">{t(language, 'noMovementsYet')}</p>
            ) : (
              <div className="space-y-2">
                {linkedMovements.map((m) => (
                  <div
                    key={m.id}
                    className="py-2 border-b border-neutral-100 last:border-b-0 flex items-center justify-between gap-4 text-xs"
                  >
                    <div className="min-w-0">
                      <span className="font-semibold text-[#0B0C0E]">
                        {translateEnumLabel(language, m.movementType)}
                      </span>{' '}
                      · <span className="text-neutral-600">{m.reason}</span>
                      <div className="text-[11px] text-neutral-500">
                        {m.fromLocation} → {m.toLocation}
                      </div>
                    </div>
                    <div className="text-right font-mono shrink-0 tabular-nums">
                      <div className="font-bold text-[#0B0C0E]">
                        {m.quantityDelta > 0 ? `+${m.quantityDelta}` : m.quantityDelta}
                      </div>
                      <div className="text-[11px] text-neutral-500">
                        {new Date(m.createdAt).toLocaleDateString()}
                      </div>
                    </div>
                  </div>
                ))}
              </div>
            )}
          </div>
        </div>
      </div>
    </div>
  );
}
