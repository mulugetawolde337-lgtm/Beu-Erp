import type { Language } from '../types/erp';

export const PUBLIC_CAPABILITY_BULLETS = {
  en: {
    featSerialBullets: [
      'Product & technical specification identification',
      'Complete serial-number movement history',
      'Warehouse bay & location assignment',
      'Real-time stock status & availability',
      'Inter-warehouse transfers & audit trails',
      'Customer unit reservations with expiry',
      'Linked sales & invoice history',
      'Post-sale warranty status tracking',
    ],
    featImportBullets: [
      'Supplier purchase orders (USD, EUR, CNY, AED)',
      'Foreign currency purchasing & FX rate tracking',
      'Letter of credit (LC) tracking & expiry alerts',
      'Shipping, freight & customs clearance costs',
      'Allocated import expenses per shipment',
      'Weighted unit landed-cost calculations in ETB',
    ],
    featSalesBullets: [
      'Corporate & individual customer records with TIN',
      'Structured quotations convertible to invoices',
      'Serial-locked sales invoices & credit notes',
      'Customer credit limit checks & aging balances',
      'Partial and full payment tracking in ETB',
      'Delivery documentation & warranty start rules',
    ],
    featDeliveryBullets: [
      'Serial-verified stock receiving',
      'Warehouse transfers & stock adjustments',
      'Authorized warehouse gate passes',
      'Delivery notes & handover tracking',
      'Installation & commissioning records',
      'Scheduled maintenance & warranty claims',
    ],
    featAccountingBullets: [
      'Structured Chart of Accounts (COA)',
      'General Ledger & automated journal entries',
      'Manual journal entries & audit reversals',
      'Accounts Receivable & Accounts Payable aging',
      'Cash & bank account reconciliation',
      'Balance Sheet, P&L & Trial Balance in ETB',
    ],
    featReportsBullets: [
      'Weighted inventory valuation reports',
      'Chronological stock movement logs',
      'Sales performance by model & salesperson',
      'Profit & loss statements in ETB',
      'Receivables & payables aging schedules',
      'Print-ready warehouse reports & CSV exports',
    ],
  },
  am: {
    featSerialBullets: [
      'የምርት እና የቴክኒክ መለያ መረጃ',
      'ሙሉ የሴሪያል ቁጥር እንቅስቃሴ ታሪክ',
      'የመጋዘን እና የቦታ ምደባ',
      'ቀጥተኛ የክምችት ሁኔታ እና ዝግጁነት',
      'የመጋዘን-ለመጋዘን ዝውውር እና ቁጥጥር',
      'ጊዜያዊ የደንበኛ ዕቃ ማስያዝ (Reservation)',
      'ከሽያጭ እና ደረሰኝ ታሪክ ጋር የተሳሰረ',
      'ከሽያጭ በኋላ የዋስትና ክትትል',
    ],
    featImportBullets: [
      'የአቅራቢ ግዢ ትዕዛዞች (USD, EUR, CNY, AED)',
      'የውጭ ምንዛሬ ግዢ እና የምንዛሬ ተመን ክትትል',
      'የLC (Letter of Credit) ክትትል እና ማንቂያ',
      'የጭነት እና የጉምሩክ ማጽጃ ወጪዎች',
      'በእያንዳንዱ ጭነት ላይ የተከፋፈሉ ወጪዎች',
      'የአንድ ክፍል ጠቅላላ የብር (Landed Cost) ስሌት',
    ],
    featSalesBullets: [
      'የደንበኛ መዝገብ እና የTIN ቁጥር አያያዝ',
      'ወደ ደረሰኝ የሚቀየሩ የዋጋ ማቅረቢያዎች',
      'ከሴሪያል ቁጥር ጋር የተሳሰሩ ደረሰኞች',
      'የደንበኛ የብድር ገደብ እና የእዳ ቁጥጥር',
      'ሙሉ እና ከፊል የክፍያ መዝገብ በብር',
      'የርክክብ ሰነዶች እና የዋስትና መረጃ',
    ],
    featDeliveryBullets: [
      'በሴሪያል ቁጥር የተረጋገጠ የክምችት ገቢ',
      'የመጋዘን ዝውውር እና የክምችት ማስተካከያ',
      'የተፈቀደ የመጋዘን መውጫ (Gate Pass)',
      'የርክክብ እና የመላኪያ መዝገቦች',
      'የተከላ እና የፍተሻ መረጃዎች',
      'የጥገና እና የዋስትና ጥያቄ አያያዝ',
    ],
    featAccountingBullets: [
      'የሂሳብ መደብ (Chart of Accounts)',
      'ዋና መዝገብ (General Ledger) እና ጆርናሎች',
      'የማስተካከያ ጆርናል እና የመቀልበስ ስርዓት',
      'የሚሰበሰብ (AR) እና የሚከፈል (AP) ሂሳብ',
      'የጥሬ ገንዘብ እና የባንክ ሂሳብ ማስታረቂያ',
      'የብር የሂሳብ መግለጫዎች እና Trial Balance',
    ],
    featReportsBullets: [
      'የክምችት ዋጋ ግምገማ ሪፖርት',
      'የክምችት እንቅስቃሴ ታሪክ',
      'በሞዴል እና በሻጭ የሽያጭ አፈጻጸም',
      'የትርፍ እና ኪሳራ መግለጫ በብር',
      'የደንበኛ እና አቅራቢ እዳ ሪፖርት',
      'ለህትመት ዝግጁ መግለጫዎች እና CSV መውጫ',
    ],
  },
} as const;

