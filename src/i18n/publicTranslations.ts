import type { Language } from '../types/erp';

export const PUBLIC_TRANSLATIONS = {
  en: {
    languageLabel: 'Language',
    loadingSystem: 'Loading BEU ERP workspace...',
    installAppButton: 'Install App',
    installIosTitle: 'Install BEU ERP on iPhone / iPad',
    installIosDesc:
      'Tap the Share button in Safari, scroll down, and tap "Add to Home Screen" for full offline access.',
    close: 'Close',
    langShortAm: 'አማ',
    langShortEn: 'EN',
    heroKicker: 'Generator & Water Pump Trade ERP',
    heroTitle: 'Manage generator & water pump imports, stock, sales, and accounts in one place.',
    heroSubtitle:
      'Built for Ethiopian importers and equipment distributors: serial-number unit control, multi-currency landed cost in ETB, invoiced sales with warranty tracking, and double-entry accounting.',
    heroSignInCta: 'Sign In',
    heroRequestAccessCta: 'Request Access',
    heroTryDemoCta: 'Try Demo',
    featuresSectionTitle: 'Everything needed for equipment operations',
    featuresSectionSubtitle:
      'Six core operational modules designed for physical serial tracking, Ethiopian Birr accounting, and clear staff permissions.',
    featSerialTitle: 'Serial-Number Inventory',
    featSerialDesc:
      'Track every diesel generator and water pump unit from container arrival to warehouse transfer, reservation, sale, and service.',
    featImportTitle: 'Import & Landed Cost',
    featImportDesc:
      'Manage foreign currency purchase orders, letters of credit, freight, customs duty, clearing, and weighted unit cost allocation.',
    featSalesTitle: 'Sales with Warranty',
    featSalesDesc:
      'Create quotations and invoices locked to physical serial numbers, enforce credit limits, and start warranty terms on sale or delivery.',
    featDeliveryTitle: 'Delivery & Service',
    featDeliveryDesc:
      'Issue warehouse gate passes and delivery notes, track installation, scheduled maintenance hours, spare parts, and warranty claims.',
    featAccountingTitle: 'Accounting in ETB',
    featAccountingDesc:
      'Double-entry Chart of Accounts, immutable journal posting, monthly period locks, AR/AP aging, and trial balance reconciliation.',
    featReportsTitle: 'Operational Reports',
    featReportsDesc:
      'Export CSV ledgers, print inventory balances, review profit & loss statements, and verify warehouse-to-GL valuation parity.',
    howItWorksTitle: 'How It Works',
    howItWorksSubtitle: 'Controlled onboarding from request to daily warehouse and financial execution.',
    step1Title: '1. Request Authorized Access',
    step1Desc:
      'Staff members submit their name, contact number, and department role request through the verified access form.',
    step2Title: '2. Administrator Review & Approval',
    step2Desc:
      'A Super Administrator reviews requests with two-factor authentication, assigns the exact role, and shares temporary login credentials directly.',
    step3Title: '3. Sign In & Work by Role',
    step3Desc:
      'Staff sign in, set a personal password on first entry, and operate within strict department boundaries.',
    securitySectionTitle: 'Built for Accountability & Security',
    securitySectionSubtitle: 'Financial and inventory controls enforced at the database level.',
    secRbacTitle: 'Role-Based Access',
    secRbacDesc:
      'Seven dedicated roles isolate purchase costs, financial ledgers, and administrative controls from front-office views.',
    secAuditTitle: 'Tamper-Evident Audit Trail',
    secAuditDesc:
      'Every stock adjustment, invoice, price change, and approval is linked in an immutable hash-chained audit log.',
    secEncryptedTitle: 'Encrypted Data & Backups',
    secEncryptedDesc:
      'Sensitive phone and customer details are encrypted on the server with RSA-4096 + AES-256 encrypted backup exports.',
    secNoSharedTitle: 'No Shared Accounts',
    secNoSharedDesc:
      'Public sign-ups stay disabled. Every employee receives an individual account with forced initial password change and MFA protection for admins.',
    footerTagline: 'Equipment Inventory, Import Landed Cost & ETB Accounting Platform',
    footerContactLabel: 'Operations Contact',
    footerContactEmail: 'info@beuerp.et',
    footerContactPhone: '+251 11 000 0000',
    footerRights: 'BEU ERP · Addis Ababa, Ethiopia',
    pwaInstallHint: 'Install this app on Android or desktop for quick offline-ready workspace launch.',
  },
  am: {
    languageLabel: 'ቋንቋ',
    loadingSystem: 'የቢዩ ኢአርፒ ስርዓት በመጫን ላይ...',
    installAppButton: 'መተግበሪያውን ጫን',
    installIosTitle: 'BEU ERP በ iPhone / iPad ላይ ይጫኑ',
    installIosDesc:
      'በ Safari ውስጥ Share የሚለውን ይጫኑ እና ከመስመር ውጭ ለመጠቀም "Add to Home Screen" ይምረጡ።',
    close: 'ዝጋ',
    langShortAm: 'አማ',
    langShortEn: 'EN',
    heroKicker: 'የጀነሬተር እና የውሃ ፓምፕ ንግድ ERP',
    heroTitle: 'የጀነሬተር እና የውሃ ፓምፕ አስመጪ፣ ክምችት፣ ሽያጭ እና ሂሳብ በአንድ ቦታ ያስተዳድሩ።',
    heroSubtitle:
      'ለኢትዮጵያውያን አስመጪዎች እና አከፋፋዮች የተዘጋጀ፦ በሴሪያል ቁጥር ክትትል፣ የማስመጫ ወጪ በብር ስሌት፣ የሽያጭ ደረሰኝ ከዋስትና ክትትል ጋር እና ድርብ ሂሳብ አያያዝ።',
    heroSignInCta: 'ግባ',
    heroRequestAccessCta: 'መግቢያ ጠይቅ',
    heroTryDemoCta: 'ማሳያ ይሞክሩ',
    featuresSectionTitle: 'ለመሳሪያ ንግድ ስራ የሚያስፈልጉ ዋና ክፍሎች',
    featuresSectionSubtitle:
      'ለእያንዳንዱ መሳሪያ ሴሪያል ቁጥር፣ ለኢትዮጵያ ብር ሂሳብ አያያዝ እና ለሰራተኞች የስራ ድርሻ የተዘጋጁ ስድስት ዋና ክፍሎች።',
    featSerialTitle: 'የሴሪያል ቁጥር ክምችት',
    featSerialDesc:
      'እያንዳንዱን ናፍጣ ጀነሬተር እና የውሃ ፓምፕ ከኮንቴይነር ገቢ ጀምሮ እስከ መጋዘን ዝውውር፣ ሽያጭ እና ጥገና በልዩ ሴሪያል ቁጥር ይከታተሉ።',
    featImportTitle: 'አስመጪ እና የማስመጫ ወጪ',
    featImportDesc:
      'የውጭ ምንዛሬ ግዢ ትዕዛዞችን፣ LC፣ የመርከብ ጭነት፣ የጉምሩክ ቀረጥ እና የአንድ እቃ ጠቅላላ ወጪ ስሌትን ያስተዳድሩ።',
    featSalesTitle: 'ሽያጭ ከዋስትና ጋር',
    featSalesDesc:
      'ከእውነተኛ ሴሪያል ቁጥር ጋር የተያያዘ የዋጋ ማቅረቢያ እና ደረሰኝ ያውጡ፣ የብድር ገደብ ይቆጣጠሩ እና ዋስትና ይከታተሉ።',
    featDeliveryTitle: 'ርክክብ እና የጥገና አገልግሎት',
    featDeliveryDesc:
      'የመጋዘን መውጫ ደረሰኝ (Gate Pass) ያውጡ፣ የተከላ ስራን፣ የሰዓት መደበኛ ጥገናን እና የመለዋወጫ ወጪን ይመዝግቡ።',
    featAccountingTitle: 'የብር (ETB) ሂሳብ አያያዝ',
    featAccountingDesc:
      'የሂሳብ መደብ (COA)፣ የማይሰረዝ ጆርናል መዝገብ፣ የወር መዝጊያ ቁልፍ፣ የደንበኛ እና አቅራቢ እዳ ዕድሜ እና ሚዛን ማስታረቂያ።',
    featReportsTitle: 'የስራ እና ፋይናንስ ሪፖርቶች',
    featReportsDesc:
      'የCSV መዝገብ ያውርዱ፣ የክምችት እና የትርፍ/ኪሳራ ሪፖርት ያትሙ፣ እንዲሁም የመጋዘንና የሂሳብ ሚዛን ትክክለኛነትን ያረጋግጡ።',
    howItWorksTitle: 'ስርዓቱ እንዴት ይሰራል',
    howItWorksSubtitle: 'ከመግቢያ ጥያቄ እስከ ዕለታዊ የመጋዘን እና የሂሳብ ስራ ድረስ ቁጥጥር ያለው አሰራር።',
    step1Title: '1. የተፈቀደ መግቢያ ይጠይቁ',
    step1Desc:
      'ሰራተኞች ስማቸውን፣ ስልክ ቁጥራቸውን እና የሚፈልጉትን የስራ ክፍል በማረጋገጫ ቅጹ በኩል ያስገባሉ።',
    step2Title: '2. የአስተዳዳሪ ግምገማ እና ፈቃድ',
    step2Desc:
      'ዋና አስተዳዳሪ በባለሁለት ደረጃ ማረጋገጫ ጥያቄውን ገምግሞ ሚና ይሰጣል እና ጊዜያዊ መግቢያውን በስልክ ያጋራል።',
    step3Title: '3. በሚናዎ ይግቡ እና ይስሩ',
    step3Desc:
      'ሰራተኛው በመጀመሪያ መግቢያ የግል የይለፍ ቃል አዘጋጅቶ በተፈቀደለት የስራ ክፍል ወሰን ውስጥ ብቻ ይሰራል።',
    securitySectionTitle: 'ለተጠያቂነት እና ለደህንነት የተገነባ',
    securitySectionSubtitle: 'የፋይናንስ እና የክምችት ቁጥጥሮች በዳታቤዝ ደረጃ የተጠበቁ ናቸው።',
    secRbacTitle: 'በሚና የተገደበ ፈቃድ',
    secRbacDesc:
      'ሰባት የተለያዩ የስራ ሚናዎች የግዢ ዋጋን፣ የሂሳብ መዝገቦችን እና የአስተዳዳሪ ቁጥጥርን ከሌሎች ክፍሎች ይለያሉ።',
    secAuditTitle: 'የማይበላሽ የኦዲት መዝገብ',
    secAuditDesc:
      'እያንዳንዱ የክምችት እንቅስቃሴ፣ ደረሰኝ፣ የዋጋ ለውጥ እና ፈቃድ በሃሽ ሰንሰለት በተሳሰረ የኦዲት መዝገብ ይቀመጣል።',
    secEncryptedTitle: 'የተመሰጠረ መረጃ እና ምትኬ',
    secEncryptedDesc:
      'የስልክ እና የደንበኛ መረጃዎች በሰርቨር ላይ ይመሰጠራሉ፤ ምትኬዎችም በRSA-4096 + AES-256 ተመስጥረው ይቀመጣሉ።',
    secNoSharedTitle: 'የጋራ መግቢያ የለም',
    secNoSharedDesc:
      'በራስ መመዝገብ ዝግ ነው። እያንዳንዱ ሰራተኛ በመጀመሪያ ጊዜ የይለፍ ቃል መቀየር የሚጠይቅ የራሱ መለያ እና ለአስተዳዳሪ MFA አለው።',
    footerTagline: 'የመሳሪያ ክምችት፣ የማስመጫ ወጪ እና የብር ሂሳብ አስተዳደር ስርዓት',
    footerContactLabel: 'የስራ ግንኙነት',
    footerContactEmail: 'info@beuerp.et',
    footerContactPhone: '+251 11 000 0000',
    footerRights: 'BEU ERP · አዲስ አበባ፣ ኢትዮጵያ',
    pwaInstallHint: 'በአንድሮይድ ወይም በኮምፒውተር ላይ በፍጥነት ለመክፈት መተግበሪያውን መጫን ይችላሉ።',
  },
} as const;

export type PublicTranslationKey = keyof typeof PUBLIC_TRANSLATIONS.en;

export function tPublic(lang: Language, key: PublicTranslationKey): string {
  return PUBLIC_TRANSLATIONS[lang][key] ?? PUBLIC_TRANSLATIONS.en[key];
}
