// Reviewed public links and original editorial notes, never imported article bodies.
import { APP_STORE_URL } from "./seo-page-layout";
import type { SeoPageEntry } from "./seo-types";

export const READING_LIST_HUB_PATH = "/reading-lists";

interface ReadingPick { title: string; url: string; source: string; note: string }
interface ReadingList {
  slug: string; title: string; heading: string; description: string; lead: string;
  lastModified: string; sourceLinks: readonly { title: string; url: string }[];
  picks: readonly ReadingPick[]; readingAdvice: string;
}

// The explicit data registry is the only authority for supported slugs and lists.
export const READING_LISTS: readonly ReadingList[] = [
  {
    slug: "hacker-news", title: "Hacker News Reading List", heading: "Hacker News Reading List: Three Articles to Save",
    description: "Three original articles surfaced on Hacker News, with editorial notes and a practical way to save the original links for reading later on iPhone or iPad.",
    lead: "Hacker News is good for finding interesting work, but a fast-moving front page is not a personal reading queue. These three editorial picks were observed on the front page on December 31, 2026; they are not a current popularity ranking.",
    lastModified: "2026-12-31",
    sourceLinks: [{title:"Hacker News front page",url:"https://news.ycombinator.com/"},{title:"Hacker News FAQ",url:"https://news.ycombinator.com/newsfaq.html"}],
    picks: [
      {title:"Anchorsort: Simple Stable In-Place O(n log n) Sorting",url:"https://orlp.net/blog/anchorsort/",source:"orlp.net",note:"A good choice for programmers who enjoy working through a concrete algorithm and its trade-offs. Keep the diagrams and code near at hand."},
      {title:"Performance Prompts",url:"https://www.brendangregg.com/blog/2026-12-29/performance-prompts.html",source:"Brendan Gregg",note:"Useful for engineers thinking about how to turn performance questions into repeatable investigations. Read slowly and note which ideas relate to your own systems."},
      {title:"Researcher Used an iPhone Camera and AI to Reconstruct Sound From a Vinyl Record",url:"https://petapixel.com/2026/12/28/researcher-used-an-iphone-camera-and-ai-to-reconstruct-sound-from-a-vinyl-record/",source:"PetaPixel",note:"A more approachable change of pace: consider the distinction between capturing a visual signal and reconstructing an audio signal."},
    ],
    readingAdvice: "Open the original publisher link, not the Hacker News comment thread, when your goal is to read the article itself. Ask HN and other text submissions are discussions; keep their original HN links separately. A discussion link does not promise that comments will import as a readable article.",
  },
  {
    slug: "paul-graham", title: "Paul Graham Essays Reading List", heading: "Paul Graham Essays: A Reading List to Start With",
    description: "Start with three accessible essays on work, startup ideas and reading from Paul Graham’s own website, then organize them in your personal reading queue.",
    lead: "Paul Graham’s official essay index is an unusually broad library of writing about building things and thinking well. This is an independent editorial path through three different themes, not an official ranking or a reproduction of his essays.",
    lastModified: "2026-12-31",
    sourceLinks: [{title:"Paul Graham’s official essays index",url:"https://paulgraham.com/articles.html"}],
    picks: [
      {title:"How to Do Great Work",url:"https://paulgraham.com/greatwork.html",source:"Paul Graham",note:"Start here if choosing a direction feels harder than working hard. Set aside an uninterrupted session and write down one question about your own projects."},
      {title:"How to Get Startup Ideas",url:"https://paulgraham.com/startupideas.html",source:"Paul Graham",note:"Follow with a founder-focused essay. While reading, keep a separate note of problems that recur in your own day rather than merely collecting startup ideas."},
      {title:"The Need to Read",url:"https://paulgraham.com/read.html",source:"Paul Graham",note:"Finish with a shorter reflection on reading itself. It makes a useful prompt for reconsidering what belongs in your regular reading routine."},
    ],
    readingAdvice:"Save just one essay when starting, then add the others after you decide what you want to read next. Use the original author’s index if you want a different theme. ReaderPod is an independent reader, not Paul Graham’s publisher or a replacement for his website.",
  },
  {
    slug: "substack", title:"Public Substack Reading List", heading:"Public Substack Posts Worth Reading: A Starter List",
    description:"Three public Substack essays on reading, attention and creative work, with original publisher links and a respectful read-later workflow for iPhone and iPad.",
    lead:"Substack has its own subscriptions, reading queue, audio and offline downloads. This independent reading list offers three publicly accessible posts about reading and creative work for readers who want to build a personal queue across multiple publishers.",
    lastModified:"2026-12-31",
    sourceLinks:[{title:"Substack reader’s guide",url:"https://support.substack.com/hc/en-us/articles/33655200073620-A-reader-s-guide-to-Substack"},{title:"Substack listening help",url:"https://support.substack.com/hc/en-us/articles/7265753724692-How-do-I-listen-to-a-Substack-post"},{title:"Substack download help",url:"https://support.substack.com/hc/en-us/articles/56236425323028-How-do-I-download-posts-and-podcasts-on-the-Substack-app"}],
    picks:[
      {title:"How I Read",url:"https://openquestionsblog.substack.com/p/how-i-read",source:"Open Questions · Victor Kumar",note:"An honest personal account to read if you are rebuilding your concentration. Consider which reading routines work for your circumstances rather than copying the author’s setup."},
      {title:"Reading: not a productivity exercise",url:"https://time2read.substack.com/p/reading-not-a-productivity-exercise",source:"Time to Read",note:"Choose this if a reading list has started to feel like a performance target. It offers a contrast to measuring progress solely through completed items."},
      {title:"Slow, but not too slow",url:"https://scenicroute.substack.com/p/slow-but-not-too-slow",source:"The Scenic Route · Bill Lascher",note:"A reflective change of pace for writers and curious readers who want to think about the gap between intentions and actual creative work."},
    ],
    readingAdvice:"Keep paid subscriptions and creator-specific audio in Substack when appropriate. Its official help describes offline downloads and listening for eligible content. ReaderPod does not unlock a paid post, transfer a subscription, or guarantee an import. The posts listed here were publicly readable when checked; access may change.",
  },
  {
    slug: "james-clear", title:"James Clear Habits Reading List", heading:"James Clear Essays: Build a Reading Habit",
    description:"Three public James Clear essays and a practical reading plan for making time to read without turning your saved articles into another obligation.",
    lead:"If you keep saving articles but rarely open them, another long list may not help. This independent sequence uses three public essays from James Clear to design a small reading routine, make it easy to start, and recover after a break. It is not a ranking or a substitute for his book.",
    lastModified:"2027-01-02",
    sourceLinks:[{title:"James Clear’s habits guide and article index",url:"https://jamesclear.com/habits"}],
    picks:[
      {title:"Habit Stacking: How to Build New Habits by Taking Advantage of Old Ones",url:"https://jamesclear.com/habit-stacking",source:"James Clear",note:"Read this first and choose one existing daily pause that could accommodate a few pages. Write the cue in your own words before adding more articles."},
      {title:"Motivation is Overvalued. Environment Often Matters More.",url:"https://jamesclear.com/power-of-environment",source:"James Clear",note:"Next, inspect the friction around your reading setup. Try keeping a single saved article easy to reach and removing one distraction for your next session."},
      {title:"Avoid the Second Mistake",url:"https://jamesclear.com/second-mistake",source:"James Clear",note:"Save this as the fallback for a busy week. Decide what a realistic restart would look like, instead of trying to clear your entire queue after missing a day."},
    ],
    readingAdvice:"Try one article on three separate days, not all three at once. Save the original links, jot one short personal experiment after each session, and archive an article when you are finished with it. The goal is a routine you will actually use, not a bigger backlog. The original essays remain on James Clear’s website; ReaderPod is independent and does not include his books or paid products.",
  },
  {
    slug:"farnam-street", title:"Farnam Street Mental Models Reading List", heading:"Farnam Street Essays: Three Mental Models for Better Decisions",
    description:"Read three public Farnam Street essays in a practical order, taking notes on assumptions, downstream consequences and avoidable mistakes.",
    lead:"Farnam Street publishes a broad collection of writing on decision-making and mental models. Instead of trying to remember a long catalogue of terms, use this independent three-essay path to work through one decision you are facing. These are public original links, not a membership collection or a summary of the books.",
    lastModified:"2027-01-02",
    sourceLinks:[{title:"Farnam Street editorial introduction",url:"https://fs.blog/start/"},{title:"Farnam Street mental models archive",url:"https://fs.blog/tag/mental-models/"}],
    picks:[
      {title:"First Principles Thinking",url:"https://fs.blog/first-principles/",source:"Farnam Street",note:"Begin by splitting your decision into things you have verified and things you are merely assuming. Keep those in two separate notes before considering a solution."},
      {title:"Second-Order Thinking: What Smart People Use to Outperform",url:"https://fs.blog/second-order-thinking/",source:"Farnam Street",note:"After naming your options, read this essay and write down what each option might change a month later. Flag uncertainty rather than treating every consequence as certain."},
      {title:"Inversion: The Power of Avoiding Stupidity",url:"https://fs.blog/inversion/",source:"Farnam Street",note:"Finish by describing one preventable failure for your preferred option. Keep that alongside the original decision so you can revisit your reasoning later."},
    ],
    readingAdvice:"Pick a real, low-stakes decision and keep the three notes together in your own reading routine. Revisit your original assumptions once you have seen the outcome. If you want member-only resources or the complete books, use Farnam Street’s services directly; saving public links in ReaderPod does not grant membership access.",
  },
];

