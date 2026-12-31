import {renderToStaticMarkup} from 'react-dom/server';
import {Layout,Island} from './layouts/Layout';
import {HomePage} from '@/components/pages/home/page';
import {DEFAULT_FOOTER_LINKS} from '@/components/sections/site-footer';
import {EditorialContent} from '@/components/sections/EditorialContent';
import {Container} from '@/components/ui/layout';
import {Heading,Text} from '@/components/ui/typography';
import {Button} from '@/components/ui/button';
import {homeAnalytics} from './home-analytics';
import data from '../.generated/content.json';

export function renderPages(style:string,script:string){
 const shared={buildId:data.buildId,style,script};
 const wrap=(el:React.ReactElement)=>'<!doctype html>'+renderToStaticMarkup(el);
 const home=wrap(<Layout {...shared} home title="Read-it-later app for iPhone and iPad" description="Your read-it-later library for iPhone and iPad. Save articles, follow RSS, read offline and see translations beside the original. AI narration on eligible trials and paid plans." image="/readerpod-share.jpg" canonical={data.home.canonical} exactGraph={data.home.graph} alternates={data.home.alternates} footerLinks={[...new Map([...DEFAULT_FOOTER_LINKS,...data.home.footerLinks].map(link=>[link.href,link])).values()]} imageAlt="ReaderPod showing personalized discovery and an illustrated article on iPhone">
  <script dangerouslySetInnerHTML={{__html:homeAnalytics}}/>
  <Island name="HomePage"><HomePage/></Island>
 </Layout>);
 const pages=data.pages.map(page=>({route:page.route,html:wrap(<Layout {...shared} home={page.kind==="home"} title={page.title} absoluteTitle={page.absoluteTitle} description={page.description} canonical={page.canonical} image={data.shareImage} imageAlt={page.kind==="home"?"ReaderPod iPhone 英文示例界面：个性化推荐与带插图的阅读页面":undefined} exactGraph={page.graph} lang={page.lang as 'en'|'zh-Hans'} alternates={'alternates' in page?page.alternates??[]:[]} type={'ogType' in page&&page.ogType==='article'?'article':'website'} modified={'lastModified' in page?page.lastModified:undefined}>{page.kind==="home"?<Island name="HomePage"><HomePage lang="zh-Hans"/></Island>:<EditorialContent page={page}/>}</Layout>)}));
 const notFound=wrap(<Layout {...shared} title="Page not found" canonical="https://getreaderpod.app/404" noindex><main className="bg-ploy-background-primary text-ploy-text-primary"><Container className="max-w-[44rem] pt-24 pb-32"><Heading as="h1" size="xl">Page not found</Heading><Text className="mt-6">This page is not available. Browse ReaderPod guides or go back to the homepage.</Text><div className="mt-6 flex gap-3"><Button href="/">Home</Button><Button variant="secondary" href="/guides">Guides</Button></div></Container></main></Layout>);
 return [{route:'/',html:home},...pages,{route:'/404.html',html:notFound}];
}
