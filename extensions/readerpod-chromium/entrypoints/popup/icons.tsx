interface IconProps {
  class?: string;
}

export function IconCheck({ class: className = 'w-3.5 h-3.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.75"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M3.25 8.5 6.5 11.75 12.75 4.75" />
    </svg>
  );
}

export function IconLock({ class: className = 'w-3.5 h-3.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <rect x="3.25" y="7.25" width="9.5" height="6.5" rx="1.75" />
      <path d="M5.5 7.25V5.25a2.5 2.5 0 0 1 5 0v2" />
    </svg>
  );
}

export function IconArchive({ class: className = 'w-3.5 h-3.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <rect x="2" y="2.75" width="12" height="3" rx="0.9" />
      <path d="M3.25 5.75v6.5a1.5 1.5 0 0 0 1.5 1.5h6.5a1.5 1.5 0 0 0 1.5-1.5v-6.5" />
      <path d="M6.5 9h3" />
    </svg>
  );
}

export function IconCloudOff({ class: className = 'w-3.5 h-3.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M2.25 2.25 13.75 13.75" />
      <path d="M12.5 12.25H4.75a2.75 2.75 0 0 1-.4-5.47" />
      <path d="M6.5 4.2A3.75 3.75 0 0 1 11.7 6.8a2.5 2.5 0 0 1 2.05 3.4" />
    </svg>
  );
}

export function IconAlertCircle({ class: className = 'w-3.5 h-3.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <circle cx="8" cy="8" r="5.75" />
      <path d="M8 5.25v3.25" />
      <circle cx="8" cy="11" r="0.5" fill="currentColor" stroke="none" />
    </svg>
  );
}

export function IconArrowUpRight({ class: className = 'w-3 h-3' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M5 11 11 5" />
      <path d="M6 5h5v5" />
    </svg>
  );
}

export function IconSettings({ class: className = 'w-3.5 h-3.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.45"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <circle cx="8" cy="8" r="2.25" />
      <path d="M12.95 9.85a1.15 1.15 0 0 0 .23 1.27l.04.04a1.38 1.38 0 1 1-1.95 1.95l-.04-.04a1.15 1.15 0 0 0-1.27-.23 1.15 1.15 0 0 0-.7 1.05v.11a1.38 1.38 0 0 1-2.76 0v-.06a1.15 1.15 0 0 0-.75-1.05 1.15 1.15 0 0 0-1.27.23l-.04.04a1.38 1.38 0 1 1-1.95-1.95l.04-.04a1.15 1.15 0 0 0 .23-1.27 1.15 1.15 0 0 0-1.05-.7h-.11a1.38 1.38 0 0 1 0-2.76h.06a1.15 1.15 0 0 0 1.05-.75 1.15 1.15 0 0 0-.23-1.27l-.04-.04a1.38 1.38 0 1 1 1.95-1.95l.04.04a1.15 1.15 0 0 0 1.27.23h.05a1.15 1.15 0 0 0 .7-1.05v-.11a1.38 1.38 0 0 1 2.76 0v.06a1.15 1.15 0 0 0 .7 1.05 1.15 1.15 0 0 0 1.27-.23l.04-.04a1.38 1.38 0 1 1 1.95 1.95l-.04.04a1.15 1.15 0 0 0-.23 1.27v.05a1.15 1.15 0 0 0 1.05.7h.11a1.38 1.38 0 0 1 0 2.76h-.06a1.15 1.15 0 0 0-1.05.7Z" />
    </svg>
  );
}

export function IconArrowLeft({ class: className = 'w-3.5 h-3.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M12.5 8h-9" />
      <path d="M7.25 4.25 3.5 8l3.75 3.75" />
    </svg>
  );
}

export function IconArrowRight({ class: className = 'w-3.5 h-3.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M3.5 8h9" />
      <path d="M8.75 4.25 12.5 8l-3.75 3.75" />
    </svg>
  );
}

export function IconPlus({ class: className = 'w-3 h-3' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.75"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M8 3.5v9M3.5 8h9" />
    </svg>
  );
}

export function IconClose({ class: className = 'w-2.5 h-2.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M4.5 4.5l7 7M11.5 4.5l-7 7" />
    </svg>
  );
}

export function IconHighlighter({ class: className = 'w-3.5 h-3.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="m6.25 8.5 4.4-4.4a1.5 1.5 0 0 1 2.12 2.12l-4.4 4.4" />
      <path d="M8.37 10.62 6.25 8.5l-2.5 1.25-.75 2.5 1.75 1.75 2.5-.75 1.12-2.63Z" />
      <path d="M2.25 14h11.5" />
    </svg>
  );
}

export function IconPageCapture({ class: className = 'w-3.5 h-3.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M9.5 2.25H4.75a1.5 1.5 0 0 0-1.5 1.5v8.5a1.5 1.5 0 0 0 1.5 1.5h6.5a1.5 1.5 0 0 0 1.5-1.5V5.5L9.5 2.25Z" />
      <path d="M9.25 2.25V5.75h3.5" />
      <path d="M8 7.5v3.75" />
      <path d="M6.5 9.75 8 11.25l1.5-1.5" />
    </svg>
  );
}

export function IconPageFallback({ class: className = 'w-3 h-3' }: IconProps) {
  return (
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M9.5 2.25H4.75a1.5 1.5 0 0 0-1.5 1.5v8.5a1.5 1.5 0 0 0 1.5 1.5h6.5a1.5 1.5 0 0 0 1.5-1.5V5.5L9.5 2.25Z" />
      <path d="M9.25 2.25V5.75h3.5" />
      <path d="M5.75 8.5h4.5M5.75 11h3" />
    </svg>
  );
}
