export type CsvEntityType = 'products' | 'suppliers' | 'customers' | 'serial_numbers';

export interface CsvTemplateDefinition {
  entityType: CsvEntityType;
  filename: string;
  headers: string[];
  sampleRows: string[][];
}

export interface CsvValidationIssue {
  row: number;
  entity: string;
  identifier: string;
  error: string;
}

export const CSV_TEMPLATES: Record<CsvEntityType, CsvTemplateDefinition> = {
  products: {
    entityType: 'products',
    filename: 'beu-erp-products-template.csv',
    headers: [
      'equipment_type',
      'name',
      'brand',
      'model_number',
      'category',
      'specifications',
      'power_kva',
      'fuel_type',
      'manufacturer',
      'purchase_cost_etb',
      'selling_price_etb',
      'min_stock_level',
      'is_serialized',
      'warehouse',
    ],
    sampleRows: [
      [
        'Generator',
        'Perkins 150 kVA Silent Diesel',
        'Perkins',
        'PERK-150-SL',
        'Industrial Silent Canopy',
        '3-Phase 400V ATS Included',
        '150',
        'Diesel',
        'Perkins UK',
        '2400000',
        '3150000',
        '1',
        'true',
        'Kaliti Main Hub',
      ],
      [
        'Water Pump',
        'Grundfos Solar Submersible 5.5 kW',
        'Grundfos',
        'GRF-SQF-55',
        'Submersible Solar',
        'High-head agricultural solar pump',
        '5.5',
        'Solar',
        'Grundfos',
        '210000',
        '285000',
        '2',
        'true',
        'Kaliti Main Hub',
      ],
    ],
  },
  suppliers: {
    entityType: 'suppliers',
    filename: 'beu-erp-suppliers-template.csv',
    headers: ['name', 'country', 'contact_person', 'phone', 'email', 'currency', 'payment_terms'],
    sampleRows: [
      [
        'Anatolia Power Systems',
        'Turkey',
        'Kemal Yilmaz',
        '+905551112233',
        'exports@anatoliapower.tr',
        'USD',
        'LC 60 Days',
      ],
    ],
  },
  customers: {
    entityType: 'customers',
    filename: 'beu-erp-customers-template.csv',
    headers: ['name', 'customer_type', 'tin_number', 'phone', 'email', 'address', 'credit_limit_etb'],
    sampleRows: [
      [
        'Abyssinia Construction PLC',
        'Corporate',
        '0044112233',
        '+251911223344',
        'procurement@abyssinia.et',
        'Bole Sub-City, Addis Ababa',
        '5000000',
      ],
    ],
  },
  serial_numbers: {
    entityType: 'serial_numbers',
    filename: 'beu-erp-serials-template.csv',
    headers: ['serial_no', 'model_number', 'warehouse', 'purchase_cost_etb', 'notes'],
    sampleRows: [
      ['SN-PERK-2026-001', 'PERK-150-SL', 'Kaliti Main Hub', '2400000', 'Initial physical count'],
    ],
  },
};

export function neutralizeCsvFormula(raw: string): string {
  const s = String(raw ?? '');
  if (/^[=+\-@\t\r]/.test(s)) {
    return `'${s}`;
  }
  return s;
}

