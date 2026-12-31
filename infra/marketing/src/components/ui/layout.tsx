import * as React from "react";
import { cva, type VariantProps } from "class-variance-authority";
import { cn } from "@/lib/utils";

const containerVariants = cva("mx-auto w-full px-5 sm:px-8", {
  variants: {
    width: {
      /** Page width: bento grids, nav, footer. */
      wide: "max-w-[76rem]",
      /** Reading width: FAQ and prose. */
      narrow: "max-w-[52rem]",
    },
  },
  defaultVariants: { width: "wide" },
});

export type ContainerProps = React.HTMLAttributes<HTMLDivElement> &
  VariantProps<typeof containerVariants>;

/**
 * @ployComponent
 * @ployComponentId container
 * @ployComponentType component
 * @ployComponentDescription Centered content column. width: wide (76rem, default) or narrow (52rem). Includes responsive side padding.
 * @ployComponentTags ui layout container
 * @ployComponentStatus stable
 */
export function Container({ width, className, ...props }: ContainerProps) {
  return <div className={cn(containerVariants({ width }), className)} {...props} />;
}

const sectionVariants = cva("relative w-full", {
  variants: {
    spacing: {
      default: "py-20 sm:py-28",
      tight: "py-14 sm:py-20",
      none: "",
    },
    ground: {
      primary: "bg-ploy-background-primary text-ploy-text-primary",
      secondary: "bg-ploy-background-secondary text-ploy-text-primary",
      inverse: "bg-ploy-background-inverse text-ploy-text-inverse",
    },
  },
  defaultVariants: { spacing: "default", ground: "primary" },
});

export type SectionProps = React.HTMLAttributes<HTMLElement> &
  VariantProps<typeof sectionVariants>;

/**
 * @ployComponent
 * @ployComponentId section
 * @ployComponentType component
 * @ployComponentDescription Page section wrapper with vertical rhythm (default/tight/none) and ground (primary white, secondary #F5F5F7, inverse near-black). Forwards ref for GSAP scopes.
 * @ployComponentTags ui layout section
 * @ployComponentStatus stable
 */
export const Section = React.forwardRef<HTMLElement, SectionProps>(
  function Section({ spacing, ground, className, ...props }, ref) {
    return (
      <section
        ref={ref}
        className={cn(sectionVariants({ spacing, ground }), className)}
        {...props}
      />
    );
  }
);

const cardVariants = cva("relative overflow-clip rounded-card", {
  variants: {
    surface: {
      /** Apple-style soft gray bento card, no border. */
      soft: "bg-ploy-background-secondary",
      /** White card for use on the gray ground. */
      white: "bg-ploy-background-primary",
      inverse: "bg-ploy-background-inverse text-ploy-text-inverse",
    },
    padding: {
      lg: "p-7 sm:p-10",
      md: "p-6 sm:p-8",
      none: "",
    },
  },
  defaultVariants: { surface: "soft", padding: "lg" },
});

/** ComponentProps includes `ref` (React 19 passes it as a prop). */
export type CardProps = React.ComponentProps<"div"> &
  VariantProps<typeof cardVariants>;

/**
 * @ployComponent
 * @ployComponentId card
 * @ployComponentType component
 * @ployComponentDescription Borderless rounded card (radius-card 28px). surface: soft (#F5F5F7, default), white, inverse. padding: lg/md/none. Clips overflow so app UI can bleed off its bottom edge.
 * @ployComponentTags ui card bento
 * @ployComponentStatus stable
 */
export function Card({ surface, padding, className, ...props }: CardProps) {
  return <div className={cn(cardVariants({ surface, padding }), className)} {...props} />;
}

export { containerVariants, sectionVariants, cardVariants };
