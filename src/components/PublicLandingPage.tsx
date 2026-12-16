import { useEffect, useRef, useState } from 'react';
import { motion, useReducedMotion, useScroll, useTransform } from 'motion/react';
import {
  ArrowRight,
  ArrowUpRight,
  BarChart3,
  Calculator,
  ChevronDown,
  FileCheck2,
  Hash,
  Lock,
  Menu,
  ShieldCheck,
  Ship,
  Truck,
  UserCheck,
  Users,
  X,
} from 'lucide-react';
import { Language } from '../types/erp';
import { tPublic } from '../i18n/publicTranslations';
import { BrandLogo } from './BrandLogo';
import { PWAInstallButton } from './PWAInstallButton';
import { ResilientImage } from './ResilientImage';
import { PlatformShowcase } from './PlatformShowcase';

interface PublicLandingPageProps {
  language: Language;
  onSelectLanguage: (lang: Language) => void;
  onNavigateSignIn: () => void;
  onNavigateRequestAccess: () => void;
}

const BEU_TECH_URL = 'https://www.beutech.com.et/';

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

const HERO_SLIDES = [
  {
    src: '/src/assets/images/hero_industrial_plant_1797445566019.jpg',
    alt: 'Industrial equipment and power plant installation',
    fallbackTitle: 'BEU ERP Industrial Plant',
  },
  {
    src: '/src/assets/images/showroom_industrial_equip_1797445566107.jpg',
    alt: 'Modern industrial equipment showroom floor',
    fallbackTitle: 'BEU ERP Equipment Showroom',
  },
  {
    src: '/src/assets/images/cta_power_station_dusk_1797445567279.jpg',
    alt: 'Heavy-duty industrial operations site at dusk',
    fallbackTitle: 'BEU ERP Operations Site',
  },
] as const;

