import {type ReactNode,useEffect} from 'react';
import {DEFAULT_NAV_LINKS} from '@/components/sections/site-nav';

export function navLinks(home:boolean,lang:"en"|"zh-Hans",languageHref:string,hasCounterpart:boolean){
 if(lang==="zh-Hans")return [
  {label:"首页",href:"/zh"},{label:"双语对照",href:"/zh/bilingual-reading"},
  {label:"AI 听文章",href:"/zh/listen-to-articles"},{label:"RSS 与电子报",href:"/zh/rss-newsletter-reader-iphone"},
  {label:"阅读指南",href:"/zh/save-articles-iphone"},{label:"对比",href:"/zh/pocket-alternative"},
  {label:hasCounterpart?"English":"English homepage",href:languageHref,lang:"en"},{label:"打开网页版",href:"https://app.getreaderpod.app"},
 ];
 return DEFAULT_NAV_LINKS.map(link=>link.lang==="zh-Hans"?{...link,label:hasCounterpart?"中文":"中文首页",href:languageHref}:
  home&&link.href==="https://app.getreaderpod.app"?{...link,href:"https://app.getreaderpod.app?rp_entry=home"}:link);
}
export function Ready({children,name}:{children:ReactNode;name:string}){
 useEffect(()=>{document.dispatchEvent(new CustomEvent('marketing:hydrated',{detail:name}));},[name]);
 return children;
}
