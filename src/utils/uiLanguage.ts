import type { Language } from '../types/erp';

export const UI_LANGUAGE_STORAGE_KEY = 'beu_erp_lang_v1';

interface StorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
}

export function readStoredUiLanguage(storage?: StorageLike | null): Language {
  try {
    const store =
      storage !== undefined
        ? storage
        : typeof window !== 'undefined'
          ? window.localStorage
          : null;
    if (!store) return 'am';
    const raw = store.getItem(UI_LANGUAGE_STORAGE_KEY);
    if (raw === 'en') return 'en';
    if (raw === 'am') return 'am';
    return 'am';
  } catch {
    return 'am';
  }
}

export function writeStoredUiLanguage(
  lang: Language,
  storage?: StorageLike | null,
): void {
  try {
    const store =
      storage !== undefined
        ? storage
        : typeof window !== 'undefined'
          ? window.localStorage
          : null;
    if (!store) return;
    store.setItem(UI_LANGUAGE_STORAGE_KEY, lang === 'en' ? 'en' : 'am');
  } catch {
    // Ignore storage quota or private browsing errors
  }
}
