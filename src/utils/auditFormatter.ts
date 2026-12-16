import { ActivityCategory, Language, OwnerActivityEvent } from '../types/erp';
import { translateEnumLabel } from '../i18n/translations';
import { formatExactEtb } from './dashboardFormatters';

const ADDIS_TZ = 'Africa/Addis_Ababa';

const DB_ROLE_TO_LABEL: Record<string, string> = {
  super_admin: 'Super Administrator',
  general_manager: 'General Manager',
  sales_manager: 'Sales Manager',
  salesperson: 'Salesperson',
  warehouse_manager: 'Warehouse Manager',
  warehouse_employee: 'Warehouse Employee',
  accountant: 'Accountant',
};

function getAddisDateKey(date: Date): string {
  try {
    const parts = new Intl.DateTimeFormat('en-CA', {
      timeZone: ADDIS_TZ,
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
    }).formatToParts(date);
    const y = parts.find((p) => p.type === 'year')?.value ?? '1970';
    const m = parts.find((p) => p.type === 'month')?.value ?? '01';
    const d = parts.find((p) => p.type === 'day')?.value ?? '01';
    return `${y}-${m}-${d}`;
  } catch {
    return date.toISOString().slice(0, 10);
  }
}

function getAddisTimeHm(date: Date): string {
  try {
    return new Intl.DateTimeFormat('en-GB', {
      timeZone: ADDIS_TZ,
      hour: '2-digit',
      minute: '2-digit',
      hour12: false,
    }).format(date);
  } catch {
    return date.toISOString().slice(11, 16);
  }
}

export function formatAuditTimestampEt(
  iso: string,
  lang: Language,
  now: Date = new Date(),
): string {
  const parsed = new Date(iso);
  if (Number.isNaN(parsed.getTime())) return iso;

  const targetKey = getAddisDateKey(parsed);
  const todayKey = getAddisDateKey(now);
  const yesterdayDate = new Date(now.getTime() - 86_400_000);
  const yesterdayKey = getAddisDateKey(yesterdayDate);
  const timeStr = getAddisTimeHm(parsed);

  if (targetKey === todayKey) {
    return `${lang === 'am' ? 'ዛሬ' : 'today'} ${timeStr}`;
  }
  if (targetKey === yesterdayKey) {
    return `${lang === 'am' ? 'ትናንት' : 'yesterday'} ${timeStr}`;
  }
  return `${targetKey} ${timeStr}`;
}

export function classifyAuditCategory(action: string, entityType: string): ActivityCategory {
  const act = (action || '').toUpperCase();
  const ent = (entityType || '').toLowerCase();

  if (
    ['sale', 'credit_note', 'customer', 'warranty', 'warranty_claim', 'delivery_note', 'service_record'].includes(ent) ||
    act.startsWith('SALE_') ||
    act.startsWith('CREDIT_NOTE') ||
    act.startsWith('DISCOUNT_') ||
    act.startsWith('WARRANTY_') ||
    act.startsWith('DN_') ||
    act.startsWith('SERVICE_') ||
    act.startsWith('CUSTOMER_')
  ) {
    return 'sales';
  }

  if (
    ['product', 'stock_movement', 'serial_number', 'purchase_order', 'warehouse'].includes(ent) ||
    act.startsWith('STOCK_') ||
    act.startsWith('PRODUCT_') ||
    act.startsWith('SERIAL_') ||
    act.startsWith('PO_')
  ) {
    return 'stock';
  }

  if (
    ['expense', 'payment', 'journal_entry', 'chart_of_accounts', 'accounting_period', 'letter_of_credit'].includes(ent) ||
    act.startsWith('EXPENSE_') ||
    act.startsWith('JOURNAL_') ||
    act.startsWith('PERIOD_') ||
    act.startsWith('COA_') ||
    act.startsWith('LC_') ||
    act.includes('PAYMENT')
  ) {
    return 'money';
  }

  if (
    ['profile', 'session', 'mfa_totp'].includes(ent) ||
    act.startsWith('STAFF_') ||
    act.startsWith('AUTH_') ||
    act.startsWith('PIN_')
  ) {
    return 'users';
  }

  return 'settings';
}

function getStringMeta(meta: Record<string, unknown>, ...keys: string[]): string | null {
  for (const key of keys) {
    const val = meta[key];
    if (typeof val === 'string' && val.trim().length > 0) return val.trim();
  }
  return null;
}

function getNumberMeta(meta: Record<string, unknown>, ...keys: string[]): number | null {
  for (const key of keys) {
    const val = meta[key];
    if (typeof val === 'number' && Number.isFinite(val)) return val;
    if (typeof val === 'string' && val.trim() !== '' && Number.isFinite(Number(val))) {
      return Number(val);
    }
  }
  return null;
}

