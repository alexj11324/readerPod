import { SITE_CONFIG } from "@/site-config";
import { ChevronDown } from "lucide-react";
import type { ReactNode } from "react";
import { Container, Section } from "@/components/ui/layout";
import { Heading, Text } from "@/components/ui/typography";

export type FaqItem = { question: string; answer: ReactNode };

export const DEFAULT_FAQ: FaqItem[] = [
  {
    question: "Where can I get ReaderPod?",
    answer: (
      <>
        Download ReaderPod for iPhone and iPad from the{" "}
        <a className="underline underline-offset-4" href={SITE_CONFIG.appStoreUrl}>
          App Store
        </a>.
      </>
    ),
  },
  {
    question: "How does Discover pick stories?",
    answer:
      "Top Stories features articles from a range of publications. For You adapts to your interests, your feedback and the stories you read and save in Discover.",
  },
  {
    question: "What can I keep in my library?",
    answer:
      "Your library holds articles, newsletters, posts, podcast episodes, YouTube links and DRM-free PDFs. ReaderPod can display a PDF in its original layout or fit the text to your screen. Some publishers require a separate subscription.",
  },
  {
    question: "Which languages can I read in?",
    answer:
      "ReaderPod supports English, Spanish, French, Japanese, Korean and Simplified Chinese. Translations are available on their own or with the original text.",
  },
  {
    question: "Do I need a subscription?",
    answer:
      "No. The Free plan includes saving, offline reading, highlights, notes and up to 50 RSS feeds. It also covers up to 15 unique article translations and 30 Folio queries a month, within AI usage allowances. Plus adds Standard AI voices for article narration, personalized recommendations and newsletter forwarding. Pro also includes Frontier AI voices.",
  },
  {
    question: "Is my library private?",
    answer: (
      <>
        Your saves and highlights stay out of the public Discover feed. The{" "}
        <a className="underline underline-offset-4" href="/privacy">
          privacy policy
        </a>{" "}
        explains what text is sent to service providers when you use
        translation, narration or Folio.
      </>
    ),
  },
  {
    question: "What happens if I leave?",
    answer: (
      <>
        For questions about your data, email{" "}
        <a
          className="underline underline-offset-4"
          href="mailto:privacy@getreaderpod.app"
        >
          privacy@getreaderpod.app
        </a>
        . Deleting your account won’t cancel your ReaderPod subscription through
        Apple.{" "}
        <a className="underline underline-offset-4" href="/support">
          ReaderPod Support
        </a>{" "}
        covers account deletion, subscription changes and offer codes.
      </>
    ),
  },
];

export type FaqProps = { title?: string; items?: FaqItem[] };

export function Faq({
  title = "Questions? Answers.",
  items = DEFAULT_FAQ,
}: FaqProps) {
  return (
    <Section id="faq" ground="secondary">
      <Container width="narrow">
        <Heading className="text-center">{title}</Heading>
        <div className="mt-10 divide-y divide-ploy-border-primary border-b border-ploy-border-primary">
          {items.map(({ question, answer }) => (
            <details key={question} className="group">
              <summary className="flex cursor-pointer list-none items-center justify-between gap-4 py-6 font-heading text-lg font-semibold tracking-tight sm:text-xl [&::-webkit-details-marker]:hidden">
                {question}
                <ChevronDown
                  aria-hidden
                  className="size-5 shrink-0 group-open:rotate-180"
                />
              </summary>
              <Text className="max-w-prose pb-6">{answer}</Text>
            </details>
          ))}
        </div>
      </Container>
    </Section>
  );
}