// Text and URLs are authored data rather than trusted HTML. The links must be HTTPS.
function escapeHtml(value: string): string {
  return value.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;").replaceAll('"', "&quot;").replaceAll("'", "&#39;");
}
function sourceLink(title: string, url: string): string {
  if (new URL(url).protocol !== "https:") throw new Error("Reading-list source must be HTTPS");
  return `<a href="${escapeHtml(url)}" rel="noopener noreferrer">${escapeHtml(title)}</a>`;
}
function pathFor(slug: string): string { return `${READING_LIST_HUB_PATH}/${slug}`; }

const readingWorkflow = `<h2>Read on iPhone or iPad</h2><p><a href="${APP_STORE_URL}">Download ReaderPod from the App Store</a> and sign in. Open a source link in Safari, then use Share → Save to ReaderPod, or paste the original URL into ReaderPod. The article appears in your personal Queue when the import succeeds. The Free plan includes saving, offline reading after content is saved, highlights, and notes. <a href="/guides/save-articles-iphone">See the step-by-step saving guide</a>.</p><p>Saving a link does not bypass a publisher’s paywall. Bilingual translation is subject to your plan or trial and AI usage allowances. Free does not include Standard AI narration; eligible trial and paid accounts may use it according to their entitlement. See <a href="/bilingual-reading">bilingual reading</a> or <a href="/listen-to-articles">listening to articles</a> for supported workflows.</p>`;

