import { cn } from "@/lib/utils";

// The Icon Composer export already includes Apple's continuous corners and rim.
export const APP_ICON_URL = "/readerpod-icon.png";

export type LogoProps = {
  /** "light" for white grounds (dark wordmark), "dark" for dark grounds (white wordmark). The icon tile is the same in both. */
  tone?: "light" | "dark";
  className?: string;
};

/**
 * @ployComponent
 * @ployComponentId logo
 * @ployComponentType component
 * @ployComponentDescription ReaderPod logo: the real App Store app icon (black rounded tile with three white page shapes) plus the "ReaderPod" wordmark in the site’s heading font. tone light (dark wordmark, for white grounds) or dark (white wordmark, for dark grounds).
 * @ployComponentTags ui brand logo
 * @ployComponentStatus stable
 */
export function Logo({ tone = "light", className }: LogoProps) {
  const dark = tone === "dark";
  return (
    <span className={cn("logo inline-flex items-center gap-2.5", className)}>
      <img
        src={APP_ICON_URL}
        alt=""
        width={240}
        height={240}
        decoding="async"
        className="logo-icon block size-8 shrink-0"
      />
      <span
        className={cn(
          "logo-wordmark font-heading text-lg font-semibold tracking-[-0.02em]",
          dark ? "text-ploy-text-inverse" : "text-ploy-text-primary",
        )}
      >
        ReaderPod
      </span>
    </span>
  );
}
