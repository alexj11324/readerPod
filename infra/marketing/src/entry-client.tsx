import '@fontsource-variable/geist';
import '@fontsource-variable/figtree';
import '@fontsource-variable/noto-sans-sc';
import './styles/globals.css';
import {hydrateRoot} from 'react-dom/client';
import {SiteNav} from '@/components/sections/site-nav';
import {navLinks,Ready} from './islands';

const nav=document.querySelector<HTMLElement>('[data-marketing-island="SiteNav"]');
if(nav){
 const lang=document.documentElement.lang==='zh-Hans'?'zh-Hans':'en';
 const languageHref=document.documentElement.dataset.marketingLanguageHref??(lang==='zh-Hans'?'/':'/zh');
 hydrateRoot(nav,<Ready name="SiteNav"><SiteNav links={navLinks(document.documentElement.dataset.marketingHome==='true',lang,languageHref,document.documentElement.dataset.marketingHasCounterpart==='true')} lang={lang}/></Ready>);
}
const home=document.querySelector<HTMLElement>('[data-marketing-island="HomePage"]');
if(home){
 void import('@/components/pages/home/page').then(({HomePage})=>{
  hydrateRoot(home,<Ready name="HomePage"><HomePage lang={document.documentElement.lang==="zh-Hans"?"zh-Hans":"en"}/></Ready>);
 });
}
