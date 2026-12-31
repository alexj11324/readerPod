import { Hero } from "./sections/hero";
import { Features } from "./sections/features";
import { HowItWorks } from "./sections/how-it-works";
import { Plans } from "./sections/plans";
import { Faq } from "./sections/faq";
import { Closing } from "./sections/closing";

/**
 * @ployComponent
 * @ployComponentId home-page
 * @ployComponentType page
 * @ployComponentDescription ReaderPod homepage ("Clean Canvas" direction): nav, iPhone screenshots, library tour, reader tools, plans, FAQ, closing band, footer.
 * @ployComponentTags homepage
 * @ployComponentStatus stable
 */
export function HomePage() {
  return (
    <>
      <main className="home bg-ploy-background-primary text-ploy-text-primary">
        <Hero />
        <Features />
        <HowItWorks />
        <Plans />
        <Faq />
        <Closing />
      </main>
    </>
  );
}
