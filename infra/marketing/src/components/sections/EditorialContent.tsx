
import {Container} from "@/components/ui/layout";
import {Heading,Text} from "@/components/ui/typography";
import {Button} from "@/components/ui/button";
import type { SeoPageEntry } from "../../../../workers/seo-types";
interface Page {kind:string; title:string; absoluteTitle:string; lang:string; eyebrow:string; bodyHtml:string; heading?:string; h1?:string; lead?:string; lastModified?:string; breadcrumbs?:SeoPageEntry['breadcrumbs']; alternates?:SeoPageEntry['alternates']; quickAnswers?:SeoPageEntry['quickAnswers']; related?:readonly {path:string;title:string;description:string}[]; ctaHeading?:string; ctaBody?:string;}
interface Props{page:Page}
export function EditorialContent({page}:Props){ const isZh=page.lang==='zh-Hans'; const editorial=page.kind==='editorial';
const alt=page.alternates?.find(x=>x.hreflang===(isZh?'en':'zh-Hans'));
const heading=page.ctaHeading??(isZh?'在 iPhone 和 iPad 上开始使用 ReaderPod':'Start reading with ReaderPod on iPhone and iPad');
const ctaBody=page.ctaBody??(isZh?'收集长文、RSS 订阅、Newsletter 与无 DRM PDF，离线阅读、双语对照、AI 语音听文章，并与 Folio 一起精读。免费起步，符合条件的新账号可享 7 天无扣费试用。':'Collect articles, RSS feeds, newsletters, and DRM-free PDFs to read offline, translate side-by-side, listen with AI voices, and ask Folio questions. Start free; eligible new accounts receive a complimentary 7-day trial.');

return (
<main className="guide bg-ploy-background-primary text-ploy-text-primary">
  <Container width="narrow" className="max-w-[44rem] pt-14 pb-24 sm:pt-24 sm:pb-32">
    {editorial && <div className="topbar flex items-start justify-between gap-3 text-sm text-ploy-text-secondary">
      <nav className="breadcrumbs" aria-label={isZh?'面包屑导航':'Breadcrumb'}><ol className="flex flex-wrap gap-2">{page.breadcrumbs?.map((crumb,i)=><li key={crumb.path}>{i===page.breadcrumbs!.length-1?<span aria-current="page">{crumb.name}</span>:<a className="underline-offset-4 hover:underline" href={crumb.path}>{crumb.name}</a>}</li>)}</ol></nav>
      <a className="lang-switch underline" href={alt?.href??(isZh?'/':'/zh')} hrefLang={isZh?'en':'zh-Hans'}>{isZh?(alt?'English':'English homepage'):(alt?'中文':'中文首页')}</a>
    </div>}
    <header className="article-header guide__header border-b border-ploy-border-primary pb-10 mt-5">
      <Text size="xs" className="eyebrow">ReaderPod · {page.eyebrow}</Text>
      <Heading as="h1" size="xl" className="mt-3">{page.h1??page.heading}</Heading>
      {page.lead && <Text size="lg" className="lead mt-5">{page.lead}</Text>}
      {page.lastModified && <p className="meta mt-4 text-sm text-ploy-text-secondary">{isZh?'更新于':'Updated'} <time dateTime={page.lastModified}>{page.lastModified}</time></p>}
    </header>
    <article className="prose marketing-prose mt-10" dangerouslySetInnerHTML={{__html:page.bodyHtml}} />
    {!!page.quickAnswers?.length && <section className="quick-answers mt-12" aria-labelledby="quick-answers-heading"><Heading as="h2" size="lg" id="quick-answers-heading">{isZh?'常见问答':'Quick Answers'}</Heading><div className="qa-list mt-2 divide-y divide-ploy-border-primary">{page.quickAnswers.map(q=><div key={q.question} className="qa-item py-6"><Heading as="h3" size="md">{q.question}</Heading><Text className="mt-2">{q.answer}</Text></div>)}</div></section>}
    {!!page.related?.length && <section className="related mt-12" aria-labelledby="related-heading"><Heading as="h2" size="lg" id="related-heading">{isZh?'相关指南':'Related Guides'}</Heading><div className="related-grid mt-4 grid gap-3">{page.related.map(r=><a key={r.path} className="related-card rounded-card bg-ploy-background-secondary p-5 hover:underline" href={r.path}><Heading as="h3" size="sm">{r.title}</Heading><Text className="mt-2" size="sm">{r.description}</Text></a>)}</div></section>}
    {editorial && <section className="cta-box mt-12 rounded-card bg-ploy-background-secondary p-6 sm:p-10" aria-labelledby="cta-heading"><Heading as="h2" size="lg" id="cta-heading">{heading}</Heading><Text className="mt-3">{ctaBody}</Text><div className="cta-actions mt-6 flex flex-wrap gap-3"><Button href="https://apps.apple.com/us/app/readerpod/id6844244508" target="_blank" rel="noopener noreferrer">{isZh?'在 App Store 下载':'Download on the App Store'}</Button><Button href="https://app.getreaderpod.app" variant="secondary">{isZh?'打开网页版':'Open Web App'}</Button></div></section>}
  </Container>
</main>
);
}
