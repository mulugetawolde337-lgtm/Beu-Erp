interface BrandLogoProps {
  size?: 'compact' | 'header' | 'sidebar' | 'splash';
  surface?: 'dark' | 'light';
  className?: string;
}

const ICON_SIZES: Record<NonNullable<BrandLogoProps['size']>, string> = {
  compact: 'h-7 w-7',
  header: 'h-9 w-9',
  sidebar: 'h-9 w-9',
  splash: 'h-16 w-16',
};

const TEXT_SIZES: Record<
  NonNullable<BrandLogoProps['size']>,
  { top: string; bottom: string }
> = {
  compact: { top: 'text-[13px]', bottom: 'text-[12px]' },
  header: { top: 'text-[15px]', bottom: 'text-[14px]' },
  sidebar: { top: 'text-[15px]', bottom: 'text-[14px]' },
  splash: { top: 'text-[26px]', bottom: 'text-[24px]' },
};

export function BrandLogo({
  size = 'header',
  surface = 'dark',
  className = '',
}: BrandLogoProps) {
  const beuTextClass = surface === 'dark' ? 'text-white' : 'text-[#0A0A0A]';
  const erpTextClass = surface === 'dark' ? 'text-[#FFC800]' : 'text-[#7A5900]';
  const barCutoutFill = surface === 'dark' ? '#0A0A0A' : '#141414';
  const textScale = TEXT_SIZES[size];

  return (
    <div
      className={`inline-flex items-center gap-2.5 select-none shrink-0 bg-transparent ${className}`}
      aria-label="BEU ERP"
    >
      <svg
        viewBox="0 0 128 112"
        className={`${ICON_SIZES[size]} shrink-0 overflow-visible`}
        role="img"
        aria-hidden="true"
      >
        {/* Main Hexagon Emblem */}
        <polygon
          points="30,30 74,30 94,64 74,98 30,98 10,64"
          fill="#FFC800"
          stroke="#FFC800"
          strokeWidth="6"
          strokeLinejoin="round"
        />
        {/* Three Ascending Enterprise Bars */}
        <rect x="29" y="65" width="11" height="19" rx="3.5" fill={barCutoutFill} />
        <rect x="46" y="54" width="11" height="30" rx="3.5" fill={barCutoutFill} />
        <rect x="63" y="42" width="11" height="42" rx="3.5" fill={barCutoutFill} />
        {/* Ascending Growth Micro-Hexagons */}
        <polygon
          points="84,18 93,18 97.5,25.5 93,33 84,33 79.5,25.5"
          fill="#FFC800"
        />
        <polygon
          points="102,11 108.5,11 111.75,16.5 108.5,22 102,22 98.75,16.5"
          fill="#FFC800"
        />
        <polygon
          points="115,6 119.5,6 121.75,9.8 119.5,13.6 115,13.6 112.75,9.8"
          fill="#FFC800"
        />
      </svg>

      <div className="flex flex-col leading-[0.95] font-display font-extrabold tracking-tight">
        <span className={`${textScale.top} ${beuTextClass}`}>BEU</span>
        <span className={`${textScale.bottom} ${erpTextClass} mt-0.5`}>ERP</span>
      </div>
    </div>
  );
}
