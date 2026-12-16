import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {
  buildDatedBackupFilename,
  decryptBackupEnvelope,
  encryptBackupWithPublicKey,
  generateRsaBackupKeyPair,
} from './backupCrypto';
import {
  buildCsvTemplateContent,
  CSV_TEMPLATES,
  CsvEntityType,
  exportValidationErrorsCsv,
  neutralizeCsvFormula,
  parseAndValidateCsv,
} from './csvImportExport';
import { computeFinancialSummary } from './phase234Logic';
import { TRANSLATIONS } from '../i18n/translations';
import { SaleRecord, UserRole } from '../types/erp';

function loadAllMigrations(): Array<{ file: string; sql: string }> {
  const migDir = path.resolve(process.cwd(), 'supabase/migrations');
  return fs
    .readdirSync(migDir)
    .filter((f) => f.endsWith('.sql'))
    .sort()
    .map((file) => ({
      file,
      sql: fs.readFileSync(path.join(migDir, file), 'utf8'),
    }));
}

test('hybrid RSA-OAEP + AES-256-GCM backup encryption hides plaintext and decrypts only with matching private key', async () => {
  const pairA = await generateRsaBackupKeyPair();
  const pairB = await generateRsaBackupKeyPair();

  const sensitivePayload = {
    format: 'BEU_ERP_BACKUP_V1',
    counts: { customers: 1, sales: 1 },
    totals_etb: { invoiced_total_etb: 345000 },
    tables: {
      customers: [{ id: 'c1', name: 'Addis Generator PLC', tin_last4: '7766' }],
    },
  };

  const filename = buildDatedBackupFilename(new Date('2026-12-16T05:30:00.000Z'));
  assert.match(filename, /^beu-erp-backup-2026-12-16T05-30-00Z\.enc\.json$/);

  const envelope = await encryptBackupWithPublicKey({
    payload: sensitivePayload,
    publicKeyPem: pairA.publicKeyPem,
    filename,
    counts: sensitivePayload.counts,
    totalsEtb: sensitivePayload.totals_etb,
  });

  assert.equal(envelope.format, 'BEU_ERP_ENC_BACKUP_V1');
  assert.equal(envelope.algorithm, 'RSA-OAEP-SHA256+AES-256-GCM');
  assert.equal(envelope.ciphertextB64.includes('Addis Generator PLC'), false);

  const decrypted = await decryptBackupEnvelope<typeof sensitivePayload>({
    envelope,
    privateKeyPem: pairA.privateKeyPem,
  });
  assert.equal(decrypted.verifiedSha256, true);
  assert.deepEqual(decrypted.payload, sensitivePayload);

  await assert.rejects(() =>
    decryptBackupEnvelope({
      envelope,
      privateKeyPem: pairB.privateKeyPem,
    }),
  );
});

test('restored encrypted backup preserves PII ciphertext decryptable only with matching ERP_FIELD_ENCRYPTION_KEY', async () => {
  const backupKeys = await generateRsaBackupKeyPair();
  const fieldKey = 'offline-escrowed-field-key-64chars-00112233445566778899aabbcc';
  const wrongKey = 'wrong-key-cannot-decrypt';

  const encryptPii = (plain: string, secret: string): Buffer => {
    const k = crypto.createHash('sha256').update(secret).digest();
    const iv = crypto.randomBytes(12);
    const cipher = crypto.createCipheriv('aes-256-gcm', k, iv);
    const enc = Buffer.concat([cipher.update(plain, 'utf8'), cipher.final()]);
    const tag = cipher.getAuthTag();
    return Buffer.concat([iv, tag, enc]);
  };

  const decryptPii = (buf: Buffer, secret: string): string | null => {
    try {
      const k = crypto.createHash('sha256').update(secret).digest();
      const iv = buf.subarray(0, 12);
      const tag = buf.subarray(12, 28);
      const body = buf.subarray(28);
      const decipher = crypto.createDecipheriv('aes-256-gcm', k, iv);
      decipher.setAuthTag(tag);
      return Buffer.concat([decipher.update(body), decipher.final()]).toString('utf8');
    } catch {
      return null;
    }
  };

  const tinEncB64 = encryptPii('0099887766', fieldKey).toString('base64');
  const envelope = await encryptBackupWithPublicKey({
    payload: {
      format: 'BEU_ERP_BACKUP_V1',
      tables: {
        customers: [{ id: 'cust-1', name: 'Habesha Pump PLC', tin_enc_b64: tinEncB64 }],
      },
    },
    publicKeyPem: backupKeys.publicKeyPem,
  });

  const restored = await decryptBackupEnvelope<{
    tables: { customers: Array<{ tin_enc_b64: string }> };
  }>({
    envelope,
    privateKeyPem: backupKeys.privateKeyPem,
  });

  const restoredCipher = Buffer.from(restored.payload.tables.customers[0].tin_enc_b64, 'base64');
  assert.equal(decryptPii(restoredCipher, fieldKey), '0099887766');
  assert.equal(decryptPii(restoredCipher, wrongKey), null);
});

