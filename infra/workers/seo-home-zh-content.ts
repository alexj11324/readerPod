// Pure shared homepage data. Worker SEO registry and marketing UI consume this text;
// no React, assets, rendering, or runtime services in this module.
type Feature = {screen:string;label:string;title:string;body:string;alt:string;link?:{href:string;label:string}};
type Plan = {name:string;monthly:string;yearly?:string;features:string[]};

type TextPart = string | {text: string; href: string};
export type HomepageLocale = "en" | "zh-Hans";

interface ZhHomeCopy {
 meta:{title:string;description:string;lastModified:string};
 hero: {headlineLines:[string,string]; subline:string; appStoreAlt:string; caption:string; phoneAlt:Record<"find"|"feeds"|"discover"|"article"|"voices",string>};
 features: {title:string;features:Feature[]};
 howItWorks:{title:string;introTemplate:[string,string,string,string];introLinks:[{href:string;label:string},{href:string;label:string},{href:string;label:string}];groupLabel:string;tools:Feature[]};
 plans:{title:string;trial:string;monthlySuffix:string;yearlyTemplate:string;freeSubtitle:string;plans:Plan[];limits:string;termsLink:{href:string;label:string}};
 faq:{title:string;items:{question:string;answer:TextPart[]}[]};
 guides:{id:string;title:string;intro:string;items:{href:string;label:string;body:string}[]};
 closing:{title:string;body:string;emailLabel:string};
}

