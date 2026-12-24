interface IconProps {
  class?: string;
}

/**
 * Pure geometric checkmark (Cosmos / Apple HUD precision).
 * Uses lowercase SVG presentation attributes so Preact applies them verbatim.
 */
export function IconCheck({ class: className = 'w-[22px] h-[22px]' }: IconProps) {
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2.6"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M4.5 12.75 9.5 17.75 19.5 6.75" />
    </svg>
  );
}

/**
 * Pure geometric cross mark for pages that cannot be saved.
 */
export function IconCross({ class: className = 'w-[20px] h-[20px]' }: IconProps) {
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2.4"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M6.5 6.5 17.5 17.5M17.5 6.5 6.5 17.5" />
    </svg>
  );
}

/**
 * Sleek Matter-style monochrome tapered arc spinner.
 */
export function IconArcSpinner({ class: className = 'w-9 h-9' }: IconProps) {
  return (
    <svg
      viewBox="0 0 36 36"
      fill="none"
      aria-hidden="true"
      class={`${className} animate-spin`}
    >
      <defs>
        <linearGradient id="rp-arc-grad" x1="0%" y1="0%" x2="100%" y2="100%">
          <stop offset="0%" stop-color="currentColor" stop-opacity="0" />
          <stop offset="100%" stop-color="currentColor" stop-opacity="0.9" />
        </linearGradient>
      </defs>
      <circle
        cx="18"
        cy="18"
        r="14"
        stroke="url(#rp-arc-grad)"
        stroke-width="2.4"
        stroke-linecap="round"
        stroke-dasharray="62 28"
      />
    </svg>
  );
}
