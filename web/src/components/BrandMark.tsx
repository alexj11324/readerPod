export function BrandMark({ compact = false }: { compact?: boolean }) {
  return (
    <div className="inline-flex items-center gap-2.5 select-none">
      <svg
        width="24"
        height="24"
        viewBox="0 0 32 32"
        fill="none"
        aria-hidden="true"
        className="shrink-0"
      >
        <rect
          width="32"
          height="32"
          rx="8"
          className="fill-[#18181B] dark:fill-[#F4F4F5]"
        />
        <path
          d="M8.5 9.5C8.5 8.67157 9.17157 8 10 8H15.5C18.5376 8 21 10.4624 21 13.5C21 15.6543 19.7606 17.5194 17.9565 18.4202L21.75 23.25C22.138 23.7438 21.7863 24.5 21.1582 24.5H19.1243C18.7381 24.5 18.3736 24.3216 18.1369 24.0166L14.65 19.5H11.5V23.5C11.5 24.0523 11.0523 24.5 10.5 24.5H9.5C8.94772 24.5 8.5 24.0523 8.5 23.5V9.5ZM11.5 11V16.5H15.25C16.7688 16.5 18 15.2688 18 13.75C18 12.2312 16.7688 11 15.25 11H11.5Z"
          className="fill-[#FAFAFA] dark:fill-[#18181B]"
        />
        <circle cx="23.25" cy="10.25" r="2.25" fill="#EAB308" />
      </svg>
      {!compact && (
        <span className="text-[15px] font-semibold tracking-[-0.02em] text-[var(--text-primary)]">
          ReaderPod
        </span>
      )}
    </div>
  );
}
