import {
  ArrowRight,
  BarChart3,
  Calculator,
  FileCheck2,
  Hash,
  History,
  Lock,
  ShieldCheck,
  Ship,
  Truck,
  UserCheck,
  Users,
} from 'lucide-react';
import { Language } from '../types/erp';
import { tPublic } from '../i18n/publicTranslations';
import { BrandLogo } from './BrandLogo';
import { PWAInstallButton } from './PWAInstallButton';

interface PublicLandingPageProps {
  language: Language;
  onSelectLanguage: (lang: Language) => void;
  onNavigateSignIn: () => void;
  onNavigateRequestAccess: () => void;
}

function getSafeDemoUrl(): string | null {
  const env = (import.meta as unknown as { env?: Record<string, string | undefined> }).env;
  const raw = (env?.VITE_DEMO_URL ?? '').trim();
  if (!raw) return null;
  if (raw.startsWith('/') && !raw.startsWith('//')) return raw;
  try {
    const parsed = new URL(raw);
    if (parsed.protocol === 'https:' || parsed.protocol === 'http:') {
      return raw;
    }
    return null;
  } catch {
    return null;
  }
}

function GeneratorAndPumpSchematic() {
  return (
    <svg
      viewBox="0 0 560 360"
      className="w-full h-auto max-w-[540px] mx-auto select-none"
      role="img"
      aria-label="Technical line illustration of industrial generator and water pump"
    >
      <defs>
        <pattern id="beu-grid" width="24" height="24" patternUnits="userSpaceOnUse">
          <path
            d="M 24 0 L 0 0 0 24"
            fill="none"
            stroke="#222222"
            strokeWidth="0.8"
          />
        </pattern>
      </defs>

      {/* Architectural Technical Backdrop */}
      <rect
        x="8"
        y="8"
        width="544"
        height="344"
        rx="16"
        fill="#0F0F10"
        stroke="#27272A"
        strokeWidth="1.5"
      />
      <rect x="20" y="20" width="520" height="320" rx="10" fill="url(#beu-grid)" />

      {/* Ground Baseline */}
      <line x1="36" y1="286" x2="524" y2="286" stroke="#FFC800" strokeWidth="2" />

      {/* Diesel Generator Enclosure (Left/Center) */}
      <g>
        {/* Heavy Skid Base */}
        <rect
          x="56"
          y="262"
          width="256"
          height="24"
          rx="4"
          fill="#18181B"
          stroke="#FFFFFF"
          strokeWidth="2"
        />
        <line x1="76" y1="262" x2="76" y2="286" stroke="#FFC800" strokeWidth="2" />
        <line x1="292" y1="262" x2="292" y2="286" stroke="#FFC800" strokeWidth="2" />

        {/* Acoustic Canopy Body */}
        <path
          d="M 64 262 L 64 114 Q 64 102 76 102 L 292 102 Q 304 102 304 114 L 304 262 Z"
          fill="#141416"
          stroke="#FFFFFF"
          strokeWidth="2.2"
        />
        {/* Roof Chamfer & Exhaust Stack */}
        <path
          d="M 90 102 L 90 74 L 106 74 L 106 102"
          fill="none"
          stroke="#FFC800"
          strokeWidth="2.2"
        />
        <path
          d="M 86 74 Q 98 62 114 68"
          fill="none"
          stroke="#FFC800"
          strokeWidth="2"
          strokeLinecap="round"
        />

        {/* Inspection Doors */}
        <rect
          x="84"
          y="126"
          width="66"
          height="118"
          rx="3"
          fill="none"
          stroke="#A1A1AA"
          strokeWidth="1.6"
        />
        <rect
          x="162"
          y="126"
          width="66"
          height="118"
          rx="3"
          fill="none"
          stroke="#A1A1AA"
          strokeWidth="1.6"
        />
        {/* Door Latches */}
        <line x1="140" y1="176" x2="140" y2="196" stroke="#FFC800" strokeWidth="3" strokeLinecap="round" />
        <line x1="218" y1="176" x2="218" y2="196" stroke="#FFC800" strokeWidth="3" strokeLinecap="round" />

        {/* Air Intake Louvers */}
        <line x1="96" y1="144" x2="132" y2="144" stroke="#FFC800" strokeWidth="2" />
        <line x1="96" y1="154" x2="132" y2="154" stroke="#FFC800" strokeWidth="2" />
        <line x1="96" y1="164" x2="132" y2="164" stroke="#FFC800" strokeWidth="2" />
        <line x1="96" y1="174" x2="132" y2="174" stroke="#FFC800" strokeWidth="2" />

        {/* Control Panel Window */}
        <rect
          x="244"
          y="130"
          width="44"
          height="58"
          rx="4"
          fill="#0A0A0A"
          stroke="#FFC800"
          strokeWidth="2"
        />
        <rect x="252" y="138" width="28" height="18" rx="2" fill="#27272A" />
        <circle cx="258" cy="172" r="4" fill="#FFC800" />
        <circle cx="274" cy="172" r="4" fill="#FFFFFF" />

        {/* Generator Serial Plate Callout */}
        <rect x="244" y="206" width="44" height="22" rx="3" fill="#FFC800" />
        <line x1="252" y1="214" x2="280" y2="214" stroke="#0A0A0A" strokeWidth="2" />
        <line x1="252" y1="220" x2="272" y2="220" stroke="#0A0A0A" strokeWidth="2" />
      </g>

      {/* Centrifugal Water Pump Assembly (Right) */}
      <g>
        {/* Pump Skid Frame */}
        <rect
          x="340"
          y="264"
          width="168"
          height="22"
          rx="4"
          fill="#18181B"
          stroke="#FFFFFF"
          strokeWidth="2"
        />

        {/* Drive Motor Housing */}
        <rect
          x="352"
          y="194"
          width="74"
          height="70"
          rx="6"
          fill="#141416"
          stroke="#FFFFFF"
          strokeWidth="2"
        />
        {/* Motor Cooling Fins */}
        <line x1="364" y1="208" x2="414" y2="208" stroke="#A1A1AA" strokeWidth="1.8" />
        <line x1="364" y1="218" x2="414" y2="218" stroke="#A1A1AA" strokeWidth="1.8" />
        <line x1="364" y1="228" x2="414" y2="228" stroke="#A1A1AA" strokeWidth="1.8" />
        <line x1="364" y1="238" x2="414" y2="238" stroke="#A1A1AA" strokeWidth="1.8" />
        <line x1="364" y1="248" x2="414" y2="248" stroke="#A1A1AA" strokeWidth="1.8" />

        {/* Coupling Guard */}
        <rect x="426" y="216" width="16" height="26" fill="#27272A" stroke="#FFC800" strokeWidth="1.8" />

        {/* Volute Pump Casing */}
        <circle
          cx="468"
          cy="226"
          r="34"
          fill="#141416"
          stroke="#FFFFFF"
          strokeWidth="2.2"
        />
        <circle
          cx="468"
          cy="226"
          r="15"
          fill="none"
          stroke="#FFC800"
          strokeWidth="2"
        />
        {/* Vertical Discharge Pipe & Flange */}
        <rect
          x="456"
          y="148"
          width="24"
          height="46"
          fill="#141416"
          stroke="#FFFFFF"
          strokeWidth="2"
        />
        <rect
          x="448"
          y="140"
          width="40"
          height="8"
          rx="2"
          fill="#FFC800"
        />
        {/* Suction Inlet Flange */}
        <rect
          x="484"
          y="214"
          width="22"
          height="24"
          fill="#141416"
          stroke="#FFFFFF"
          strokeWidth="2"
        />
        <line x1="506" y1="208" x2="506" y2="244" stroke="#FFC800" strokeWidth="3" />

        {/* Flow Arrow */}
        <path
          d="M 468 124 L 468 94 M 458 106 L 468 94 L 478 106"
          fill="none"
          stroke="#FFC800"
          strokeWidth="2.4"
          strokeLinecap="round"
          strokeLinejoin="round"
        />
      </g>

      {/* Serial & Dimension Technical Callouts (pure geometric indicators, no invented stats) */}
      <g stroke="#52525B" strokeWidth="1" strokeDasharray="4 4">
        <line x1="56" y1="308" x2="312" y2="308" />
        <line x1="340" y1="308" x2="508" y2="308" />
      </g>
      <circle cx="56" cy="308" r="3" fill="#FFC800" />
      <circle cx="312" cy="308" r="3" fill="#FFC800" />
      <circle cx="340" cy="308" r="3" fill="#FFC800" />
      <circle cx="508" cy="308" r="3" fill="#FFC800" />
    </svg>
  );
}

