import { Logo } from "@/components/ui/logo";
import { Container } from "@/components/ui/layout";
import { Text } from "@/components/ui/typography";
import { SITE_CONFIG } from "@/site-config";

export type FooterLink = { label: string; href: string };

/** Reading guides, then legal and help pages (moved from the original site to the same paths on Ploy). */
export const DEFAULT_FOOTER_LINKS: FooterLink[] = [
  { label: "Home", href: "/" },
  { label: "Guides", href: "/guides" },
  { label: "Reading lists", href: "/reading-lists" },
  { label: "Save Articles", href: "/guides/save-articles-iphone" },
  { label: "RSS & Newsletters", href: "/guides/rss-newsletter-reader-iphone" },
  { label: "Pocket Alternative", href: "/alternatives/pocket" },
  { label: "中文", href: "/zh" },
  { label: "Web App", href: "https://app.getreaderpod.app" },
  { label: "Listen to articles", href: "/listen-to-articles" },
  { label: "Bilingual reading", href: "/bilingual-reading" },
  { label: "Privacy Policy", href: "/privacy" },
  { label: "Terms of Service", href: "/terms" },
  { label: "Support", href: "/support" },
  { label: "Image credits", href: "/screens/credits.txt" },
];

const ZH_FOOTER_LINKS: FooterLink[] = [
  {label:"English Home",href:"/"},{label:"英文指南",href:"/guides"},{label:"中文首页",href:"/zh"},
  {label:"网页文章稍后阅读",href:"/zh/save-articles-iphone"},{label:"RSS 与电子报",href:"/zh/rss-newsletter-reader-iphone"},
  {label:"双语对照阅读",href:"/zh/bilingual-reading"},{label:"AI 听文章",href:"/zh/listen-to-articles"},
  {label:"Pocket 替代方案",href:"/zh/pocket-alternative"},{label:"英文阅读清单",href:"/reading-lists"},
  {label:"英文隐私政策",href:"/privacy"},{label:"英文服务条款",href:"/terms"},{label:"英文支持中心",href:"/support"},
];
export type SiteFooterProps = { links?: FooterLink[]; lang?:"en"|"zh-Hans" };

/**
 * @ployComponent
 * @ployComponentId site-footer
 * @ployComponentType section
 * @ployComponentDescription Shared footer section (id "contact"): logo, the founder, support and legal email addresses from SITE_CONFIG, reading-guide and legal/help links, and a copyright line. Prop links overrides those links.
 * @ployComponentTags footer contact
 * @ployComponentStatus stable
 */
export function SiteFooter({ links, lang = "en" }: SiteFooterProps) {
  const zh = lang === "zh-Hans";
  const navLinks = links ?? (zh ? ZH_FOOTER_LINKS : DEFAULT_FOOTER_LINKS);
  const { founder, support, legal } = SITE_CONFIG.emails;
  const contacts = [
    { label: zh?"创始人":"Founder", email: founder },
    { label: zh?"支持":"Support", email: support },
    { label: zh?"法律事务":"Legal", email: legal },
  ];
  const year = new Date().getFullYear();

  return (
    <footer
      id="contact"
      className="site-footer scroll-mt-20 bg-ploy-background-secondary pb-10 pt-8"
    >
      <Container className="max-w-[65rem]">
        <div className="flex flex-col gap-10 border-t border-ploy-border-primary pt-6 md:flex-row md:items-start md:justify-between">
          <a
            href={zh?"/zh":"/"}
            aria-label={zh?"ReaderPod 首页":"ReaderPod home"}
            className="site-footer__logo w-fit"
          >
            <Logo />
          </a>
          <ul className="site-footer__contacts grid gap-5 sm:grid-cols-3 sm:gap-10">
            {contacts.map((contact) => (
              <li key={contact.email}>
                <Text size="xs">{contact.label}</Text>
                <a
                  href={`mailto:${contact.email}`}
                  className="mt-1 block font-heading text-sm font-medium text-ploy-text-primary underline-offset-4 hover:underline"
                >
                  {contact.email}
                </a>
              </li>
            ))}
          </ul>
        </div>
        <div className="mt-7 flex flex-col-reverse gap-4 border-t border-ploy-border-primary pt-6 sm:flex-row sm:items-center sm:justify-between">
          <Text size="xs">© {year} ReaderPod by Aspectly Labs</Text>
          <nav aria-label={zh?"指南、法律与帮助":"Guides, legal and help"}>
            <ul className="flex flex-wrap gap-x-6 gap-y-3">
              {navLinks.map((link) => (
                <li key={link.label}>
                  <a
                    href={link.href}
                    className="text-sm text-ploy-text-secondary underline-offset-4 transition-colors hover:text-ploy-text-primary hover:underline"
                  >
                    {link.label}
                  </a>
                </li>
              ))}
            </ul>
          </nav>
        </div>
      </Container>
    </footer>
  );
}
