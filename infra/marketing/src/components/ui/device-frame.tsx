import * as React from "react";
import { cn } from "@/lib/utils";

/**
 * Device frames for ReaderPod's own app UI, rendered in code.
 *
 * Why code frames: the owner picked the "Clean Canvas" painting, which shows
 * an iPad and iPhone running the app, and ReaderPod has no screen recordings
 * yet for the video-clip device kit. The screens are built from the app's
 * real UI patterns (Unread/Read segmented control, article rows, bottom tab
 * bar) so the page shows the product, not a stock picture.
 *
 * Scaling: each frame is an inline-size container and its screen sets
 * `font-size` in `cqw`, so everything inside sized in `em` scales with the
 * frame width, with no JavaScript and no layout shift.
 *
 * `cqw` on the frame element itself would resolve against an outer container
 * (or the viewport), so the bezel radius uses elliptical percentages that
 * match the frame's aspect ratio, and the screen is inset with `cqw` from
 * inside the frame.
 */

export type DeviceFrameProps = {
  children: React.ReactNode;
  className?: string;
  /** Screen background. Defaults to the app's grouped gray. */
  screenClassName?: string;
  /** Accessible description of what the screen shows. */
  label?: string;
};

/**
 * @ployComponent
 * @ployComponentId phone-frame
 * @ployComponentType component
 * @ployComponentDescription iPhone-style frame (near-black bezel, dynamic island) whose screen scales its em-sized children with the frame width (1em ≈ 16px at 390px wide). Width comes from className; height follows a 9:19.5 ratio.
 * @ployComponentTags ui device mockup app
 * @ployComponentStatus stable
 */
export function PhoneFrame({
  children,
  className,
  screenClassName,
  label,
}: DeviceFrameProps) {
  return (
    <div
      role={label ? "img" : undefined}
      aria-label={label}
      className={cn(
        "device-phone relative aspect-[9/19.5] rounded-[15%_/_6.92%] bg-ploy-background-inverse shadow-2xl shadow-ploy-text-primary/25 [container-type:inline-size]",
        className
      )}
    >
      <div
        className={cn(
          "absolute inset-[2.6cqw] overflow-hidden rounded-[12.6cqw] bg-ploy-background-secondary text-[4.1cqw] text-ploy-text-primary",
          screenClassName
        )}
      >
        <div
          aria-hidden="true"
          className="absolute left-1/2 top-[0.7em] z-20 h-[1.75em] w-[6.2em] -translate-x-1/2 rounded-full bg-ploy-background-inverse"
        />
        {children}
      </div>
    </div>
  );
}

/**
 * @ployComponent
 * @ployComponentId tablet-frame
 * @ployComponentType component
 * @ployComponentDescription iPad-style landscape frame (near-black bezel) whose screen scales em-sized children with the frame width (1em ≈ 15px at 1000px wide). Width comes from className; 4:3 ratio.
 * @ployComponentTags ui device mockup app
 * @ployComponentStatus stable
 */
export function TabletFrame({
  children,
  className,
  screenClassName,
  label,
}: DeviceFrameProps) {
  return (
    <div
      role={label ? "img" : undefined}
      aria-label={label}
      className={cn(
        "device-tablet relative aspect-[4/3] rounded-[3.4%_/_4.53%] bg-ploy-background-inverse shadow-2xl shadow-ploy-text-primary/20 [container-type:inline-size]",
        className
      )}
    >
      <div
        className={cn(
          "absolute inset-[1.5cqw] overflow-hidden rounded-[2cqw] bg-ploy-background-primary text-[1.5cqw] text-ploy-text-primary",
          screenClassName
        )}
      >
        {children}
      </div>
    </div>
  );
}

/** iOS status bar row (time, signal, battery) sized in em. */
export function StatusBar({ className }: { className?: string }) {
  return (
    <div
      aria-hidden="true"
      className={cn(
        "flex items-center justify-between px-[1.6em] pt-[0.85em] font-heading text-[0.9em] font-semibold",
        className
      )}
    >
      <span>9:41</span>
      <span className="flex items-center gap-[0.35em]">
        <span className="flex items-end gap-[0.12em]">
          {[0.35, 0.5, 0.65, 0.8].map((h) => (
            <span
              key={h}
              className="w-[0.2em] rounded-[0.05em] bg-current"
              style={{ height: `${h}em` }}
            />
          ))}
        </span>
        <span className="relative h-[0.75em] w-[1.6em] rounded-[0.25em] border-[0.09em] border-current p-[0.08em]">
          <span className="block h-full w-3/4 rounded-[0.12em] bg-current" />
        </span>
      </span>
    </div>
  );
}
