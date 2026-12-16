import React, { useEffect, useRef, useState } from 'react';
import { BrowserMultiFormatReader, IScannerControls } from '@zxing/browser';
import { Camera, Keyboard, QrCode, X } from 'lucide-react';
import { Language } from '../types/erp';
import { t } from '../i18n/translations';
import { parseScannedSerialCode } from '../services/supabasePhase4';

interface QrScannerModalProps {
  isOpen: boolean;
  language: Language;
  title?: string;
  onDetected: (serialCode: string) => void;
  onClose: () => void;
}

interface BarcodeDetectorLike {
  detect: (source: HTMLVideoElement) => Promise<Array<{ rawValue?: string }>>;
}

export const QrScannerModal: React.FC<QrScannerModalProps> = ({
  isOpen,
  language,
  title,
  onDetected,
  onClose,
}) => {
  const videoRef = useRef<HTMLVideoElement | null>(null);
  const controlsRef = useRef<IScannerControls | null>(null);
  const detectedOnceRef = useRef(false);

  const [manualCode, setManualCode] = useState('');
  const [cameraError, setCameraError] = useState<string | null>(null);
  const [isScanning, setIsScanning] = useState(false);

  useEffect(() => {
    if (!isOpen) {
      detectedOnceRef.current = false;
      setManualCode('');
      setCameraError(null);
      return;
    }

    let cancelled = false;
    let rafId: number | null = null;
    let activeStream: MediaStream | null = null;

    const handleCode = (raw: string) => {
      const cleaned = parseScannedSerialCode(raw);
      if (!cleaned || detectedOnceRef.current) return;
      detectedOnceRef.current = true;
      onDetected(cleaned);
      onClose();
    };

    const startCamera = async () => {
      if (!navigator.mediaDevices?.getUserMedia) {
        setCameraError(t(language, 'scannerCameraUnavailable'));
        return;
      }

      setIsScanning(true);
      setCameraError(null);

      try {
        // Prefer native BarcodeDetector when available for low-latency mobile PWA scanning
        const GlobalDetector = (window as unknown as {
          BarcodeDetector?: new (opts: { formats: string[] }) => BarcodeDetectorLike;
        }).BarcodeDetector;

        if (GlobalDetector && videoRef.current) {
          activeStream = await navigator.mediaDevices.getUserMedia({
            video: { facingMode: { ideal: 'environment' } },
            audio: false,
          });
          if (cancelled || !videoRef.current) return;
          videoRef.current.srcObject = activeStream;
          await videoRef.current.play();

          const detector = new GlobalDetector({
            formats: ['qr_code', 'code_128', 'code_39', 'ean_13'],
          });

          const loop = async () => {
            if (cancelled || !videoRef.current || detectedOnceRef.current) return;
            try {
              if (videoRef.current.readyState >= 2) {
                const hits = await detector.detect(videoRef.current);
                if (hits.length > 0 && hits[0].rawValue) {
                  handleCode(hits[0].rawValue);
                  return;
                }
              }
            } catch {
              // Ignore single frame decode failure
            }
            rafId = requestAnimationFrame(loop);
          };
          rafId = requestAnimationFrame(loop);
          return;
        }

        // Cross-browser fallback via @zxing/browser (no photos stored or uploaded)
        if (videoRef.current) {
          const reader = new BrowserMultiFormatReader();
          const controls = await reader.decodeFromVideoDevice(
            undefined,
            videoRef.current,
            (result) => {
              if (cancelled || !result) return;
              handleCode(result.getText());
            },
          );
          if (cancelled) {
            controls.stop();
          } else {
            controlsRef.current = controls;
          }
        }
      } catch {
        if (!cancelled) {
          setCameraError(t(language, 'scannerCameraPermissionError'));
        }
      } finally {
        if (!cancelled) setIsScanning(false);
      }
    };

    startCamera();

    return () => {
      cancelled = true;
      if (rafId !== null) cancelAnimationFrame(rafId);
      if (controlsRef.current) {
        controlsRef.current.stop();
        controlsRef.current = null;
      }
      if (activeStream) {
        activeStream.getTracks().forEach((track) => track.stop());
      }
    };
  }, [isOpen, language, onClose, onDetected]);

  if (!isOpen) return null;

  const submitManual = (e: React.FormEvent) => {
    e.preventDefault();
    const cleaned = parseScannedSerialCode(manualCode);
    if (!cleaned) return;
    onDetected(cleaned);
    onClose();
  };

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/75 p-4">
      <div className="w-full max-w-md rounded-xl border border-neutral-800 bg-[#14161A] text-neutral-100 shadow-2xl">
        <div className="flex items-center justify-between border-b border-neutral-800 px-5 py-3.5">
          <div className="flex items-center gap-2.5">
            <QrCode className="h-5 w-5 text-[#FACC15]" />
            <h3 className="text-sm font-semibold tracking-wide text-white">
              {title || t(language, 'scanQrOrBarcode')}
            </h3>
          </div>
          <button
            type="button"
            onClick={onClose}
            className="rounded-lg p-1.5 text-neutral-400 hover:bg-neutral-800 hover:text-white"
            aria-label={t(language, 'close')}
          >
            <X className="h-4 w-4" />
          </button>
        </div>

        <div className="space-y-4 p-5">
          <div className="relative overflow-hidden rounded-lg border border-neutral-800 bg-black aspect-video flex items-center justify-center">
            <video
              ref={videoRef}
              playsInline
              muted
              className="h-full w-full object-cover"
            />
            {!cameraError && (
              <div className="pointer-events-none absolute inset-6 rounded-lg border-2 border-[#FACC15]/70" />
            )}
            {cameraError && (
              <div className="absolute inset-0 flex flex-col items-center justify-center gap-2 bg-neutral-950/90 p-4 text-center">
                <Camera className="h-7 w-7 text-neutral-500" />
                <p className="text-xs text-neutral-300">{cameraError}</p>
              </div>
            )}
            {isScanning && !cameraError && (
              <span className="sr-only">{t(language, 'scannerInitializing')}</span>
            )}
          </div>

          <p className="text-xs text-neutral-400">{t(language, 'scannerHintNoPhotoStored')}</p>

          <form onSubmit={submitManual} className="space-y-2 border-t border-neutral-800 pt-3">
            <label className="flex items-center gap-1.5 text-xs font-medium text-neutral-300">
              <Keyboard className="h-3.5 w-3.5 text-[#FACC15]" />
              {t(language, 'scannerManualFallbackLabel')}
            </label>
            <div className="flex gap-2">
              <input
                type="text"
                value={manualCode}
                onChange={(e) => setManualCode(e.target.value)}
                placeholder="GEN-2026-0001"
                className="flex-1 rounded-lg border border-neutral-700 bg-[#0B0C0E] px-3 py-2 text-sm font-mono text-white placeholder:text-neutral-600 focus:border-[#FACC15] focus:outline-none"
                autoFocus
              />
              <button
                type="submit"
                disabled={!manualCode.trim()}
                className="rounded-lg bg-[#FACC15] px-4 py-2 text-xs font-semibold text-neutral-950 hover:bg-yellow-300 disabled:opacity-40 whitespace-nowrap shrink-0"
              >
                {t(language, 'useCode')}
              </button>
            </div>
          </form>
        </div>
      </div>
    </div>
  );
};