export function PublicLandingPage({
  language,
  onSelectLanguage,
  onNavigateSignIn,
  onNavigateRequestAccess,
}: PublicLandingPageProps) {
  const demoUrl = getSafeDemoUrl();

  const featureCards = [
    {
      icon: Hash,
      title: tPublic(language, 'featSerialTitle'),
      desc: tPublic(language, 'featSerialDesc'),
    },
    {
      icon: Ship,
      title: tPublic(language, 'featImportTitle'),
      desc: tPublic(language, 'featImportDesc'),
    },
    {
      icon: FileCheck2,
      title: tPublic(language, 'featSalesTitle'),
      desc: tPublic(language, 'featSalesDesc'),
    },
    {
      icon: Truck,
      title: tPublic(language, 'featDeliveryTitle'),
      desc: tPublic(language, 'featDeliveryDesc'),
    },
    {
      icon: Calculator,
      title: tPublic(language, 'featAccountingTitle'),
      desc: tPublic(language, 'featAccountingDesc'),
    },
    {
      icon: BarChart3,
      title: tPublic(language, 'featReportsTitle'),
      desc: tPublic(language, 'featReportsDesc'),
    },
  ];

  const steps = [
    {
      title: tPublic(language, 'step1Title'),
      desc: tPublic(language, 'step1Desc'),
    },
    {
      title: tPublic(language, 'step2Title'),
      desc: tPublic(language, 'step2Desc'),
    },
    {
      title: tPublic(language, 'step3Title'),
      desc: tPublic(language, 'step3Desc'),
    },
  ];

  const securityItems = [
    {
      icon: Users,
      title: tPublic(language, 'secRbacTitle'),
      desc: tPublic(language, 'secRbacDesc'),
    },
    {
      icon: History,
      title: tPublic(language, 'secAuditTitle'),
      desc: tPublic(language, 'secAuditDesc'),
    },
    {
      icon: Lock,
      title: tPublic(language, 'secEncryptedTitle'),
      desc: tPublic(language, 'secEncryptedDesc'),
    },
    {
      icon: UserCheck,
      title: tPublic(language, 'secNoSharedTitle'),
      desc: tPublic(language, 'secNoSharedDesc'),
    },
  ];

  return (
    <div className="min-h-screen bg-white text-[#0A0A0A] flex flex-col pb-24 md:pb-0">
      {/* Header */}
      <header className="sticky top-0 z-30 bg-[#0A0A0A] text-white border-b border-white/15">
        <div className="max-w-6xl mx-auto px-4 sm:px-6 min-h-[68px] py-2 flex items-center justify-between gap-2">
          <a
            href="/"
            onClick={(e) => {
              e.preventDefault();
              window.scrollTo({ top: 0, behavior: 'smooth' });
            }}
            className="inline-flex items-center min-h-[48px] shrink-0"
          >
            <BrandLogo size="header" surface="dark" />
          </a>

          <div className="flex items-center gap-2 shrink-0">
            {/* አማ | EN Language Switcher */}
            <div
              role="group"
              aria-label={tPublic(language, 'languageLabel')}
              className="inline-flex items-center rounded-lg border border-white/25 bg-white/5 p-0.5"
            >
              <button
                type="button"
                onClick={() => onSelectLanguage('am')}
                aria-pressed={language === 'am'}
                className={`min-h-[48px] min-w-[48px] px-2.5 rounded-md text-xs sm:text-sm font-bold transition-colors cursor-pointer ${
                  language === 'am'
                    ? 'bg-[#FFC800] text-[#0A0A0A]'
                    : 'text-white hover:bg-white/10'
                }`}
              >
                {tPublic(language, 'langShortAm')}
              </button>
              <button
                type="button"
                onClick={() => onSelectLanguage('en')}
                aria-pressed={language === 'en'}
                className={`min-h-[48px] min-w-[48px] px-2.5 rounded-md text-xs sm:text-sm font-bold transition-colors cursor-pointer ${
                  language === 'en'
                    ? 'bg-[#FFC800] text-[#0A0A0A]'
                    : 'text-white hover:bg-white/10'
                }`}
              >
                {tPublic(language, 'langShortEn')}
              </button>
            </div>

            <button
              type="button"
              onClick={onNavigateSignIn}
              className="inline-flex items-center justify-center min-h-[48px] px-3.5 sm:px-5 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-xs sm:text-sm font-bold hover:bg-[#e6b400] transition-colors whitespace-nowrap cursor-pointer"
            >
              {tPublic(language, 'heroSignInCta')}
            </button>
          </div>
        </div>
      </header>

      <main className="flex-1">
        {/* Dark Hero */}
        <section className="bg-[#0A0A0A] text-white border-b border-white/10">
          <div className="max-w-6xl mx-auto px-4 sm:px-6 py-10 sm:py-16 lg:py-20 grid grid-cols-1 lg:grid-cols-12 gap-10 items-center">
            <div className="lg:col-span-7 space-y-6">
              <div className="inline-flex items-center gap-2 px-3 py-1.5 rounded-md border border-[#FFC800]/60 bg-[#FFC800]/10">
                <span className="w-2 h-2 rounded-full bg-[#FFC800] shrink-0" aria-hidden="true" />
                <span className="text-xs sm:text-sm font-bold tracking-wide text-[#FFC800]">
                  {tPublic(language, 'heroKicker')}
                </span>
              </div>

              <h1 className="font-display text-3xl sm:text-4xl lg:text-5xl font-extrabold tracking-tight leading-[1.2] text-white break-words">
                {tPublic(language, 'heroTitle')}
              </h1>

              <p className="text-base sm:text-lg text-neutral-300 leading-relaxed max-w-2xl break-words">
                {tPublic(language, 'heroSubtitle')}
              </p>

              <div className="flex flex-col sm:flex-row flex-wrap items-stretch sm:items-center gap-3 pt-2">
                <button
                  type="button"
                  onClick={onNavigateSignIn}
                  className="inline-flex items-center justify-center gap-2 min-h-[48px] px-6 py-3 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-sm sm:text-base font-extrabold hover:bg-[#e6b400] transition-colors cursor-pointer"
                >
                  <span>{tPublic(language, 'heroSignInCta')}</span>
                  <ArrowRight className="w-4 h-4 shrink-0" />
                </button>

                <button
                  type="button"
                  onClick={onNavigateRequestAccess}
                  className="inline-flex items-center justify-center gap-2 min-h-[48px] px-6 py-3 rounded-lg border-2 border-white/30 bg-white/5 text-white text-sm sm:text-base font-bold hover:bg-white/15 transition-colors cursor-pointer"
                >
                  <span>{tPublic(language, 'heroRequestAccessCta')}</span>
                </button>

                {demoUrl && (
                  <a
                    href={demoUrl}
                    className="inline-flex items-center justify-center gap-2 min-h-[48px] px-5 py-3 rounded-lg border border-[#FFC800]/70 text-[#FFC800] text-sm sm:text-base font-bold hover:bg-[#FFC800]/10 transition-colors"
                  >
                    <span>{tPublic(language, 'heroTryDemoCta')}</span>
                  </a>
                )}
              </div>
            </div>

            <div className="lg:col-span-5">
              <GeneratorAndPumpSchematic />
            </div>
          </div>
        </section>

        {/* 6 Feature Cards on White Surface */}
        <section className="bg-white py-12 sm:py-16 lg:py-20 border-b border-neutral-200">
          <div className="max-w-6xl mx-auto px-4 sm:px-6 space-y-10">
            <div className="max-w-2xl space-y-3">
              <h2 className="font-display text-2xl sm:text-3xl font-extrabold text-[#0A0A0A] leading-snug break-words">
                {tPublic(language, 'featuresSectionTitle')}
              </h2>
              <p className="text-sm sm:text-base text-neutral-700 leading-relaxed break-words">
                {tPublic(language, 'featuresSectionSubtitle')}
              </p>
            </div>

            <div className="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-5">
              {featureCards.map((card) => {
                const Icon = card.icon;
                return (
                  <article
                    key={card.title}
                    className="rounded-xl border-2 border-neutral-200 bg-white p-6 space-y-3.5 hover:border-[#0A0A0A] transition-colors"
                  >
                    <div className="w-11 h-11 rounded-lg bg-[#0A0A0A] flex items-center justify-center">
                      <Icon className="w-5 h-5 text-[#FFC800]" aria-hidden="true" />
                    </div>
                    <h3 className="font-display text-lg font-bold text-[#0A0A0A] leading-snug break-words">
                      {card.title}
                    </h3>
                    <p className="text-sm text-neutral-700 leading-relaxed break-words">
                      {card.desc}
                    </p>
                  </article>
                );
              })}
            </div>
          </div>
        </section>

        {/* How It Works (3 Steps) on Crisp Neutral Surface */}
        <section className="bg-[#FAFAFA] py-12 sm:py-16 border-b border-neutral-200">
          <div className="max-w-6xl mx-auto px-4 sm:px-6 space-y-10">
            <div className="max-w-2xl space-y-3">
              <h2 className="font-display text-2xl sm:text-3xl font-extrabold text-[#0A0A0A] leading-snug break-words">
                {tPublic(language, 'howItWorksTitle')}
              </h2>
              <p className="text-sm sm:text-base text-neutral-700 leading-relaxed break-words">
                {tPublic(language, 'howItWorksSubtitle')}
              </p>
            </div>

            <div className="grid grid-cols-1 md:grid-cols-3 gap-5">
              {steps.map((step) => (
                <div
                  key={step.title}
                  className="rounded-xl border border-neutral-300 bg-white p-6 space-y-2.5 border-t-4 border-t-[#FFC800]"
                >
                  <h3 className="font-display text-base sm:text-lg font-bold text-[#0A0A0A] leading-snug break-words">
                    {step.title}
                  </h3>
                  <p className="text-sm text-neutral-700 leading-relaxed break-words">
                    {step.desc}
                  </p>
                </div>
              ))}
            </div>
          </div>
        </section>

        {/* Security Section on Dark Surface */}
        <section className="bg-[#0A0A0A] text-white py-12 sm:py-16">
          <div className="max-w-6xl mx-auto px-4 sm:px-6 space-y-10">
            <div className="max-w-2xl space-y-3">
              <div className="inline-flex items-center gap-2 text-sm font-bold text-[#FFC800]">
                <ShieldCheck className="w-5 h-5 shrink-0" aria-hidden="true" />
                <span>{tPublic(language, 'securitySectionTitle')}</span>
              </div>
              <h2 className="font-display text-2xl sm:text-3xl font-extrabold text-white leading-snug break-words">
                {tPublic(language, 'securitySectionSubtitle')}
              </h2>
            </div>

            <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-5">
              {securityItems.map((item) => {
                const Icon = item.icon;
                return (
                  <div
                    key={item.title}
                    className="rounded-xl border border-white/15 bg-white/5 p-5 space-y-3"
                  >
                    <Icon className="w-5 h-5 text-[#FFC800]" aria-hidden="true" />
                    <h3 className="font-display text-base font-bold text-white leading-snug break-words">
                      {item.title}
                    </h3>
                    <p className="text-sm text-neutral-300 leading-relaxed break-words">
                      {item.desc}
                    </p>
                  </div>
                );
              })}
            </div>
          </div>
        </section>
      </main>

      {/* Footer with Company Name, Contact & PWA Install Button */}
      <footer className="bg-white border-t border-neutral-200 py-10">
        <div className="max-w-6xl mx-auto px-4 sm:px-6 flex flex-col md:flex-row items-start md:items-center justify-between gap-6">
          <div className="space-y-2 max-w-md">
            <BrandLogo size="header" surface="light" />
            <p className="text-sm text-neutral-700 leading-relaxed break-words">
              {tPublic(language, 'footerTagline')}
            </p>
            <p className="text-xs text-neutral-600">{tPublic(language, 'footerRights')}</p>
          </div>

          <div className="space-y-3">
            <div className="space-y-1 text-sm text-[#0A0A0A]">
              <p className="font-bold">{tPublic(language, 'footerContactLabel')}</p>
              <p className="text-neutral-700">
                <a
                  href={`mailto:${tPublic(language, 'footerContactEmail')}`}
                  className="underline hover:text-[#0A0A0A]"
                >
                  {tPublic(language, 'footerContactEmail')}
                </a>{' '}
                ·{' '}
                <a
                  href={`tel:${tPublic(language, 'footerContactPhone').replace(/\s+/g, '')}`}
                  className="underline hover:text-[#0A0A0A]"
                >
                  {tPublic(language, 'footerContactPhone')}
                </a>
              </p>
            </div>

            <div className="flex flex-col sm:flex-row sm:items-center gap-3">
              <PWAInstallButton language={language} />
              <p className="text-xs text-neutral-600 max-w-xs break-words">
                {tPublic(language, 'pwaInstallHint')}
              </p>
            </div>
          </div>
        </div>
      </footer>

      {/* Mobile Sticky Bottom CTA Bar (< 768px) */}
      <div className="md:hidden fixed inset-x-0 bottom-0 z-40 bg-[#0A0A0A]/95 border-t border-white/15 px-3 py-2.5 backdrop-blur-sm">
        <div className="grid grid-cols-2 gap-2.5 max-w-md mx-auto">
          <button
            type="button"
            onClick={onNavigateSignIn}
            className="min-h-[48px] px-3 py-2 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-sm font-extrabold hover:bg-[#e6b400] transition-colors cursor-pointer"
          >
            {tPublic(language, 'heroSignInCta')}
          </button>
          <button
            type="button"
            onClick={onNavigateRequestAccess}
            className="min-h-[48px] px-3 py-2 rounded-lg border border-white/35 bg-white/10 text-white text-sm font-bold hover:bg-white/20 transition-colors cursor-pointer"
          >
            {tPublic(language, 'heroRequestAccessCta')}
          </button>
        </div>
      </div>
    </div>
  );
}
