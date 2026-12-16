import { useCallback, useEffect, useState } from 'react';
import {
  AlertTriangle,
  Archive,
  CheckCircle2,
  Database,
  Download,
  FileSpreadsheet,
  HardDrive,
  KeyRound,
  RefreshCw,
  RotateCcw,
  ShieldCheck,
  Trash2,
  Upload,
} from 'lucide-react';
import { FinancialSettings, Language } from '../types/erp';
import { t } from '../i18n/translations';
import { formatEtb, formatInteger } from '../utils/inventoryLogic';
import {
  buildDatedBackupFilename,
  decryptBackupEnvelope,
  EncryptedBackupEnvelope,
  encryptBackupWithPublicKey,
  generateRsaBackupKeyPair,
} from '../utils/backupCrypto';
import {
  buildCsvTemplateContent,
  CSV_TEMPLATES,
  CsvEntityType,
  CsvValidationIssue,
  exportValidationErrorsCsv,
  parseAndValidateCsv,
} from '../utils/csvImportExport';
import {
  BackupHistoryEntry,
  CsvImportReport,
  executeSafeCleanupSupabase,
  exportFullBackupPayloadSupabase,
  fetchBackupHistorySupabase,
  fetchStorageMetricsSupabase,
  gatherLegacyMigrationSource,
  importCsvEntitiesSupabase,
  importLegacyBatchSupabase,
  LegacyMigrationReport,
  LegacyMigrationSourceData,
  previewSafeCleanupSupabase,
  recordBackupExportMetadataSupabase,
  restoreBackupPayloadSupabase,
  RestoreValidationReport,
  SafeCleanupPreview,
  SafeCleanupResult,
  StorageAndDbMetrics,
  updateFinancialSettingsSupabase,
} from '../services/supabasePhase3';
import { formatPhase2Error } from '../services/supabasePhase2';

interface AdminBackupRestoreViewProps {
  language: Language;
  financialSettings: FinancialSettings;
  onDataMutated: () => Promise<void>;
}

type AdminTab = 'backup' | 'restore' | 'cleanup' | 'migration' | 'csv';

function formatMb(bytes: number): string {
  return (Math.max(0, bytes) / (1024 * 1024)).toFixed(2);
}

function triggerTextDownload(filename: string, content: string, mime = 'text/plain;charset=utf-8;') {
  const blob = new Blob([content], { type: mime });
  const url = URL.createObjectURL(blob);
  const link = document.createElement('a');
  link.href = url;
  link.setAttribute('download', filename);
  document.body.appendChild(link);
  link.click();
  document.body.removeChild(link);
  URL.revokeObjectURL(url);
}

