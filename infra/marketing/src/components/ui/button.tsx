import * as React from "react";
import { cva, type VariantProps } from "class-variance-authority";
import { cn } from "@/lib/utils";
import { SITE_CONFIG } from "@/site-config";

const buttonVariants = cva(
  "inline-flex items-center justify-center gap-2 whitespace-nowrap rounded-button font-button typography-button transition-[background-color,color,transform] duration-200 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ploy-text-primary focus-visible:ring-offset-2 active:scale-[0.98] disabled:pointer-events-none disabled:opacity-50 [&_svg]:shrink-0",
  {
    variants: {
      variant: {
        /** Solid near-black pill, the site's one primary action style. */
        primary:
          "bg-ploy-button-primary-background text-ploy-button-primary-text hover:bg-ploy-button-primary-background/85",
        /** Soft gray pill for secondary actions on white. */
        secondary:
          "bg-ploy-background-secondary text-ploy-text-primary hover:bg-ploy-neutral-primary-s4",
        /** White pill for use on the inverse (dark) ground. */
        inverse:
          "bg-ploy-background-primary text-ploy-text-primary hover:bg-ploy-background-primary/85",
        /** Text-only link-style button. */
        ghost:
          "text-ploy-text-primary underline-offset-4 hover:underline",
      },
      size: {
        sm: "h-9 px-4 text-sm",
        md: "h-11 px-5 text-base",
        lg: "h-14 px-7 text-lg",
      },
    },
    defaultVariants: { variant: "primary", size: "md" },
  }
);

export type ButtonProps = React.ButtonHTMLAttributes<HTMLButtonElement> &
  VariantProps<typeof buttonVariants> & {
    /** Renders an anchor instead of a button when set. */
    href?: string;
    target?: string;
    rel?: string;
  };

/**
 * @ployComponent
 * @ployComponentId button
 * @ployComponentType component
 * @ployComponentDescription Pill button for ReaderPod. Variants: primary (near-black), secondary (soft gray), inverse (white on dark), ghost (text). Sizes sm/md/lg. Pass href to render a link.
 * @ployComponentTags ui button cta
 * @ployComponentStatus stable
 */
export function Button({
  className,
  variant,
  size,
  href,
  target,
  rel,
  children,
  ...props
}: ButtonProps) {
  const classes = cn(buttonVariants({ variant, size }), className);
  if (href) {
    return (
      <a href={href} target={target} rel={rel} className={classes}>
        {children}
      </a>
    );
  }
  return (
    <button className={classes} {...props}>
      {children}
    </button>
  );
}

/** Official English black App Store badge, shown once per marketing page. */
export function AppStoreButton({ className, alt = "Download on the App Store" }: { className?: string; alt?: string }) {
  return (
    <a
      href={SITE_CONFIG.appStoreUrl}
      className={cn("inline-block align-middle focus-visible:outline-2 focus-visible:outline-offset-4", className)}
    >
      <img
        src="/download-on-the-app-store.svg"
        width="144"
        height="48"
        alt={alt}
        className="block h-12 w-auto"
      />
    </a>
  );
}

export { buttonVariants };
