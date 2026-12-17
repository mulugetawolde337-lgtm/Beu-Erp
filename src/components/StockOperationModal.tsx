import { useMemo, useState, type FormEvent } from 'react';
import { QrCode, X } from 'lucide-react';
import { Language, MovementType, Product, SerialStatus, SerialUnit } from '../types/erp';
import { WAREHOUSE_LOCATIONS } from '../data/starterCatalog';
import {
  calculateStockOperation,
  getAvailableQuantity,
  parseSerialNumbersInput,
  validateSerialList,
} from '../utils/inventoryLogic';
import { mapInventoryErrorCode } from '../utils/localStateEngine';
import { t } from '../i18n/translations';
import { RolePermissions } from '../utils/rbac';
import { ExecuteStockMovementPayload } from '../types/erpPayloads';
import { formatPhase2Error } from '../services/supabasePhase2';
import { QrScannerModal } from './QrScannerModal';
import { useScrollToFeedback } from '../utils/scrollFeedback';

interface StockOperationModalProps {
  language: Language;
  product: Product;
  serialUnits: SerialUnit[];
  existingSerialNumbers: Set<string>;
  permissions: RolePermissions;
  onClose: () => void;
  onSubmit: (payload: ExecuteStockMovementPayload) => Promise<void>;
}

