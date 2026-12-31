import { useState } from "react";
import { cn } from "@/lib/utils";
import { Heading } from "@/components/ui/typography";
import { Phone } from "../components/phone";
import type { Feature } from "./features";

/**
 * The public guides are served by the owner's Worker on getreaderpod.app, so
 * these links are absolute: /guides does not exist on the Ploy site itself.
 */
const GUIDES = {
  index: "https://getreaderpod.app/guides",
  listen: "https://getreaderpod.app/listen-to-articles",
  bilingual: "https://getreaderpod.app/bilingual-reading",
};

const DEFAULT_TOOLS: Feature[] = [
  {
    screen: "appearance",
    label: "Appearance",
    title: "Just your type.",
    body: "Your favorite typeface. A little more space between lines. And a dark page for one last story before bed.",
    alt: "The reader in dark mode with typeface, color, spacing and margin controls",
  },
  {
    screen: "highlight",
    label: "Highlight",
    title: "Lines worth keeping.",
    body: "Your Notebook brings together the passages you highlight and the notes you make as you read.",
    alt: "The highlight and underline menu above a selected passage",
  },
  {
    screen: "find",
    label: "Find",
    title: "Back to that passage.",
    body: "Find highlights a word or phrase right in the article, so you can reread the lines around it.",
    alt: "A match highlighted in an article above the Find controls",
  },
  {
    screen: "folio",
    label: "Folio",
    title: "What does the author mean?",
    body: "Folio, your AI reading assistant, can explain an unfamiliar reference or a tricky paragraph right in the article.",
    alt: "An unsent question in Folio above the open article",
  },
  {
    screen: "voices",
    label: "Listen",
    title: "A long read for the walk home.",
    body: "On Plus and Pro, AI narration reads the original article or a translation aloud while you follow along on the page.",
    alt: "ReaderPod’s voice picker in dark mode",
    link: { href: GUIDES.listen, label: "How to listen to articles" },
  },
  {
    screen: "reader",
    label: "Translate",
    title: "Two languages. One page.",
    body: "A translation can fill the page or appear alongside the original, paragraph by paragraph.",
    alt: "Reading language options for English, Spanish, French, Japanese, Korean and Simplified Chinese",
    link: { href: GUIDES.bilingual, label: "How bilingual reading works" },
  },
];

export function HowItWorks({
  title = "A beautiful place to read.",
  tools = DEFAULT_TOOLS,
  introTemplate = ["Read ", ", paragraph by paragraph. On Plus and Pro, you can also ", ". There’s more in the ", "."],
  introLinks = [
    { href: GUIDES.bilingual, label: "a translation alongside the original" },
    { href: GUIDES.listen, label: "listen to articles with read-along AI narration" },
    { href: GUIDES.index, label: "ReaderPod guides" },
  ],
  groupLabel = "Reader tools",
}: {title?:string;tools?:Feature[];introTemplate?:[string,string,string,string];introLinks?:[{href:string;label:string},{href:string;label:string},{href:string;label:string}];groupLabel?:string}) {
  const [index, setIndex] = useState(0);
  const tool = tools[index];
  return (
    <section
      id="how-it-works"
      aria-labelledby="reader-title"
      className="bg-ploy-background-primary px-4 pt-16 pb-10 sm:px-8 sm:pt-24 sm:pb-16 lg:pt-28"
    >
      <Heading
        id="reader-title"
        className="mx-auto max-w-[19ch] text-center lg:text-6xl"
      >
        {title}
      </Heading>
      <p className="mx-auto mt-4 max-w-prose text-center text-ploy-text-secondary">
        {introTemplate[0]}
        {introLinks.map((link,i)=>(
          <span key={link.href}>
            <a href={link.href} className="underline underline-offset-4">{link.label}</a>
            {introTemplate[i+1]}
          </span>
        ))}
      </p>
      <div
        role="group"
        aria-label={groupLabel}
        className="mx-auto mt-7 grid w-fit grid-cols-3 gap-1 rounded-3xl bg-ploy-background-secondary p-1 sm:mt-9 sm:flex sm:rounded-full"
      >
        {tools.map(({ label, screen }, i) => (
          <button
            key={screen}
            type="button"
            aria-pressed={index === i}
            onClick={() => setIndex(i)}
            className="min-h-11 cursor-pointer rounded-full px-2 text-sm font-medium tracking-tight hover:bg-ploy-text-primary/5 aria-pressed:bg-ploy-text-primary aria-pressed:text-ploy-text-inverse sm:px-4 md:px-5 md:text-base"
          >
            {label}
          </button>
        ))}
      </div>
      <div className="mx-auto mt-9 grid max-w-[53rem] items-center gap-7 sm:mt-14 md:grid-cols-[1fr_1.2fr] md:gap-16">
        <div
          aria-live="polite"
          aria-atomic="true"
          className="grid text-center md:text-left"
        >
          {tools.map(({ screen, title, body, link }, i) => (
            <div
              key={screen}
              className={cn(
                "col-start-1 row-start-1 self-center",
                i !== index && "invisible",
              )}
            >
              <Heading as="h3" size="lg" className="lg:text-[2.5rem]">
                {title}
              </Heading>
              <p className="mx-auto mt-3 max-w-[24rem] text-base leading-snug tracking-tight text-balance sm:text-lg md:mx-0 md:text-xl md:text-pretty">
                {body}
              </p>
              {link ? (
                <a
                  href={link.href}
                  className="mt-4 inline-block justify-self-center text-base font-medium tracking-tight text-ploy-text-primary underline decoration-ploy-text-primary/30 underline-offset-4 transition-colors hover:decoration-ploy-text-primary md:justify-self-start"
                >
                  {link.label}
                </a>
              ) : null}
            </div>
          ))}
        </div>
        <Phone
          screen={tool.screen}
          alt={tool.alt}
          className="mx-auto w-[min(68%,30svh,16rem)] min-w-48 md:order-first md:w-[min(90%,18rem)]"
        />
      </div>
    </section>
  );
}
