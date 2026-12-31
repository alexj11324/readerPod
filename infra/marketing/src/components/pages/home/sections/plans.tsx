import { Container, Section } from "@/components/ui/layout";
import { Heading, Text } from "@/components/ui/typography";

export type Plan = {
  name: string;
  monthly: string;
  yearly?: string;
  features: string[];
};

const DEFAULT_PLANS: Plan[] = [
  {
    name: "Free",
    monthly: "$0",
    features: [
      "Saving, tags and offline reading",
      "Highlights and notes",
      "Up to 50 RSS feeds and Following",
      "Up to 15 unique article translations a month",
      "Up to 30 Folio queries a month",
    ],
  },
  {
    name: "Plus",
    monthly: "$9.99",
    yearly: "$83.99",
    features: [
      "Everything in Free",
      "Standard AI voices for article narration",
      "Personalized recommendations in Discover",
      "Newsletter forwarding to Feeds",
      "More RSS feeds, translations and Folio queries",
    ],
  },
  {
    name: "Pro",
    monthly: "$19.99",
    yearly: "$143.99",
    features: ["Everything in Plus", "Frontier AI voices for narration"],
  },
];

export function Plans({
  title = "Compare plans.",
  plans = DEFAULT_PLANS,
  trial = "Eligible new accounts get a 7-day trial at sign-in. No card is required. The trial ends automatically without a charge.",
  monthlySuffix = " / month",
  yearlyTemplate = "or {price} / year",
  freeSubtitle = "No subscription required",
  limits = "US pricing. Local App Store prices apply at checkout. Usage limits apply to Folio, translation and Frontier voices. Monthly translation and Folio figures are plan ceilings; AI request and usage allowances also apply. Paid plans renew automatically until canceled.",
  termsLink = {href:"/terms",label:"Subscription terms"},
}: {title?:string;plans?:Plan[];trial?:string;monthlySuffix?:string;yearlyTemplate?:string;freeSubtitle?:string;limits?:string;termsLink?:{href:string;label:string}}) {
  return (
    <Section
      id="plans"
      aria-labelledby="plans-title"
      className="pt-16 sm:pt-24"
    >
      <Container className="max-w-[65rem]">
        <Heading id="plans-title" className="text-center">
          {title}
        </Heading>
        <Text className="mx-auto mt-5 max-w-2xl text-center">
          {trial}
        </Text>
        <div className="mt-10 grid border-b border-ploy-border-primary md:grid-cols-3 md:gap-10">
          {plans.map((plan) => (
            <section
              key={plan.name}
              className="border-t border-ploy-border-primary py-7 sm:py-9"
            >
              <Heading as="h3" size="lg">
                {plan.name}
              </Heading>
              <p className="mt-4 text-lg">
                <strong className="font-heading text-4xl font-semibold tracking-tight">
                  {plan.monthly}
                </strong>
                {plan.yearly && monthlySuffix}
              </p>
              <Text size="sm" className="mt-1">
                {plan.yearly
                  ? yearlyTemplate.replace("{price}",plan.yearly)
                  : freeSubtitle}
              </Text>
              <ul className="mt-6 space-y-2 text-pretty leading-snug">
                {plan.features.map((item) => (
                  <li key={item}>{item}</li>
                ))}
              </ul>
            </section>
          ))}
        </div>
        <Text size="xs" className="mt-5 max-w-3xl">
          {limits}{" "}
          <a href={termsLink.href} className="underline underline-offset-4">
            {termsLink.label}
          </a>
        </Text>
      </Container>
    </Section>
  );
}
