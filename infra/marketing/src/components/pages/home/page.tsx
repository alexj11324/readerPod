import { Hero } from "./sections/hero";
import { Features } from "./sections/features";
import { HowItWorks } from "./sections/how-it-works";
import { Plans } from "./sections/plans";
import { Faq } from "./sections/faq";
import { Closing } from "./sections/closing";
import { ZH_HOME_COPY, type HomepageLocale } from "../../../../../workers/seo-home-zh-content";
import { Container, Section } from "@/components/ui/layout";
import { Heading, Text } from "@/components/ui/typography";
import { Fragment } from "react";

/**
 * @ployComponent
 * @ployComponentId home-page
 * @ployComponentType page
 * @ployComponentDescription ReaderPod homepage ("Clean Canvas" direction): nav, iPhone screenshots, library tour, reader tools, plans, FAQ, closing band, footer.
 * @ployComponentTags homepage
 * @ployComponentStatus stable
 */
export function HomePage({lang = "en"}: {lang?:HomepageLocale}) {
  const copy = lang === "zh-Hans" ? ZH_HOME_COPY : undefined;
  const faq = copy && {title:copy.faq.title,items:copy.faq.items.map(item=>({
    question:item.question,
    answer:item.answer.map((part,i)=>typeof part === "string" ? <Fragment key={i}>{part}</Fragment> : <a key={i} className="underline underline-offset-4" href={part.href}>{part.text}</a>),
  }))};
  return (
    <>
      <main className="home bg-ploy-background-primary text-ploy-text-primary">
        <Hero {...copy?.hero} />
        <Features {...copy?.features} />
        <HowItWorks {...copy?.howItWorks} />
        <Plans {...copy?.plans} />
        {copy && <Section id={copy.guides.id} aria-labelledby="home-guides-title">
          <Container width="narrow">
            <Heading id="home-guides-title" className="text-center">{copy.guides.title}</Heading>
            <Text className="mt-4 text-center">{copy.guides.intro}</Text>
            <p className="mt-2 text-center text-xs text-ploy-text-secondary">更新于 <time dateTime={copy.meta.lastModified}>{copy.meta.lastModified}</time></p>
            <ul className="mt-8 grid gap-4">
              {copy.guides.items.map(guide=><li key={guide.href}><a href={guide.href} className="block rounded-card bg-ploy-background-secondary p-5 hover:underline"><Heading as="h3" size="sm">{guide.label}</Heading><Text className="mt-2" size="sm">{guide.body}</Text></a></li>)}
            </ul>
          </Container>
        </Section>}
        <Faq {...faq} />
        <Closing {...copy?.closing} />
      </main>
    </>
  );
}