export function PublicLandingPage({
  language,
  onSelectLanguage,
  onNavigateSignIn,
  onNavigateRequestAccess,
}: PublicLandingPageProps) {
  const demoUrl = getSafeDemoUrl();
  const shouldReduceMotion = useReducedMotion();

  const [scrolled, setScrolled] = useState(false);
  const [mobileMenuOpen, setMobileMenuOpen] = useState(false);
  const [activeHeroSlide, setActiveHeroSlide] = useState(0);

  const heroRef = useRef<HTMLElement | null>(null);
  const { scrollYProgress: heroScrollProgress } = useScroll({
    target: heroRef,
    offset: ['start start', 'end start'],
  });
  const heroBgY = useTransform(heroScrollProgress, [0, 1], ['0%', '14%']);

  useEffect(() => {
    if (shouldReduceMotion) return;
    const interval = window.setInterval(() => {
      setActiveHeroSlide((prev) => (prev + 1) % HERO_SLIDES.length);
    }, 5000);
    return () => window.clearInterval(interval);
  }, [shouldReduceMotion]);

  useEffect(() => {
    const onScroll = () => {
      setScrolled(window.scrollY > 24);
    };
    onScroll();
    window.addEventListener('scroll', onScroll, { passive: true });
    return () => window.removeEventListener('scroll', onScroll);
  }, []);

  const navItems = [
    { href: '#home', label: tPublic(language, 'navHome') },
    { href: '#features', label: tPublic(language, 'navFeatures') },
    { href: '#platform', label: tPublic(language, 'navPlatform') },
    { href: '#how-it-works', label: tPublic(language, 'navHowItWorks') },
    { href: '#security', label: tPublic(language, 'navSecurity') },
    { href: '#contact', label: tPublic(language, 'navContact') },
  ];

  const handleNavClick = (href: string) => {
    setMobileMenuOpen(false);
    const id = href.replace('#', '');
    const target = document.getElementById(id);
    if (target) {
      target.scrollIntoView({ behavior: shouldReduceMotion ? 'auto' : 'smooth' });
    }
  };

  const steps = [
    {
      code: tPublic(language, 'step1Code'),
      title: tPublic(language, 'step1Title'),
      desc: tPublic(language, 'step1Desc'),
    },
    {
      code: tPublic(language, 'step2Code'),
      title: tPublic(language, 'step2Title'),
      desc: tPublic(language, 'step2Desc'),
    },
    {
      code: tPublic(language, 'step3Code'),
      title: tPublic(language, 'step3Title'),
      desc: tPublic(language, 'step3Desc'),
    },
  ];

  const securityPillars = [
    {
      icon: Users,
      title: tPublic(language, 'secItem1Title'),
      desc: tPublic(language, 'secItem1Desc'),
    },
    {
      icon: ShieldCheck,
      title: tPublic(language, 'secItem2Title'),
      desc: tPublic(language, 'secItem2Desc'),
    },
    {
      icon: UserCheck,
      title: tPublic(language, 'secItem3Title'),
      desc: tPublic(language, 'secItem3Desc'),
    },
    {
      icon: Lock,
      title: tPublic(language, 'secItem4Title'),
      desc: tPublic(language, 'secItem4Desc'),
    },
  ];

  return (
    <div className="min-h-screen bg-[#FFFFFF] text-[#090909] flex flex-col pb-20 md:pb-0">
      {/* Compact Sticky Navigation Bar */}
      <header
        className={`fixed top-0 inset-x-0 z-40 transition-colors duration-200 ${
          scrolled || mobileMenuOpen
            ? 'bg-[#090909]/95 backdrop-blur-md border-b border-white/15'
            : 'bg-[#090909]/70 backdrop-blur-sm border-b border-white/10'
        }`}
      >
        <div className="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8 h-16 sm:h-[72px] flex items-center justify-between gap-3">
          <a
            href="#home"
            onClick={(e) => {
              e.preventDefault();
              handleNavClick('#home');
            }}
            className="inline-flex items-center min-h-[44px] shrink-0 focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-[#FFC400]"
          >
            <BrandLogo size="header" surface="dark" />
          </a>

          {/* Desktop Navigation */}
          <nav
            aria-label="Primary navigation"
            className="hidden lg:flex items-center gap-7"
          >
            {navItems.map((item) => (
              <a
                key={item.href}
                href={item.href}
                onClick={(e) => {
                  e.preventDefault();
                  handleNavClick(item.href);
                }}
                className="relative py-2 text-sm font-medium text-neutral-300 hover:text-white transition-colors whitespace-nowrap shrink-0 group focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-[#FFC400]"
              >
                <span>{item.label}</span>
                <span
                  aria-hidden="true"
                  className="absolute inset-x-0 bottom-0 h-[2px] bg-[#FFC400] scale-x-0 group-hover:scale-x-100 transition-transform duration-200 origin-left"
                />
              </a>
            ))}
          </nav>

          {/* Right Controls */}
          <div className="flex items-center gap-2 sm:gap-2.5 shrink-0">
            <div
              role="group"
              aria-label={tPublic(language, 'languageLabel')}
              className="inline-flex items-center rounded-lg border border-white/20 bg-white/5 p-0.5"
            >
              <button
                type="button"
                onClick={() => onSelectLanguage('am')}
                aria-pressed={language === 'am'}
                className={`min-h-[40px] min-w-[42px] px-2.5 rounded-md text-xs font-bold transition-colors whitespace-nowrap shrink-0 cursor-pointer ${
                  language === 'am'
                    ? 'bg-[#FFC400] text-[#090909]'
                    : 'text-white hover:bg-white/10'
                }`}
              >
                {tPublic(language, 'langShortAm')}
              </button>
              <button
                type="button"
                onClick={() => onSelectLanguage('en')}
                aria-pressed={language === 'en'}
                className={`min-h-[40px] min-w-[42px] px-2.5 rounded-md text-xs font-bold transition-colors whitespace-nowrap shrink-0 cursor-pointer ${
                  language === 'en'
                    ? 'bg-[#FFC400] text-[#090909]'
                    : 'text-white hover:bg-white/10'
                }`}
              >
                {tPublic(language, 'langShortEn')}
              </button>
            </div>

            <button
              type="button"
              onClick={onNavigateSignIn}
              className="hidden sm:inline-flex items-center justify-center min-h-[44px] px-3.5 rounded-lg text-sm font-semibold text-neutral-200 hover:text-white hover:bg-white/10 transition-colors whitespace-nowrap shrink-0 cursor-pointer"
            >
              {tPublic(language, 'heroSignInCta')}
            </button>

            <button
              type="button"
              onClick={onNavigateRequestAccess}
              className="hidden sm:inline-flex items-center justify-center min-h-[44px] px-5 rounded-lg bg-[#FFC400] text-[#090909] text-sm font-extrabold hover:bg-[#e8b300] transition-colors whitespace-nowrap shrink-0 cursor-pointer"
            >
              {tPublic(language, 'heroRequestAccessCta')}
            </button>

            {/* Mobile Hamburger Button */}
            <button
              type="button"
              onClick={() => setMobileMenuOpen((prev) => !prev)}
              aria-expanded={mobileMenuOpen}
              aria-label={
                mobileMenuOpen
                  ? tPublic(language, 'navCloseMenu')
                  : tPublic(language, 'navOpenMenu')
              }
              className="lg:hidden inline-flex items-center justify-center min-h-[44px] min-w-[44px] rounded-lg border border-white/20 bg-white/5 text-white hover:bg-white/10 transition-colors cursor-pointer"
            >
              {mobileMenuOpen ? <X className="w-5 h-5" /> : <Menu className="w-5 h-5" />}
            </button>
          </div>
        </div>

        {/* Mobile Drawer */}
        {mobileMenuOpen && (
          <div className="lg:hidden border-t border-white/15 bg-[#090909] px-4 py-4 space-y-2.5">
            <nav aria-label="Mobile navigation" className="grid grid-cols-2 gap-2">
              {navItems.map((item) => (
                <a
                  key={item.href}
                  href={item.href}
                  onClick={(e) => {
                    e.preventDefault();
                    handleNavClick(item.href);
                  }}
                  className="flex items-center min-h-[44px] px-3 rounded-lg text-sm font-medium text-neutral-200 hover:bg-white/10 hover:text-white transition-colors"
                >
                  {item.label}
                </a>
              ))}
            </nav>
            <div className="pt-3 border-t border-white/10 grid grid-cols-2 gap-2.5">
              <button
                type="button"
                onClick={() => {
                  setMobileMenuOpen(false);
                  onNavigateSignIn();
                }}
                className="min-h-[46px] px-4 rounded-lg border border-white/25 text-sm font-semibold text-white hover:bg-white/10 transition-colors cursor-pointer"
              >
                {tPublic(language, 'heroSignInCta')}
              </button>
              <button
                type="button"
                onClick={() => {
                  setMobileMenuOpen(false);
                  onNavigateRequestAccess();
                }}
                className="min-h-[46px] px-4 rounded-lg bg-[#FFC400] text-sm font-extrabold text-[#090909] hover:bg-[#e8b300] transition-colors cursor-pointer"
              >
                {tPublic(language, 'heroRequestAccessCta')}
              </button>
            </div>
          </div>
        )}
      </header>

      <main className="flex-1">
        {/* 1. FULL-SCREEN HERO SECTION — Clean, Bold Typography, Uncluttered */}
        <section
          id="home"
          ref={heroRef}
          className="relative min-h-[100svh] lg:h-[100svh] lg:min-h-[680px] lg:max-h-[960px] flex flex-col justify-between bg-[#090909] text-white overflow-hidden pt-16 sm:pt-[72px]"
        >
          {/* 3-Photo Scrolling Industrial Background */}
          <motion.div
            style={shouldReduceMotion ? undefined : { y: heroBgY }}
            className="absolute inset-0 overflow-hidden pointer-events-none select-none"
          >
            <motion.div
              animate={{ x: `-${activeHeroSlide * (100 / HERO_SLIDES.length)}%` }}
              transition={
                shouldReduceMotion
                  ? { duration: 0 }
                  : { duration: 1.05, ease: [0.16, 1, 0.3, 1] }
              }
              className="flex h-full w-[300%] scale-y-105"
            >
              {HERO_SLIDES.map((slide) => (
                <div key={slide.src} className="w-1/3 h-full shrink-0">
                  <ResilientImage
                    src={slide.src}
                    alt={slide.alt}
                    loading="eager"
                    className="w-full h-full object-cover object-center"
                    fallbackTitle={slide.fallbackTitle}
                  />
                </div>
              ))}
            </motion.div>
          </motion.div>

          {/* Layered Contrast Scrims & Subtle Yellow Accent Lighting */}
          <div
            aria-hidden="true"
            className="absolute inset-0 bg-gradient-to-r from-[#090909]/95 via-[#090909]/80 to-[#090909]/45 pointer-events-none"
          />
          <div
            aria-hidden="true"
            className="absolute inset-0 bg-gradient-to-t from-[#090909] via-[#090909]/25 to-[#090909]/50 pointer-events-none"
          />
          <div
            aria-hidden="true"
            className="absolute -bottom-32 -left-24 w-[480px] h-[480px] rounded-full bg-[#FFC400]/12 blur-3xl pointer-events-none"
          />

          {/* Spacer top for vertical centering on desktop */}
          <div className="hidden lg:block h-4" aria-hidden="true" />

          {/* Main Editorial Hero Content */}
          <div className="relative z-10 max-w-7xl mx-auto w-full px-4 sm:px-6 lg:px-8 py-12 sm:py-16">
            <motion.div
              initial={shouldReduceMotion ? false : { opacity: 0, y: 20 }}
              animate={{ opacity: 1, y: 0 }}
              transition={{ duration: 0.55, ease: [0.16, 1, 0.3, 1] }}
              className="max-w-4xl space-y-6 sm:space-y-7"
            >
              {/* Small Yellow Eyebrow */}
              <div className="flex items-center gap-3">
                <motion.span
                  initial={shouldReduceMotion ? false : { scaleX: 0 }}
                  animate={{ scaleX: 1 }}
                  transition={{ duration: 0.5, ease: [0.16, 1, 0.3, 1] }}
                  className="w-8 sm:w-10 h-[2px] bg-[#FFC400] origin-left shrink-0"
                  aria-hidden="true"
                />
                <span className="text-sm sm:text-base font-bold tracking-[0.06em] text-[#FFC400]">
                  {tPublic(language, 'heroKicker')}
                </span>
              </div>

              {/* Bold, Large Main Headline */}
              <h1
                className="font-display font-extrabold tracking-tight text-white leading-[1.22] max-w-4xl"
                style={{ fontSize: 'clamp(2.2rem, 5vw, 4.4rem)' }}
              >
                {tPublic(language, 'heroTitle')}
              </h1>

              {/* Short Readable Description */}
              <p className="text-base sm:text-lg lg:text-xl text-neutral-200 leading-relaxed max-w-2xl">
                {tPublic(language, 'heroSubtitle')}
              </p>

              {/* Two Clear Action Buttons */}
              <div className="flex flex-col sm:flex-row sm:flex-wrap items-stretch sm:items-center gap-3.5 pt-2">
                <button
                  type="button"
                  onClick={onNavigateRequestAccess}
                  className="inline-flex items-center justify-center gap-2.5 min-h-[52px] px-7 sm:px-8 py-3.5 rounded-lg bg-[#FFC400] text-[#090909] text-base font-extrabold hover:bg-[#e8b300] transition-colors whitespace-nowrap shrink-0 cursor-pointer"
                >
                  <span>{tPublic(language, 'heroRequestAccessCta')}</span>
                  <ArrowRight className="w-4 h-4 shrink-0" aria-hidden="true" />
                </button>

                <a
                  href="#platform"
                  onClick={(e) => {
                    e.preventDefault();
                    handleNavClick('#platform');
                  }}
                  className="inline-flex items-center justify-center gap-2 min-h-[52px] px-7 py-3.5 rounded-lg border border-white/35 bg-[#151515]/85 text-white text-base font-semibold hover:bg-white/15 hover:border-white/60 transition-colors whitespace-nowrap shrink-0"
                >
                  <span>{tPublic(language, 'heroExploreCta')}</span>
                </a>

                {demoUrl && (
                  <a
                    href={demoUrl}
                    className="inline-flex items-center justify-center gap-2 min-h-[52px] px-6 py-3.5 rounded-lg border border-[#FFC400]/60 text-[#FFC400] text-base font-semibold hover:bg-[#FFC400]/10 transition-colors whitespace-nowrap shrink-0"
                  >
                    <span>{tPublic(language, 'heroTryDemoCta')}</span>
                  </a>
                )}
              </div>

              <p className="pt-1 text-sm text-neutral-300">
                {tPublic(language, 'heroTrustNote')}
              </p>
            </motion.div>
          </div>

          {/* Subtle Scroll Indicator & 3-Photo Progress Controls */}
          <div className="relative z-10 pb-6 sm:pb-8 px-4 sm:px-6 lg:px-8 max-w-7xl mx-auto w-full flex items-center justify-between gap-4">
            <a
              href="#features"
              onClick={(e) => {
                e.preventDefault();
                handleNavClick('#features');
              }}
              className="inline-flex items-center gap-2 py-2 rounded-lg text-xs sm:text-sm font-medium text-neutral-300 hover:text-[#FFC400] transition-colors"
            >
              <span>{tPublic(language, 'heroScrollHint')}</span>
              <motion.span
                aria-hidden="true"
                animate={shouldReduceMotion ? undefined : { y: [0, 4, 0] }}
                transition={{ duration: 1.8, repeat: Infinity, ease: 'easeInOut' }}
              >
                <ChevronDown className="w-4 h-4" />
              </motion.span>
            </a>

            <div className="flex items-center gap-2" role="group" aria-label="Hero background photos">
              {HERO_SLIDES.map((slide, idx) => {
                const isActive = idx === activeHeroSlide;
                return (
                  <button
                    key={slide.src}
                    type="button"
                    onClick={() => setActiveHeroSlide(idx)}
                    aria-label={`Background ${idx + 1} of ${HERO_SLIDES.length}`}
                    aria-pressed={isActive}
                    className="py-2 cursor-pointer"
                  >
                    <span
                      className={`block h-[3px] transition-all duration-300 ${
                        isActive ? 'w-9 bg-[#FFC400]' : 'w-5 bg-white/35 hover:bg-white/60'
                      }`}
                    />
                  </button>
                );
              })}
            </div>
          </div>
        </section>

        {/* 2. STREAMLINED CAPABILITIES — Fewer, More Meaningful Sections */}
        <section id="features" className="bg-[#F5F5F3] text-[#090909] py-16 sm:py-24 lg:py-28">
          <div className="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8 space-y-12 sm:space-y-16">
            {/* Section Title */}
            <motion.div
              initial={shouldReduceMotion ? false : { opacity: 0, y: 18 }}
              whileInView={{ opacity: 1, y: 0 }}
              viewport={{ once: true, amount: 0.2 }}
              transition={{ duration: 0.45, ease: [0.16, 1, 0.3, 1] }}
              className="max-w-3xl space-y-4"
            >
              <div className="flex items-center gap-3">
                <span className="w-8 h-[2px] bg-[#090909]" aria-hidden="true" />
                <span className="text-xs sm:text-sm font-bold tracking-[0.14em] text-[#7A5900] uppercase">
                  {tPublic(language, 'featuresEyebrow')}
                </span>
              </div>
              <h2 className="font-display text-3xl sm:text-4xl lg:text-5xl font-extrabold tracking-tight leading-[1.2] text-[#090909]">
                {tPublic(language, 'featuresSectionTitle')}
              </h2>
              <p className="text-base sm:text-lg text-neutral-700 leading-relaxed max-w-2xl">
                {tPublic(language, 'featuresSectionSubtitle')}
              </p>
            </motion.div>

            {/* Band 1: Serial-Number Inventory & Warehouse Delivery — Split Showcase */}
            <motion.article
              initial={shouldReduceMotion ? false : { opacity: 0, y: 20 }}
              whileInView={{ opacity: 1, y: 0 }}
              viewport={{ once: true, amount: 0.15 }}
              transition={{ duration: 0.5, ease: [0.16, 1, 0.3, 1] }}
              className="grid grid-cols-1 lg:grid-cols-12 items-stretch rounded-2xl overflow-hidden border border-neutral-200 bg-white"
            >
              <div className="lg:col-span-6 relative min-h-[250px] sm:min-h-[340px] lg:min-h-full overflow-hidden bg-[#090909] group">
                <ResilientImage
                  src="/src/assets/images/dashboard_industrial_bay_bg_1797327225112.jpg"
                  alt="Generator and solar water pump warehouse bay"
                  className="w-full h-full object-cover transition-transform duration-500 ease-out group-hover:scale-[1.03]"
                  fallbackTitle="Serial-Number Warehouse Bay"
                />
                <div
                  aria-hidden="true"
                  className="absolute inset-0 bg-gradient-to-t from-[#090909]/60 via-transparent to-transparent pointer-events-none"
                />
              </div>

              <div className="lg:col-span-6 p-6 sm:p-10 flex flex-col justify-center gap-8">
                <div className="space-y-3">
                  <div className="flex items-center gap-2.5 text-xs sm:text-sm font-bold tracking-[0.08em] text-[#7A5900] uppercase">
                    <Hash className="w-4 h-4 shrink-0" aria-hidden="true" />
                    <span>{tPublic(language, 'featSerialTag')}</span>
                  </div>
                  <h3 className="font-display text-2xl sm:text-3xl font-extrabold tracking-tight text-[#090909] leading-[1.25]">
                    {tPublic(language, 'featSerialTitle')}
                  </h3>
                  <p className="text-base text-neutral-700 leading-relaxed">
                    {tPublic(language, 'featSerialDesc')}
                  </p>
                </div>

                <div className="pt-6 border-t border-neutral-200 space-y-3">
                  <div className="flex items-center gap-2.5 text-xs sm:text-sm font-bold tracking-[0.08em] text-[#7A5900] uppercase">
                    <Truck className="w-4 h-4 shrink-0" aria-hidden="true" />
                    <span>{tPublic(language, 'featDeliveryTag')}</span>
                  </div>
                  <h3 className="font-display text-xl sm:text-2xl font-bold tracking-tight text-[#090909] leading-[1.25]">
                    {tPublic(language, 'featDeliveryTitle')}
                  </h3>
                  <p className="text-base text-neutral-700 leading-relaxed">
                    {tPublic(language, 'featDeliveryDesc')}
                  </p>
                </div>
              </div>
            </motion.article>

            {/* Band 2: Imports (Dark) & Sales (Light) Dual Feature Row */}
            <div className="grid grid-cols-1 lg:grid-cols-12 gap-6 items-stretch">
              <motion.article
                initial={shouldReduceMotion ? false : { opacity: 0, y: 20 }}
                whileInView={{ opacity: 1, y: 0 }}
                viewport={{ once: true, amount: 0.15 }}
                transition={{ duration: 0.5, ease: [0.16, 1, 0.3, 1] }}
                className="lg:col-span-6 rounded-2xl overflow-hidden bg-[#090909] text-white border border-neutral-800 flex flex-col"
              >
                <div className="relative h-60 sm:h-72 overflow-hidden group">
                  <ResilientImage
                    src="/src/assets/images/logistics_depot_backdrop_1797327223709.jpg"
                    alt="Shipping containers and heavy generator cargo at logistics port"
                    className="w-full h-full object-cover transition-transform duration-500 ease-out group-hover:scale-[1.03]"
                    fallbackTitle="Import Containers & Cargo"
                  />
                  <div
                    aria-hidden="true"
                    className="absolute inset-0 bg-gradient-to-t from-[#090909] via-[#090909]/25 to-transparent pointer-events-none"
                  />
                </div>
                <div className="p-6 sm:p-9 flex-1 flex flex-col justify-center space-y-3.5">
                  <div className="flex items-center gap-2.5 text-xs sm:text-sm font-bold tracking-[0.08em] text-[#FFC400] uppercase">
                    <Ship className="w-4 h-4 shrink-0" aria-hidden="true" />
                    <span>{tPublic(language, 'featImportTag')}</span>
                  </div>
                  <h3 className="font-display text-2xl sm:text-3xl font-extrabold tracking-tight text-white leading-[1.25]">
                    {tPublic(language, 'featImportTitle')}
                  </h3>
                  <p className="text-base text-neutral-300 leading-relaxed">
                    {tPublic(language, 'featImportDesc')}
                  </p>
                </div>
              </motion.article>

              <motion.article
                initial={shouldReduceMotion ? false : { opacity: 0, y: 20 }}
                whileInView={{ opacity: 1, y: 0 }}
                viewport={{ once: true, amount: 0.15 }}
                transition={{ duration: 0.5, delay: 0.08, ease: [0.16, 1, 0.3, 1] }}
                className="lg:col-span-6 rounded-2xl overflow-hidden bg-white text-[#090909] border border-neutral-200 flex flex-col"
              >
                <div className="relative h-60 sm:h-72 overflow-hidden group">
                  <ResilientImage
                    src="/src/assets/images/showroom_industrial_equip_1797445566107.jpg"
                    alt="Modern industrial diesel generator and water pump showroom"
                    className="w-full h-full object-cover transition-transform duration-500 ease-out group-hover:scale-[1.03]"
                    fallbackTitle="Industrial Equipment Showroom"
                  />
                  <div
                    aria-hidden="true"
                    className="absolute inset-0 bg-gradient-to-t from-black/35 via-transparent to-transparent pointer-events-none"
                  />
                </div>
                <div className="p-6 sm:p-9 flex-1 flex flex-col justify-center space-y-3.5">
                  <div className="flex items-center gap-2.5 text-xs sm:text-sm font-bold tracking-[0.08em] text-[#7A5900] uppercase">
                    <FileCheck2 className="w-4 h-4 shrink-0" aria-hidden="true" />
                    <span>{tPublic(language, 'featSalesTag')}</span>
                  </div>
                  <h3 className="font-display text-2xl sm:text-3xl font-extrabold tracking-tight text-[#090909] leading-[1.25]">
                    {tPublic(language, 'featSalesTitle')}
                  </h3>
                  <p className="text-base text-neutral-700 leading-relaxed">
                    {tPublic(language, 'featSalesDesc')}
                  </p>
                </div>
              </motion.article>
            </div>

            {/* Band 3: ETB Financial Accounting & Executive Reporting — Dark Photographic Band */}
            <motion.article
              initial={shouldReduceMotion ? false : { opacity: 0, y: 20 }}
              whileInView={{ opacity: 1, y: 0 }}
              viewport={{ once: true, amount: 0.15 }}
              transition={{ duration: 0.5, ease: [0.16, 1, 0.3, 1] }}
              className="relative rounded-2xl overflow-hidden bg-[#090909] text-white border border-neutral-800"
            >
              <ResilientImage
                src="/src/assets/images/warehouse_bay_operations_1797445565839.jpg"
                alt="Technician inspecting diesel generator in modern numbered warehouse bay"
                ariaHidden
                className="absolute inset-0 w-full h-full object-cover pointer-events-none select-none"
              />
              <div
                aria-hidden="true"
                className="absolute inset-0 bg-gradient-to-r from-[#090909]/95 via-[#090909]/88 to-[#090909]/75 pointer-events-none"
              />

              <div className="relative z-10 p-6 sm:p-10 lg:p-12 grid grid-cols-1 lg:grid-cols-12 gap-8 lg:gap-10">
                <div className="lg:col-span-6 space-y-3.5">
                  <div className="flex items-center gap-2.5 text-xs sm:text-sm font-bold tracking-[0.08em] text-[#FFC400] uppercase">
                    <Calculator className="w-4 h-4 shrink-0" aria-hidden="true" />
                    <span>{tPublic(language, 'featAccountingTag')}</span>
                  </div>
                  <h3 className="font-display text-2xl sm:text-3xl font-extrabold tracking-tight text-white leading-[1.25]">
                    {tPublic(language, 'featAccountingTitle')}
                  </h3>
                  <p className="text-base text-neutral-200 leading-relaxed">
                    {tPublic(language, 'featAccountingDesc')}
                  </p>
                </div>

                <div className="lg:col-span-6 pt-6 lg:pt-0 border-t lg:border-t-0 lg:border-l border-white/15 lg:pl-10 space-y-3.5">
                  <div className="flex items-center gap-2.5 text-xs sm:text-sm font-bold tracking-[0.08em] text-[#FFC400] uppercase">
                    <BarChart3 className="w-4 h-4 shrink-0" aria-hidden="true" />
                    <span>{tPublic(language, 'featReportsTag')}</span>
                  </div>
                  <h3 className="font-display text-2xl sm:text-3xl font-extrabold tracking-tight text-white leading-[1.25]">
                    {tPublic(language, 'featReportsTitle')}
                  </h3>
                  <p className="text-base text-neutral-200 leading-relaxed">
                    {tPublic(language, 'featReportsDesc')}
                  </p>
                </div>
              </div>
            </motion.article>
          </div>
        </section>

        {/* 3. INTERACTIVE PLATFORM PREVIEW */}
        <PlatformShowcase language={language} />

        {/* 4. HOW IT WORKS — Clean 3-Step Workflow */}
        <section
          id="how-it-works"
          className="bg-[#F5F5F3] text-[#090909] py-16 sm:py-24 lg:py-28 border-t border-neutral-200"
        >
          <div className="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8 space-y-12 sm:space-y-14">
            <motion.div
              initial={shouldReduceMotion ? false : { opacity: 0, y: 18 }}
              whileInView={{ opacity: 1, y: 0 }}
              viewport={{ once: true, amount: 0.2 }}
              transition={{ duration: 0.45, ease: [0.16, 1, 0.3, 1] }}
              className="max-w-2xl space-y-4"
            >
              <div className="flex items-center gap-3">
                <span className="w-8 h-[2px] bg-[#090909]" aria-hidden="true" />
                <span className="text-xs sm:text-sm font-bold tracking-[0.14em] text-[#7A5900] uppercase">
                  {tPublic(language, 'howItWorksEyebrow')}
                </span>
              </div>
              <h2 className="font-display text-3xl sm:text-4xl lg:text-5xl font-extrabold tracking-tight leading-[1.2] text-[#090909]">
                {tPublic(language, 'howItWorksTitle')}
              </h2>
              <p className="text-base sm:text-lg text-neutral-700 leading-relaxed">
                {tPublic(language, 'howItWorksSubtitle')}
              </p>
            </motion.div>

            <div className="relative">
              {/* Desktop Horizontal Connector */}
              <div
                aria-hidden="true"
                className="hidden md:block absolute top-7 left-8 right-8 h-[2px] bg-neutral-300"
              />
              <motion.div
                aria-hidden="true"
                initial={shouldReduceMotion ? false : { scaleX: 0 }}
                whileInView={{ scaleX: 1 }}
                viewport={{ once: true, amount: 0.4 }}
                transition={{ duration: 0.7, ease: [0.16, 1, 0.3, 1] }}
                className="hidden md:block absolute top-7 left-8 right-8 h-[2px] bg-[#FFC400] origin-left"
              />

              <div className="grid grid-cols-1 md:grid-cols-3 gap-6 relative">
                {steps.map((step, index) => (
                  <motion.div
                    key={step.code}
                    initial={shouldReduceMotion ? false : { opacity: 0, y: 18 }}
                    whileInView={{ opacity: 1, y: 0 }}
                    viewport={{ once: true, amount: 0.2 }}
                    transition={{
                      duration: 0.45,
                      delay: index * 0.08,
                      ease: [0.16, 1, 0.3, 1],
                    }}
                    className="relative pl-12 md:pl-0"
                  >
                    {index < steps.length - 1 && (
                      <div
                        aria-hidden="true"
                        className="md:hidden absolute left-[18px] top-10 bottom-[-24px] w-[2px] bg-neutral-300"
                      />
                    )}

                    <div className="absolute left-0 top-0 md:relative md:mb-6 w-9 h-9 md:w-14 md:h-14 rounded-xl bg-[#090909] text-[#FFC400] font-mono tabular-nums text-xs md:text-sm font-bold flex items-center justify-center border border-neutral-800 z-10">
                      0{index + 1}
                    </div>

                    <div className="rounded-2xl bg-white border border-neutral-200 p-6 sm:p-7 space-y-2.5 h-full">
                      <p className="text-xs sm:text-sm font-bold tracking-[0.12em] text-[#7A5900] uppercase">
                        {step.code}
                      </p>
                      <h3 className="font-display text-xl font-bold text-[#090909] leading-snug">
                        {step.title}
                      </h3>
                      <p className="text-base text-neutral-700 leading-relaxed">{step.desc}</p>
                    </div>
                  </motion.div>
                ))}
              </div>
            </div>
          </div>
        </section>

        {/* 5. SECURITY & ACCESS CONTROL — Focused Governance + Interactive Role Inspector */}
        <section
          id="security"
          className="bg-[#090909] text-white py-16 sm:py-24 lg:py-28 border-t border-white/10"
        >
          <div className="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8 space-y-12 sm:space-y-14">
            <motion.div
              initial={shouldReduceMotion ? false : { opacity: 0, y: 18 }}
              whileInView={{ opacity: 1, y: 0 }}
              viewport={{ once: true, amount: 0.2 }}
              transition={{ duration: 0.45, ease: [0.16, 1, 0.3, 1] }}
              className="max-w-3xl space-y-4"
            >
              <div className="flex items-center gap-3">
                <span className="w-8 h-[2px] bg-[#FFC400]" aria-hidden="true" />
                <span className="text-xs sm:text-sm font-bold tracking-[0.14em] text-[#FFC400] uppercase">
                  {tPublic(language, 'securityEyebrow')}
                </span>
              </div>
              <h2 className="font-display text-3xl sm:text-4xl lg:text-5xl font-extrabold tracking-tight leading-[1.2] text-white">
                {tPublic(language, 'securitySectionTitle')}
              </h2>
              <p className="text-base sm:text-lg text-neutral-300 leading-relaxed max-w-2xl">
                {tPublic(language, 'securitySectionSubtitle')}
              </p>
            </motion.div>

            {/* 4 Clear Safety & Trust Cards */}
            <div className="grid grid-cols-1 md:grid-cols-2 gap-5">
              {securityPillars.map((item, idx) => {
                const Icon = item.icon;
                return (
                  <motion.div
                    key={item.title}
                    initial={shouldReduceMotion ? false : { opacity: 0, y: 14 }}
                    whileInView={{ opacity: 1, y: 0 }}
                    viewport={{ once: true, amount: 0.15 }}
                    transition={{
                      duration: 0.4,
                      delay: idx * 0.05,
                      ease: [0.16, 1, 0.3, 1],
                    }}
                    className="rounded-2xl border border-white/15 bg-[#151515] p-6 sm:p-7 space-y-3 hover:border-white/30 transition-colors"
                  >
                    <div className="flex items-center gap-3">
                      <Icon className="w-5 h-5 text-[#FFC400] shrink-0" aria-hidden="true" />
                      <h3 className="font-display text-xl font-bold text-white leading-snug">
                        {item.title}
                      </h3>
                    </div>
                    <p className="text-base text-neutral-300 leading-relaxed">
                      {item.desc}
                    </p>
                  </motion.div>
                );
              })}
            </div>
          </div>
        </section>

        {/* 6. FINAL CALL TO ACTION */}
        <section className="relative bg-[#090909] text-white overflow-hidden border-t border-white/10">
          <ResilientImage
            src="/src/assets/images/cta_power_station_dusk_1797445567279.jpg"
            alt="Industrial power and equipment facility at dusk"
            ariaHidden
            className="absolute inset-0 w-full h-full object-cover pointer-events-none select-none"
          />
          <div
            aria-hidden="true"
            className="absolute inset-0 bg-gradient-to-t from-[#090909]/95 via-[#090909]/80 to-[#090909]/70 pointer-events-none"
          />

          <div className="relative z-10 max-w-5xl mx-auto px-4 sm:px-6 lg:px-8 py-20 sm:py-28 lg:py-32 text-center space-y-6">
            <p className="text-xs sm:text-sm font-bold tracking-[0.16em] text-[#FFC400] uppercase">
              {tPublic(language, 'ctaEyebrow')}
            </p>
            <h2
              className="font-display font-extrabold tracking-tight text-white leading-[1.2] mx-auto max-w-3xl"
              style={{ fontSize: 'clamp(2rem, 4.2vw, 3.5rem)' }}
            >
              {tPublic(language, 'ctaTitle')}
            </h2>
            <p className="text-base sm:text-lg lg:text-xl text-neutral-200 leading-relaxed max-w-2xl mx-auto">
              {tPublic(language, 'ctaSubtitle')}
            </p>

            <div className="flex flex-col sm:flex-row items-stretch sm:items-center justify-center gap-4 pt-3 max-w-md sm:max-w-none mx-auto">
              <button
                type="button"
                onClick={onNavigateRequestAccess}
                className="inline-flex items-center justify-center gap-2.5 min-h-[52px] px-8 py-3.5 rounded-lg bg-[#FFC400] text-[#090909] text-base font-extrabold hover:bg-[#e8b300] transition-colors whitespace-nowrap shrink-0 cursor-pointer"
              >
                <span>{tPublic(language, 'ctaPrimaryButton')}</span>
                <ArrowRight className="w-4 h-4 shrink-0" aria-hidden="true" />
              </button>

              <a
                href={BEU_TECH_URL}
                target="_blank"
                rel="noopener noreferrer"
                className="inline-flex items-center justify-center gap-1.5 min-h-[52px] px-6 py-3.5 rounded-lg border border-white/30 bg-[#090909]/75 text-white text-base font-semibold hover:bg-white/15 transition-colors whitespace-nowrap shrink-0"
              >
                <span>{tPublic(language, 'ctaDeveloperLink')}</span>
                <ArrowUpRight className="w-4 h-4 shrink-0" aria-hidden="true" />
              </a>
            </div>
          </div>
        </section>
      </main>

      {/* 7. CLEAN DARK FOOTER */}
      <footer
        id="contact"
        className="bg-[#090909] text-white border-t border-white/15 py-14 lg:py-16"
      >
        <div className="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8 space-y-10">
          <div className="grid grid-cols-1 md:grid-cols-12 gap-10">
            {/* Brand & Description */}
            <div className="md:col-span-5 space-y-4">
              <BrandLogo size="header" surface="dark" />
              <p className="text-sm sm:text-base text-neutral-300 leading-relaxed max-w-sm">
                {tPublic(language, 'footerDescription')}
              </p>
              <div className="pt-2 space-y-2">
                <PWAInstallButton language={language} />
                <p className="text-xs sm:text-sm text-[#858585] max-w-xs">
                  {tPublic(language, 'pwaInstallHint')}
                </p>
              </div>
            </div>

            {/* Product Links */}
            <div className="md:col-span-3 space-y-3">
              <h3 className="text-xs sm:text-sm font-bold tracking-[0.14em] text-[#FFC400] uppercase">
                {tPublic(language, 'footerProductHeading')}
              </h3>
              <ul className="space-y-2.5 text-sm sm:text-base text-neutral-300">
                <li>
                  <a
                    href="#features"
                    onClick={(e) => {
                      e.preventDefault();
                      handleNavClick('#features');
                    }}
                    className="hover:text-white transition-colors"
                  >
                    {tPublic(language, 'navFeatures')}
                  </a>
                </li>
                <li>
                  <a
                    href="#platform"
                    onClick={(e) => {
                      e.preventDefault();
                      handleNavClick('#platform');
                    }}
                    className="hover:text-white transition-colors"
                  >
                    {tPublic(language, 'navPlatform')}
                  </a>
                </li>
                <li>
                  <a
                    href="#security"
                    onClick={(e) => {
                      e.preventDefault();
                      handleNavClick('#security');
                    }}
                    className="hover:text-white transition-colors"
                  >
                    {tPublic(language, 'navSecurity')}
                  </a>
                </li>
                <li>
                  <button
                    type="button"
                    onClick={onNavigateRequestAccess}
                    className="hover:text-white transition-colors cursor-pointer"
                  >
                    {tPublic(language, 'heroRequestAccessCta')}
                  </button>
                </li>
                <li>
                  <button
                    type="button"
                    onClick={onNavigateSignIn}
                    className="hover:text-white transition-colors cursor-pointer"
                  >
                    {tPublic(language, 'heroSignInCta')}
                  </button>
                </li>
              </ul>
            </div>

            {/* Developer Info (BEU Tech) */}
            <div className="md:col-span-4 space-y-3">
              <h3 className="text-xs sm:text-sm font-bold tracking-[0.14em] text-[#FFC400] uppercase">
                {tPublic(language, 'footerDeveloperHeading')}
              </h3>
              <div className="space-y-2.5 text-sm sm:text-base text-neutral-300">
                <p className="font-semibold text-white">
                  {tPublic(language, 'footerDevelopedBy')}
                </p>
                <p>{tPublic(language, 'footerLocation')}</p>
                <p>
                  <a
                    href={BEU_TECH_URL}
                    target="_blank"
                    rel="noopener noreferrer"
                    className="inline-flex items-center gap-1 text-[#FFC400] hover:underline font-medium"
                  >
                    <span>{tPublic(language, 'footerWebsiteLabel')}</span>
                    <ArrowUpRight className="w-4 h-4" aria-hidden="true" />
                  </a>
                </p>
                <p className="text-sm text-neutral-400 pt-1">
                  <a
                    href="mailto:infobeutech@gmail.com"
                    className="hover:text-white transition-colors"
                  >
                    infobeutech@gmail.com
                  </a>
                  {' · '}
                  <a
                    href="https://t.me/Beutechsupport"
                    target="_blank"
                    rel="noopener noreferrer"
                    className="hover:text-white transition-colors"
                  >
                    @Beutechsupport
                  </a>
                </p>
              </div>
            </div>
          </div>

          <div className="pt-8 border-t border-white/10 flex flex-col sm:flex-row items-start sm:items-center justify-between gap-3 text-sm text-[#858585]">
            <p>{tPublic(language, 'footerCopyright')}</p>
            <p>{tPublic(language, 'footerRights')}</p>
          </div>
        </div>
      </footer>

      {/* Mobile Sticky Bottom CTA Bar (< 768px) */}
      <div className="md:hidden fixed inset-x-0 bottom-0 z-40 bg-[#090909]/95 border-t border-white/15 px-3 py-2 backdrop-blur-sm">
        <div className="grid grid-cols-2 gap-2.5 max-w-md mx-auto">
          <button
            type="button"
            onClick={onNavigateRequestAccess}
            className="min-h-[46px] px-3 py-2 rounded-lg bg-[#FFC400] text-[#090909] text-sm font-extrabold hover:bg-[#e8b300] transition-colors whitespace-nowrap cursor-pointer"
          >
            {tPublic(language, 'heroRequestAccessCta')}
          </button>
          <button
            type="button"
            onClick={onNavigateSignIn}
            className="min-h-[46px] px-3 py-2 rounded-lg border border-white/30 bg-white/10 text-white text-sm font-bold hover:bg-white/20 transition-colors whitespace-nowrap cursor-pointer"
          >
            {tPublic(language, 'heroSignInCta')}
          </button>
        </div>
      </div>
    </div>
  );
}