export function StockOperationModal({
  language,
  product,
  serialUnits,
  existingSerialNumbers,
  permissions,
  onClose,
  onSubmit,
}: StockOperationModalProps) {
  const allowedOps: MovementType[] = [
    ...(permissions.canReceiveStock ? [MovementType.RECEIVE] : []),
    ...(permissions.canTransferStock ? [MovementType.TRANSFER] : []),
    ...(permissions.canAdjustStock ? [MovementType.ADJUSTMENT] : []),
    ...(permissions.canReserveStock ? [MovementType.RESERVE, MovementType.RELEASE] : []),
  ];

  const [movementType, setMovementType] = useState<MovementType>(
    allowedOps[0] ?? MovementType.RESERVE,
  );
  const [quantity, setQuantity] = useState('1');
  const [toLocation, setToLocation] = useState(
    WAREHOUSE_LOCATIONS.find((w) => w !== product.warehouseLocation) ?? WAREHOUSE_LOCATIONS[0],
  );
  const [reason, setReason] = useState('');
  const [referenceCode, setReferenceCode] = useState('');
  const [newSerialsRaw, setNewSerialsRaw] = useState('');
  const [selectedSerials, setSelectedSerials] = useState<string[]>([]);
  const [scannerMode, setScannerMode] = useState<null | 'add' | 'select'>(null);
  const [error, setError] = useState<string | null>(null);
  const errorRef = useScrollToFeedback<HTMLDivElement>(error);
  const [submitting, setSubmitting] = useState(false);

  const available = getAvailableQuantity(product.quantityOnHand, product.quantityReserved);

  const candidateSerials = useMemo(() => {
    const prodUnits = serialUnits.filter((u) => u.productId === product.id);
    if (movementType === MovementType.RELEASE) {
      return prodUnits.filter((u) => u.status === SerialStatus.RESERVED);
    }
    return prodUnits.filter((u) => u.status === SerialStatus.IN_STOCK);
  }, [serialUnits, product.id, movementType]);

  const toggleSerial = (sn: string) => {
    setSelectedSerials((prev) =>
      prev.includes(sn) ? prev.filter((item) => item !== sn) : [...prev, sn],
    );
  };

  const opLabel = (op: MovementType) => {
    switch (op) {
      case MovementType.RECEIVE:
        return t(language, 'opReceive');
      case MovementType.TRANSFER:
        return t(language, 'opTransfer');
      case MovementType.ADJUSTMENT:
        return t(language, 'opAdjustment');
      case MovementType.RESERVE:
        return t(language, 'opReserve');
      case MovementType.RELEASE:
        return t(language, 'opRelease');
      case MovementType.RETURN:
        return t(language, 'opReturn');
      default:
        return String(op);
    }
  };

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setError(null);

    const qtyNum = Math.trunc(Number(quantity));
    const calc = calculateStockOperation(product, {
      movementType,
      quantity: qtyNum,
      toLocation: movementType === MovementType.TRANSFER ? toLocation : undefined,
      reason,
    });

    if (!calc.ok) {
      const msgMap: Record<string, string> = {
        REASON_REQUIRED: t(language, 'errReasonRequired'),
        INSUFFICIENT_AVAILABLE_STOCK: t(language, 'errInsufficientStock'),
        INSUFFICIENT_RESERVED_STOCK: t(language, 'errInsufficientReserved'),
        SAME_WAREHOUSE: t(language, 'errSameWarehouse'),
        NEGATIVE_STOCK_BLOCKED: t(language, 'errNegativeStock'),
        INVALID_QUANTITY: t(language, 'errRequiredFields'),
        DESTINATION_REQUIRED: t(language, 'errRequiredFields'),
      };
      setError(msgMap[calc.errorCode ?? ''] ?? t(language, 'errRequiredFields'));
      return;
    }

    const newSerials = parseSerialNumbersInput(newSerialsRaw);
    const isAddingSerials =
      product.isSerialized &&
      (movementType === MovementType.RECEIVE ||
        (movementType === MovementType.ADJUSTMENT && qtyNum > 0));

    if (isAddingSerials && (movementType === MovementType.RECEIVE || newSerials.length > 0)) {
      const check = validateSerialList(newSerials, Math.abs(qtyNum), existingSerialNumbers);
      if (!check.valid) {
        if (check.errorCode === 'COUNT_MISMATCH' || check.errorCode === 'EMPTY_SERIALS') {
          setError(t(language, 'errSerialCountMismatch'));
        } else if (check.errorCode === 'INVALID_FORMAT') {
          setError(t(language, 'errInvalidSerialFormat'));
        } else {
          setError(`${t(language, 'errDuplicateSerials')} (${(check.duplicates ?? []).join(', ')})`);
        }
        return;
      }
    }

    const requiresExistingSerialSelection =
      product.isSerialized &&
      !isAddingSerials &&
      candidateSerials.length >= Math.abs(qtyNum) &&
      Math.abs(qtyNum) > 0;

    if (
      (requiresExistingSerialSelection || selectedSerials.length > 0) &&
      selectedSerials.length !== Math.abs(qtyNum) &&
      !isAddingSerials &&
      candidateSerials.length > 0
    ) {
      setError(t(language, 'errSerialCountMismatch'));
      return;
    }

    setSubmitting(true);
    try {
      await onSubmit({
        product,
        movementType,
        quantity: qtyNum,
        toLocation: movementType === MovementType.TRANSFER ? toLocation : undefined,
        reason: reason.trim(),
        referenceCode: referenceCode.trim(),
        selectedSerials,
        newSerials,
      });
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
      aria-labelledby="stock-op-title"
    >
      <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-xl max-h-[90vh] flex flex-col overflow-hidden">
        <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between bg-[#0B0C0E] text-white">
          <div>
            <h2 id="stock-op-title" className="font-display text-lg font-bold">
              {t(language, 'stockOperation')}
            </h2>
            <p className="text-xs text-neutral-300">
              {product.name} · {product.modelNumber}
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

        <form onSubmit={handleSubmit} className="p-6 overflow-y-auto space-y-4">
          <div className="grid grid-cols-3 gap-3 p-3 rounded-lg bg-[#F6F7F9] border border-neutral-200 text-xs">
            <div>
              <span className="text-neutral-500 block">{t(language, 'colOnHand')}</span>
              <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                {product.quantityOnHand}
              </span>
            </div>
            <div>
              <span className="text-neutral-500 block">{t(language, 'colReserved')}</span>
              <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                {product.quantityReserved}
              </span>
            </div>
            <div>
              <span className="text-neutral-500 block">{t(language, 'colAvailable')}</span>
              <span className="font-mono font-bold text-emerald-700 tabular-nums">{available}</span>
            </div>
          </div>

          {error && (
            <div ref={errorRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-medium">
              {error}
            </div>
          )}

          <div>
            <label htmlFor="op-type" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
              {t(language, 'fieldOpType')}
            </label>
            <select
              id="op-type"
              value={movementType}
              onChange={(e) => {
                setMovementType(e.target.value as MovementType);
                setSelectedSerials([]);
                setError(null);
              }}
              className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            >
              {allowedOps.map((op) => (
                <option key={op} value={op}>
                  {opLabel(op)}
                </option>
              ))}
            </select>
          </div>

          <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
            <div>
              <label htmlFor="op-qty" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {movementType === MovementType.ADJUSTMENT
                  ? t(language, 'fieldOpQtySigned')
                  : t(language, 'fieldOpQty')}{' '}
                *
              </label>
              <input
                id="op-qty"
                type="number"
                required
                step="1"
                min={movementType === MovementType.ADJUSTMENT ? undefined : 1}
                value={quantity}
                onChange={(e) => setQuantity(e.target.value)}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="op-ref" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldRefCode')}
              </label>
              <input
                id="op-ref"
                type="text"
                value={referenceCode}
                onChange={(e) => setReferenceCode(e.target.value)}
                placeholder="GRN-2026-0115"
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>
          </div>

          {movementType === MovementType.TRANSFER && (
            <div>
              <label htmlFor="op-dest" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'fieldToWarehouse')} *
              </label>
              <select
                id="op-dest"
                value={toLocation}
                onChange={(e) => setToLocation(e.target.value)}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              >
                {WAREHOUSE_LOCATIONS.map((wh) => (
                  <option key={wh} value={wh}>
                    {wh}
                  </option>
                ))}
              </select>
            </div>
          )}

          {product.isSerialized &&
            (movementType === MovementType.RECEIVE ||
              (movementType === MovementType.ADJUSTMENT && Number(quantity) > 0)) && (
              <div>
                <div className="flex items-center justify-between mb-1">
                  <label htmlFor="op-new-serials" className="block text-xs font-semibold text-[#0B0C0E]">
                    {t(language, 'fieldNewSerials')}{' '}
                    {movementType === MovementType.RECEIVE ? '*' : ''}
                  </label>
                  <button
                    type="button"
                    onClick={() => setScannerMode('add')}
                    className="inline-flex items-center gap-1 text-xs font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                  >
                    <QrCode className="w-3.5 h-3.5" />
                    <span>{t(language, 'scanSerialBtn')}</span>
                  </button>
                </div>
                <textarea
                  id="op-new-serials"
                  rows={3}
                  value={newSerialsRaw}
                  onChange={(e) => setNewSerialsRaw(e.target.value)}
                  placeholder="SN-BEU-NEW-001"
                  className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                />
              </div>
            )}

          {product.isSerialized &&
            movementType !== MovementType.RECEIVE &&
            !(movementType === MovementType.ADJUSTMENT && Number(quantity) > 0) &&
            candidateSerials.length > 0 && (
              <div>
                <div className="flex items-center justify-between mb-1.5">
                  <div className="flex items-center gap-2.5">
                    <p className="text-xs font-semibold text-[#0B0C0E]">
                      {t(language, 'fieldSelectSerials')}
                    </p>
                    <button
                      type="button"
                      onClick={() => setScannerMode('select')}
                      className="inline-flex items-center gap-1 text-[11px] font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                    >
                      <QrCode className="w-3.5 h-3.5" />
                      <span>{t(language, 'scanSerialBtn')}</span>
                    </button>
                  </div>
                  <span
                    className={`text-xs font-mono font-semibold tabular-nums ${
                      selectedSerials.length === Math.abs(Math.trunc(Number(quantity) || 0))
                        ? 'text-emerald-700'
                        : 'text-amber-700'
                    }`}
                  >
                    {selectedSerials.length} / {Math.abs(Math.trunc(Number(quantity) || 0))}
                  </span>
                </div>
                <div className="max-h-36 overflow-y-auto border border-neutral-200 rounded-lg divide-y divide-neutral-100">
                {candidateSerials.map((unit) => {
                  const checked = selectedSerials.includes(unit.serialNumber);
                  return (
                    <label
                      key={unit.id}
                      className="flex items-center justify-between px-3 py-2 text-xs hover:bg-neutral-50 cursor-pointer"
                    >
                      <span className="flex items-center gap-2.5">
                        <input
                          type="checkbox"
                          checked={checked}
                          onChange={() => toggleSerial(unit.serialNumber)}
                          className="accent-[#0B0C0E]"
                        />
                        <span className="font-mono font-semibold text-[#0B0C0E]">
                          {unit.serialNumber}
                        </span>
                      </span>
                      <span className="text-neutral-500">{unit.warehouseLocation}</span>
                    </label>
                  );
                })}
              </div>
            </div>
          )}

          <div>
            <label htmlFor="op-reason" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
              {t(language, 'fieldReason')} *
            </label>
            <input
              id="op-reason"
              type="text"
              required
              value={reason}
              onChange={(e) => setReason(e.target.value)}
              placeholder="e.g. Port intake clearance / Customer bid hold"
              className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            />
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
              {submitting ? '...' : t(language, 'submitOperation')}
            </button>
          </div>
        </form>
      </div>

      <QrScannerModal
        isOpen={scannerMode !== null}
        language={language}
        onDetected={(code) => {
          if (scannerMode === 'add') {
            setNewSerialsRaw((prev) => (prev.trim() ? `${prev.trim()}\n${code}` : code));
          } else if (scannerMode === 'select') {
            const match = candidateSerials.find(
              (u) => u.serialNumber.toUpperCase() === code.toUpperCase(),
            );
            if (match && !selectedSerials.includes(match.serialNumber)) {
              setSelectedSerials((prev) => [...prev, match.serialNumber]);
            }
          }
        }}
        onClose={() => setScannerMode(null)}
      />
    </div>
  );
}
