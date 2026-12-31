import { Logo } from "@/components/ui/logo";
import { Container, Section } from "@/components/ui/layout";
import { Heading, Text } from "@/components/ui/typography";
import { SITE_CONFIG } from "@/site-config";

export type ClosingProps = { title?: string; body?: string; emailLabel?:string };

/**
 * @ployComponent
 * @ployComponentId home-closing
 * @ployComponentType section
 * @ployComponentDescription Support contact below the FAQ. Props: title, body.
 * @ployComponentTags homepage cta
 * @ployComponentStatus stable
 */
export function Closing({
  title = "Get in touch.",
  body = "Have a question about ReaderPod?",
  emailLabel = "Email us",
}: ClosingProps) {
  return (
    <Section spacing="tight" ground="secondary" className="closing text-center">
      <Container width="narrow">
        <Logo className="[&_.logo-icon]:size-14 [&_.logo-wordmark]:sr-only" />
        <Heading size="lg" className="mt-4">
          {title}
        </Heading>
        <Text className="mt-2">{body}</Text>
        <a
          href={`mailto:${SITE_CONFIG.emails.support}`}
          className="mt-1 inline-flex min-h-11 items-center font-medium underline underline-offset-4"
        >
          {emailLabel}
        </a>
      </Container>
    </Section>
  );
}