test('CSV templates use UTF-8 BOM, RFC-4180 parser validates rows, and error export neutralizes spreadsheet formulas', () => {
  const entities: CsvEntityType[] = ['products', 'suppliers', 'customers', 'serial_numbers'];
  for (const entity of entities) {
    const csv = buildCsvTemplateContent(entity);
    assert.equal(csv.startsWith('\uFEFF'), true);
    const parsed = parseAndValidateCsv(entity, csv);
    assert.equal(parsed.errors.length, 0);
    assert.equal(parsed.rows.length, CSV_TEMPLATES[entity].sampleRows.length);
  }

  const badCsv =
    'name,model_number,selling_price_etb\n' +
    '"Generator, Silent 50kVA",GEN-50,1500000\n' +
    ',MISSING-NAME,abc\n' +
    'Pump Bad Price,PMP-10,not-a-number\n';

  const parsedBad = parseAndValidateCsv('products', badCsv);
  assert.equal(parsedBad.rows.length, 1);
  assert.equal(parsedBad.rows[0].name, 'Generator, Silent 50kVA');
  assert.equal(parsedBad.errors.length, 2);

  assert.equal(neutralizeCsvFormula('=cmd|"/c calc"!A0'), "'=cmd|\"/c calc\"!A0");
  const exportedErr = exportValidationErrorsCsv([
    { row: 2, entity: 'products', identifier: '=SUM(1,2)', error: '+123 bad row' },
  ]);
  assert.ok(exportedErr.includes("'=SUM(1,2)"));
  assert.ok(exportedErr.includes("'+123 bad row"));
});

test('computeFinancialSummary counts finalized invoices and excludes draft, cancelled, and credited sales', () => {
  const baseSale: Omit<SaleRecord, 'id' | 'status' | 'totalAmountEtb' | 'subtotalEtb' | 'taxAmountEtb'> = {
    documentNumber: 'INV-2026-000001',
    docType: 'Invoice',
    customerId: 'c1',
    customerName: 'Test PLC',
    customerTin: '***1234',
    items: [
      {
        productId: 'p1',
        productName: 'Gen',
        modelNumber: 'G1',
        quantity: 1,
        unitPriceEtb: 100000,
        unitCostEtb: 60000,
        serialNumbers: [],
        lineTotalEtb: 100000,
      },
    ],
    taxRatePercent: 15,
    paidAmountEtb: 0,
    paymentStatus: 'Unpaid',
    paymentAccount: 'Bank',
    soldByUid: 'u1',
    soldByName: 'Seller',
    soldByEmail: 's@beu.et',
    soldByRole: UserRole.SALESPERSON,
    registeredByUid: 'u1',
    registeredByName: 'Seller',
    notes: '',
    createdAt: '2026-12-10T00:00:00Z',
    updatedAt: '2026-12-10T00:00:00Z',
  };

  const summary = computeFinancialSummary({
    sales: [
      { ...baseSale, id: 's1', status: 'finalized', subtotalEtb: 100000, taxAmountEtb: 15000, totalAmountEtb: 115000 },
      { ...baseSale, id: 's2', status: 'draft', subtotalEtb: 200000, taxAmountEtb: 30000, totalAmountEtb: 230000 },
      { ...baseSale, id: 's3', status: 'cancelled', subtotalEtb: 300000, taxAmountEtb: 45000, totalAmountEtb: 345000 },
      { ...baseSale, id: 's4', status: 'credited', subtotalEtb: 400000, taxAmountEtb: 60000, totalAmountEtb: 460000 },
    ],
    importOrders: [],
    expenses: [],
    ledgerEntries: [],
  });

  assert.equal(summary.invoiceCount, 1);
  assert.equal(summary.netSalesRevenueEtb, 100000);
  assert.equal(summary.grossSalesRevenueEtb, 115000);
  assert.equal(summary.cogsEtb, 60000);
  assert.equal(summary.grossProfitEtb, 40000);
});

