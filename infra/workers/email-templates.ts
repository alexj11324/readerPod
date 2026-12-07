// Resend-style branded transactional email templates for Cloudflare Email Sending (`env.EMAIL`).
// Every template returns BOTH `html` (responsive editorial layout) and `text` (plain-text fallback)
// to maximize deliverability and satisfy Cloudflare Email Service best practices.

export type EmailTemplateName =
  | "welcome"
  | "verification_code"
  | "support_receipt"
  | "kindle_setup"
  | "reading_digest";

export interface RenderedEmail {
  subject: string;
  html: string;
  text: string;
}

export interface EmailTemplatePayloads {
  welcome: {
    userName?: string;
    appUrl?: string;
  };
  verification_code: {
    code: string;
    expiresMinutes?: number;
  };
  support_receipt: {
    ticketId: string;
    topic: string;
    messagePreview?: string;
  };
  kindle_setup: {
    kindleEmail: string;
    senderEmail?: string;
  };
  reading_digest: {
    userName?: string;
    periodLabel: string;
    items: Array<{ title: string; source: string; url: string; minutes: number }>;
  };
}

function escapeHtml(raw: string): string {
  return raw
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function wrapEditorialShell(params: {
  preheader: string;
  eyebrow: string;
  heading: string;
  bodyHtml: string;
  ctaLabel?: string;
  ctaUrl?: string;
  footerNote?: string;
}): string {
  const ctaBlock =
    params.ctaLabel && params.ctaUrl
      ? `<tr>
          <td style="padding:24px 0 8px 0;">
            <a href="${escapeHtml(params.ctaUrl)}" style="display:inline-block;background:#111113;color:#ffffff;font-family:-apple-system,BlinkMacSystemFont,'SF Pro Text','Segoe UI',Roboto,sans-serif;font-size:15px;font-weight:600;line-height:1;text-decoration:none;padding:14px 24px;border-radius:999px;">
              ${escapeHtml(params.ctaLabel)}
            </a>
          </td>
        </tr>`
      : "";

  return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <meta name="color-scheme" content="light dark" />
  <title>${escapeHtml(params.heading)}</title>
</head>
<body style="margin:0;padding:0;background:#f5f5f7;color:#111113;-webkit-font-smoothing:antialiased;">
  <div style="display:none;max-height:0;overflow:hidden;opacity:0;">${escapeHtml(params.preheader)}</div>
  <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background:#f5f5f7;padding:32px 16px;">
    <tr>
      <td align="center">
        <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width:560px;background:#ffffff;border-radius:20px;border:1px solid #e5e5ea;overflow:hidden;">
          <tr>
            <td style="padding:32px 32px 24px 32px;font-family:-apple-system,BlinkMacSystemFont,'SF Pro Display','Segoe UI',Roboto,sans-serif;">
              <table role="presentation" width="100%" cellspacing="0" cellpadding="0">
                <tr>
                  <td style="font-size:12px;font-weight:700;letter-spacing:0.08em;text-transform:uppercase;color:#6e6e73;padding-bottom:10px;">
                    ReaderPod · ${escapeHtml(params.eyebrow)}
                  </td>
                </tr>
                <tr>
                  <td style="font-size:24px;font-weight:700;line-height:1.25;color:#111113;padding-bottom:16px;">
                    ${escapeHtml(params.heading)}
                  </td>
                </tr>
                <tr>
                  <td style="font-size:15px;line-height:1.65;color:#3a3a3c;font-family:-apple-system,BlinkMacSystemFont,'SF Pro Text','Segoe UI',Roboto,sans-serif;">
                    ${params.bodyHtml}
                  </td>
                </tr>
                ${ctaBlock}
              </table>
            </td>
          </tr>
          <tr>
            <td style="padding:20px 32px 28px 32px;border-top:1px solid #f0f0f3;font-family:-apple-system,BlinkMacSystemFont,'SF Pro Text','Segoe UI',Roboto,sans-serif;font-size:12px;line-height:1.6;color:#8e8e93;">
              ${escapeHtml(params.footerNote || "Sent by ReaderPod · Calm global reading, bilingual translation & AI narration.")}<br/>
              <a href="https://getreaderpod.app/privacy" style="color:#6e6e73;text-decoration:underline;">Privacy</a> ·
              <a href="https://getreaderpod.app/terms" style="color:#6e6e73;text-decoration:underline;">Terms</a> ·
              <a href="mailto:support@getreaderpod.app" style="color:#6e6e73;text-decoration:underline;">support@getreaderpod.app</a>
            </td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>`;
}

export function renderEmailTemplate<T extends EmailTemplateName>(
  template: T,
  data: EmailTemplatePayloads[T]
): RenderedEmail {
  switch (template) {
    case "welcome": {
      const d = data as EmailTemplatePayloads["welcome"];
      const greeting = d.userName ? `Hi ${escapeHtml(d.userName)},` : "Welcome to ReaderPod,";
      const appUrl = d.appUrl || "https://getreaderpod.app";
      return {
        subject: "Welcome to ReaderPod — Your calm reading river awaits",
        html: wrapEditorialShell({
          preheader: "Save long-form articles, switch to bilingual reading, and listen anywhere.",
          eyebrow: "Welcome",
          heading: "Your quiet reading space is ready.",
          bodyHtml: `<p style="margin:0 0 12px 0;">${greeting}</p>
            <p style="margin:0 0 12px 0;">ReaderPod brings together long-form essays, newsletters, podcasts, faithful paragraph-by-paragraph bilingual translation, and natural AI narration in one calm iOS &amp; iPadOS library.</p>
            <ul style="margin:0;padding-left:20px;color:#3a3a3c;">
              <li style="margin-bottom:6px;">Share any Safari article directly to your Queue.</li>
              <li style="margin-bottom:6px;">Tap <strong>A文</strong> in the reader for instant bilingual translation.</li>
              <li>Reply to this email anytime at <strong>founder@getreaderpod.app</strong>.</li>
            </ul>`,
          ctaLabel: "Open ReaderPod",
          ctaUrl: appUrl,
        }),
        text: `${d.userName ? `Hi ${d.userName},` : "Welcome to ReaderPod,"}\n\nYour quiet reading space is ready.\n- Share any Safari article directly to your Queue.\n- Tap A文 in the reader for instant bilingual translation.\n- Questions or ideas? Email founder@getreaderpod.app.\n\nOpen ReaderPod: ${appUrl}`,
      };
    }

    case "verification_code": {
      const d = data as EmailTemplatePayloads["verification_code"];
      const mins = d.expiresMinutes ?? 10;
      const safeCode = escapeHtml(d.code);
      return {
        subject: `${d.code} is your ReaderPod verification code`,
        html: wrapEditorialShell({
          preheader: `Use code ${d.code} to verify your ReaderPod sign-in.`,
          eyebrow: "Security",
          heading: "Verify your sign-in",
          bodyHtml: `<p style="margin:0 0 16px 0;">Enter the one-time verification code below in ReaderPod. It expires in ${mins} minutes.</p>
            <div style="background:#f5f5f7;border:1px solid #e5e5ea;border-radius:14px;padding:18px 20px;text-align:center;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:28px;font-weight:700;letter-spacing:0.22em;color:#111113;margin:0 0 16px 0;">
              ${safeCode}
            </div>
            <p style="margin:0;font-size:13px;color:#6e6e73;">If you didn't request this code, you can safely ignore this email.</p>`,
        }),
        text: `Your ReaderPod verification code is: ${d.code}\n\nIt expires in ${mins} minutes. If you didn't request this code, you can safely ignore this email.`,
      };
    }

    case "support_receipt": {
      const d = data as EmailTemplatePayloads["support_receipt"];
      const previewBlock = d.messagePreview
        ? `<blockquote style="margin:14px 0;padding:12px 16px;border-left:3px solid #d1d1d6;background:#fafafa;border-radius:0 10px 10px 0;color:#48484a;font-size:14px;">${escapeHtml(d.messagePreview.slice(0, 400))}</blockquote>`
        : "";
      return {
        subject: `[ReaderPod #${d.ticketId}] We received your message: ${d.topic}`,
        html: wrapEditorialShell({
          preheader: `Ticket #${d.ticketId} received — we will reply shortly.`,
          eyebrow: `Support #${d.ticketId}`,
          heading: "We received your note",
          bodyHtml: `<p style="margin:0 0 12px 0;">Thanks for reaching out about <strong>${escapeHtml(d.topic)}</strong>. Our team reads every message and will follow up as soon as possible.</p>
            ${previewBlock}
            <p style="margin:0;font-size:13px;color:#6e6e73;">You can reply directly to this email to add screenshots or extra details.</p>`,
        }),
        text: `Thanks for reaching out to ReaderPod (Ticket #${d.ticketId}) about "${d.topic}".\n\n${d.messagePreview ? `Your message:\n${d.messagePreview.slice(0, 400)}\n\n` : ""}Reply directly to this email to add more details.`,
      };
    }

    case "kindle_setup": {
      const d = data as EmailTemplatePayloads["kindle_setup"];
      const sender = d.senderEmail || "kindle@getreaderpod.app";
      return {
        subject: "Finish connecting Send to Kindle in ReaderPod",
        html: wrapEditorialShell({
          preheader: `Authorize ${sender} in your Amazon Approved Personal Document E-mail List.`,
          eyebrow: "Send to Kindle",
          heading: "Approve ReaderPod on Amazon",
          bodyHtml: `<p style="margin:0 0 12px 0;">To deliver long-form articles to <strong>${escapeHtml(d.kindleEmail)}</strong>, add the sender address below to your Amazon <em>Approved Personal Document E-mail List</em>:</p>
            <div style="background:#f5f5f7;border:1px solid #e5e5ea;border-radius:12px;padding:14px 16px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:15px;font-weight:600;color:#111113;margin:0 0 14px 0;">
              ${escapeHtml(sender)}
            </div>
            <p style="margin:0;font-size:13px;color:#6e6e73;">Once approved, any article you export from ReaderPod will arrive cleanly formatted on your Kindle.</p>`,
        }),
        text: `To deliver articles to ${d.kindleEmail}, add ${sender} to your Amazon Approved Personal Document E-mail List.`,
      };
    }

    case "reading_digest": {
      const d = data as EmailTemplatePayloads["reading_digest"];
      const listHtml = d.items
        .slice(0, 8)
        .map(
          (item) => `<li style="margin:0 0 12px 0;">
            <a href="${escapeHtml(item.url)}" style="color:#111113;font-weight:600;text-decoration:none;">${escapeHtml(item.title)}</a><br/>
            <span style="font-size:13px;color:#6e6e73;">${escapeHtml(item.source)} · ${item.minutes} min read</span>
          </li>`
        )
        .join("");
      const listText = d.items
        .slice(0, 8)
        .map((item, i) => `${i + 1}. ${item.title} (${item.source}, ${item.minutes} min)\n   ${item.url}`)
        .join("\n\n");
      return {
        subject: `ReaderPod ${d.periodLabel} Digest — ${d.items.length} picks in your river`,
        html: wrapEditorialShell({
          preheader: `${d.items.length} curated reads waiting in your ReaderPod queue.`,
          eyebrow: d.periodLabel,
          heading: "Your Reading Digest",
          bodyHtml: `<p style="margin:0 0 14px 0;">${d.userName ? `Hi ${escapeHtml(d.userName)}, here` : "Here"} are the top pieces waiting in your Queue:</p>
            <ul style="margin:0;padding-left:18px;">${listHtml}</ul>`,
          ctaLabel: "Read in ReaderPod",
          ctaUrl: "https://getreaderpod.app",
        }),
        text: `ReaderPod ${d.periodLabel} Digest\n\n${listText}\n\nOpen ReaderPod: https://getreaderpod.app`,
      };
    }
  }
}
