import { useEffect, useRef } from 'react';

export function prefersReducedMotion(): boolean {
  if (typeof window === 'undefined' || typeof window.matchMedia !== 'function') {
    return false;
  }
  return window.matchMedia('(prefers-reduced-motion: reduce)').matches;
}

export function scrollToTop(): void {
  if (typeof window === 'undefined') return;
  try {
    window.scrollTo({ top: 0, left: 0, behavior: 'auto' });
  } catch {
    window.scrollTo(0, 0);
  }
  if (typeof document !== 'undefined') {
    if (document.documentElement) document.documentElement.scrollTop = 0;
    if (document.body) document.body.scrollTop = 0;
  }
}

export function scrollElementToFeedback(el: HTMLElement | null): void {
  if (!el || typeof window === 'undefined') return;
  const behavior: ScrollBehavior = prefersReducedMotion() ? 'auto' : 'smooth';
  try {
    el.scrollIntoView({ behavior, block: 'center', inline: 'nearest' });
  } catch {
    el.scrollIntoView();
  }
}

/**
 * Automatically scrolls a feedback/error/success banner into view whenever its
 * message changes to a non-empty value.
 */
export function useScrollToFeedback<T extends HTMLElement>(
  ...triggers: ReadonlyArray<unknown>
) {
  const ref = useRef<T | null>(null);
  const serialized = triggers
    .map((v) => (v === null || v === undefined || v === false ? '' : String(v)))
    .join('\u0000');
  const hasFeedback = triggers.some((v) => Boolean(v));

  useEffect(() => {
    if (!hasFeedback) return;
    const raf = window.requestAnimationFrame(() => {
      scrollElementToFeedback(ref.current);
    });
    return () => window.cancelAnimationFrame(raf);
  }, [hasFeedback, serialized]);

  return ref;
}
