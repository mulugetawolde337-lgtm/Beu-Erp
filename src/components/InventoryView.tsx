import { useMemo, useState } from 'react';
import {
  AlertTriangle,
  ArrowLeftRight,
  CheckCircle2,
  Edit3,
  Eye,
  Package,
  Plus,
  Search,
  XCircle,
} from 'lucide-react';
import { Language, EquipmentType, Product, StockStatus } from '../types/erp';
import {
  formatEtb,
  formatInteger,
  getAvailableQuantity,
  getPowerUnitLabel,
  inferEquipmentType,
} from '../utils/inventoryLogic';
import { t, translateEnumLabel } from '../i18n/translations';
import { RolePermissions } from '../utils/rbac';

interface InventoryViewProps {
  language: Language;
  products: Product[];
  permissions: RolePermissions;
  onOpenRegister: () => void;
  onEditProduct: (product: Product) => void;
  onViewProduct: (product: Product) => void;
  onStockAction: (product: Product) => void;
}

type SortKey = 'name' | 'kva_desc' | 'value_desc' | 'stock_asc';

const PAGE_SIZE = 8;

export function InventoryView({
  language,
  products,
  permissions,
  onOpenRegister,
  onEditProduct,
  onViewProduct,
  onStockAction,
}: InventoryViewProps) {
  const [search, setSearch] = useState('');
  const [equipmentFilter, setEquipmentFilter] = useState('all');
  const [categoryFilter, setCategoryFilter] = useState('all');
  const [warehouseFilter, setWarehouseFilter] = useState('all');
  const [statusFilter, setStatusFilter] = useState('all');
  const [sortBy, setSortBy] = useState<SortKey>('name');
  const [page, setPage] = useState(1);

  const categories = useMemo(
    () => Array.from(new Set(products.map((p) => p.category))).sort(),
    [products],
  );

  const warehouses = useMemo(
    () => Array.from(new Set(products.map((p) => p.warehouseLocation))).sort(),
    [products],
  );

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    const list = products.filter((p) => {
      if (equipmentFilter !== 'all' && inferEquipmentType(p) !== equipmentFilter) return false;
      if (categoryFilter !== 'all' && p.category !== categoryFilter) return false;
      if (warehouseFilter !== 'all' && p.warehouseLocation !== warehouseFilter) return false;
      if (statusFilter !== 'all' && p.stockStatus !== statusFilter) return false;
      if (!q) return true;
      return (
        p.name.toLowerCase().includes(q) ||
        p.brand.toLowerCase().includes(q) ||
        p.modelNumber.toLowerCase().includes(q) ||
        p.category.toLowerCase().includes(q) ||
        p.warehouseLocation.toLowerCase().includes(q) ||
        p.manufacturer.toLowerCase().includes(q) ||
        p.specifications.toLowerCase().includes(q)
      );
    });

    list.sort((a, b) => {
      switch (sortBy) {
        case 'kva_desc':
          return b.powerKva - a.powerKva;
        case 'value_desc':
          return permissions.canViewPurchaseCosts
            ? b.quantityOnHand * b.purchaseCostEtb - a.quantityOnHand * a.purchaseCostEtb
            : b.quantityOnHand * b.sellingPriceEtb - a.quantityOnHand * a.sellingPriceEtb;
        case 'stock_asc':
          return (
            getAvailableQuantity(a.quantityOnHand, a.quantityReserved) -
            getAvailableQuantity(b.quantityOnHand, b.quantityReserved)
          );
        case 'name':
        default:
          return a.name.localeCompare(b.name);
      }
    });
    return list;
  }, [
    products,
    search,
    equipmentFilter,
    categoryFilter,
    warehouseFilter,
    statusFilter,
    sortBy,
    permissions.canViewPurchaseCosts,
  ]);

  const totalPages = Math.max(1, Math.ceil(filtered.length / PAGE_SIZE));
  const safePage = Math.min(page, totalPages);
  const pageItems = filtered.slice((safePage - 1) * PAGE_SIZE, safePage * PAGE_SIZE);

  const canPerformStockOp =
    permissions.canReceiveStock ||
    permissions.canTransferStock ||
    permissions.canAdjustStock ||
    permissions.canReserveStock;

  return (
    <div className="space-y-6">
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4">
        <div>
          <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
            {t(language, 'inventoryTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'inventorySubtitle')}</p>
        </div>

        {permissions.canRegisterProduct && (
          <button
            type="button"
            onClick={onOpenRegister}
            className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] transition-colors whitespace-nowrap shrink-0 cursor-pointer"
          >
            <Plus className="w-4 h-4" />
            <span>{t(language, 'registerProduct')}</span>
          </button>
        )}
      </div>

      {/* Filters & Search Toolbar */}
      <div className="bg-white border border-neutral-200 rounded-xl p-4 flex flex-wrap gap-3">
        <div className="w-full md:flex-[2_1_240px] relative">
          <Search className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
          <input
            type="search"
            value={search}
            onChange={(e) => {
              setSearch(e.target.value);
              setPage(1);
            }}
            placeholder={t(language, 'searchPlaceholder')}
            aria-label={t(language, 'searchPlaceholder')}
            className="w-full pl-9 pr-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          />
        </div>

        <div className="w-full sm:w-[calc(50%-0.375rem)] md:flex-[1_1_165px]">
          <select
            value={equipmentFilter}
            onChange={(e) => {
              setEquipmentFilter(e.target.value);
              setPage(1);
            }}
            aria-label={t(language, 'allEquipmentTypes')}
            className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          >
            <option value="all">{t(language, 'allEquipmentTypes')}</option>
            <option value={EquipmentType.GENERATOR}>{t(language, 'equipmentGenerator')}</option>
            <option value={EquipmentType.WATER_PUMP}>{t(language, 'equipmentWaterPump')}</option>
          </select>
        </div>

        <div className="w-full sm:w-[calc(50%-0.375rem)] md:flex-[1_1_150px]">
          <select
            value={categoryFilter}
            onChange={(e) => {
              setCategoryFilter(e.target.value);
              setPage(1);
            }}
            aria-label={t(language, 'allCategories')}
            className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          >
            <option value="all">{t(language, 'allCategories')}</option>
            {categories.map((cat) => (
              <option key={cat} value={cat}>
                {cat}
              </option>
            ))}
          </select>
        </div>

        <div className="w-full sm:w-[calc(50%-0.375rem)] md:flex-[1_1_150px]">
          <select
            value={warehouseFilter}
            onChange={(e) => {
              setWarehouseFilter(e.target.value);
              setPage(1);
            }}
            aria-label={t(language, 'allWarehouses')}
            className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          >
            <option value="all">{t(language, 'allWarehouses')}</option>
            {warehouses.map((w) => (
              <option key={w} value={w}>
                {w}
              </option>
            ))}
          </select>
        </div>

        <div className="w-full sm:w-[calc(50%-0.375rem)] md:flex-[1_1_165px]">
          <select
            value={statusFilter}
            onChange={(e) => {
              setStatusFilter(e.target.value);
              setPage(1);
            }}
            aria-label={t(language, 'allStatuses')}
            className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          >
            <option value="all">{t(language, 'allStatuses')}</option>
            <option value={StockStatus.IN_STOCK}>{translateEnumLabel(language, StockStatus.IN_STOCK)}</option>
            <option value={StockStatus.LOW_STOCK}>{translateEnumLabel(language, StockStatus.LOW_STOCK)}</option>
            <option value={StockStatus.OUT_OF_STOCK}>{translateEnumLabel(language, StockStatus.OUT_OF_STOCK)}</option>
          </select>
        </div>

        <div className="w-full sm:w-[calc(50%-0.375rem)] md:flex-[1_1_145px]">
          <select
            value={sortBy}
            onChange={(e) => setSortBy(e.target.value as SortKey)}
            aria-label={t(language, 'sortBy')}
            className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
          >
            <option value="name">{t(language, 'sortName')}</option>
            <option value="kva_desc">{t(language, 'sortKvaDesc')}</option>
            {permissions.canViewPurchaseCosts && (
              <option value="value_desc">{t(language, 'sortValueDesc')}</option>
            )}
            <option value="stock_asc">{t(language, 'sortStockAsc')}</option>
          </select>
        </div>
      </div>

      {/* Data Grid */}
      <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
        {pageItems.length === 0 ? (
          <div className="p-10 text-center space-y-3">
            <Package className="w-8 h-8 text-neutral-400 mx-auto" />
            <p className="text-sm font-semibold text-[#0B0C0E]">
              {products.length === 0 ? t(language, 'emptyInventoryTitle') : t(language, 'noMatchingResults')}
            </p>
            {products.length > 0 && (
              <button
                type="button"
                onClick={() => {
                  setSearch('');
                  setEquipmentFilter('all');
                  setCategoryFilter('all');
                  setWarehouseFilter('all');
                  setStatusFilter('all');
                  setPage(1);
                }}
                className="inline-flex items-center px-3.5 py-1.5 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
              >
                {t(language, 'clearFilters')}
              </button>
            )}
          </div>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-left border-collapse">
              <thead>
                <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                  <th className="py-3 px-3">{t(language, 'colProduct')}</th>
                  <th className="py-3 px-2">{t(language, 'colSpecs')}</th>
                  <th className="py-3 px-2">{t(language, 'colWarehouse')}</th>
                  <th className="py-3 px-2 text-right whitespace-nowrap">
                    {t(language, 'colAvailable')} / {t(language, 'colOnHand')}
                  </th>
                  <th className="py-3 px-2 text-right whitespace-nowrap">{t(language, 'colReserved')}</th>
                  {permissions.canViewPurchaseCosts && (
                    <th className="py-3 px-2 text-right whitespace-nowrap">{t(language, 'colCost')}</th>
                  )}
                  <th className="py-3 px-2 text-right whitespace-nowrap">{t(language, 'colPrice')}</th>
                  <th className="py-3 px-2 whitespace-nowrap">{t(language, 'colStatus')}</th>
                  <th className="py-3 px-3 text-right whitespace-nowrap">{t(language, 'colActions')}</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100 text-xs">
                {pageItems.map((p) => {
                  const available = getAvailableQuantity(p.quantityOnHand, p.quantityReserved);
                  const eqType = inferEquipmentType(p);
                  const powerUnit = getPowerUnitLabel(p);
                  return (
                    <tr key={p.id} className="hover:bg-neutral-50/80 transition-colors">
                      <td className="py-3 px-3">
                        <div className="flex items-center gap-2.5 min-w-[175px]">
                          {p.imageUrl ? (
                            <img
                              src={p.imageUrl}
                              alt={p.name}
                              referrerPolicy="no-referrer"
                              className="w-10 h-8 object-cover rounded border border-neutral-200 shrink-0 bg-neutral-100"
                            />
                          ) : (
                            <div className="w-10 h-8 rounded border border-neutral-200 bg-neutral-100 flex items-center justify-center shrink-0">
                              <Package className="w-4 h-4 text-neutral-400" />
                            </div>
                          )}
                          <div className="min-w-0">
                            <div className="font-semibold text-[#0B0C0E] truncate max-w-[165px]">
                              {p.name}
                            </div>
                            <div className="text-[11px] text-neutral-500 font-mono truncate max-w-[165px]">
                              {p.modelNumber} · {translateEnumLabel(language, eqType)}
                            </div>
                          </div>
                        </div>
                      </td>

                      <td className="py-3 px-2 whitespace-nowrap text-neutral-700">
                        <span className="font-mono font-semibold text-[#0B0C0E] tabular-nums">
                          {p.powerKva} {powerUnit}
                        </span>{' '}
                        · {translateEnumLabel(language, p.fuelType)}
                      </td>

                      <td className="py-3 px-2 text-neutral-600 max-w-[125px] truncate">
                        {p.warehouseLocation}
                      </td>

                      <td className="py-3 px-2 text-right font-mono tabular-nums whitespace-nowrap">
                        <span className="font-bold text-[#0B0C0E]">{formatInteger(available)}</span>
                        <span className="text-neutral-400"> / {formatInteger(p.quantityOnHand)}</span>
                      </td>

                      <td className="py-3 px-2 text-right font-mono text-neutral-600 tabular-nums">
                        {formatInteger(p.quantityReserved)}
                      </td>

                      {permissions.canViewPurchaseCosts && (
                        <td className="py-3 px-2 text-right font-mono text-neutral-600 whitespace-nowrap tabular-nums">
                          {formatInteger(Math.round(p.purchaseCostEtb))}
                        </td>
                      )}

                      <td className="py-3 px-2 text-right font-mono font-semibold text-[#0B0C0E] whitespace-nowrap tabular-nums">
                        {formatInteger(Math.round(p.sellingPriceEtb))}
                      </td>

                      <td className="py-3 px-2 whitespace-nowrap">
                        {p.stockStatus === StockStatus.IN_STOCK && (
                          <span className="inline-flex items-center gap-1 text-emerald-700 font-semibold">
                            <CheckCircle2 className="w-3.5 h-3.5 shrink-0" />
                            <span>{translateEnumLabel(language, p.stockStatus)}</span>
                          </span>
                        )}
                        {p.stockStatus === StockStatus.LOW_STOCK && (
                          <span className="inline-flex items-center gap-1 text-amber-700 font-semibold">
                            <AlertTriangle className="w-3.5 h-3.5 shrink-0" />
                            <span>{translateEnumLabel(language, p.stockStatus)}</span>
                          </span>
                        )}
                        {p.stockStatus === StockStatus.OUT_OF_STOCK && (
                          <span className="inline-flex items-center gap-1 text-red-700 font-semibold">
                            <XCircle className="w-3.5 h-3.5 shrink-0" />
                            <span>{translateEnumLabel(language, p.stockStatus)}</span>
                          </span>
                        )}
                      </td>

                      <td className="py-3 px-3 text-right whitespace-nowrap">
                        <div className="inline-flex items-center gap-1">
                          <button
                            type="button"
                            onClick={() => onViewProduct(p)}
                            aria-label={`View details for ${p.modelNumber}`}
                            className="p-1.5 rounded border border-neutral-200 text-neutral-700 hover:bg-neutral-100 cursor-pointer"
                            title={t(language, 'productDetails')}
                          >
                            <Eye className="w-3.5 h-3.5" />
                          </button>

                          {canPerformStockOp && (
                            <button
                              type="button"
                              onClick={() => onStockAction(p)}
                              aria-label={`Stock action for ${p.modelNumber}`}
                              className="inline-flex items-center gap-1 px-2 py-1.5 rounded bg-[#0B0C0E] text-white text-[11px] font-semibold hover:bg-neutral-800 cursor-pointer"
                            >
                              <ArrowLeftRight className="w-3 h-3 text-[#FACC15]" />
                              <span>{t(language, 'stockOperation')}</span>
                            </button>
                          )}

                          {permissions.canEditProduct && (
                            <button
                              type="button"
                              onClick={() => onEditProduct(p)}
                              aria-label={`Edit ${p.modelNumber}`}
                              className="p-1.5 rounded border border-neutral-200 text-neutral-700 hover:bg-neutral-100 cursor-pointer"
                              title={t(language, 'editProduct')}
                            >
                              <Edit3 className="w-3.5 h-3.5" />
                            </button>
                          )}
                        </div>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}

        {/* Pagination */}
        <div className="px-4 py-3 border-t border-neutral-200 flex items-center justify-between text-xs text-neutral-600">
          <span className="tabular-nums">
            {t(language, 'showingRecords')} {filtered.length === 0 ? 0 : (safePage - 1) * PAGE_SIZE + 1} to{' '}
            {Math.min(safePage * PAGE_SIZE, filtered.length)} {t(language, 'ofRecords')}{' '}
            {filtered.length}
          </span>
          <div className="flex items-center gap-2">
            <button
              type="button"
              disabled={safePage <= 1}
              onClick={() => setPage((curr) => Math.max(1, curr - 1))}
              className="px-3 py-1.5 rounded border border-neutral-300 bg-white font-medium text-[#0B0C0E] disabled:opacity-40 hover:bg-neutral-50 cursor-pointer"
            >
              {t(language, 'previousPage')}
            </button>
            <span className="font-mono tabular-nums">
              {safePage} / {totalPages}
            </span>
            <button
              type="button"
              disabled={safePage >= totalPages}
              onClick={() => setPage((curr) => Math.min(totalPages, curr + 1))}
              className="px-3 py-1.5 rounded border border-neutral-300 bg-white font-medium text-[#0B0C0E] disabled:opacity-40 hover:bg-neutral-50 cursor-pointer"
            >
              {t(language, 'nextPage')}
            </button>
          </div>
        </div>
      </div>
    </div>
  );
}
