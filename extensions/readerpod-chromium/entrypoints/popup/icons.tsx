interface IconProps {
  class?: string;
  filled?: boolean;
}

export function IconSettings({ class: className = 'w-[15px] h-[15px]' }: IconProps) {
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.9"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <circle cx="12" cy="12" r="3" />
      <path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1Z" />
    </svg>
  );
}

export function IconArrowLeft({ class: className = 'w-4 h-4' }: IconProps) {
  return (
    <svg
      viewBox="0 0 20 20"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.9"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M15.5 10h-11" />
      <path d="M9 5.5 4.5 10 9 14.5" />
    </svg>
  );
}

export function IconClose({ class: className = 'w-2.5 h-2.5' }: IconProps) {
  return (
    <svg
      viewBox="0 0 12 12"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.9"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M3 3l6 6M9 3 3 9" />
    </svg>
  );
}

export function IconCheck({ class: className = 'w-[18px] h-[18px]' }: IconProps) {
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="2.35"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M5 12.75 9.75 17.5 19 7.25" />
    </svg>
  );
}

export function IconTag({ class: className = 'w-[18px] h-[18px]', filled = false }: IconProps) {
  if (filled) {
    return (
      <svg viewBox="0 0 24 24" fill="none" aria-hidden="true" class={className}>
        <path
          fill="currentColor"
          fillRule="evenodd"
          clipRule="evenodd"
          d="M12.586 2.586A2 2 0 0 0 11.172 2H4a2 2 0 0 0-2 2v7.172a2 2 0 0 0 .586 1.414l8.704 8.704a2.426 2.426 0 0 0 3.42 0l6.58-6.58a2.426 2.426 0 0 0 0-3.42zM7.5 6a1.5 1.5 0 1 0 0 3 1.5 1.5 0 0 0 0-3z"
        />
      </svg>
    );
  }
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.85"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M12.586 2.586A2 2 0 0 0 11.172 2H4a2 2 0 0 0-2 2v7.172a2 2 0 0 0 .586 1.414l8.704 8.704a2.426 2.426 0 0 0 3.42 0l6.58-6.58a2.426 2.426 0 0 0 0-3.42z" />
      <circle cx="7.5" cy="7.5" r="1.25" fill="currentColor" stroke="none" />
    </svg>
  );
}

export function IconNote({ class: className = 'w-[18px] h-[18px]', filled = false }: IconProps) {
  if (filled) {
    return (
      <svg viewBox="0 0 24 24" fill="none" aria-hidden="true" class={className}>
        <path
          fill="currentColor"
          fillRule="evenodd"
          clipRule="evenodd"
          d="M6 3.5h12a3 3 0 0 1 3 3v8a3 3 0 0 1-3 3h-6.8l-3.7 2.9a.75.75 0 0 1-1.22-.58V17.5H6a3 3 0 0 1-3-3v-8a3 3 0 0 1 3-3Zm2.35 4.4a.85.85 0 1 0 0 1.7h7.3a.85.85 0 1 0 0-1.7h-7.3Zm0 3.5a.85.85 0 1 0 0 1.7h4.3a.85.85 0 1 0 0-1.7h-4.3Z"
        />
      </svg>
    );
  }
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.85"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M6 3.5h12a3 3 0 0 1 3 3v8a3 3 0 0 1-3 3h-6.8l-3.7 2.9a.75.75 0 0 1-1.22-.58V17.5H6a3 3 0 0 1-3-3v-8a3 3 0 0 1 3-3Z" />
      <path d="M8 8.75h8" />
      <path d="M8 12.25h5" />
    </svg>
  );
}

export function IconHighlighter({
  class: className = 'w-[18px] h-[18px]',
  filled = false,
}: IconProps) {
  if (filled) {
    return (
      <svg viewBox="0 0 24 24" fill="none" aria-hidden="true" class={className}>
        <path
          fill="currentColor"
          d="M15.15 3.65a1.9 1.9 0 0 1 2.69 0l2.51 2.51a1.9 1.9 0 0 1 0 2.69l-7.2 7.2-5.2-5.2 7.2-7.2Z"
        />
        <path
          fill="currentColor"
          d="M6.85 11.95 12.05 17.15 9.1 19.35a1.2 1.2 0 0 1-.72.24H4.5a.75.75 0 0 1-.75-.75v-2.75c0-.32.13-.63.36-.85l2.74-3.29Z"
        />
        <rect x="13" y="18.25" width="7" height="1.8" rx="0.9" fill="currentColor" />
      </svg>
    );
  }
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M15.15 3.85a1.85 1.85 0 0 1 2.62 0l2.38 2.38a1.85 1.85 0 0 1 0 2.62l-7.5 7.5-5-5 7.5-7.5Z" />
      <path d="m7.65 11.35-2.9 3.3a1 1 0 0 0-.25.66v3.19h3.65a1 1 0 0 0 .6-.2l3.9-2.95" />
      <path d="M13.5 19.25h6.25" />
    </svg>
  );
}

export function IconFullPage({ class: className = 'w-[18px] h-[18px]' }: IconProps) {
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.85"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <path d="M14.5 2.75H7a2.25 2.25 0 0 0-2.25 2.25v14A2.25 2.25 0 0 0 7 21.25h10a2.25 2.25 0 0 0 2.25-2.25V7.5L14.5 2.75Z" />
      <path d="M14 2.75V7.75h5" />
      <path d="M8.5 12.25h7" />
      <path d="M8.5 16h4.5" />
    </svg>
  );
}

export function IconArchive({
  class: className = 'w-[18px] h-[18px]',
  filled = false,
}: IconProps) {
  if (filled) {
    return (
      <svg viewBox="0 0 24 24" fill="none" aria-hidden="true" class={className}>
        <rect x="2.5" y="3.5" width="19" height="4.5" rx="1.5" fill="currentColor" />
        <path
          fill="currentColor"
          fillRule="evenodd"
          clipRule="evenodd"
          d="M4.25 9.5h15.5v8.75a2.25 2.25 0 0 1-2.25 2.25h-11a2.25 2.25 0 0 1-2.25-2.25V9.5Zm5.5 2.75a.85.85 0 1 0 0 1.7h4.5a.85.85 0 1 0 0-1.7h-4.5Z"
        />
      </svg>
    );
  }
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.85"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      class={className}
    >
      <rect x="2.75" y="3.75" width="18.5" height="4.5" rx="1.5" />
      <path d="M4.5 8.25v10a2 2 0 0 0 2 2h11a2 2 0 0 0 2-2v-10" />
      <path d="M9.5 12.75h5" />
    </svg>
  );
}
