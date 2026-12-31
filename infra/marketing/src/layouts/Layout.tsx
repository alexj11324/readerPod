import {type ReactNode} from 'react';
import {renderToString} from 'react-dom/server';
import {SiteNav} from '@/components/sections/site-nav';
import {SiteFooter,type FooterLink} from '@/components/sections/site-footer';
import {SEO} from '@/components/seo';
import {APP_ICON_URL} from '@/components/ui/logo';
import {SITE_CONFIG} from '@/site-config';
import {navLinks,Ready} from '../islands';

interface Props {
 title:string;description?:string;canonical:string;image?:string;imageAlt?:string;noindex?:boolean;
 exactGraph?:Record<string,unknown>;absoluteTitle?:string;alternates?:readonly {hreflang:string;href:string}[];
 lang?:'en'|'zh-Hans';modified?:string;type?:'website'|'article';footerLinks?:FooterLink[];
 buildId:string;home?:boolean;style:string;script:string;children:ReactNode;
}
export function Island({name,children}:{name:string;children:ReactNode}){
 return <div className="marketing-island" data-marketing-island={name} dangerouslySetInnerHTML={{__html:renderToString(<Ready name={name}>{children}</Ready>)}}/>;
}
// Keep native dialog controls responsive even when the shared client bundle
// is still downloading. Replay only a real clicked button in its own island.
const earlyClick=`{let pending;const home=document.documentElement.dataset.marketingHome==='true';const remember=event=>{const button=event.target.closest('button[aria-haspopup="dialog"]');if(button)pending=button;};const stop=()=>{document.removeEventListener('click',remember);document.removeEventListener('marketing:hydrated',ready);};const ready=event=>{if(!pending){if(event.detail===(home?'HomePage':'SiteNav'))stop();return;}const target=pending.closest('[data-marketing-island]');if(target?.dataset.marketingIsland!==event.detail)return;const button=pending;stop();button.click();};document.addEventListener('click',remember);document.addEventListener('marketing:hydrated',ready);}`;
export function Layout({title,description,canonical,image,imageAlt,noindex=false,type='website',exactGraph,absoluteTitle,alternates=[],lang='en',modified,footerLinks,buildId,home=false,style,script,children}:Props){
 const language=lang==="zh-Hans"?"en":"zh-Hans";
 const counterpart=alternates.find(alternate=>alternate.hreflang===language);
 const alternateUrl=counterpart?new URL(counterpart.href,SITE_CONFIG.publicSiteUrl):undefined;
 if(alternateUrl&&alternateUrl.origin!==new URL(SITE_CONFIG.publicSiteUrl).origin)throw Error("Invalid marketing language counterpart");
 const languageHref=alternateUrl?.pathname??(lang==="zh-Hans"?"/":"/zh");
 const imageUrl=image?new URL(image,SITE_CONFIG.publicSiteUrl).toString():undefined;
 return <html lang={lang} data-marketing-build={buildId} data-marketing-home={String(home)} data-marketing-language-href={languageHref} data-marketing-has-counterpart={String(!!counterpart)}>
  <head>
   <meta charSet="UTF-8"/>
   <meta name="viewport" content="width=device-width, initial-scale=1.0"/>
   <link rel="icon" type="image/png" sizes="240x240" href={APP_ICON_URL}/>
   <link rel="apple-touch-icon" href={APP_ICON_URL}/>
   <SEO title={title} description={description??SITE_CONFIG.description} canonicalUrl={canonical} imageUrl={imageUrl} imageAlt={imageAlt} noindex={noindex} type={type} siteName={SITE_CONFIG.name} exactGraph={exactGraph} absoluteTitle={absoluteTitle} alternates={alternates} locale={lang==='zh-Hans'?'zh_CN':'en_US'} modified={modified}/>
   <link rel="stylesheet" href={style}/>
   <script type="module" src={script}/>
  </head>
  <body className="font-body antialiased">
   <Island name="SiteNav"><SiteNav links={navLinks(home,lang,languageHref,!!counterpart)} lang={lang}/></Island>
   <script dangerouslySetInnerHTML={{__html:earlyClick}}/>
   {children}
   <SiteFooter links={footerLinks} lang={lang}/>
  </body>
 </html>;
}
