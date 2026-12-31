# ReaderPod site design

## Direction and feeling
- Clean Canvas: a clean Apple-app look in white and black; the page should read like the app itself.

## Palette
- `#FFFFFF` — page background, white app-screen surfaces, and white controls on dark surfaces.
- `#F5F5F7` — soft gray feature cards, grouped app-screen surfaces, secondary controls, and the reader tool selector.
- `#1D1D1F` — primary text, primary buttons, logo tile, and device bezels.
- `#000000` — configured pure-black accent-primary token; the dark surfaces listed above render in near-black `#1D1D1F` in the current components.
- `#6E6E73` — secondary copy, labels, and other de-emphasized text.
- Approximately `#E5E5EA` — hairline dividers and outlines in the navigation, FAQ, and app UI.

## Typography
- Use native system type on Apple devices, with Geist and Figtree as fallbacks. Keep the display copy short and centered.
- Headings use weight 650 (700 for bold), `-0.035em` tracking, and `1.05` line-height. Display sizing is 2.5rem on phones, 4rem at small breakpoints, and 5rem on desktop; section headings scale from 2rem to 3.25rem.
- Body copy uses weight 400 (600 bold), normal tracking, and `1.55` line-height. Buttons use weight 550, `-0.01em` tracking, and `1` line-height.

## Shape and components
- Buttons are pills; cards have a 28px radius, soft gray fill, and no border. Inputs use a 12px radius.
- Use authentic ReaderPod captures with the corresponding Apple Product Bezels from https://developer.apple.com/design/resources/#product-bezels. The current iPhone 18 Pro captures are 1206 × 2622 inside a 1350 × 2760 black portrait bezel. Keep each complete device upright, at the same scale, without added shadows, overlap or animation.
- The logo pairs the real ReaderPod App Store icon (black rounded square with three white page shapes) with the ReaderPod wordmark. The same app icon is used for the browser favicon and Apple touch icon.

## Layout and imagery
- Use a compact product navigation bar above a white hero. Center the ReaderPod icon and name, a two-line headline, a short paragraph and one unmodified English black App Store download badge linked to the ReaderPod listing.
- Keep the five upright iPhones in a staggered row with Discover in the center. Smaller screens show Discover between two partial neighboring devices. Identify examples as a sample library.
- Present Discover, Feeds, Queue and Search in a pale gray section with white panels. Show all four on scroll. Place the reader controls in a separate white section with a segmented selector.
- Keep all publication content inside noninteractive app screenshots. No article cards, media links, or separate article artwork. Maintain image credits in public/screens/credits.txt.
- Compare Free, Plus and Pro below the tour. Group questions and contact details on a soft gray surface.

## Legal and support pages
- Privacy, Terms, and Support share a quiet reading-page shell: white background, centered column capped at 44rem, generous top/bottom spacing, and the shared sticky navigation and footer.
- The page title is a large left-aligned heading. A thin divider underlines the title area; Privacy and Terms show a small last-updated line there. Body content uses dark-text and secondary-gray typography, with clear section headings, spaced paragraphs, bulleted lists, and understated inline links. The Privacy page starts with a quick-read summary list before its numbered sections. The title and body enter with the site's brief upward fade.
- The support and legal pages mirror the versioned public Worker text, including dates and links.

## How-to guide pages
- `/listen-to-articles` and `/bilingual-reading` use the shared quiet reading-page shell: the sticky site navigation and footer, a white page, and a centered reading column capped at 44rem.
- Each page has one large left-aligned H1 and a direct-answer lead above a thin divider, followed by two real ReaderPod iPhone captures in a centered two-column grid with descriptive alt text.
- The how-to steps use an ordered list with numbered gray circles. Direct-answer questions are separated by hairline dividers; the save/read/listen workflow sits in a soft-gray, 28px-radius card.
- Finish with a related-guide link and a centered App Store download badge separated by a thin top divider.

## Motion
- On the homepage, animate hero copy only; the hero devices remain still. How-to guide pages use the shared entrance animation for their title and full content, including the app captures.
- The visitor selects reader tools. The closing invitation appears on scroll.
- Honor reduced-motion preferences by disabling motion and smooth scrolling.
