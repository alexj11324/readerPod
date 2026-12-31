import type { ComponentPropsWithoutRef } from "react";

// Screens are exported with Apple's iPhone 18 Pro Black portrait bezel already in place.
export function Phone({
  screen,
  alt,
  className,
  ...source
}: {
  screen: string;
  alt: string;
  className?: string;
} & Pick<
  ComponentPropsWithoutRef<"img">,
  "srcSet" | "sizes" | "fetchPriority" | "loading"
>) {
  return (
    <img
      src={`/screens/${screen}.webp`}
      alt={alt}
      width={900}
      height={1840}
      className={className}
      {...source}
    />
  );
}
