export function BrandMark({ compact = false }: { compact?: boolean }) {
  return (
    <div className="inline-flex items-center gap-2.5 select-none">
      <img
        src="/app-icon.png"
        alt=""
        aria-hidden="true"
        width={24}
        height={24}
        className="h-6 w-6 shrink-0 rounded-[6px] object-cover ring-1 ring-black/10 dark:ring-white/15"
      />
      {!compact && (
        <span className="text-[15px] font-semibold tracking-[-0.02em] text-[var(--text-primary)]">
          ReaderPod
        </span>
      )}
    </div>
  );
}
