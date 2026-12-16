import { useState } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import {
  ArrowLeftRight,
  BarChart3,
  Calculator,
  CheckCircle2,
  FileSpreadsheet,
  Hash,
  LayoutDashboard,
  Package,
  Receipt,
  Ship,
  Wallet,
} from 'lucide-react';
import { Language } from '../types/erp';
import { tPublic } from '../i18n/publicTranslations';
import { BrandLogo } from './BrandLogo';

type ShowcaseTab =
  | 'dashboard'
  | 'inventory'
  | 'imports'
  | 'sales'
  | 'finance'
  | 'reports';

interface PlatformShowcaseProps {
  language: Language;
}

export function PlatformShowcase({ language }: PlatformShowcaseProps) {
  const [activeTab, setActiveTab] = useState<ShowcaseTab>('dashboard');
  const shouldReduceMotion = useReducedMotion();
  const isAm = language === 'am';

  const tabs: Array<{
    id: ShowcaseTab;
    label: string;
    icon: typeof LayoutDashboard;
  }> = [
    {
      id: 'dashboard',
      label: tPublic(language, 'showcaseTabDashboard'),
      icon: LayoutDashboard,
    },
    {
      id: 'inventory',
      label: tPublic(language, 'showcaseTabInventory'),
      icon: Package,
    },
    {
      id: 'imports',
      label: tPublic(language, 'showcaseTabImports'),
      icon: Ship,
    },
    {
      id: 'sales',
      label: tPublic(language, 'showcaseTabSales'),
      icon: Receipt,
    },
    {
      id: 'finance',
      label: tPublic(language, 'showcaseTabFinance'),
      icon: Wallet,
    },
    {
      id: 'reports',
      label: tPublic(language, 'showcaseTabReports'),
      icon: BarChart3,
    },
  ];

  const activeMeta = tabs.find((item) => item.id === activeTab) ?? tabs[0];

  return (
    <section
      id="platform"
      className="bg-[#0A0A0A] text-white py-16 sm:py-24 lg:py-28 border-t border-white/10"
    >
      <div className="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8 space-y-10 sm:space-y-12">
        {/* Section Header */}
        <motion.div
          initial={shouldReduceMotion ? false : { opacity: 0, y: 20 }}
          whileInView={{ opacity: 1, y: 0 }}
          viewport={{ once: true, amount: 0.2 }}
          transition={{ duration: 0.45, ease: [0.16, 1, 0.3, 1] }}
          className="flex flex-col lg:flex-row lg:items-end justify-between gap-6"
        >
          <div className="max-w-2xl space-y-4">
            <div className="flex items-center gap-3">
              <span className="w-8 h-[2px] bg-[#FFC800]" aria-hidden="true" />
              <span className="text-xs sm:text-sm font-bold tracking-[0.14em] text-[#FFC800] uppercase">
                {tPublic(language, 'showcaseEyebrow')}
              </span>
            </div>
            <h2 className="font-display text-3xl sm:text-4xl lg:text-5xl font-extrabold tracking-tight leading-[1.2] text-white">
              {tPublic(language, 'showcaseTitle')}
            </h2>
            <p className="text-base sm:text-lg text-neutral-300 leading-relaxed max-w-xl">
              {tPublic(language, 'showcaseSubtitle')}
            </p>
          </div>

          <p className="text-sm font-medium text-neutral-400 whitespace-nowrap">
            {tPublic(language, 'showcasePreviewNote')}
          </p>
        </motion.div>

        {/* Simple Module Switcher Tabs */}
        <div
          role="tablist"
          aria-label={tPublic(language, 'showcaseTitle')}
          className="flex sm:flex-wrap items-center gap-2 overflow-x-auto no-scrollbar pb-2 border-b border-white/10"
        >
          {tabs.map((tab) => {
            const Icon = tab.icon;
            const selected = activeTab === tab.id;
            return (
              <button
                key={tab.id}
                type="button"
                role="tab"
                aria-selected={selected}
                onClick={() => setActiveTab(tab.id)}
                className={`inline-flex items-center gap-2 min-h-[46px] px-4 py-2.5 rounded-lg text-sm font-semibold transition-colors whitespace-nowrap shrink-0 cursor-pointer ${
                  selected
                    ? 'bg-[#FFC800] text-[#0A0A0A]'
                    : 'bg-[#151515] text-neutral-300 border border-white/10 hover:text-white hover:border-white/25'
                }`}
              >
                <Icon className="w-4 h-4 shrink-0" aria-hidden="true" />
                <span>{tab.label}</span>
              </button>
            );
          })}
        </div>

        {/* Clean Application Frame */}
        <motion.div
          initial={shouldReduceMotion ? false : { opacity: 0, y: 24 }}
          whileInView={{ opacity: 1, y: 0 }}
          viewport={{ once: true, amount: 0.15 }}
          transition={{ duration: 0.5, ease: [0.16, 1, 0.3, 1] }}
          className="rounded-2xl border border-white/15 bg-[#151515] overflow-hidden shadow-2xl"
        >
          {/* Minimal Workspace Frame Header */}
          <div className="px-4 sm:px-6 py-3.5 bg-[#0A0A0A] border-b border-white/10 flex items-center justify-between gap-4">
            <div className="flex items-center gap-3 min-w-0">
              <div className="flex items-center gap-1.5 shrink-0" aria-hidden="true">
                <span className="w-2.5 h-2.5 rounded-full bg-white/20" />
                <span className="w-2.5 h-2.5 rounded-full bg-white/20" />
                <span className="w-2.5 h-2.5 rounded-full bg-[#FFC800]" />
              </div>
              <span className="text-sm font-medium text-neutral-300 truncate">
                BEU ERP · {activeMeta.label}
              </span>
            </div>
            <span className="text-xs sm:text-sm text-neutral-400 hidden sm:inline whitespace-nowrap">
              {isAm ? 'አዲስ አበባ · በብር (ETB)' : 'Addis Ababa · Ethiopian Birr (ETB)'}
            </span>
          </div>

          {/* Sidebar + Simple View Split */}
          <div className="grid grid-cols-1 lg:grid-cols-12 min-h-[420px]">
            {/* Left Sidebar */}
            <aside className="hidden lg:flex lg:col-span-3 flex-col justify-between bg-[#0B0C0E] border-r border-white/10 p-5">
              <div className="space-y-5">
                <div className="pb-3 border-b border-white/10">
                  <BrandLogo size="compact" surface="dark" />
                </div>
                <nav className="space-y-1.5" aria-label="Workspace preview tabs">
                  {tabs.map((item) => {
                    const Icon = item.icon;
                    const isCurrent = item.id === activeTab;
                    return (
                      <button
                        key={item.id}
                        type="button"
                        onClick={() => setActiveTab(item.id)}
                        className={`w-full flex items-center gap-3 px-3.5 py-2.5 rounded-lg text-sm font-semibold transition-colors text-left cursor-pointer ${
                          isCurrent
                            ? 'bg-[#FFC800] text-[#0A0A0A]'
                            : 'text-neutral-300 hover:bg-white/5 hover:text-white'
                        }`}
                      >
                        <Icon
                          className={`w-4 h-4 shrink-0 ${
                            isCurrent ? 'text-[#0A0A0A]' : 'text-neutral-400'
                          }`}
                          aria-hidden="true"
                        />
                        <span className="truncate">{item.label}</span>
                      </button>
                    );
                  })}
                </nav>
              </div>
              <div className="pt-4 border-t border-white/10 text-xs text-neutral-400 space-y-1">
                <p className="text-white font-semibold truncate">BEU ERP</p>
                <p className="truncate">BEU Tech · Addis Ababa</p>
              </div>
            </aside>

            {/* Right View Surface — Simple & Easy to Read */}
            <div className="lg:col-span-9 bg-[#F5F5F3] text-[#0A0A0A] p-5 sm:p-8">
              {activeTab === 'dashboard' && (
                <div className="space-y-6">
                  <div className="pb-4 border-b border-neutral-200">
                    <h3 className="font-display text-xl sm:text-2xl font-bold text-[#0A0A0A]">
                      {isAm ? 'የንግድዎ አጠቃላይ እይታ' : 'Your Daily Business Overview'}
                    </h3>
                    <p className="text-sm sm:text-base text-neutral-600 mt-1">
                      {isAm
                        ? 'መጋዘን ውስጥ ያለውን እቃ፣ የተሸጠውን እና ዝቅተኛ ክምችትን በአንድ ቦታ ይመልከቱ።'
                        : 'See your stock value, items ready for sale, and recent updates at a glance.'}
                    </p>
                  </div>

                  {/* 4 Simple Summary Boxes */}
                  <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-4 gap-3.5">
                    <div className="bg-white border border-neutral-200 rounded-xl p-4 sm:p-5">
                      <p className="text-sm font-medium text-neutral-600">
                        {isAm ? 'ጠቅላላ የክምችት ዋጋ' : 'Total Stock Value'}
                      </p>
                      <p className="mt-2 font-mono tabular-nums text-lg font-bold text-[#0A0A0A]">
                        48,620,000 {isAm ? 'ብር' : 'ETB'}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4 sm:p-5">
                      <p className="text-sm font-medium text-neutral-600">
                        {isAm ? 'ለሽያጭ ዝግጁ እቃዎች' : 'Ready to Sell'}
                      </p>
                      <p className="mt-2 font-mono tabular-nums text-lg font-bold text-[#0A0A0A]">
                        142 {isAm ? 'እቃዎች' : 'Units'}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4 sm:p-5">
                      <p className="text-sm font-medium text-neutral-600">
                        {isAm ? 'ለደንበኛ የተያዙ' : 'Reserved for Clients'}
                      </p>
                      <p className="mt-2 font-mono tabular-nums text-lg font-bold text-[#0A0A0A]">
                        18 {isAm ? 'እቃዎች' : 'Units'}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4 sm:p-5">
                      <p className="text-sm font-medium text-neutral-600">
                        {isAm ? 'እያለቁ ያሉ እቃዎች' : 'Low Stock'}
                      </p>
                      <p className="mt-2 font-mono tabular-nums text-lg font-bold text-[#7A5900]">
                        3 {isAm ? 'ዓይነቶች' : 'Items'}
                      </p>
                    </div>
                  </div>

                  {/* 3 Simple Daily Updates */}
                  <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                    <div className="px-4 sm:px-5 py-3.5 border-b border-neutral-200 flex items-center justify-between">
                      <span className="text-sm font-bold text-[#0A0A0A]">
                        {isAm ? 'የዛሬ እንቅስቃሴዎች' : 'Latest Updates'}
                      </span>
                      <ArrowLeftRight className="w-4 h-4 text-neutral-500" aria-hidden="true" />
                    </div>
                    <div className="divide-y divide-neutral-100 text-sm sm:text-base">
                      <div className="px-4 sm:px-5 py-3.5 flex flex-col sm:flex-row sm:items-center justify-between gap-1">
                        <div>
                          <p className="font-semibold text-[#0A0A0A]">
                            {isAm ? 'ለአዲስ ኮንስትራክሽን 1 እቃ ተይዟል' : '1 unit reserved for Addis Construction'}
                          </p>
                          <p className="text-neutral-600 text-sm">
                            {isAm ? 'ቦሌ መጋዘን · መለያ ቁጥር SN-250-084' : 'Bole Warehouse · Serial SN-250-084'}
                          </p>
                        </div>
                        <span className="font-semibold text-[#0A0A0A] whitespace-nowrap">
                          {isAm ? 'ተይዟል' : 'Reserved'}
                        </span>
                      </div>
                      <div className="px-4 sm:px-5 py-3.5 flex flex-col sm:flex-row sm:items-center justify-between gap-1">
                        <div>
                          <p className="font-semibold text-[#0A0A0A]">
                            {isAm ? '6 አዳዲስ እቃዎች መጋዘን ገቡ' : '6 new units arrived at warehouse'}
                          </p>
                          <p className="text-neutral-600 text-sm">
                            {isAm ? 'ቃሊቲ መጋዘን · ከአዲስ ጭነት' : 'Kality Depot · From new import shipment'}
                          </p>
                        </div>
                        <span className="font-semibold text-[#0A0A0A] whitespace-nowrap">
                          +6 {isAm ? 'ገቢ' : 'Added'}
                        </span>
                      </div>
                      <div className="px-4 sm:px-5 py-3.5 flex flex-col sm:flex-row sm:items-center justify-between gap-1">
                        <div>
                          <p className="font-semibold text-[#0A0A0A]">
                            {isAm ? 'ለደንበኛ ደረሰኝ እና ርክክብ ተፈጸመ' : 'Delivered to customer with 1-year warranty'}
                          </p>
                          <p className="text-neutral-600 text-sm">
                            {isAm ? 'የርክክብ ሰነድ DN-204 · ዋስትና ተጀምሯል' : 'Delivery Note DN-204 · Warranty Active'}
                          </p>
                        </div>
                        <span className="font-semibold text-[#0A0A0A] whitespace-nowrap">
                          {isAm ? 'ተሸጧል' : 'Sold'}
                        </span>
                      </div>
                    </div>
                  </div>
                </div>
              )}

              {activeTab === 'inventory' && (
                <div className="space-y-5">
                  <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-2 pb-4 border-b border-neutral-200">
                    <div>
                      <h3 className="font-display text-xl sm:text-2xl font-bold text-[#0A0A0A]">
                        {isAm ? 'የመጋዘን እቃዎች ዝርዝር' : 'Warehouse Stock List'}
                      </h3>
                      <p className="text-sm sm:text-base text-neutral-600 mt-1">
                        {isAm
                          ? 'እያንዳንዱን እቃ በመለያ ቁጥሩ፣ በቦታው እና በዋጋው ይመልከቱ።'
                          : 'See every unit, where it is stored, and whether it is available.'}
                      </p>
                    </div>
                    <Hash className="w-5 h-5 text-neutral-500 shrink-0" aria-hidden="true" />
                  </div>

                  <div className="bg-white border border-neutral-200 rounded-xl overflow-x-auto no-scrollbar">
                    <table className="w-full text-left border-collapse text-sm sm:text-base">
                      <thead>
                        <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-700 text-xs sm:text-sm">
                          <th className="py-3.5 px-4 font-semibold whitespace-nowrap">{isAm ? 'መለያ ቁጥር' : 'Serial'}</th>
                          <th className="py-3.5 px-4 font-semibold whitespace-nowrap">{isAm ? 'እቃ' : 'Item'}</th>
                          <th className="py-3.5 px-4 font-semibold whitespace-nowrap">{isAm ? 'መጋዘን' : 'Warehouse'}</th>
                          <th className="py-3.5 px-4 font-semibold whitespace-nowrap">{isAm ? 'ሁኔታ' : 'Status'}</th>
                          <th className="py-3.5 px-4 font-semibold text-right whitespace-nowrap">{isAm ? 'ዋጋ' : 'Price'}</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        <tr>
                          <td className="py-3.5 px-4 font-mono font-semibold text-[#0A0A0A] whitespace-nowrap">SN-250-084</td>
                          <td className="py-3.5 px-4">Perkins 250 kVA</td>
                          <td className="py-3.5 px-4 text-neutral-600 whitespace-nowrap">{isAm ? 'ቦሌ መጋዘን' : 'Bole Main'}</td>
                          <td className="py-3.5 px-4 font-semibold text-[#0A0A0A] whitespace-nowrap">
                            {isAm ? 'ዝግጁ' : 'Available'}
                          </td>
                          <td className="py-3.5 px-4 text-right font-mono tabular-nums whitespace-nowrap">4,850,000</td>
                        </tr>
                        <tr>
                          <td className="py-3.5 px-4 font-mono font-semibold text-[#0A0A0A] whitespace-nowrap">SN-500-012</td>
                          <td className="py-3.5 px-4">Cummins 500 kVA</td>
                          <td className="py-3.5 px-4 text-neutral-600 whitespace-nowrap">{isAm ? 'ቃሊቲ መጋዘን' : 'Kality Yard'}</td>
                          <td className="py-3.5 px-4 font-semibold text-[#7A5900] whitespace-nowrap">
                            {isAm ? 'ተይዟል' : 'Reserved'}
                          </td>
                          <td className="py-3.5 px-4 text-right font-mono tabular-nums whitespace-nowrap">9,420,000</td>
                        </tr>
                        <tr>
                          <td className="py-3.5 px-4 font-mono font-semibold text-[#0A0A0A] whitespace-nowrap">SN-PMP-119</td>
                          <td className="py-3.5 px-4">60 HP Pump Unit</td>
                          <td className="py-3.5 px-4 text-neutral-600 whitespace-nowrap">{isAm ? 'ቦሌ መጋዘን' : 'Bole Main'}</td>
                          <td className="py-3.5 px-4 font-semibold text-[#0A0A0A] whitespace-nowrap">
                            {isAm ? 'ዝግጁ' : 'Available'}
                          </td>
                          <td className="py-3.5 px-4 text-right font-mono tabular-nums whitespace-nowrap">785,000</td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                </div>
              )}

              {activeTab === 'imports' && (
                <div className="space-y-5">
                  <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-2 pb-4 border-b border-neutral-200">
                    <div>
                      <h3 className="font-display text-xl sm:text-2xl font-bold text-[#0A0A0A]">
                        {isAm ? 'የጭነት እና የማስመጫ ወጪ' : 'Shipments & True Item Cost'}
                      </h3>
                      <p className="text-sm sm:text-base text-neutral-600 mt-1">
                        {isAm
                          ? 'የእቃ ዋጋን፣ የመርከብ ጭነትን እና የጉምሩክ ቀረጥን አንድ ላይ ያሰሉ።'
                          : 'Combine purchase price, shipping, and customs so you know your exact cost per item.'}
                      </p>
                    </div>
                    <Ship className="w-5 h-5 text-neutral-500 shrink-0" aria-hidden="true" />
                  </div>

                  <div className="grid grid-cols-1 md:grid-cols-3 gap-3.5">
                    <div className="bg-white border border-neutral-200 rounded-xl p-4 sm:p-5">
                      <p className="text-sm font-medium text-neutral-600">
                        {isAm ? 'የውጭ ግዢ ትዕዛዝ' : 'Supplier Order'}
                      </p>
                      <p className="mt-1.5 font-mono tabular-nums text-lg font-bold text-[#0A0A0A]">
                        $148,500
                      </p>
                      <p className="text-sm text-neutral-600 mt-1">
                        {isAm ? 'ጉምሩክ ላይ ነው' : 'At customs clearance'}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4 sm:p-5">
                      <p className="text-sm font-medium text-neutral-600">
                        {isAm ? 'ጭነት እና ቀረጥ' : 'Shipping & Customs'}
                      </p>
                      <p className="mt-1.5 font-mono tabular-nums text-lg font-bold text-[#0A0A0A]">
                        5,412,000 {isAm ? 'ብር' : 'ETB'}
                      </p>
                      <p className="text-sm text-neutral-600 mt-1">
                        {isAm ? 'በእቃዎቹ ላይ ተካፍሏል' : 'Split across all items'}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4 sm:p-5">
                      <p className="text-sm font-medium text-neutral-600">
                        {isAm ? 'የጭነት ሁኔታ' : 'Shipment Status'}
                      </p>
                      <p className="mt-1.5 text-lg font-bold text-[#0A0A0A]">
                        {isAm ? 'ወደ መጋዘን እየገባ ነው' : 'Ready for Warehouse'}
                      </p>
                      <p className="text-sm text-neutral-600 mt-1">
                        {isAm ? 'ሁሉም ወጪ ተመዝግቧል' : 'All costs recorded'}
                      </p>
                    </div>
                  </div>
                </div>
              )}

              {activeTab === 'sales' && (
                <div className="space-y-5">
                  <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-2 pb-4 border-b border-neutral-200">
                    <div>
                      <h3 className="font-display text-xl sm:text-2xl font-bold text-[#0A0A0A]">
                        {isAm ? 'የደንበኞች ሽያጭ እና ክፍያ' : 'Sales Invoices & Customer Payments'}
                      </h3>
                      <p className="text-sm sm:text-base text-neutral-600 mt-1">
                        {isAm
                          ? 'ማን ምን እንደገዛ፣ ስንት እንደከፈለ እና ስንት እንደቀረው በቀላሉ ይመልከቱ።'
                          : 'See every sale, how much the customer paid, and any remaining balance.'}
                      </p>
                    </div>
                    <Receipt className="w-5 h-5 text-neutral-500 shrink-0" aria-hidden="true" />
                  </div>

                  <div className="bg-white border border-neutral-200 rounded-xl overflow-x-auto no-scrollbar">
                    <table className="w-full text-left border-collapse text-sm sm:text-base">
                      <thead>
                        <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-700 text-xs sm:text-sm">
                          <th className="py-3.5 px-4 font-semibold whitespace-nowrap">{isAm ? 'ደረሰኝ' : 'Invoice'}</th>
                          <th className="py-3.5 px-4 font-semibold whitespace-nowrap">{isAm ? 'ደንበኛ' : 'Customer'}</th>
                          <th className="py-3.5 px-4 font-semibold text-right whitespace-nowrap">{isAm ? 'ጠቅላላ (ብር)' : 'Total (ETB)'}</th>
                          <th className="py-3.5 px-4 font-semibold text-right whitespace-nowrap">{isAm ? 'ክፍያ' : 'Payment'}</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        <tr>
                          <td className="py-3.5 px-4 font-mono font-semibold whitespace-nowrap">INV-0118</td>
                          <td className="py-3.5 px-4">Addis Construction PLC</td>
                          <td className="py-3.5 px-4 text-right font-mono tabular-nums whitespace-nowrap">5,577,500</td>
                          <td className="py-3.5 px-4 text-right font-semibold text-[#0A0A0A] whitespace-nowrap">
                            {isAm ? 'ሙሉ ተከፍሏል' : 'Paid'}
                          </td>
                        </tr>
                        <tr>
                          <td className="py-3.5 px-4 font-mono font-semibold whitespace-nowrap">INV-0119</td>
                          <td className="py-3.5 px-4">Rift Valley Agro Farm</td>
                          <td className="py-3.5 px-4 text-right font-mono tabular-nums whitespace-nowrap">902,750</td>
                          <td className="py-3.5 px-4 text-right font-semibold text-[#7A5900] whitespace-nowrap">
                            {isAm ? 'ከፊል ተከፍሏል' : 'Part Paid'}
                          </td>
                        </tr>
                        <tr>
                          <td className="py-3.5 px-4 font-mono font-semibold whitespace-nowrap">QUO-0092</td>
                          <td className="py-3.5 px-4">Hawassa Industrial Park</td>
                          <td className="py-3.5 px-4 text-right font-mono tabular-nums whitespace-nowrap">10,833,000</td>
                          <td className="py-3.5 px-4 text-right font-semibold text-neutral-600 whitespace-nowrap">
                            {isAm ? 'የዋጋ ማቅረቢያ' : 'Price Quote'}
                          </td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                </div>
              )}

              {activeTab === 'finance' && (
                <div className="space-y-5">
                  <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-2 pb-4 border-b border-neutral-200">
                    <div>
                      <h3 className="font-display text-xl sm:text-2xl font-bold text-[#0A0A0A]">
                        {isAm ? 'የገንዘብ እና የባንክ ቀሪ ሂሳብ' : 'Cash, Bank & Daily Money'}
                      </h3>
                      <p className="text-sm sm:text-base text-neutral-600 mt-1">
                        {isAm
                          ? 'ባንክ ውስጥ ያለውን ገንዘብ፣ ከደንበኞች የሚሰበሰበውን እና ወጪዎችን በግልጽ ይመልከቱ።'
                          : 'See your bank cash, what customers owe you, and what you owe suppliers.'}
                      </p>
                    </div>
                    <Calculator className="w-5 h-5 text-neutral-500 shrink-0" aria-hidden="true" />
                  </div>

                  <div className="grid grid-cols-1 sm:grid-cols-3 gap-3.5">
                    <div className="bg-white border border-neutral-200 rounded-xl p-4 sm:p-5">
                      <p className="text-sm font-medium text-neutral-600">
                        {isAm ? 'ባንክ እና ጥሬ ገንዘብ' : 'Cash & Bank'}
                      </p>
                      <p className="mt-1.5 font-mono tabular-nums text-lg font-bold text-[#0A0A0A]">
                        18,940,250 {isAm ? 'ብር' : 'ETB'}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4 sm:p-5">
                      <p className="text-sm font-medium text-neutral-600">
                        {isAm ? 'ከደንበኞች የሚሰበሰብ' : 'Customers Owe Us'}
                      </p>
                      <p className="mt-1.5 font-mono tabular-nums text-lg font-bold text-[#0A0A0A]">
                        6,410,500 {isAm ? 'ብር' : 'ETB'}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4 sm:p-5">
                      <p className="text-sm font-medium text-neutral-600">
                        {isAm ? 'ለአቅራቢ የሚከፈል' : 'We Owe Suppliers'}
                      </p>
                      <p className="mt-1.5 font-mono tabular-nums text-lg font-bold text-[#0A0A0A]">
                        4,120,000 {isAm ? 'ብር' : 'ETB'}
                      </p>
                    </div>
                  </div>
                </div>
              )}

              {activeTab === 'reports' && (
                <div className="space-y-5">
                  <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-2 pb-4 border-b border-neutral-200">
                    <div>
                      <h3 className="font-display text-xl sm:text-2xl font-bold text-[#0A0A0A]">
                        {isAm ? 'ቀላል የንግድ ሪፖርቶች' : 'Simple Profit & Stock Reports'}
                      </h3>
                      <p className="text-sm sm:text-base text-neutral-600 mt-1">
                        {isAm
                          ? 'ሽያጭዎን፣ ትርፍዎን እና የክምችት ዝርዝርዎን በቀላሉ ይመልከቱ ወይም ያትሙ።'
                          : 'View clear monthly numbers or print clean summaries anytime.'}
                      </p>
                    </div>
                    <FileSpreadsheet className="w-5 h-5 text-neutral-500 shrink-0" aria-hidden="true" />
                  </div>

                  <div className="grid grid-cols-1 md:grid-cols-2 gap-4 text-sm sm:text-base">
                    <div className="bg-white border border-neutral-200 rounded-xl p-5 space-y-3">
                      <div className="flex items-center justify-between">
                        <span className="font-bold text-[#0A0A0A]">
                          {isAm ? 'የክምችት እና የሂሳብ ትክክለኛነት' : 'Stock & Money Match'}
                        </span>
                        <CheckCircle2 className="w-5 h-5 text-[#0A0A0A]" aria-hidden="true" />
                      </div>
                      <p className="text-neutral-600">
                        {isAm
                          ? 'መጋዘን ውስጥ ያለው እቃ ከገንዘብ መዝገብ ጋር በራሱ ይመጣጠናል።'
                          : 'Warehouse counts and money totals always stay matched automatically.'}
                      </p>
                    </div>

                    <div className="bg-white border border-neutral-200 rounded-xl p-5 space-y-2.5">
                      <p className="font-bold text-[#0A0A0A]">
                        {isAm ? 'ማውረድ የሚችሉት' : 'Ready to Print or Download'}
                      </p>
                      <ul className="space-y-2 text-neutral-700 text-sm sm:text-base">
                        <li className="py-1 border-b border-neutral-100">
                          {isAm ? '• የመጋዘን እቃዎች ዝርዝር' : '• Full Stock List'}
                        </li>
                        <li className="py-1 border-b border-neutral-100">
                          {isAm ? '• የወር ሽያጭ እና ትርፍ ማጠቃለያ' : '• Monthly Sales & Profit Summary'}
                        </li>
                        <li className="py-1">
                          {isAm ? '• የደንበኛ እዳ ዝርዝር' : '• Unpaid Customer Balances'}
                        </li>
                      </ul>
                    </div>
                  </div>
                </div>
              )}
            </div>
          </div>
        </motion.div>
      </div>
    </section>
  );
}
