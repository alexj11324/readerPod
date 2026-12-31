import * as React from "react";
import { cva, type VariantProps } from "class-variance-authority";
import { cn } from "@/lib/utils";

const headingVariants = cva(
  "font-heading typography-heading text-balance text-ploy-text-primary",
  {
    variants: {
      size: {
        /** Hero display: 40px phone to 80px desktop. */
        display: "text-4xl sm:text-6xl lg:text-7xl",
        /** Section title. */
        xl: "text-3xl sm:text-4xl lg:text-5xl",
        /** Card / feature title. */
        lg: "text-2xl sm:text-3xl",
        /** Small title, list items, FAQ questions. */
        md: "text-xl leading-tight",
        sm: "text-lg leading-snug",
      },
      tone: {
        default: "",
        inverse: "text-ploy-text-inverse",
      },
    },
    defaultVariants: { size: "xl", tone: "default" },
  }
);

type HeadingTag = "h1" | "h2" | "h3" | "h4" | "p";

export type HeadingProps = React.HTMLAttributes<HTMLHeadingElement> &
  VariantProps<typeof headingVariants> & { as?: HeadingTag };

/**
 * @ployComponent
 * @ployComponentId heading
 * @ployComponentType component
 * @ployComponentDescription Geist heading with sizes display/xl/lg/md/sm and tone default/inverse. Renders h2 unless `as` is passed (use as="h1" for the hero).
 * @ployComponentTags ui typography heading
 * @ployComponentStatus stable
 */
export function Heading({
  as: Tag = "h2",
  size,
  tone,
  className,
  ...props
}: HeadingProps) {
  return (
    <Tag className={cn(headingVariants({ size, tone }), className)} {...props} />
  );
}

const textVariants = cva("font-body typography-body text-pretty", {
  variants: {
    size: {
      lg: "text-lg sm:text-xl",
      md: "text-base sm:text-lg",
      sm: "text-sm sm:text-base",
      xs: "text-sm",
    },
    tone: {
      default: "text-ploy-text-primary",
      muted: "text-ploy-text-secondary",
      inverse: "text-ploy-text-inverse",
      "inverse-muted": "text-ploy-text-inverse-secondary",
    },
  },
  defaultVariants: { size: "md", tone: "muted" },
});

export type TextProps = React.HTMLAttributes<HTMLParagraphElement> &
  VariantProps<typeof textVariants> & { as?: "p" | "span" | "div" };

/**
 * @ployComponent
 * @ployComponentId text
 * @ployComponentType component
 * @ployComponentDescription Figtree body text. Sizes lg/md/sm/xs; tones default, muted (secondary gray, the default), inverse, inverse-muted.
 * @ployComponentTags ui typography text
 * @ployComponentStatus stable
 */
export function Text({
  as: Tag = "p",
  size,
  tone,
  className,
  ...props
}: TextProps) {
  return <Tag className={cn(textVariants({ size, tone }), className)} {...props} />;
}

export { headingVariants, textVariants };
