import * as React from "react";
import { Menu, X } from "lucide-react";
import { Button } from "@/components/ui/button";
import { useIsMobile } from "@/hooks/use-mobile";
import { cn } from "@/lib/utils";

export type NavLink = { label: string; href: string; lang?: string };

export const DEFAULT_NAV_LINKS: NavLink[] = [
  { label: "Library", href: "/#features" },
  { label: "Reader", href: "/#how-it-works" },
  { label: "Plans", href: "/#plans" },
  { label: "FAQ", href: "/#faq" },
  { label: "Guides", href: "/guides" },
  { label: "Compare", href: "/alternatives/pocket" },
  { label: "中文", href: "/zh", lang: "zh-Hans" },
  { label: "Open Web App", href: "https://app.getreaderpod.app" },
];

export type SiteNavProps = {
  links?: NavLink[];
  lang?: "en" | "zh-Hans";
};

/**
 * @ployComponent
 * @ployComponentId site-nav
 * @ployComponentType section
 * @ployComponentDescription Shared navigation section. Sticky site header: logo, anchor links, and a support link. White at the top, then a white blurred backdrop (on a ::before layer) once scrolled. Below md it shows a menu button that opens a full-viewport panel which scrolls itself, locks the page and closes on link tap.
 * @ployComponentTags navigation header chrome
 * @ployComponentStatus stable
 */
export function SiteNav({ links = DEFAULT_NAV_LINKS, lang = "en" }: SiteNavProps) {
  const zh = lang === "zh-Hans";
  const [scrolled, setScrolled] = React.useState(false);
  const panel = React.useRef<HTMLDialogElement>(null);
  const isMobile = useIsMobile();

  React.useEffect(() => {
    const onScroll = () => setScrolled(window.scrollY > 8);
    onScroll();
    window.addEventListener("scroll", onScroll, { passive: true });
    return () => window.removeEventListener("scroll", onScroll);
  }, []);

  React.useEffect(() => {
    if (!isMobile) panel.current?.close();
  }, [isMobile]);

  return (
    <header
      className={cn(
        "site-nav sticky top-0 z-50 w-full",
        "before:pointer-events-none before:absolute before:inset-0 before:-z-10 before:border-b before:transition-[background-color,border-color,backdrop-filter] before:duration-300",
        scrolled
          ? "before:border-ploy-border-primary before:bg-ploy-background-primary/80 before:backdrop-blur-xl"
          : "before:border-ploy-border-primary before:bg-ploy-background-primary",
      )}
    >
      <div className="mx-auto flex h-14 w-full max-w-[65rem] items-center justify-between px-5 sm:px-8">
        <a
          href={zh?"/zh":"/"}
          aria-label={zh?"ReaderPod 首页":"ReaderPod home"}
          className="site-nav__logo font-heading text-xl font-semibold tracking-tight"
        >
          ReaderPod
        </a>
        <nav aria-label={zh?"主导航":"Main"} className="hidden items-center gap-3 lg:flex xl:gap-6">
          {links.map((link) => (
            <a
              key={link.href}
              href={link.href}
              lang={link.lang}
              className="font-heading text-[0.8125rem] text-ploy-text-primary/80 transition-colors hover:text-ploy-text-primary"
            >
              {link.label}
            </a>
          ))}
          <Button
            href="/support"
            size="sm"
            className="h-8 px-4 text-[0.8125rem]"
          >
            {zh?"英文支持":"Support"}
          </Button>
        </nav>
        <button
          type="button"
          className="grid size-11 place-items-center rounded-full text-ploy-text-primary hover:bg-ploy-background-secondary lg:hidden"
          aria-label={zh?"打开菜单":"Open menu"}
          aria-haspopup="dialog"
          aria-controls="site-nav-panel"
          onClick={() => panel.current?.showModal()}
        >
          <Menu className="size-5" />
        </button>
      </div>
      <dialog
        ref={panel}
        id="site-nav-panel"
        aria-label={zh?"网站菜单":"Site menu"}
        className="fixed inset-0 m-0 h-dvh max-h-none w-full max-w-none overflow-y-auto overscroll-contain bg-ploy-background-primary px-5 pb-10 text-ploy-text-primary sm:px-8"
      >
        <div className="flex h-14 items-center justify-between">
          <a
            href={zh?"/zh":"/"}
            aria-label={zh?"ReaderPod 首页":"ReaderPod home"}
            className="font-heading text-xl font-semibold tracking-tight"
          >
            ReaderPod
          </a>
          <button
            type="button"
            aria-label={zh?"关闭菜单":"Close menu"}
            className="grid size-11 place-items-center rounded-full hover:bg-ploy-background-secondary"
            onClick={() => panel.current?.close()}
          >
            <X className="size-5" />
          </button>
        </div>
        <nav aria-label={zh?"移动导航":"Mobile"} className="flex flex-col pt-6">
          {links.map((link) => (
            <a
              key={link.href}
              href={link.href}
              lang={link.lang}
              onClick={() => panel.current?.close()}
              className="border-b border-ploy-border-primary py-4 font-heading text-2xl font-semibold tracking-tight"
            >
              {link.label}
            </a>
          ))}
          <Button href="/support" size="lg" className="mt-8 w-full">
            {zh?"英文支持":"Support"}
          </Button>
        </nav>
      </dialog>
    </header>
  );
}