export const PUBLIC_TRANSLATIONS = {
  en: {
    languageLabel: 'Language',
    loadingSystem: 'Loading BEU ERP workspace...',
    installAppButton: 'Install App',
    installIosTitle: 'Install BEU ERP on iPhone / iPad',
    installIosDesc:
      'Tap the Share button in Safari, scroll down, and tap "Add to Home Screen" for quick access.',
    close: 'Close',
    langShortAm: 'አማ',
    langShortEn: 'EN',

    // Navigation
    navHome: 'Home',
    navPlatform: 'Preview',
    navFeatures: 'Features',
    navHowItWorks: 'How It Works',
    navSecurity: 'Safety',
    navContact: 'Contact',
    navOpenMenu: 'Open navigation menu',
    navCloseMenu: 'Close navigation menu',

    // Hero
    heroKicker: 'Industrial Business Management System',
    heroTitle: 'Complete Control of Your Industrial Business.',
    heroSubtitle:
      'Manage your stock, orders, sales, money, and staff in one simple place.',
    heroSignInCta: 'Sign In',
    heroRequestAccessCta: 'Request Access',
    heroExploreCta: 'Explore the Platform',
    heroTryDemoCta: 'Try Demo',
    heroScrollHint: 'Scroll to explore',
    heroTrustNote: 'Addis Ababa, Ethiopia · Developed by BEU Tech',
    heroPanelTitle: 'All-in-One Business System',
    heroPanelItem1Label: 'Stock Tracking',
    heroPanelItem1Value: 'Know every item by serial number',
    heroPanelItem2Label: 'Imports & Costs',
    heroPanelItem2Value: 'See your true landed cost in Birr',
    heroPanelItem3Label: 'Sales & Money',
    heroPanelItem3Value: 'Invoices, payments, and cash balance',
    heroPanelItem4Label: 'Staff Access',
    heroPanelItem4Value: 'Each worker sees only their job',

    // Capabilities
    featuresEyebrow: 'What It Does',
    featuresSectionTitle: 'Everything You Need to Run Your Business.',
    featuresSectionSubtitle:
      'Built for Ethiopian businesses—easy tools for your warehouse, sales team, and finance office.',

    featSerialTag: '01 · Stock Control',
    featSerialTitle: 'Always know what is in your warehouse.',
    featSerialDesc:
      'Follow every item by its serial number, see which warehouse it sits in, and know what is ready to sell.',

    featImportTag: '02 · Buying & Imports',
    featImportTitle: 'Track every shipment and real cost.',
    featImportDesc:
      'Put supplier prices, shipping, and customs costs in one place so you always know your true unit cost in Birr.',

    featSalesTag: '03 · Sales & Customers',
    featSalesTitle: 'Send quotes, make invoices, and track payments.',
    featSalesDesc:
      'Give customers clear price quotes, create VAT invoices fast, and see who paid and who still owes.',

    featDeliveryTag: '04 · Delivery & Service',
    featDeliveryTitle: 'Easy delivery and after-sales care.',
    featDeliveryDesc:
      'Print warehouse exit passes and delivery notes, and keep clean records of installations and warranty service.',

    featAccountingTag: '05 · Money & Accounts',
    featAccountingTitle: 'Clear income, expenses, and cash records.',
    featAccountingDesc:
      'Keep track of cash, bank balances, customer credits, and daily expenses in Ethiopian Birr without messy spreadsheets.',

    featReportsTag: '06 · Simple Reports',
    featReportsTitle: 'See your profit and stock value in seconds.',
    featReportsDesc:
      'Check daily sales, remaining stock, and clear profit summaries anytime on your phone or computer.',

    // Product Showcase
    showcaseEyebrow: 'See How It Looks',
    showcaseTitle: 'Simple, Clear Screens for Every Team.',
    showcaseSubtitle:
      'Click any tab below to preview how managers, storekeepers, sales staff, and accountants use BEU ERP.',
    showcasePreviewNote: 'Simple Interactive Preview',
    showcaseTabDashboard: 'Overview',
    showcaseTabInventory: 'Stock',
    showcaseTabImports: 'Imports',
    showcaseTabSales: 'Sales',
    showcaseTabFinance: 'Money',
    showcaseTabReports: 'Reports',

    // How It Works
    howItWorksEyebrow: 'Getting Started',
    howItWorksTitle: 'How It Works',
    howItWorksSubtitle:
      'Three simple steps to get your team started safely.',
    step1Code: 'Step 01',
    step1Title: 'Ask for Access',
    step1Desc:
      'Fill out the short access form with your name, phone number, and your role at the company.',
    step2Code: 'Step 02',
    step2Title: 'Admin Approves',
    step2Desc:
      'Your company administrator reviews your request and turns on your personal account.',
    step3Code: 'Step 03',
    step3Title: 'Start Working',
    step3Desc:
      'Sign in from phone or computer and use only the screens made for your daily job.',

    // Security Section
    securityEyebrow: 'Safe & Organized',
    securitySectionTitle: 'Every Person Sees Only What They Need.',
    securitySectionSubtitle:
      'Keep your prices, cash records, and stock safe with clear rules for every staff member.',
    secItem1Title: 'Right Access for Each Job',
    secItem1Desc:
      'Sales staff see sales and stock. Warehouse staff see deliveries. Only managers and finance see costs and profits.',
    secItem2Title: 'Approved Team Members Only',
    secItem2Desc:
      'Nobody can sign up on their own. Only staff approved by the administrator can enter the system.',
    secItem3Title: 'Clear History of Every Change',
    secItem3Desc:
      'Whenever someone adds stock, edits a price, or makes an invoice, the system records who did it and when.',
    secItem4Title: 'Safe Backups Anytime',
    secItem4Desc:
      'Administrators can save safe copies of all business data and restore them cleanly whenever needed.',
    secItem5Title: 'Clear Activity Log',
    secItem5Desc: 'Every stock move and sale is recorded with name and time.',
    secItem6Title: 'No Duplicate Serials',
    secItem6Desc: 'The system stops mistakes like selling the same serial item twice.',
    secItem7Title: 'Accurate Birr Totals',
    secItem7Desc: 'Sales, VAT, and expenses add up cleanly with zero manual math errors.',
    secItem8Title: 'Easy Data Backup',
    secItem8Desc: 'Download safe backups and export clean spreadsheets anytime.',
    secRoleMatrixTitle: 'Simple Team Roles',
    secRoleMatrixSubtitle: 'Each department gets clean screens built for their work.',

    // Final CTA
    ctaEyebrow: 'Get Started',
    ctaTitle: 'Bring Your Whole Business Into One Place.',
    ctaSubtitle:
      'Keep your stock, sales, and accounts clear and simple with BEU ERP.',
    ctaPrimaryButton: 'Request Access',
    ctaDeveloperLink: 'Developed by BEU Tech',

    // Footer
    footerDescription:
      'A simple, all-in-one business management system for importers and equipment sellers in Ethiopia.',
    footerProductHeading: 'Links',
    footerDeveloperHeading: 'Developer',
    footerDevelopedBy: 'Designed and developed by BEU Tech.',
    footerLocation: 'Addis Ababa, Ethiopia',
    footerWebsiteLabel: 'beutech.com.et',
    footerRights: 'BEU ERP · Addis Ababa, Ethiopia',
    footerCopyright: '© 2026 BEU ERP · Developed by BEU Tech.',
    pwaInstallHint:
      'Install BEU ERP on your phone or computer for one-tap access.',
  },
  am: {
    languageLabel: 'ቋንቋ',
    loadingSystem: 'የቢዩ ኢአርፒ ስርዓት በመጫን ላይ...',
    installAppButton: 'መተግበሪያውን ጫን',
    installIosTitle: 'BEU ERP በ iPhone / iPad ላይ ይጫኑ',
    installIosDesc:
      'በ Safari ውስጥ Share የሚለውን ይጫኑ እና "Add to Home Screen" የሚለውን ይምረጡ።',
    close: 'ዝጋ',
    langShortAm: 'አማ',
    langShortEn: 'EN',

    // Navigation
    navHome: 'መነሻ',
    navPlatform: 'እይታ',
    navFeatures: 'ጥቅሞች',
    navHowItWorks: 'አሰራር',
    navSecurity: 'ደህንነት',
    navContact: 'ግንኙነት',
    navOpenMenu: 'ምናሌ ክፈት',
    navCloseMenu: 'ምናሌ ዝጋ',

    // Hero
    heroKicker: 'የኢንዱስትሪ ንግድ አስተዳደር ስርዓት',
    heroTitle: 'የንግድ ስራዎን በአንድ ቦታ ሙሉ በሙሉ ይቆጣጠሩ።',
    heroSubtitle:
      'ክምችትዎን፣ ግዢዎን፣ ሽያጭዎን፣ ገንዘብዎን እና ሰራተኞችዎን በአንድ ቀላል ቦታ ያስተዳድሩ።',
    heroSignInCta: 'ግባ',
    heroRequestAccessCta: 'መግቢያ ጠይቅ',
    heroExploreCta: 'መድረኩን ይመልከቱ',
    heroTryDemoCta: 'ማሳያ ይሞክሩ',
    heroScrollHint: 'ወደ ታች ይመልከቱ',
    heroTrustNote: 'አዲስ አበባ፣ ኢትዮጵያ · በ BEU Tech የበለጸገ',
    heroPanelTitle: 'ሁሉም በአንድ የንግድ ስርዓት',
    heroPanelItem1Label: 'የክምችት ቁጥጥር',
    heroPanelItem1Value: 'እያንዳንዱን እቃ በመለያ ቁጥሩ ይወቁ',
    heroPanelItem2Label: 'ግዢ እና ወጪ',
    heroPanelItem2Value: 'ትክክለኛ የእቃ ወጪን በብር ይሰሉ',
    heroPanelItem3Label: 'ሽያጭ እና ገንዘብ',
    heroPanelItem3Value: 'ደረሰኝ፣ ክፍያ እና የቀሪ ገንዘብ ቁጥጥር',
    heroPanelItem4Label: 'የሰራተኛ ፈቃድ',
    heroPanelItem4Value: 'እያንዳንዱ ሰራተኛ የራሱን ስራ ብቻ ያያል',

    // Capabilities
    featuresEyebrow: 'ስርዓቱ ምን ይሰራል',
    featuresSectionTitle: 'ንግድዎን ለመምራት የሚያስፈልግዎ ሁሉ።',
    featuresSectionSubtitle:
      'በኢትዮጵያ ላሉ ድርጅቶች የተዘጋጀ—ለመጋዘን፣ ለሽያጭ እና ለሂሳብ ስራ ቀላል እና ግልጽ።',

    featSerialTag: '01 · የክምችት ቁጥጥር',
    featSerialTitle: 'መጋዘንዎ ውስጥ ምን እንዳለ ሁልጊዜ ይወቁ።',
    featSerialDesc:
      'እያንዳንዱን እቃ በመለያ ቁጥሩ ይከታተሉ፣ የትኛው መጋዘን ውስጥ እንዳለ እና ለሽያጭ ዝግጁ መሆኑን በቀላሉ ይመልከቱ።',

    featImportTag: '02 · ግዢ እና ማስመጣት',
    featImportTitle: 'እያንዳንዱን ጭነት እና ትክክለኛ ወጪ ይከታተሉ።',
    featImportDesc:
      'የአቅራቢ ዋጋን፣ የጭነት እና የጉምሩክ ወጪዎችን አንድ ላይ በመመዝገብ የእያንዳንዱን እቃ ትክክለኛ ዋጋ በብር ይወቁ።',

    featSalesTag: '03 · ሽያጭ እና ደንበኞች',
    featSalesTitle: 'ዋጋ ይስጡ፣ ደረሰኝ ያውጡ፣ ክፍያን ይከታተሉ።',
    featSalesDesc:
      'ለደንበኞች ግልጽ የዋጋ ማቅረቢያ ይስጡ፣ በፍጥነት ደረሰኝ ያውጡ እና የከፈለውንና ቀሪውን እዳ በቀላሉ ይከታተሉ።',

    featDeliveryTag: '04 · ርክክብ እና ጥገና',
    featDeliveryTitle: 'ቀላል የርክክብ እና ከሽያጭ በኋላ አገልግሎት።',
    featDeliveryDesc:
      'የመጋዘን መውጫ እና የርክክብ ወረቀት ያውጡ፤ የተከላ እና የዋስትና ጥገና መረጃን በስርዓት ያስቀምጡ።',

    featAccountingTag: '05 · ገንዘብ እና ሂሳብ',
    featAccountingTitle: 'ገቢን፣ ወጪን እና የባንክ ሂሳብን በግልጽ ይያዙ።',
    featAccountingDesc:
      'ጥሬ ገንዘብን፣ የባንክ ቀሪ ሂሳብን፣ የደንበኛ እዳን እና የዕለት ወጪዎችን በብር ያለ ውስብስብ ስሌት ይከታተሉ።',

    featReportsTag: '06 · ቀላል ሪፖርቶች',
    featReportsTitle: 'ትርፍዎን እና የክምችት ዋጋዎን በሰከንዶች ውስጥ ይመልከቱ።',
    featReportsDesc:
      'የዕለት ሽያጭን፣ የመጋዘን ቀሪ ክምችትን እና የትርፍ ማጠቃለያን በስልክ ወይም በኮምፒውተር በማንኛውም ሰዓት ይመልከቱ።',

    // Product Showcase
    showcaseEyebrow: 'ስርዓቱ እንዴት ይታያል',
    showcaseTitle: 'ለእያንዳንዱ ቡድን ቀላል እና ግልጽ ገጾች።',
    showcaseSubtitle:
      'ስራ አስኪያጆች፣ የመጋዘን ሰራተኞች፣ ሻጮች እና የሂሳብ ባለሙያዎች እንዴት እንደሚጠቀሙበት ከታች ይመልከቱ።',
    showcasePreviewNote: 'የስርዓቱ ቀላል ማሳያ',
    showcaseTabDashboard: 'አጠቃላይ እይታ',
    showcaseTabInventory: 'ክምችት',
    showcaseTabImports: 'ማስመጫ',
    showcaseTabSales: 'ሽያጭ',
    showcaseTabFinance: 'ገንዘብ',
    showcaseTabReports: 'ሪፖርቶች',

    // How It Works
    howItWorksEyebrow: 'ለመጀመር',
    howItWorksTitle: 'ስርዓቱ እንዴት ይሰራል',
    howItWorksSubtitle:
      'ቡድንዎን በደህንነት ለማስጀመር ሶስት ቀላል ደረጃዎች።',
    step1Code: 'ደረጃ 01',
    step1Title: 'መግቢያ ይጠይቁ',
    step1Desc:
      'ስምዎን፣ ስልክ ቁጥርዎን እና የስራ ድርሻዎን በአጭር ቅጽ ውስጥ ያስገቡ።',
    step2Code: 'ደረጃ 02',
    step2Title: 'አስተዳዳሪ ያጸድቃል',
    step2Desc:
      'የድርጅቱ አስተዳዳሪ ጥያቄዎን አይቶ የግል መለያዎን ይከፍትልዎታል።',
    step3Code: 'ደረጃ 03',
    step3Title: 'ስራዎን ይጀምሩ',
    step3Desc:
      'በስልክ ወይም በኮምፒውተር ገብተው ለዕለት ስራዎ የተዘጋጁትን ገጾች ብቻ ይጠቀሙ።',

    // Security Section
    securityEyebrow: 'ደህንነቱ የተጠበቀ እና የተደራጀ',
    securitySectionTitle: 'እያንዳንዱ ሰው የሚያስፈልገውን ብቻ ያያል።',
    securitySectionSubtitle:
      'ለእያንዳንዱ ሰራተኛ ግልጽ ድንበር በመስጠት ዋጋዎን፣ ገንዘብዎን እና ክምችትዎን ይጠብቁ።',
    secItem1Title: 'ለእያንዳንዱ ስራ ትክክለኛ ፈቃድ',
    secItem1Desc:
      'ሻጮች ሽያጭን እና ክምችትን ያያሉ። የመጋዘን ሰራተኞች ርክክብን ያያሉ። ወጪና ትርፍን ስራ አስኪያጅና ሂሳብ ክፍል ብቻ ያያሉ።',
    secItem2Title: 'የተፈቀደላቸው ሰራተኞች ብቻ',
    secItem2Desc:
      'ማንም በራሱ መመዝገብ አይችልም። አስተዳዳሪው የፈቀደላቸው ሰራተኞች ብቻ ወደ ስርዓቱ ይገባሉ።',
    secItem3Title: 'የእያንዳንዱ ለውጥ ግልጽ ታሪክ',
    secItem3Desc:
      'ማንም ሰው እቃ ሲያስገባ፣ ዋጋ ሲቀይር ወይም ደረሰኝ ሲያወጣ ማን እና መቼ እንዳደረገው ይመዘገባል።',
    secItem4Title: 'አስተማማኝ ምትኬ በማንኛውም ጊዜ',
    secItem4Desc:
      'አስተዳዳሪዎች የድርጅቱን ሙሉ መረጃ በምትኬ ማስቀመጥ እና አስፈላጊ ሲሆን በቀላሉ መመለስ ይችላሉ።',
    secItem5Title: 'ግልጽ የእንቅስቃሴ መዝገብ',
    secItem5Desc: 'እያንዳንዱ የክምችት እና የሽያጭ እንቅስቃሴ በስምና በሰዓት ይቀመጣል።',
    secItem6Title: 'የስህተት መከላከያ',
    secItem6Desc: 'አንድ መለያ ቁጥር በስህተት ሁለት ጊዜ እንዳይሸጥ ስርዓቱ ይጠብቃል።',
    secItem7Title: 'ትክክለኛ የብር ድምር',
    secItem7Desc: 'ሽያጭ፣ ቫት እና ወጪዎች ያለ ስሌት ስህተት በቀጥታ ይደመራሉ።',
    secItem8Title: 'ቀላል የመረጃ ምትኬ',
    secItem8Desc: 'መረጃዎችን በማንኛውም ጊዜ በምትኬ ማውረድ እና ማስቀመጥ ይቻላል።',
    secRoleMatrixTitle: 'የቡድን ስራ ክፍፍል',
    secRoleMatrixSubtitle: 'እያንዳንዱ የስራ ክፍል ለስራው የተዘጋጀ ቀላል ገጽ አለው።',

    // Final CTA
    ctaEyebrow: 'ይጀምሩ',
    ctaTitle: 'ሙሉ ንግድዎን በአንድ ቦታ ያዋህዱ።',
    ctaSubtitle:
      'ክምችትዎን፣ ሽያጭዎን እና ሂሳብዎን በBEU ERP ቀላል እና ግልጽ ያድርጉት።',
    ctaPrimaryButton: 'መግቢያ ጠይቅ',
    ctaDeveloperLink: 'በ BEU Tech የበለጸገ',

    // Footer
    footerDescription:
      'በኢትዮጵያ ለአስመጪዎች እና ለመሳሪያ አከፋፋዮች የተዘጋጀ ቀላል እና ሁሉን አቀፍ የንግድ አስተዳደር ስርዓት።',
    footerProductHeading: 'ገጾች',
    footerDeveloperHeading: 'ገንቢ ድርጅት',
    footerDevelopedBy: 'በ BEU Tech የተነደፈ እና የበለጸገ።',
    footerLocation: 'አዲስ አበባ፣ ኢትዮጵያ',
    footerWebsiteLabel: 'beutech.com.et',
    footerRights: 'BEU ERP · አዲስ አበባ፣ ኢትዮጵያ',
    footerCopyright: '© 2026 BEU ERP · በ BEU Tech የበለጸገ።',
    pwaInstallHint:
      'በስልክ ወይም በኮምፒውተር በአንድ ንክኪ ለመክፈት BEU ERPን ይጫኑ።',
  },
} as const;

export type PublicTranslationKey = keyof typeof PUBLIC_TRANSLATIONS.en;

export function tPublic(lang: Language, key: PublicTranslationKey): string {
  return PUBLIC_TRANSLATIONS[lang][key] ?? PUBLIC_TRANSLATIONS.en[key];
}

export function tPublicList(
  lang: Language,
  key: keyof typeof PUBLIC_CAPABILITY_BULLETS.en,
): readonly string[] {
  return PUBLIC_CAPABILITY_BULLETS[lang][key] ?? PUBLIC_CAPABILITY_BULLETS.en[key];
}