export function escapeCsvValue(value: unknown): string {
  const safe = neutralizeCsvFormula(String(value ?? ''));
  if (/[",\n\r]/.test(safe)) {
    return `"${safe.replace(/"/g, '""')}"`;
  }
  return safe;
}

/**
 * Generates an Excel-compatible UTF-8 BOM CSV file string.
 */
export function buildCsvContent(headers: string[], rows: unknown[][]): string {
  const headerLine = headers.map((h) => escapeCsvValue(h)).join(',');
  const bodyLines = rows.map((row) => row.map((cell) => escapeCsvValue(cell)).join(','));
  return `\uFEFF${[headerLine, ...bodyLines].join('\r\n')}`;
}

export function buildCsvTemplateContent(entityType: CsvEntityType): string {
  const tpl = CSV_TEMPLATES[entityType];
  return buildCsvContent(tpl.headers, tpl.sampleRows);
}

/**
 * Parses RFC-4180 CSV text (including UTF-8 BOM and quoted commas/newlines).
 */
export function parseCsvMatrix(csvText: string): string[][] {
  const clean = csvText.replace(/^\uFEFF/, '');
  const rows: string[][] = [];
  let row: string[] = [];
  let field = '';
  let inQuotes = false;

  for (let i = 0; i < clean.length; i++) {
    const ch = clean[i];
    if (inQuotes) {
      if (ch === '"') {
        if (clean[i + 1] === '"') {
          field += '"';
          i += 1;
        } else {
          inQuotes = false;
        }
      } else {
        field += ch;
      }
    } else if (ch === '"') {
      inQuotes = true;
    } else if (ch === ',') {
      row.push(field.trim());
      field = '';
    } else if (ch === '\r') {
      if (clean[i + 1] === '\n') i += 1;
      row.push(field.trim());
      if (row.some((c) => c !== '')) rows.push(row);
      row = [];
      field = '';
    } else if (ch === '\n') {
      row.push(field.trim());
      if (row.some((c) => c !== '')) rows.push(row);
      row = [];
      field = '';
    } else {
      field += ch;
    }
  }

  row.push(field.trim());
  if (row.some((c) => c !== '')) {
    rows.push(row);
  }
  return rows;
}

export function parseAndValidateCsv(
  entityType: CsvEntityType,
  csvText: string,
): {
  rows: Array<Record<string, string>>;
  errors: CsvValidationIssue[];
} {
  const matrix = parseCsvMatrix(csvText);
  if (matrix.length < 2) {
    return {
      rows: [],
      errors: [
        {
          row: 1,
          entity: entityType,
          identifier: 'header',
          error: 'CSV file must contain a header row and at least one data row.',
        },
      ],
    };
  }

  const headers = matrix[0].map((h) => h.toLowerCase().replace(/\s+/g, '_'));
  const rows: Array<Record<string, string>> = [];
  const errors: CsvValidationIssue[] = [];

  for (let idx = 1; idx < matrix.length; idx++) {
    const cells = matrix[idx];
    const obj: Record<string, string> = {};
    headers.forEach((h, cIdx) => {
      if (h) obj[h] = cells[cIdx] ?? '';
    });

    const rowNum = idx + 1;
    if (entityType === 'products') {
      if (!obj.name || !obj.model_number) {
        errors.push({
          row: rowNum,
          entity: 'products',
          identifier: obj.model_number || obj.name || `Row ${rowNum}`,
          error: 'Both name and model_number are required.',
        });
        continue;
      }
      if (obj.selling_price_etb && Number.isNaN(Number(obj.selling_price_etb))) {
        errors.push({
          row: rowNum,
          entity: 'products',
          identifier: obj.model_number,
          error: 'selling_price_etb must be numeric.',
        });
        continue;
      }
    } else if (entityType === 'suppliers' || entityType === 'customers') {
      if (!obj.name) {
        errors.push({
          row: rowNum,
          entity: entityType,
          identifier: `Row ${rowNum}`,
          error: 'name is required.',
        });
        continue;
      }
    } else if (entityType === 'serial_numbers') {
      if (!obj.serial_no || !obj.model_number) {
        errors.push({
          row: rowNum,
          entity: 'serial_numbers',
          identifier: obj.serial_no || `Row ${rowNum}`,
          error: 'Both serial_no and model_number are required.',
        });
        continue;
      }
    }

    rows.push(obj);
  }

  return { rows, errors };
}

export function exportValidationErrorsCsv(errors: CsvValidationIssue[]): string {
  return buildCsvContent(
    ['row_or_index', 'entity', 'legacy_id_or_identifier', 'error'],
    errors.map((err) => [err.row, err.entity, err.identifier, err.error]),
  );
}