/** Chinese copy uses the same six homepage sections, existing screenshots and links. */
export const ZH_HOME_COPY: ZhHomeCopy = {
  "meta": {
    "title": "ReaderPod：iPhone 与 iPad 稍后阅读、双语对照与 AI 听文章",
    "description": "在 iPhone 与 iPad 上保存文章与无 DRM PDF、订阅 RSS、离线阅读。逐段双语对照与 Folio 阅读助手；符合条件的试用及付费方案可使用 AI 语音朗读。",
    "lastModified": "2026-12-31"
  },
  "hero": {
    "headlineLines": ["iPhone 与 iPad 的", "稍后阅读书库"],
    "subline": "登录 ReaderPod 账号，即可免费收藏文章和无 DRM PDF、订阅 RSS、离线阅读。联网生成译文后可逐段对照；符合条件的试用及付费方案可使用 AI 语音朗读。",
    "appStoreAlt": "在 App Store 下载 ReaderPod（英文官方徽标）",
    "caption": "ReaderPod 的 iPhone 英文界面与示例书库截图。",
    "phoneAlt": {
      "find": "英文阅读器的查找功能，文中高亮匹配的词句",
      "feeds": "英文订阅页，显示当天来自关注作者的文章",
      "discover": "英文 Discover 推荐页，展示艺术与太空主题的文章插图",
      "article": "英文排版阅读页，包含绘画插图和高亮文字",
      "voices": "深色模式下的英文语音选择界面"
    }
  },
  "features": {
    "title": "把想读的内容整理成自己的书库",
    "features": [
      {
        "screen": "recommendations",
        "label": "Discover · 精选推荐",
        "title": "在熟悉的主题里发现新作者",
        "body": "Plus 与 Pro 的 Discover 会根据你在 Discover 内的阅读、收藏和反馈推荐文章。从感兴趣的主题出发，遇见从未读过的作者。",
        "alt": "英文 Discover 文章菜单，含类似推荐、浏览相关文章和不感兴趣选项"
      },
      {
        "screen": "feeds",
        "label": "Feeds · 订阅",
        "title": "在一处阅读关注的作者",
        "body": "按日期浏览关注作者与 RSS 订阅的新文章。Plus 与 Pro 也可通过专属邮箱转发电子报（Newsletter）。Gmail 只读同步仅在功能可用且另行授权时提供，Google 登录不等于授权邮箱。",
        "alt": "英文 Feeds 页面按日期展示关注作者和刊物的文章"
      },
      {
        "screen": "queue",
        "label": "Queue · 稍后阅读",
        "title": "把五分钟或五十分钟的阅读留到合适时候",
        "body": "将文章和无 DRM PDF 保存到 Queue。阅读时间估算帮助你选择下一篇，已完成离线下载的文章没有网络也能读。",
        "alt": "英文 Queue 页面显示已保存文章、阅读时间、进度和标签"
      },
      {
        "screen": "search",
        "label": "Search · 搜索",
        "title": "忘记标题，也能找回读过的文章",
        "body": "记住几个词就可以搜索个人书库，找回曾经收藏的文章，并查看匹配的文段。",
        "alt": "英文搜索页面，在两篇已保存文章中高亮相同关键词"
      }
    ]
  },
  "howItWorks": {
    "title": "按自己的方式阅读",
    "introLinks": [
      {
        "href": "https://getreaderpod.app/zh/bilingual-reading",
        "label": "逐段对照原文与译文"
      },
      {
        "href": "https://getreaderpod.app/zh/listen-to-articles",
        "label": "使用 AI 语音朗读并同步跟读"
      },
      {
        "href": "#guides",
        "label": "查看中文阅读指南"
      }
    ],
    "introTemplate": [
      "需要时可以",
      "。Plus、Pro 或符合条件的试用期间，还可以",
      "。更多技巧请",
      "。"
    ],
    "groupLabel": "阅读工具",
    "tools": [
      {
        "screen": "appearance",
        "label": "外观",
        "title": "把文字调成舒服的样子",
        "body": "选择字体、调整行距、颜色和页边距。睡前可切换深色阅读背景。",
        "alt": "英文深色阅读器，展示字体、颜色、行距和页边距设置"
      },
      {
        "screen": "highlight",
        "label": "高亮",
        "title": "留下值得回看的句子",
        "body": "Notebook 汇集阅读中标记的文字与记下的想法，方便日后温习。",
        "alt": "英文文章选中文字后的高亮和下划线菜单"
      },
      {
        "screen": "find",
        "label": "查找",
        "title": "回到刚才读过的那一段",
        "body": "直接在当前文章查找词汇，回到上下文重读。",
        "alt": "英文文章查找功能，显示高亮的匹配文字和查找控制"
      },
      {
        "screen": "folio",
        "label": "Folio",
        "title": "让难懂的段落更容易理解",
        "body": "联网时可在当前文章中向 Folio 阅读助手提问，让它解释陌生的引用、难懂的段落或概念。问答受方案与 AI 用量限制。",
        "alt": "英文 Folio 阅读助手界面，文章上方有尚未发送的问题"
      },
      {
        "screen": "voices",
        "label": "听读",
        "title": "把长文带进通勤与散步",
        "body": "Plus、Pro 或符合条件的试用期间可用 AI 语音朗读原文或已生成译文。正文随朗读同步高亮；Free 不含 AI 语音。",
        "alt": "ReaderPod 深色模式的英文语音选择页面",
        "link": {
          "href": "https://getreaderpod.app/zh/listen-to-articles",
          "label": "了解如何用 AI 听文章"
        }
      },
      {
        "screen": "reader",
        "label": "翻译",
        "title": "逐段对照两种语言",
        "body": "可只看译文、只看原文，或将译文与原文逐段并列。联网生成译文并下载正文和译文后，可离线阅读；翻译受方案与 AI 用量限制。",
        "alt": "英文阅读器显示英语、西班牙语、法语、日语、韩语和简体中文的阅读语言选项",
        "link": {
          "href": "https://getreaderpod.app/zh/bilingual-reading",
          "label": "了解双语对照阅读"
        }
      }
    ]
  },
  "plans": {
    "title": "比较订阅方案",
    "trial": "符合条件的新账号登录后可获 7 天免费试用，无需绑定支付卡，到期自动结束，不会自动扣费。试用不是付费会员，有独立用量限制，包含 Standard AI 语音；只有主动订阅 Plus 或 Pro 才会收费，可通过 App Store 或在支持网页结账的地区通过网站订阅。",
    "monthlySuffix": " / 月",
    "yearlyTemplate": "或 {price} / 年",
    "freeSubtitle": "无需订阅",
    "plans": [
      {
        "name": "Free",
        "monthly": "$0",
        "features": [
          "收藏文章、标签和离线阅读",
          "高亮、笔记和无 DRM PDF",
          "最多 50 个 RSS 订阅及关注",
          "每月最多 15 篇不同文章的双语翻译（按篇计数）",
          "每月最多 30 次 Folio 问答",
          "每天 5 次 MCP（OAuth）访问",
          "不含 AI 语音、电子报转发、Gmail 同步或 Discover 精选"
        ]
      },
      {
        "name": "Plus",
        "monthly": "$9.99",
        "yearly": "$83.99",
        "features": [
          "包含 Free 的功能",
          "无限量 Standard AI 语音",
          "Discover 个性化精选推荐",
          "专属电子报转发地址",
          "Gmail 只读同步仅在功能可用且另行授权时提供",
          "最多 500 个 RSS 订阅及关注",
          "每月最多 150 篇不同文章的双语翻译（按篇计数）",
          "每月最多 200 次 Folio 问答",
          "不限次 MCP（OAuth）访问"
        ]
      },
      {
        "name": "Pro",
        "monthly": "$19.99",
        "yearly": "$143.99",
        "features": [
          "包含 Plus 的功能",
          "最多 2,000 个 RSS 订阅及关注",
          "每月最多 500 篇不同文章的双语翻译（按篇计数）",
          "每月最多 600 次 Folio 问答",
          "每月最多 5 小时 Frontier AI 语音，用完自动切换为无限量 Standard AI 语音"
        ]
      }
    ],
    "limits": "以上为美国 App Store 基准价格；实际价格与网页结账可用性以付款页面为准。翻译、Folio 与 Frontier AI 语音数量均为上限，另受每日及每月共享 AI 用量限制。符合条件的 Standard AI 语音不消耗该共享额度。付费订阅会自动续订，直至取消。",
    "termsLink": {
      "href": "/terms",
      "label": "订阅条款（英文）"
    }
  },
  "faq": {
    "title": "常见问题",
    "items": [
      {
        "question": "在哪里可以下载 ReaderPod？",
        "answer": [
          "可在 ",
          {
            "text": "App Store",
            "href": "https://apps.apple.com/us/app/readerpod/id6844244508"
          },
          " 下载 iPhone 与 iPad 原生应用。登录 ReaderPod 账号后即可使用免费书库，也可通过 iOS 系统分享菜单、Chromium 浏览器扩展和网页版保存文章。"
        ]
      },
      {
        "question": "Discover 如何推荐文章？",
        "answer": [
          "Top Stories 汇集不同刊物的文章，For You 根据你的兴趣、反馈以及在 Discover 内阅读和收藏的内容调整推荐。Discover 精选包含在 Plus 与 Pro。"
        ]
      },
      {
        "question": "可以在书库里保存哪些内容？",
        "answer": [
          "可以收藏文章、电子报、帖子、播客单集、YouTube 链接和无 DRM PDF。PDF 可按原版式阅读，或让文字适应屏幕。部分出版物需要单独订阅，ReaderPod 不绕过付费墙。"
        ]
      },
      {
        "question": "阅读与翻译支持什么语言？",
        "answer": [
          "应用界面支持英语、简体中文、繁体中文、法语、日语、西班牙语和韩语。阅读时可按需显示译文或原文与译文对照；实际可选翻译语言以应用中的语言选项为准。"
        ]
      },
      {
        "question": "必须付费吗？免费试用会自动扣费吗？",
        "answer": [
          "不必付费，但需登录 ReaderPod 账号。Free 可保存文章、离线阅读、做高亮和笔记，最多订阅 50 个 RSS，每月最多双语翻译 15 篇不同文章（按篇计数）、向 Folio 提问 30 次，每天可通过 MCP（OAuth）访问 5 次。Plus 提供无限量 Standard AI 语音、Discover 和电子报转发等；Pro 还包含 Frontier AI 语音。AI 翻译、Folio 和 Frontier 语音有每日及每月共享用量限制。符合条件的新账号登录后开启独立的 7 天免费试用，无需支付卡，到期不会自动扣费。"
        ]
      },
      {
        "question": "我的书库内容会公开吗？",
        "answer": [
          "收藏文章、高亮、私人订阅及转发电子报按账号隔离，不进入公开 Discover 推荐。",
          {
            "text": "隐私政策（英文）",
            "href": "/privacy"
          },
          " 说明使用翻译、朗读或 Folio 时哪些文本会传送给服务提供者。"
        ]
      },
      {
        "question": "如果不再使用 ReaderPod，如何处理数据和订阅？",
        "answer": [
          "可通过 ",
          {
            "text": "privacy@getreaderpod.app",
            "href": "mailto:privacy@getreaderpod.app"
          },
          " 申请个人书库、高亮、笔记与关注订阅的数据副本。设备端 Markdown 或 JSON 导出仅在功能开启时提供。删除账号不会自动取消通过 Apple 购买的订阅。",
          {
            "text": "支持中心（英文）",
            "href": "/support"
          },
          " 提供账号删除、订阅管理及优惠码说明。"
        ]
      }
    ]
  },
  "guides": {
    "id": "guides",
    "title": "中文阅读指南",
    "intro": "从真实的阅读场景出发，了解如何使用 ReaderPod，以及免费方案与付费功能的区别。",
    "items": [
      {
        "href": "/zh/save-articles-iphone",
        "label": "如何在 iPhone 保存文章，稍后离线阅读",
        "body": "用 iOS 分享菜单或电脑保存网页，准备离线阅读。"
      },
      {
        "href": "/zh/bilingual-reading",
        "label": "英文长文的逐段双语对照阅读",
        "body": "了解如何对照原文和译文，以及翻译用量。"
      },
      {
        "href": "/zh/listen-to-articles",
        "label": "在 iPhone 和 iPad 上用 AI 听文章",
        "body": "在通勤时听长文，使用同步高亮，了解语音方案。"
      },
      {
        "href": "/zh/rss-newsletter-reader-iphone",
        "label": "如何订阅 RSS 与电子报",
        "body": "关注博客与通讯，将值得细读的文章保存到 Queue。"
      },
      {
        "href": "/zh/pocket-alternative",
        "label": "Pocket 停服后的稍后阅读替代方案",
        "body": "比较 ReaderPod、Readwise Reader、Matter 与 Instapaper。"
      }
    ]
  },
  "closing": {
    "title": "有问题？欢迎联系我们",
    "body": "想进一步了解 ReaderPod 的阅读功能或订阅方案？",
    "emailLabel": "发送邮件"
  }
};