test('EN and AM translations retain strict 1:1 key parity after Phase 3 additions', () => {
  const enKeys = Object.keys(TRANSLATIONS.en).sort();
  const amKeys = Object.keys(TRANSLATIONS.am).sort();
  assert.deepEqual(enKeys, amKeys);
});

test('Item #9 audit: every active SECURITY DEFINER function sets search_path = "", invoices use locked counter, offline drafts use idempotency keys, and cleanup never touches protected ledgers', () => {
  const migrations = loadAllMigrations();
  const activeSecurityDefiner = new Map<string, { file: string; hasEmptySearchPath: boolean }>();

  for (const { file, sql } of migrations) {
    // Remove dropped function signatures
    const dropRegex = /DROP\s+FUNCTION\s+IF\s+EXISTS\s+(public\.[a-zA-Z0-9_]+)\s*\(([\s\S]*?)\)\s*;/gi;
    let dMatch: RegExpExecArray | null;
    while ((dMatch = dropRegex.exec(sql)) !== null) {
      const normalizedArgs = dMatch[2].replace(/\s+/g, ' ').trim();
      for (const existingKey of Array.from(activeSecurityDefiner.keys())) {
        if (existingKey.startsWith(`${dMatch[1]}(`) && existingKey.length >= normalizedArgs.length) {
          // Track exact drop for 10-arg save_sale_draft
          if (dMatch[1].toLowerCase() === 'public.save_sale_draft' && existingKey.split(',').length === 10) {
            activeSecurityDefiner.delete(existingKey);
          }
        }
      }
    }

    const fnRegex =
      /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(public\.[a-zA-Z0-9_]+)\s*\(([\s\S]*?)\)\s*RETURNS[\s\S]*?AS\s+\$\$/gi;
    let match: RegExpExecArray | null;
    while ((match = fnRegex.exec(sql)) !== null) {
      const fnName = match[1].toLowerCase();
      const args = match[2].replace(/\s+/g, ' ').trim();
      const sig = `${fnName}(${args.split(',').map((a) => a.trim().split(' ')[1] ?? a.trim()).join(',')})`;
      const headerSlice = match[0];
      if (/SECURITY\s+DEFINER/i.test(headerSlice)) {
        const hasEmptySearchPath = /SET\s+search_path\s*=\s*''/i.test(headerSlice);
        activeSecurityDefiner.set(sig, { file, hasEmptySearchPath });
      } else {
        activeSecurityDefiner.delete(sig);
      }
    }
  }

  const missingSearchPath = Array.from(activeSecurityDefiner.entries())
    .filter(([, meta]) => !meta.hasEmptySearchPath)
    .map(([sig, meta]) => `${sig} (${meta.file})`);

  assert.deepEqual(
    missingSearchPath,
    [],
    `SECURITY DEFINER functions missing SET search_path = '': ${missingSearchPath.join(', ')}`,
  );

  const combinedSql = migrations.map((m) => m.sql).join('\n');
  assert.equal(
    /CREATE\s+SEQUENCE[\s\S]*?(invoice|inv|quote|credit|po_)/i.test(combinedSql),
    false,
    'Must NOT use Postgres SEQUENCE for invoice/document numbering',
  );
  assert.match(combinedSql, /INSERT\s+INTO\s+public\.invoice_sequences/i);
  assert.match(combinedSql, /p_idempotency_key\s+text\s+DEFAULT\s+NULL/i);
  assert.match(combinedSql, /client_idempotency_key/i);

  // Safe cleanup must only touch sales (document_number IS NULL), auth_login_attempts, and storage.objects temp/%
  const mig008 = migrations.find((m) => m.file.startsWith('008_'))?.sql ?? '';
  const cleanupMatch = mig008.match(
    /CREATE OR REPLACE FUNCTION public\.execute_safe_cleanup[\s\S]*?\$\$;$/m,
  );
  assert.ok(cleanupMatch, 'execute_safe_cleanup must exist in 008 migration');
  const cleanupBody = cleanupMatch[0];
  assert.match(cleanupBody, /PERFORM\s+public\._assert_fresh_backup\(\)/);
  for (const protectedTable of [
    'stock_movements',
    'payments',
    'credit_notes',
    'journal_entries',
    'journal_lines',
    'serial_numbers',
    'audit_log',
  ]) {
    assert.equal(
      new RegExp(`DELETE\\s+FROM\\s+public\\.${protectedTable}`, 'i').test(cleanupBody),
      false,
      `execute_safe_cleanup must NEVER delete from protected table ${protectedTable}`,
    );
  }
});
