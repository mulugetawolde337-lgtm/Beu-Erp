import React, { useEffect, useState } from 'react';
import QRCode from 'qrcode';
import { Printer, QrCode, X } from 'lucide-react';
import { Language } from '../types/erp';
import { t } from '../i18n/translations';

export interface PrintableQrLabelItem {
  serialNumber: string;
  productName: string;
  modelNumber: string;
  powerKva?: number;
}

interface QrLabelPrintModalProps {
  isOpen: boolean;
  language: Language;
  companyName: string;
  items: PrintableQrLabelItem[];
  onClose: () => void;
}

export const QrLabelPrintModal: React.FC<QrLabelPrintModalProps> = ({
  isOpen,
  language,
  companyName,
  items,
  onClose,
}) => {
  const [qrDataUrls, setQrDataUrls] = useState<Record<string, string>>({});

  useEffect(() => {
    if (!isOpen || items.length === 0) {
      setQrDataUrls({});
      return;
    }

    let cancelled = false;
    const renderAll = async () => {
      const next: Record<string, string> = {};
      for (const item of items) {
        // QR encodes ONLY the serial number — never price, cost, or internal data
        const dataUrl = await QRCode.toDataURL(item.serialNumber.trim().toUpperCase(), {
          width: 180,
          margin: 1,
          errorCorrectionLevel: 'M',
        });
        next[item.serialNumber] = dataUrl;
      }
      if (!cancelled) setQrDataUrls(next);
    };
    renderAll();

    return () => {
      cancelled = true;
    };
  }, [isOpen, items]);

  if (!isOpen) return null;

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/75 p-4 print:static print:bg-white print:p-0">
      <div className="flex max-h-[90vh] w-full max-w-4xl flex-col rounded-xl border border-neutral-800 bg-[#14161A] text-neutral-100 shadow-2xl print:max-h-none print:border-0 print:bg-white print:text-black print:shadow-none">
        <div className="flex items-center justify-between border-b border-neutral-800 px-5 py-3.5 print:hidden">
          <div className="flex items-center gap-2.5">
            <QrCode className="h-5 w-5 text-[#FACC15]" />
            <h3 className="text-sm font-semibold text-white">
              {t(language, 'qrLabelPrintTitle')} ({items.length})
            </h3>
          </div>
          <div className="flex items-center gap-2">
            <button
              type="button"
              onClick={() => window.print()}
              className="flex items-center gap-2 rounded-lg bg-[#FACC15] px-4 py-2 text-xs font-semibold text-neutral-950 hover:bg-yellow-300 whitespace-nowrap shrink-0"
            >
              <Printer className="h-4 w-4" />
              {t(language, 'printLabels')}
            </button>
            <button
              type="button"
              onClick={onClose}
              className="rounded-lg p-1.5 text-neutral-400 hover:bg-neutral-800 hover:text-white"
              aria-label={t(language, 'close')}
            >
              <X className="h-4 w-4" />
            </button>
          </div>
        </div>

        <div className="overflow-y-auto p-5 print:overflow-visible print:p-2">
          <p className="mb-4 text-xs text-neutral-400 print:hidden">
            {t(language, 'qrLabelSecurityNote')}
          </p>
          <div className="grid grid-cols-1 gap-4 sm:grid-cols-2 md:grid-cols-3 print:grid-cols-3 print:gap-3">
            {items.map((item) => (
              <div
                key={item.serialNumber}
                className="flex items-center gap-3 rounded-lg border border-neutral-300 bg-white p-3 text-neutral-950 break-inside-avoid"
              >
                {qrDataUrls[item.serialNumber] ? (
                  <img
                    src={qrDataUrls[item.serialNumber]}
                    alt={`QR ${item.serialNumber}`}
                    className="h-24 w-24 shrink-0"
                  />
                ) : (
                  <div className="h-24 w-24 shrink-0 bg-neutral-100" />
                )}
                <div className="min-w-0 flex-1 space-y-1">
                  <p className="truncate text-[10px] font-semibold uppercase tracking-wider text-neutral-500">
                    {companyName}
                  </p>
                  <p className="truncate text-xs font-semibold text-neutral-900">
                    {item.productName}
                  </p>
                  <p className="truncate text-[11px] text-neutral-600">
                    {item.modelNumber}
                    {item.powerKva ? ` · ${item.powerKva} kVA` : ''}
                  </p>
                  <p className="break-all font-mono text-xs font-bold text-black">
                    {item.serialNumber}
                  </p>
                </div>
              </div>
            ))}
          </div>
        </div>
      </div>
    </div>
  );
};