export function AdminBackupRestoreView({
  language,
  financialSettings,
  onDataMutated,
}: AdminBackupRestoreViewProps) {
  const [activeTab, setActiveTab] = useState<AdminTab>('backup');
  const [busy, setBusy] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [noticeMsg, setNoticeMsg] = useState<string | null>(null);

  // Storage & History
  const [metrics, setMetrics] = useState<StorageAndDbMetrics | null>(null);
  const [history, setHistory] = useState<BackupHistoryEntry[]>([]);

  // Backup Keypair (Private key held in RAM only, cleared after download)
  const [publicKeyInput, setPublicKeyInput] = useState(
    financialSettings.backupPublicKeyPem ?? '',
  );
  const [oneTimePrivateKeyPem, setOneTimePrivateKeyPem] = useState<string | null>(null);

  // Restore State (Private key held strictly in RAM)
  const [restoreEnvelope, setRestoreEnvelope] = useState<EncryptedBackupEnvelope | null>(null);
  const [restoreFilename, setRestoreFilename] = useState('');
  const [restorePrivateKeyPem, setRestorePrivateKeyPem] = useState('');
  const [restoreReport, setRestoreReport] = useState<RestoreValidationReport | null>(null);
  const [restoreShaVerified, setRestoreShaVerified] = useState<boolean | null>(null);
  const [restoreConfirmOverwrite, setRestoreConfirmOverwrite] = useState(false);

  // Safe Cleanup State
  const [cleanupPreview, setCleanupPreview] = useState<SafeCleanupPreview | null>(null);
  const [cleanupResult, setCleanupResult] = useState<SafeCleanupResult | null>(null);

  // Legacy Migration State
  const [migrationSourceType, setMigrationSourceType] = useState<
    'local_indexeddb' | 'firebase_firestore'
  >('local_indexeddb');
  const [migrationSourceData, setMigrationSourceData] =
    useState<LegacyMigrationSourceData | null>(null);
  const [migrationReport, setMigrationReport] = useState<LegacyMigrationReport | null>(null);

  // CSV Bulk Import State
  const [csvEntityType, setCsvEntityType] = useState<CsvEntityType>('products');
  const [csvParsedRows, setCsvParsedRows] = useState<Array<Record<string, string>>>([]);
  const [csvLocalErrors, setCsvLocalErrors] = useState<CsvValidationIssue[]>([]);
  const [csvServerReport, setCsvServerReport] = useState<CsvImportReport | null>(null);
  const [csvFilename, setCsvFilename] = useState('');

  useEffect(() => {
    setPublicKeyInput(financialSettings.backupPublicKeyPem ?? '');
  }, [financialSettings.backupPublicKeyPem]);

  // Warn if user tries to close tab while an undownloaded private key exists in RAM
  useEffect(() => {
    if (!oneTimePrivateKeyPem) return;
    const onBeforeUnload = (e: BeforeUnloadEvent) => {
      e.preventDefault();
      e.returnValue = '';
    };
    window.addEventListener('beforeunload', onBeforeUnload);
    return () => window.removeEventListener('beforeunload', onBeforeUnload);
  }, [oneTimePrivateKeyPem]);

  // Ensure private keys in memory are cleared on unmount
  useEffect(() => {
    return () => {
      setOneTimePrivateKeyPem(null);
      setRestorePrivateKeyPem('');
    };
  }, []);

  const refreshMonitorAndCleanup = useCallback(async () => {
    try {
      const [m, hist, prev] = await Promise.all([
        fetchStorageMetricsSupabase(),
        fetchBackupHistorySupabase(),
        previewSafeCleanupSupabase(),
      ]);
      setMetrics(m);
      setHistory(hist);
      setCleanupPreview(prev);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    }
  }, [language]);

  useEffect(() => {
    void refreshMonitorAndCleanup();
  }, [refreshMonitorAndCleanup]);

  const handleGenerateKeypair = async () => {
    setErrorMsg(null);
    setNoticeMsg(null);
    setBusy(true);
    try {
      const pair = await generateRsaBackupKeyPair();
      setPublicKeyInput(pair.publicKeyPem);
      setOneTimePrivateKeyPem(pair.privateKeyPem);
      setNoticeMsg(
        'New RSA keypair staged in RAM. Download and store your Private Key PEM offline in two locations to activate this Public Key on the server.',
      );
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleDownloadAndActivatePrivateKey = async () => {
    if (!oneTimePrivateKeyPem) return;
    setErrorMsg(null);
    setBusy(true);
    try {
      triggerTextDownload('beu-erp-backup-PRIVATE-KEY-OFFLINE.pem', oneTimePrivateKeyPem);
      await updateFinancialSettingsSupabase({
        backupPublicKeyPem: publicKeyInput.trim(),
      });
      await onDataMutated();
      setOneTimePrivateKeyPem(null);
      setNoticeMsg(
        'Private Key PEM downloaded and Public Key saved. Store the private key offline in two separate places and reuse this Public Key for future backups.',
      );
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleSavePublicKey = async () => {
    setErrorMsg(null);
    setNoticeMsg(null);
    setBusy(true);
    try {
      await updateFinancialSettingsSupabase({
        backupPublicKeyPem: publicKeyInput.trim(),
      });
      await onDataMutated();
      setNoticeMsg('Public backup key saved.');
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleExportEncryptedBackup = async () => {
    setErrorMsg(null);
    setNoticeMsg(null);
    const pubKey = publicKeyInput.trim();
    if (!pubKey.includes('BEGIN PUBLIC KEY')) {
      setErrorMsg('Configure or generate a valid RSA PUBLIC KEY PEM before exporting backups.');
      return;
    }

    setBusy(true);
    try {
      const payload = await exportFullBackupPayloadSupabase();
      const filename = buildDatedBackupFilename();
      const envelope = await encryptBackupWithPublicKey({
        payload,
        publicKeyPem: pubKey,
        filename,
        counts: payload.counts,
        totalsEtb: payload.totals_etb,
      });

      await recordBackupExportMetadataSupabase({
        filename,
        payloadSha256: envelope.payloadSha256,
        counts: payload.counts,
        totalsEtb: payload.totals_etb,
      });

      triggerTextDownload(
        filename,
        JSON.stringify(envelope, null, 2),
        'application/json;charset=utf-8;',
      );
      await Promise.all([refreshMonitorAndCleanup(), onDataMutated()]);
      setNoticeMsg(`Encrypted backup exported: ${filename}`);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleSelectRestoreFile = async (file: File | null) => {
    if (!file) return;
    setErrorMsg(null);
    setRestoreReport(null);
    setRestoreShaVerified(null);
    try {
      const raw = await file.text();
      const parsed = JSON.parse(raw) as EncryptedBackupEnvelope;
      if (parsed?.format !== 'BEU_ERP_ENC_BACKUP_V1') {
        throw new Error('Selected file is not a valid BEU ERP encrypted backup (.enc.json).');
      }
      setRestoreEnvelope(parsed);
      setRestoreFilename(file.name);
    } catch (err) {
      setRestoreEnvelope(null);
      setRestoreFilename('');
      setErrorMsg(err instanceof Error ? err.message : String(err));
    }
  };

  const handleRunRestore = async (dryRun: boolean) => {
    if (!restoreEnvelope) {
      setErrorMsg('Please select an encrypted backup (.enc.json) file first.');
      return;
    }
    if (!restorePrivateKeyPem.trim().includes('BEGIN PRIVATE KEY')) {
      setErrorMsg('Please paste or load your offline RSA PRIVATE KEY PEM (held in memory only).');
      return;
    }
    setErrorMsg(null);
    setNoticeMsg(null);
    setBusy(true);
    try {
      const { payload, verifiedSha256 } = await decryptBackupEnvelope<Record<string, unknown>>({
        envelope: restoreEnvelope,
        privateKeyPem: restorePrivateKeyPem,
      });
      setRestoreShaVerified(verifiedSha256);

      const report = await restoreBackupPayloadSupabase(
        payload,
        dryRun,
        dryRun ? false : restoreConfirmOverwrite,
      );
      setRestoreReport(report);

      if (!dryRun) {
        setRestorePrivateKeyPem('');
        await Promise.all([refreshMonitorAndCleanup(), onDataMutated()]);
        setNoticeMsg('Restore committed and validation report generated.');
      } else {
        setNoticeMsg('Dry-run completed (database rolled back cleanly — zero mutations applied).');
      }
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleExecuteCleanup = async () => {
    setErrorMsg(null);
    setNoticeMsg(null);
    setBusy(true);
    try {
      const res = await executeSafeCleanupSupabase();
      setCleanupResult(res);
      await Promise.all([refreshMonitorAndCleanup(), onDataMutated()]);
      setNoticeMsg(
        `Cleanup complete: ${res.deletedDraftsOrCancelled} stale/test drafts, ${res.deletedLoginAttempts} old login attempts, ${res.deletedRejectedAccessRequests} rejected requests, ${res.deletedTempFiles} temp files removed.`,
      );
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleScanLegacySource = async () => {
    setErrorMsg(null);
    setNoticeMsg(null);
    setMigrationReport(null);
    setBusy(true);
    try {
      const source = await gatherLegacyMigrationSource(migrationSourceType);
      setMigrationSourceData(source);
      setNoticeMsg(
        `Scanned ${source.products.length} products, ${source.suppliers.length} suppliers, ${source.customers.length} customers, ${source.sales.length} sales.`,
      );
    } catch (err) {
      setErrorMsg(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  };

  const handleRunMigration = async (dryRun: boolean) => {
    if (!migrationSourceData) {
      setErrorMsg('Scan a source workspace first.');
      return;
    }
    setErrorMsg(null);
    setNoticeMsg(null);
    setBusy(true);
    try {
      const report = await importLegacyBatchSupabase(migrationSourceData, dryRun);
      setMigrationReport(report);
      if (!dryRun) {
        await Promise.all([refreshMonitorAndCleanup(), onDataMutated()]);
        setNoticeMsg('Idempotent legacy migration completed.');
      } else {
        setNoticeMsg('Migration dry-run validated (changes rolled back).');
      }
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleCsvFileSelected = async (file: File | null) => {
    if (!file) return;
    setErrorMsg(null);
    setCsvServerReport(null);
    try {
      const text = await file.text();
      const parsed = parseAndValidateCsv(csvEntityType, text);
      setCsvParsedRows(parsed.rows);
      setCsvLocalErrors(parsed.errors);
      setCsvFilename(file.name);
    } catch (err) {
      setErrorMsg(err instanceof Error ? err.message : String(err));
    }
  };

  const handleRunCsvImport = async (dryRun: boolean) => {
    if (csvParsedRows.length === 0) {
      setErrorMsg('Upload a CSV file with valid rows first.');
      return;
    }
    setErrorMsg(null);
    setNoticeMsg(null);
    setBusy(true);
    try {
      const report = await importCsvEntitiesSupabase({
        entityType: csvEntityType,
        rows: csvParsedRows,
        dryRun,
      });
      setCsvServerReport(report);
      if (!dryRun) {
        await Promise.all([refreshMonitorAndCleanup(), onDataMutated()]);
        setNoticeMsg(
          `CSV import complete: ${report.inserted} inserted, ${report.skipped} skipped.`,
        );
      } else {
        setNoticeMsg('CSV dry-run completed (rolled back — review counts and errors below).');
      }
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const dbPct = metrics
    ? Math.min(100, Math.round((metrics.dbSizeBytes / metrics.dbLimitBytes) * 100))
    : 0;
  const storagePct = metrics
    ? Math.min(100, Math.round((metrics.storageSizeBytes / metrics.storageLimitBytes) * 100))
    : 0;

  return (
    <div className="space-y-6">
      {/* Header */}
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4">
        <div>
          <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
            {t(language, 'adminBackupTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'adminBackupSubtitle')}</p>
        </div>
        <button
          type="button"
          onClick={() => void refreshMonitorAndCleanup()}
          disabled={busy}
          className="inline-flex items-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer shrink-0"
        >
          <RefreshCw className={`w-3.5 h-3.5 ${busy ? 'animate-spin' : ''}`} />
          <span>{t(language, 'syncNowButton')}</span>
        </button>
      </div>

      {/* Sub-navigation Tabs */}
      <div className="flex flex-wrap gap-2 border-b border-neutral-200 pb-3">
        {(
          [
            { id: 'backup', label: t(language, 'tabBackupStorage'), icon: Archive },
            { id: 'restore', label: t(language, 'tabRestoreBackup'), icon: RotateCcw },
            { id: 'cleanup', label: t(language, 'tabSafeCleanup'), icon: Trash2 },
            { id: 'migration', label: t(language, 'tabLegacyMigration'), icon: Database },
            { id: 'csv', label: t(language, 'tabCsvImport'), icon: FileSpreadsheet },
          ] as const
        ).map((tab) => {
          const Icon = tab.icon;
          const active = activeTab === tab.id;
          return (
            <button
              key={tab.id}
              type="button"
              onClick={() => {
                setActiveTab(tab.id);
                setErrorMsg(null);
                setNoticeMsg(null);
              }}
              className={`inline-flex items-center gap-2 px-3.5 py-2 rounded-lg text-xs font-bold transition-colors cursor-pointer ${
                active
                  ? 'bg-[#0B0C0E] text-[#FACC15]'
                  : 'bg-white border border-neutral-200 text-neutral-700 hover:bg-neutral-50'
              }`}
            >
              <Icon className="w-3.5 h-3.5" />
              <span>{tab.label}</span>
            </button>
          );
        })}
      </div>

      {errorMsg && (
        <div className="p-3.5 rounded-xl bg-red-50 border border-red-200 text-xs text-red-800 font-medium flex items-start gap-2.5">
          <AlertTriangle className="w-4 h-4 shrink-0 mt-0.5 text-red-600" />
          <span>{errorMsg}</span>
        </div>
      )}

      {noticeMsg && (
        <div className="p-3.5 rounded-xl bg-emerald-50 border border-emerald-200 text-xs text-emerald-800 font-medium flex items-start gap-2.5">
          <CheckCircle2 className="w-4 h-4 shrink-0 mt-0.5 text-emerald-600" />
          <span>{noticeMsg}</span>
        </div>
      )}

      {/* TAB 1: BACKUP & STORAGE MONITOR */}
      {activeTab === 'backup' && (
        <div className="grid grid-cols-1 lg:grid-cols-12 gap-6">
          {/* Left: Public-key encryption + One-click backup */}
          <div className="lg:col-span-7 space-y-5">
            <div className="bg-white border border-neutral-200 rounded-xl p-6 space-y-4">
              <div className="flex items-start justify-between gap-3">
                <div>
                  <h2 className="font-display text-base font-bold text-[#0B0C0E] flex items-center gap-2">
                    <KeyRound className="w-4 h-4 text-[#CA8A04]" />
                    <span>{t(language, 'backupPublicKeyTitle')}</span>
                  </h2>
                  <p className="text-xs text-neutral-600 mt-1">
                    {t(language, 'backupPublicKeyDesc')}
                  </p>
                </div>
              </div>

              {oneTimePrivateKeyPem && (
                <div className="p-4 rounded-xl bg-amber-50 border border-amber-300 space-y-2.5">
                  <p className="text-xs font-bold text-amber-900">
                    {t(language, 'privateKeyOnceWarning')}
                  </p>
                  <div className="flex flex-wrap gap-2">
                    <button
                      type="button"
                      disabled={busy}
                      onClick={handleDownloadAndActivatePrivateKey}
                      className="inline-flex items-center gap-2 px-3 py-1.5 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold cursor-pointer disabled:opacity-50"
                    >
                      <Download className="w-3.5 h-3.5" />
                      <span>{t(language, 'downloadPrivateKeyBtn')}</span>
                    </button>
                  </div>
                </div>
              )}

              <div>
                <textarea
                  rows={5}
                  value={publicKeyInput}
                  onChange={(e) => setPublicKeyInput(e.target.value)}
                  placeholder="-----BEGIN PUBLIC KEY-----&#10;...&#10;-----END PUBLIC KEY-----"
                  className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg bg-[#F9FAFB]"
                />
              </div>

              <div className="flex flex-wrap items-center gap-2.5">
                <button
                  type="button"
                  onClick={handleGenerateKeypair}
                  disabled={busy}
                  className="inline-flex items-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
                >
                  <KeyRound className="w-3.5 h-3.5" />
                  <span>{t(language, 'generateKeyPairBtn')}</span>
                </button>
                <button
                  type="button"
                  onClick={handleSavePublicKey}
                  disabled={busy || !publicKeyInput.trim() || Boolean(oneTimePrivateKeyPem)}
                  className="inline-flex items-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 disabled:opacity-50 cursor-pointer"
                >
                  <span>{t(language, 'savePublicKeyBtn')}</span>
                </button>
                <button
                  type="button"
                  onClick={handleExportEncryptedBackup}
                  disabled={busy || Boolean(oneTimePrivateKeyPem) || !publicKeyInput.includes('BEGIN PUBLIC KEY')}
                  className="inline-flex items-center gap-2 px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 cursor-pointer ml-auto"
                >
                  <Download className="w-4 h-4" />
                  <span>
                    {busy
                      ? t(language, 'exportingBackup')
                      : t(language, 'exportEncryptedBackupBtn')}
                  </span>
                </button>
              </div>
            </div>

            {/* Backup History */}
            <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
              <div className="px-5 py-3.5 border-b border-neutral-200">
                <h3 className="font-display text-sm font-bold text-[#0B0C0E]">
                  {t(language, 'backupHistoryTitle')}
                </h3>
              </div>
              {history.length === 0 ? (
                <div className="p-6 text-xs text-neutral-500 text-center">
                  {t(language, 'dashboardBackupNever')}
                </div>
              ) : (
                <div className="divide-y divide-neutral-100">
                  {history.map((item) => (
                    <div
                      key={item.id}
                      className="px-5 py-3 flex items-center justify-between gap-4 text-xs"
                    >
                      <div className="min-w-0">
                        <div className="font-mono font-semibold text-[#0B0C0E] truncate">
                          {item.filename}
                        </div>
                        <div className="text-neutral-500">
                          {item.backupType} · {formatMb(item.dbSizeBytes)} MB DB
                        </div>
                      </div>
                      <span className="font-mono text-neutral-500 shrink-0 tabular-nums">
                        {new Date(item.createdAt).toLocaleString()}
                      </span>
                    </div>
                  ))}
                </div>
              )}
            </div>
          </div>

          {/* Right: 500 MB DB & 1 GB Storage Monitor (400 MB alert) */}
          <div className="lg:col-span-5 space-y-5">
            <div className="bg-white border border-neutral-200 rounded-xl p-6 space-y-4">
              <h2 className="font-display text-base font-bold text-[#0B0C0E] flex items-center gap-2">
                <HardDrive className="w-4 h-4 text-[#CA8A04]" />
                <span>{t(language, 'storageMonitorTitle')}</span>
              </h2>

              {metrics?.isDbWarning && (
                <div className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-semibold flex items-start gap-2">
                  <AlertTriangle className="w-4 h-4 text-red-600 shrink-0 mt-0.5" />
                  <span>{t(language, 'storageAlert400Mb')}</span>
                </div>
              )}

              <div>
                <div className="flex justify-between text-xs mb-1">
                  <span className="font-semibold text-neutral-700">
                    {t(language, 'dbSizeLabel')}
                  </span>
                  <span
                    className={`font-mono font-bold tabular-nums ${
                      metrics?.isDbWarning ? 'text-red-600' : 'text-[#0B0C0E]'
                    }`}
                  >
                    {metrics ? `${formatMb(metrics.dbSizeBytes)} MB / 500 MB` : '...'}
                  </span>
                </div>
                <div className="h-2.5 bg-neutral-100 rounded-full overflow-hidden">
                  <div
                    className={`h-full rounded-full ${
                      metrics?.isDbWarning ? 'bg-red-600' : 'bg-[#0B0C0E]'
                    }`}
                    style={{ width: `${dbPct}%` }}
                  />
                </div>
              </div>

              <div>
                <div className="flex justify-between text-xs mb-1">
                  <span className="font-semibold text-neutral-700">
                    {t(language, 'fileStorageLabel')}
                  </span>
                  <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                    {metrics ? `${formatMb(metrics.storageSizeBytes)} MB / 1024 MB` : '...'}
                  </span>
                </div>
                <div className="h-2.5 bg-neutral-100 rounded-full overflow-hidden">
                  <div
                    className="h-full bg-[#FACC15] rounded-full"
                    style={{ width: `${storagePct}%` }}
                  />
                </div>
              </div>

              {metrics && metrics.tableSizes.length > 0 && (
                <div className="pt-2 border-t border-neutral-100">
                  <div className="text-[11px] font-semibold text-neutral-500 mb-2">
                    Top Tables by Footprint
                  </div>
                  <div className="space-y-1.5 max-h-60 overflow-y-auto pr-1">
                    {metrics.tableSizes.map((tbl) => (
                      <div
                        key={tbl.table}
                        className="flex items-center justify-between text-xs py-1 border-b border-neutral-50"
                      >
                        <span className="font-mono text-neutral-700">{tbl.table}</span>
                        <span className="font-mono text-neutral-600 tabular-nums">
                          {formatMb(tbl.bytes)} MB · {formatInteger(tbl.approxRows)} rows
                        </span>
                      </div>
                    ))}
                  </div>
                </div>
              )}
            </div>
          </div>
        </div>
      )}

      {/* TAB 2: RESTORE INTO CLEAN / TEST PROJECT */}
      {activeTab === 'restore' && (
        <div className="bg-white border border-neutral-200 rounded-xl p-6 space-y-5">
          <div className="grid grid-cols-1 lg:grid-cols-2 gap-5">
            <div className="space-y-3">
              <label className="block text-xs font-bold text-[#0B0C0E]">
                {t(language, 'restoreUploadLabel')}
              </label>
              <label className="flex items-center justify-center gap-2 px-4 py-6 border-2 border-dashed border-neutral-300 rounded-xl bg-[#F9FAFB] hover:border-[#0B0C0E] cursor-pointer text-xs font-semibold text-neutral-700">
                <Upload className="w-4 h-4" />
                <span>{restoreFilename || 'Choose .enc.json backup file'}</span>
                <input
                  type="file"
                  accept=".json,.enc.json,application/json"
                  className="hidden"
                  onChange={(e) => void handleSelectRestoreFile(e.target.files?.[0] ?? null)}
                />
              </label>
              {restoreEnvelope && (
                <div className="p-3 rounded-lg bg-neutral-50 border border-neutral-200 text-xs space-y-1">
                  <div className="font-mono text-[#0B0C0E] font-semibold">
                    SHA-256: {restoreEnvelope.payloadSha256.slice(0, 24)}...
                  </div>
                  <div className="text-neutral-600">
                    Created: {new Date(restoreEnvelope.createdAt).toLocaleString()}
                  </div>
                </div>
              )}
            </div>

            <div className="space-y-3">
              <label className="block text-xs font-bold text-[#0B0C0E]">
                {t(language, 'restorePrivateKeyLabel')}
              </label>
              <textarea
                rows={5}
                value={restorePrivateKeyPem}
                onChange={(e) => setRestorePrivateKeyPem(e.target.value)}
                placeholder="-----BEGIN PRIVATE KEY-----&#10;...&#10;-----END PRIVATE KEY-----"
                className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg bg-[#F9FAFB]"
              />
            </div>
          </div>

          <div className="flex flex-wrap items-center gap-3 pt-2 border-t border-neutral-100">
            <button
              type="button"
              disabled={busy || !restoreEnvelope || !restorePrivateKeyPem.trim()}
              onClick={() => void handleRunRestore(true)}
              className="inline-flex items-center gap-2 px-4 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-bold text-[#0B0C0E] hover:bg-neutral-50 disabled:opacity-50 cursor-pointer"
            >
              <span>{t(language, 'runDryRunRestoreBtn')}</span>
            </button>
            <label className="inline-flex items-center gap-2 text-xs text-neutral-700 cursor-pointer select-none">
              <input
                type="checkbox"
                checked={restoreConfirmOverwrite}
                onChange={(e) => setRestoreConfirmOverwrite(e.target.checked)}
                className="rounded border-neutral-300"
              />
              <span>Confirm restore into non-empty workspace (if target already has data)</span>
            </label>
            <button
              type="button"
              disabled={busy || !restoreReport || !restoreReport.dryRun}
              onClick={() => void handleRunRestore(false)}
              className="inline-flex items-center gap-2 px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 cursor-pointer"
            >
              <span>{t(language, 'commitRestoreBtn')}</span>
            </button>
          </div>

          {restoreReport && (
            <div className="p-4 rounded-xl bg-[#F9FAFB] border border-neutral-200 space-y-4">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <h3 className="font-display text-sm font-bold text-[#0B0C0E]">
                  {t(language, 'validationReportTitle')} (
                  {restoreReport.dryRun ? 'DRY-RUN' : 'COMMITTED'})
                </h3>
                <div className="text-xs font-semibold text-emerald-700">
                  {t(language, 'restorePiiCheckLabel')}: {restoreReport.piiRecordsDecryptable} ·{' '}
                  {restoreShaVerified ? 'SHA-256 Verified' : 'Checksum Mismatch'}
                </div>
              </div>
              <div className="overflow-x-auto">
                <table className="w-full text-left text-xs border-collapse bg-white rounded-lg overflow-hidden border border-neutral-200">
                  <thead>
                    <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-600">
                      <th className="py-2 px-3">Metric</th>
                      <th className="py-2 px-3 text-right">{t(language, 'beforeLabel')}</th>
                      <th className="py-2 px-3 text-right">{t(language, 'afterLabel')}</th>
                      <th className="py-2 px-3 text-right">{t(language, 'expectedBackupLabel')}</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-neutral-100 font-mono tabular-nums">
                    {Object.keys(restoreReport.countsAfter).map((k) => (
                      <tr key={k}>
                        <td className="py-1.5 px-3 font-sans font-medium text-[#0B0C0E]">{k}</td>
                        <td className="py-1.5 px-3 text-right">
                          {formatInteger(restoreReport.countsBefore[k] ?? 0)}
                        </td>
                        <td className="py-1.5 px-3 text-right font-bold">
                          {formatInteger(restoreReport.countsAfter[k] ?? 0)}
                        </td>
                        <td className="py-1.5 px-3 text-right text-neutral-500">
                          {formatInteger(restoreReport.expectedFromBackup.counts[k] ?? 0)}
                        </td>
                      </tr>
                    ))}
                    {Object.keys(restoreReport.totalsAfter).map((k) => (
                      <tr key={k} className="bg-amber-50/40">
                        <td className="py-1.5 px-3 font-sans font-semibold text-[#0B0C0E]">{k}</td>
                        <td className="py-1.5 px-3 text-right">
                          {formatEtb(restoreReport.totalsBefore[k] ?? 0)}
                        </td>
                        <td className="py-1.5 px-3 text-right font-bold">
                          {formatEtb(restoreReport.totalsAfter[k] ?? 0)}
                        </td>
                        <td className="py-1.5 px-3 text-right text-neutral-500">
                          {formatEtb(restoreReport.expectedFromBackup.totalsEtb[k] ?? 0)}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </div>
          )}
        </div>
      )}

      {/* TAB 3: SAFE CLEANUP */}
      {activeTab === 'cleanup' && cleanupPreview && (
        <div className="grid grid-cols-1 lg:grid-cols-12 gap-6">
          <div className="lg:col-span-7 bg-white border border-neutral-200 rounded-xl p-6 space-y-4">
            <div
              className={`p-3.5 rounded-lg border text-xs font-semibold flex items-center gap-2.5 ${
                cleanupPreview.hasFreshBackup
                  ? 'bg-emerald-50 border-emerald-200 text-emerald-800'
                  : 'bg-red-50 border-red-200 text-red-800'
              }`}
            >
              <ShieldCheck className="w-4 h-4 shrink-0" />
              <span>
                {cleanupPreview.hasFreshBackup
                  ? t(language, 'cleanupFreshGuardOk')
                  : t(language, 'cleanupFreshGuardBlocked')}
              </span>
            </div>

            <div className="divide-y divide-neutral-100 text-xs">
              <div className="py-2.5 flex justify-between">
                <span>Stale Unnumbered Drafts (&gt; 30 days)</span>
                <span className="font-mono font-bold">
                  {formatInteger(cleanupPreview.staleUnnumberedDrafts)}
                </span>
              </div>
              <div className="py-2.5 flex justify-between">
                <span>Cancelled Unnumbered Quotes</span>
                <span className="font-mono font-bold">
                  {formatInteger(cleanupPreview.cancelledUnnumberedQuotes)}
                </span>
              </div>
              <div className="py-2.5 flex justify-between">
                <span>Test Data Drafts (is_test_data = true)</span>
                <span className="font-mono font-bold">
                  {formatInteger(cleanupPreview.testDrafts)}
                </span>
              </div>
              <div className="py-2.5 flex justify-between">
                <span>Expired Auth Login Attempts (&gt; 7 days)</span>
                <span className="font-mono font-bold">
                  {formatInteger(cleanupPreview.oldLoginAttempts)}
                </span>
              </div>
              <div className="py-2.5 flex justify-between">
                <span>Temporary Storage Files (temp/ &gt; 7 days)</span>
                <span className="font-mono font-bold">
                  {formatInteger(cleanupPreview.tempStorageFiles)}
                </span>
              </div>
              <div className="py-2.5 flex justify-between">
                <span>{t(language, 'cleanupRejectedRequestsLabel')}</span>
                <span className="font-mono font-bold">
                  {formatInteger(cleanupPreview.expiredRejectedAccessRequests)}
                </span>
              </div>
            </div>

            <div className="flex flex-wrap items-center gap-3 pt-2">
              <button
                type="button"
                onClick={() => void refreshMonitorAndCleanup()}
                disabled={busy}
                className="px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold cursor-pointer"
              >
                {t(language, 'runCleanupPreviewBtn')}
              </button>
              <button
                type="button"
                disabled={busy || !cleanupPreview.hasFreshBackup}
                onClick={() => void handleExecuteCleanup()}
                className="px-4 py-2 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold disabled:opacity-50 cursor-pointer"
              >
                {t(language, 'executeSafeCleanupBtn')}
              </button>
            </div>

            {cleanupResult && (
              <div className="p-3 rounded-lg bg-neutral-50 border border-neutral-200 text-xs font-mono">
                Deleted: {cleanupResult.deletedDraftsOrCancelled} drafts ·{' '}
                {cleanupResult.deletedLoginAttempts} login attempts ·{' '}
                {cleanupResult.deletedRejectedAccessRequests} rejected requests ·{' '}
                {cleanupResult.deletedTempFiles} temp files
              </div>
            )}
          </div>

          <div className="lg:col-span-5 bg-white border border-neutral-200 rounded-xl p-6 space-y-3">
            <h3 className="font-display text-sm font-bold text-[#0B0C0E]">
              {t(language, 'protectedTablesTitle')}
            </h3>
            <ul className="space-y-2 text-xs text-neutral-700">
              {cleanupPreview.protectedTables.map((tbl) => (
                <li key={tbl} className="flex items-center gap-2 font-mono">
                  <ShieldCheck className="w-3.5 h-3.5 text-emerald-600 shrink-0" />
                  <span>{tbl}</span>
                </li>
              ))}
            </ul>
          </div>
        </div>
      )}

      {/* TAB 4: LOCAL / FIREBASE LEGACY MIGRATION */}
      {activeTab === 'migration' && (
        <div className="bg-white border border-neutral-200 rounded-xl p-6 space-y-5">
          {cleanupPreview && !cleanupPreview.hasFreshBackup && (
            <div className="p-3.5 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-semibold">
              {t(language, 'cleanupFreshGuardBlocked')}
            </div>
          )}

          <div className="flex flex-wrap items-center gap-3">
            <select
              value={migrationSourceType}
              onChange={(e) => {
                setMigrationSourceType(e.target.value as 'local_indexeddb' | 'firebase_firestore');
                setMigrationSourceData(null);
                setMigrationReport(null);
              }}
              className="px-3 py-2 text-xs font-semibold border border-neutral-300 rounded-lg bg-white"
            >
              <option value="local_indexeddb">{t(language, 'migrationSourceLocal')}</option>
              <option value="firebase_firestore">{t(language, 'migrationSourceFirebase')}</option>
            </select>
            <button
              type="button"
              disabled={busy}
              onClick={() => void handleScanLegacySource()}
              className="px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold cursor-pointer"
            >
              {t(language, 'scanLegacySourceBtn')}
            </button>
            <button
              type="button"
              disabled={busy || !migrationSourceData || !cleanupPreview?.hasFreshBackup}
              onClick={() => void handleRunMigration(true)}
              className="px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-bold disabled:opacity-50 cursor-pointer"
            >
              {t(language, 'runMigrationDryRunBtn')}
            </button>
            <button
              type="button"
              disabled={busy || !migrationReport || !cleanupPreview?.hasFreshBackup}
              onClick={() => void handleRunMigration(false)}
              className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold disabled:opacity-50 cursor-pointer"
            >
              {t(language, 'commitMigrationBtn')}
            </button>
          </div>

          {migrationReport && (
            <div className="space-y-4">
              <div className="flex items-center justify-between">
                <h3 className="font-display text-sm font-bold text-[#0B0C0E]">
                  {t(language, 'validationReportTitle')} (
                  {migrationReport.dryRun ? 'DRY-RUN' : 'COMMITTED'})
                </h3>
                {migrationReport.errors.length > 0 && (
                  <button
                    type="button"
                    onClick={() =>
                      triggerTextDownload(
                        'legacy-migration-errors.csv',
                        exportValidationErrorsCsv(migrationReport.errors),
                        'text/csv;charset=utf-8;',
                      )
                    }
                    className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg border border-red-300 bg-red-50 text-red-700 text-xs font-bold cursor-pointer"
                  >
                    <Download className="w-3.5 h-3.5" />
                    <span>
                      {t(language, 'exportErrorsCsvBtn')} ({migrationReport.errors.length})
                    </span>
                  </button>
                )}
              </div>

              <div className="overflow-x-auto">
                <table className="w-full text-left text-xs border-collapse border border-neutral-200">
                  <thead>
                    <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-600">
                      <th className="py-2 px-3">Entity</th>
                      <th className="py-2 px-3 text-right">{t(language, 'beforeLabel')}</th>
                      <th className="py-2 px-3 text-right">{t(language, 'afterLabel')}</th>
                      <th className="py-2 px-3 text-right">Imported</th>
                      <th className="py-2 px-3 text-right">Skipped (legacy_id)</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-neutral-100 font-mono tabular-nums">
                    {Object.keys(migrationReport.importedCounts).map((k) => (
                      <tr key={k}>
                        <td className="py-1.5 px-3 font-sans font-medium text-[#0B0C0E]">{k}</td>
                        <td className="py-1.5 px-3 text-right">
                          {formatInteger(migrationReport.countsBefore[k] ?? 0)}
                        </td>
                        <td className="py-1.5 px-3 text-right font-bold">
                          {formatInteger(migrationReport.countsAfter[k] ?? 0)}
                        </td>
                        <td className="py-1.5 px-3 text-right text-emerald-700 font-bold">
                          +{formatInteger(migrationReport.importedCounts[k] ?? 0)}
                        </td>
                        <td className="py-1.5 px-3 text-right text-neutral-500">
                          {formatInteger(migrationReport.skippedCounts[k] ?? 0)}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </div>
          )}
        </div>
      )}

      {/* TAB 5: CSV / EXCEL IMPORT */}
      {activeTab === 'csv' && (
        <div className="bg-white border border-neutral-200 rounded-xl p-6 space-y-5">
          <div className="flex flex-wrap items-center gap-3">
            <select
              value={csvEntityType}
              onChange={(e) => {
                setCsvEntityType(e.target.value as CsvEntityType);
                setCsvParsedRows([]);
                setCsvLocalErrors([]);
                setCsvServerReport(null);
                setCsvFilename('');
              }}
              className="px-3 py-2 text-xs font-semibold border border-neutral-300 rounded-lg bg-white"
            >
              <option value="products">Products Catalog</option>
              <option value="suppliers">Suppliers</option>
              <option value="customers">Customers</option>
              <option value="serial_numbers">Serial Numbers (Opening Units)</option>
            </select>
            <button
              type="button"
              onClick={() =>
                triggerTextDownload(
                  CSV_TEMPLATES[csvEntityType].filename,
                  buildCsvTemplateContent(csvEntityType),
                  'text/csv;charset=utf-8;',
                )
              }
              className="inline-flex items-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold cursor-pointer"
            >
              <Download className="w-3.5 h-3.5" />
              <span>{t(language, 'downloadTemplateBtn')}</span>
            </button>
          </div>

          <label className="flex items-center justify-center gap-2 px-4 py-6 border-2 border-dashed border-neutral-300 rounded-xl bg-[#F9FAFB] hover:border-[#0B0C0E] cursor-pointer text-xs font-semibold text-neutral-700">
            <Upload className="w-4 h-4" />
            <span>
              {csvFilename
                ? `${csvFilename} (${csvParsedRows.length} valid rows, ${csvLocalErrors.length} errors)`
                : 'Select Excel-compatible .csv file'}
            </span>
            <input
              type="file"
              accept=".csv,text/csv"
              className="hidden"
              onChange={(e) => void handleCsvFileSelected(e.target.files?.[0] ?? null)}
            />
          </label>

          <div className="flex flex-wrap items-center gap-3">
            <button
              type="button"
              disabled={busy || csvParsedRows.length === 0}
              onClick={() => void handleRunCsvImport(true)}
              className="px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-bold disabled:opacity-50 cursor-pointer"
            >
              {t(language, 'csvDryRunBtn')}
            </button>
            <button
              type="button"
              disabled={busy || !csvServerReport || !csvServerReport.dryRun}
              onClick={() => void handleRunCsvImport(false)}
              className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold disabled:opacity-50 cursor-pointer"
            >
              {t(language, 'csvCommitBtn')}
            </button>
            {(csvLocalErrors.length > 0 || (csvServerReport?.errors.length ?? 0) > 0) && (
              <button
                type="button"
                onClick={() =>
                  triggerTextDownload(
                    'csv-import-errors.csv',
                    exportValidationErrorsCsv([
                      ...csvLocalErrors,
                      ...(csvServerReport?.errors ?? []),
                    ]),
                    'text/csv;charset=utf-8;',
                  )
                }
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg border border-red-300 bg-red-50 text-red-700 text-xs font-bold cursor-pointer"
              >
                <Download className="w-3.5 h-3.5" />
                <span>{t(language, 'exportErrorsCsvBtn')}</span>
              </button>
            )}
          </div>

          {csvServerReport && (
            <div className="p-4 rounded-xl bg-[#F9FAFB] border border-neutral-200 text-xs space-y-1 font-mono">
              <div>
                Mode: {csvServerReport.dryRun ? 'DRY-RUN' : 'COMMITTED'} · Entity:{' '}
                {csvServerReport.entityType}
              </div>
              <div>
                Inserted: {csvServerReport.inserted} · Skipped: {csvServerReport.skipped} · Errors:{' '}
                {csvServerReport.errors.length}
              </div>
            </div>
          )}
        </div>
      )}
    </div>
  );
}
