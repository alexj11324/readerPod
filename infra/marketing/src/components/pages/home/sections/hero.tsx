import { Logo } from "@/components/ui/logo";
import { Phone } from "../components/phone";
import { AppStoreButton } from "@/components/ui/button";

// This source is selected only while the two decorative outer phones are CSS-hidden.
const HIDDEN_PHONE_SOURCE = "/screens/hidden-phone.svg";

const HERO_SCREEN_SIZES =
  "(min-width: 48rem) clamp(12rem, 18.3vw, 18rem), min(53vw, 14rem)";

export function Hero({
  headline = "Your read-it-later library\nfor iPhone and iPad.",
  subline = "Save articles and DRM-free PDFs, follow RSS and read offline. Articles are beautifully typeset, with a translation beside the original when you want one.",
}) {
  return (
    <section className="overflow-hidden bg-ploy-background-primary pt-10 text-center sm:pt-14 lg:pt-16">
      <div className="px-5">
        <Logo className="flex-col gap-2.5 [&_.logo-icon]:size-14 sm:[&_.logo-icon]:size-20 [&_.logo-wordmark]:text-base sm:[&_.logo-wordmark]:text-xl" />
        <h1 className="hero-in mt-3 font-heading text-[clamp(2.5rem,5.4vw,4.75rem)] leading-[1.035] font-semibold tracking-[-0.04em] sm:mt-4 sm:whitespace-pre-line">
          {headline}
        </h1>
        <p className="hero-in mx-auto mt-5 max-w-[43rem] text-lg leading-snug font-medium tracking-tight text-balance sm:text-[1.375rem]">
          {subline}
        </p>
        <AppStoreButton className="mt-7" />
      </div>
      <div className="mt-11 flex justify-center gap-[clamp(0.65rem,1.4vw,1.5rem)] sm:mt-16 lg:mt-20 [&>*]:w-[min(53vw,14rem)] [&>*]:max-w-none [&>*]:shrink-0 [&>*]:self-start md:[&>*]:w-[clamp(12rem,18.3vw,18rem)]">
        <picture className="mt-14 hidden md:block">
          <source media="(width < 48rem)" srcSet={HIDDEN_PHONE_SOURCE} />
          <Phone
            screen="find"
            srcSet="/screens/find-400.webp 400w, /screens/find-600.webp 600w, /screens/find.webp 900w"
            sizes={HERO_SCREEN_SIZES}
            alt="A match highlighted in the reader’s Find view"
            className="block w-full"
          />
        </picture>
        <Phone
          screen="feeds"
          srcSet="/screens/feeds-400.webp 400w, /screens/feeds-600.webp 600w, /screens/feeds.webp 900w"
          sizes={HERO_SCREEN_SIZES}
          alt="Today’s stories from followed writers in Feeds"
        />
        <Phone
          screen="discover"
          srcSet="/screens/discover-400.webp 400w, /screens/discover-600.webp 600w, /screens/discover-720.webp 720w, /screens/discover.webp 900w"
          sizes={HERO_SCREEN_SIZES}
          fetchPriority="high"
          alt="Illustrated recommendations for art and space in Discover"
          className="mt-7 aspect-[900/1840] sm:mt-14"
        />
        <Phone
          screen="article"
          srcSet="/screens/article-400.webp 400w, /screens/article-600.webp 600w, /screens/article.webp 900w"
          sizes={HERO_SCREEN_SIZES}
          alt="A typeset article with a painting and a highlighted phrase"
        />
        <picture className="mt-14 hidden md:block">
          <source media="(width < 48rem)" srcSet={HIDDEN_PHONE_SOURCE} />
          <Phone
            screen="voices"
            srcSet="/screens/voices-400.webp 400w, /screens/voices-600.webp 600w, /screens/voices.webp 900w"
            sizes={HERO_SCREEN_SIZES}
            alt="The reader’s voice picker in dark mode"
            className="block w-full"
          />
        </picture>
      </div>
      <p className="mx-auto mt-6 mb-14 px-5 text-xs leading-relaxed text-ploy-text-secondary sm:mb-24">
        ReaderPod for iPhone, shown with a sample library.
      </p>
    </section>
  );
}