export function formatAuditEventPlain(
  event: OwnerActivityEvent,
  lang: Language,
  now: Date = new Date(),
): string {
  const actor = (event.actor_name || (lang === 'am' ? 'ስርዓት' : 'System')).trim();
  const mappedRole = DB_ROLE_TO_LABEL[event.actor_role] ?? event.actor_role;
  const roleDisplay =
    mappedRole && mappedRole !== 'system'
      ? ` (${translateEnumLabel(lang, mappedRole)})`
      : '';

  const meta = event.metadata ?? {};
  const action = (event.action || '').toUpperCase();
  const docNum = getStringMeta(
    meta,
    'document_number',
    'doc_number',
    'invoice_number',
    'credit_note_number',
    'po_number',
    'lc_number',
    'dn_number',
    'entry_number',
    'model_number',
  );
  const amount = getNumberMeta(meta, 'total_amount_etb', 'amount_etb', 'net_amount_etb', 'amount');
  const qty = getNumberMeta(meta, 'quantity', 'quantity_delta', 'qty');
  const when = formatAuditTimestampEt(event.created_at, lang, now);
  const amountPart = amount !== null ? `, ${formatExactEtb(Math.abs(amount), lang)}` : '';
  const refPart = docNum ? ` ${docNum}` : '';

  let phrase: string;

  if (action.includes('SALE_FINALIZED') || action === 'FINALIZE_SALE') {
    phrase =
      lang === 'am'
        ? `ደረሰኝ${refPart} አጸደቀ${amountPart}`
        : `finalized invoice${refPart}${amountPart}`;
  } else if (action.includes('CREDIT_NOTE')) {
    phrase =
      lang === 'am'
        ? `የተመላሽ ሰነድ${refPart} አወጣ${amountPart}`
        : `issued credit note${refPart}${amountPart}`;
  } else if (action.includes('SALE_PAYMENT') || action.includes('PAYMENT_RECORDED')) {
    phrase =
      lang === 'am'
        ? `ክፍያ መዘገበ${refPart}${amountPart}`
        : `recorded payment${refPart}${amountPart}`;
  } else if (action.includes('DISCOUNT_APPROVED')) {
    phrase =
      lang === 'am'
        ? `ለደረሰኝ${refPart} ቅናሽ አጸደቀ`
        : `approved discount for${refPart || ' sale'}`;
  } else if (action.includes('STOCK_RECEIVE') || action.includes('PO_RECEIVED')) {
    const qtyTxt = qty !== null ? ` (${Math.abs(qty)})` : '';
    phrase =
      lang === 'am'
        ? `ዕቃ ወደ መጋዘን አስገባ${refPart}${qtyTxt}`
        : `received stock${refPart}${qtyTxt}`;
  } else if (action.includes('STOCK_TRANSFER')) {
    const qtyTxt = qty !== null ? ` (${Math.abs(qty)})` : '';
    phrase =
      lang === 'am'
        ? `ዕቃ ወደ ሌላ መጋዘን አዛወረ${refPart}${qtyTxt}`
        : `transferred stock${refPart}${qtyTxt}`;
  } else if (action.includes('STOCK_ADJUST')) {
    phrase =
      lang === 'am'
        ? `የክምችት ማስተካከያ አደረገ${refPart}`
        : `adjusted stock${refPart}`;
  } else if (action.includes('EXPENSE')) {
    phrase =
      lang === 'am'
        ? `ወጪ መዘገበ${amountPart}`
        : `recorded expense${amountPart}`;
  } else if (action.includes('STAFF_CREATED')) {
    const staffName = getStringMeta(meta, 'display_name', 'email') ?? '';
    phrase =
      lang === 'am'
        ? `አዲስ ሰራተኛ ጨመረ${staffName ? ` (${staffName})` : ''}`
        : `created staff account${staffName ? ` (${staffName})` : ''}`;
  } else if (action.includes('STAFF_ROLE') || action.includes('STAFF_STATUS')) {
    phrase =
      lang === 'am'
        ? 'የሰራተኛ ሚና ወይም ሁኔታ አሻሻለ'
        : 'updated staff role or status';
  } else if (action.includes('BACKUP_EXPORT')) {
    phrase = lang === 'am' ? 'የዳታቤዝ ምትኬ አወረደ' : 'exported full backup';
  } else if (action.includes('BACKUP_RESTORE')) {
    phrase = lang === 'am' ? 'ዳታቤዝ ከምትኬ መለሰ' : 'restored backup';
  } else if (action.includes('PERIOD_CLOSED')) {
    phrase =
      lang === 'am'
        ? `የሂሳብ ወር ዘጋ${refPart}`
        : `closed accounting period${refPart}`;
  } else if (action.includes('PRODUCT_REGISTERED')) {
    phrase =
      lang === 'am'
        ? `አዲስ ምርት መዘገበ${refPart}`
        : `registered product${refPart}`;
  } else {
    const cleanSummary = (event.summary || event.action || '').trim();
    phrase = `${cleanSummary}${amountPart}`;
  }

  return `${actor}${roleDisplay} ${phrase}, ${when}`;
}