export function buildReadingListPages(lists: readonly ReadingList[] = READING_LISTS): readonly SeoPageEntry[] {
  const slugs = new Set<string>();
  for (const list of lists) {
    if (!/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(list.slug) || slugs.has(list.slug)) throw new Error("Invalid or duplicate reading-list slug");
    slugs.add(list.slug);
  }
  const listPaths = lists.map(list => pathFor(list.slug));
  const hub: SeoPageEntry = {
    path: READING_LIST_HUB_PATH, lang:"en", title:"Curated Reading Lists for Curious Readers", metaDescription:"Explore independent reading lists with original public links, editorial recommendations, and a practical read-later routine for iPhone and iPad.", eyebrow:"Reading Lists", h1:"Curated Reading Lists", lead:"Choose a short reading list for your next quiet reading session. Each links to original public sources, with independent reading guidance for ReaderPod on iPhone and iPad.",
    lastModified: lists.reduce((latest,list)=>list.lastModified > latest ? list.lastModified : latest,"2026-12-31"), schemaType:"CollectionPage", ogType:"website", breadcrumbs:[{name:"Home",path:"/"},{name:"Reading Lists",path:READING_LIST_HUB_PATH}], alternates:[],
    bodyHtml:`<h2>Choose a reading list</h2><ul>${lists.map(list=>`<li><a href="${escapeHtml(pathFor(list.slug))}">${escapeHtml(list.title)}</a>: ${escapeHtml(list.description)}</li>`).join("")}</ul>${readingWorkflow}<p>These are independent editorial lists, not the in-app Discover catalog or live popularity rankings. The original publishers own their articles. We link rather than reproduce their work.</p>`, relatedPaths:["/guides",...listPaths],
  };
  return [hub, ...lists.map((list): SeoPageEntry => ({
    path:pathFor(list.slug), lang:"en", title:list.title, metaDescription:list.description, eyebrow:"Reading List", h1:list.heading, lead:`${list.lead} Save the pieces you want to revisit in ReaderPod on iPhone or iPad.`, lastModified:list.lastModified, schemaType:"CollectionPage", ogType:"website", breadcrumbs:[{name:"Home",path:"/"},{name:"Reading Lists",path:READING_LIST_HUB_PATH},{name:list.title,path:pathFor(list.slug)}], alternates:[],
    bodyHtml:`<h2>What to read</h2><ol>${list.picks.map(p=>`<li><h3>${sourceLink(p.title,p.url)}</h3><p>${escapeHtml(p.source)} · ${escapeHtml(p.note)}</p></li>`).join("")}</ol>${readingWorkflow}<h2>How to use this list</h2><p>${escapeHtml(list.readingAdvice)}</p><h2>Original source references</h2><ul>${list.sourceLinks.map(s=>`<li>${sourceLink(s.title,s.url)}</li>`).join("")}</ul><p>Independent editorial selection, not a ranking. Access was checked on ${escapeHtml(list.lastModified)}; sources may change. <a href="${READING_LIST_HUB_PATH}">Explore all reading lists</a>.</p>`, relatedPaths:[READING_LIST_HUB_PATH,"/guides/save-articles-iphone"],
  }))];
}

export const READING_LIST_SEO_PAGES = buildReadingListPages();
