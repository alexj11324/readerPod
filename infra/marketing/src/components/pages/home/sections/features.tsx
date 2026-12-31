import { cn } from "@/lib/utils";
import { Heading } from "@/components/ui/typography";
import { Phone } from "../components/phone";

export type Feature = {
  screen: string;
  label: string;
  title: string;
  body: string;
  alt: string;
  /** Optional follow-up link under the body (rendered by the Reader section). */
  link?: { href: string; label: string };
};

const DEFAULT_LIBRARY: Feature[] = [
  {
    screen: "recommendations",
    label: "Discover",
    title: "A new voice on a favorite subject.",
    body: "Discover learns from the stories you read and save. An interest in art might lead you to an essay by a critic you’ve never read.",
    alt: "Discover’s article menu with Recommend More Like This, Browse Similar Articles and Not Interested",
  },
  {
    screen: "feeds",
    label: "Feeds",
    title: "Your writers, in one place.",
    body: "New posts from writers and RSS feeds you follow arrive together, grouped by day. On Plus and Pro, you can forward newsletters here too.",
    alt: "Posts from followed writers and publications grouped by date in Feeds",
  },
  {
    screen: "queue",
    label: "Queue",
    title: "Five minutes or fifty?",
    body: "Save articles and DRM-free PDFs to your Queue. It shows how long a saved article will take to read, and downloaded articles are available offline.",
    alt: "Saved articles in Queue with reading times, progress and tags",
  },
  {
    screen: "search",
    label: "Search",
    title: "Forgot the title?",
    body: "A few words can bring back a story you saved months ago. Search highlights matching passages across your library.",
    alt: "Search highlights the same term in two different saved stories",
  },
];

export function Features({
  title = "A library shaped by what you read.",
  features = DEFAULT_LIBRARY,
}) {
  return (
    <section
      id="features"
      aria-labelledby="library-title"
      className="bg-ploy-background-secondary px-4 py-16 sm:px-8 sm:py-24 lg:py-28"
    >
      <Heading
        id="library-title"
        className="mx-auto max-w-[19ch] text-center lg:text-6xl"
      >
        {title}
      </Heading>
      <div className="mx-auto mt-10 grid max-w-[61.25rem] gap-5 sm:mt-14 md:grid-cols-2 md:gap-6">
        {features.map(({ screen, label, title, body, alt }) => {
          const wide = screen === "recommendations" || screen === "search";
          return (
            <div
              key={screen}
              className={cn(
                "grid gap-8 rounded-card bg-ploy-background-primary px-7 py-10 sm:px-12 sm:py-12",
                wide
                  ? "md:col-span-2 md:grid-cols-2 md:items-center lg:px-20"
                  : "md:grid-rows-[1fr_auto]",
              )}
            >
              <div className="mx-auto max-w-[25rem]">
                <p className="text-sm font-semibold tracking-tight text-ploy-text-secondary sm:text-base">
                  {label}
                </p>
                <Heading
                  as="h3"
                  size="lg"
                  className={cn("mt-2", wide && "lg:text-[2.5rem]")}
                >
                  {title}
                </Heading>
                <p className="mt-3 text-base leading-snug tracking-tight text-pretty sm:text-lg">
                  {body}
                </p>
              </div>
              <Phone
                loading="lazy"
                screen={screen}
                alt={alt}
                className={cn(
                  "mx-auto w-[min(80%,15rem)] self-center",
                  screen === "search" && "md:order-first",
                )}
              />
            </div>
          );
        })}
      </div>
    </section>
  );
}
